defmodule Clay.RetentionTest do
  # Billing fixtures configure Stripe at call time.
  # shared: application config stripe is global
  use Clay.DataCase, async: false
  @moduletag area: :storage
  import Clay.AccountsFixtures
  import Clay.StorageFixtures
  alias Clay.{Accounts, Authz, Chat, Retention, Storage, Usage}
  alias Clay.Accounts.{Scope, Tenant, User, UserToken}
  alias Clay.Chat.{Event, Log, PrivateEntry}
  alias Clay.Projects.Record
  alias Clay.Retention.{Data, DeletionJob, Export}
  alias Clay.Screening.Decision
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {scope, project} = project_fixture(Path.join(tmp, "project"))
    File.mkdir_p!(Path.join(project.dir, "export"))
    File.write!(Path.join(project.dir, "main.scad"), "cube(10);")
    File.write!(Path.join(project.dir, "export/part.stl"), "solid part\nendsolid part\n")
    backend = {Storage.Local, %{root: Path.join(tmp, "objects")}}
    File.mkdir_p!(elem(backend, 1).root)
    %{scope: scope, project: project, backend: backend}
  end

  test "removal refuses a symlinked project directory", %{tmp_dir: tmp} do
    target = Path.join(tmp, "target")
    link = Path.join(tmp, "link")
    File.mkdir_p!(target)
    File.write!(Path.join(target, "keep.scad"), "cube(1);")
    File.ln_s!(target, link)
    assert {:error, :unsafe_project_directory} = Clay.Retention.Files.remove(link)
    assert File.read!(Path.join(target, "keep.scad")) == "cube(1);"
    assert File.read_link!(link) == target
  end

  test "deletion revokes access, drains policies, and persists one retryable job", context do
    %{scope: scope, project: project} = context
    session = sandbox_session(scope, project)
    token = Accounts.generate_user_session_token(scope.user)
    {magic, _} = generate_user_magic_link_token(scope.user)
    topic = "users_sessions:#{Base.url_encode64(token)}"
    ClayWeb.Endpoint.subscribe(topic)

    assert {:ok, deletion} = Accounts.delete_account(scope)
    assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    assert DateTime.diff(deletion.purge_after, DateTime.utc_now()) >= 3899
    assert {:ok, ^deletion} = Accounts.delete_account(scope)

    assert Repo.aggregate(
             from(o in Oban.Job, where: o.worker == "Clay.Retention.DeletionJob"),
             :count
           ) == 1

    assert nil == Accounts.get_user_by_session_token(token)
    assert nil == Accounts.get_user_by_magic_link_token(magic)
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(magic)
    assert {:error, :not_found} = Accounts.deliver_login_instructions(scope.user, & &1)
    assert {:error, :inactive_session} = Clay.Sessions.mint(session.id)
    assert {:error, :forbidden} = Authz.authorize(scope, :write, project)
    assert {:error, :forbidden} = Authz.authorize(scope, :create, {:tenant, scope.tenant_id})
    assert {:error, :forbidden} = Export.build(scope)
    assert {:ok, {:pending, _}} = Retention.purge(scope.tenant_id)

    assert {:snooze, seconds} =
             DeletionJob.perform(%Oban.Job{args: %{"tenant_id" => scope.tenant_id}})

    assert seconds > 0
  end

  test "purge removes all owned objects and rows while preserving another tenant", context do
    %{scope: scope, project: project, backend: backend, tmp_dir: tmp} = context
    {other, other_project} = project_fixture(Path.join(tmp, "other"))
    File.mkdir_p!(other_project.dir)
    File.write!(Path.join(other_project.dir, "part.stl"), "other STL")
    Chat.append(project, :assistant, text: "answer")
    {:ok, _} = Chat.append_private(project, text: "private request")
    decision(project.id, "screened request")
    Chat.append(other_project, :assistant, text: "other answer")
    decision(other_project.id, "other screening")
    session = sandbox_session(scope, project)
    seed_usage(scope.tenant_id, session.id)
    seed_billing(scope)
    assert :ok = Clay.Reservations.reserve(%{email: scope.user.email})
    assert :ok = Clay.Reservations.reserve(%{email: other.user.email})

    # Seed a finished export for purge without Jobs.start/4 launching an export worker.
    Repo.insert!(%Clay.Jobs.Record{
      project_id: project.id,
      kind: "export",
      stage: "done",
      status: :done
    })

    owned_keys = [
      "checkpoints/#{project.id}/old",
      "checkpoints/#{project.id}/current",
      "downloads/#{project.id}/snapshot",
      "staging/#{project.id}/browser",
      "staging/#{session.id}/#{project.id}/lease/object"
    ]

    for key <- owned_keys, do: assert(:ok == Storage.call(backend, :put, [key, "owned"]))
    other_key = "checkpoints/#{other_project.id}/current"
    assert :ok = Storage.call(backend, :put, [other_key, "other"])

    archive =
      Path.join(
        Application.fetch_env!(:clay, :export_dir),
        "#{scope.tenant_id}.#{scope.user.id}.zip"
      )

    File.mkdir_p!(Path.dirname(archive))
    File.write!(archive, "finished export")

    assert {:ok, _} = Accounts.delete_account(scope)
    ready(scope.tenant_id)
    assert {:ok, :deleted} = Retention.purge(scope.tenant_id, [backend])
    assert {:ok, :deleted} = Retention.purge(scope.tenant_id, [backend])
    refute File.exists?(archive)

    assert nil == Repo.get(User, scope.user.id)
    assert nil == Repo.get(Tenant, scope.tenant_id)
    assert nil == Repo.get(Record, project.id)
    refute File.exists?(project.dir)

    for schema <- [Event, Log, PrivateEntry, Decision, Clay.Jobs.Record],
        do: refute_owned(schema, project.id)

    for table <- Data.tenant_tables() ++ ["sessions"] do
      refute Repo.exists?(Data.tenant_query(table, scope.tenant_id))
    end

    refute Repo.exists?(from(t in UserToken, where: t.user_id == ^scope.user.id))
    refute Repo.exists?(from(a in "usage_allocations"))
    refute Repo.get_by(Clay.Reservations.Reservation, email: scope.user.email)
    assert Repo.get_by(Clay.Reservations.Reservation, email: other.user.email)
    for key <- owned_keys, do: assert({:error, :enoent} == Storage.call(backend, :get, [key]))
    assert {:ok, "other"} = Storage.call(backend, :get, [other_key])
    assert File.read!(Path.join(other_project.dir, "part.stl")) == "other STL"
    assert Repo.get!(User, other.user.id)
    assert Repo.exists?(from(d in Decision, where: d.project_slug == ^other_project.id))
  end

  test "legal holds survive erasure and only a live admin can hold or release them", context do
    %{scope: scope, project: project, backend: backend} = context
    admin = user_fixture()
    {:ok, admin} = Accounts.set_user_role(admin, :admin)
    admin_scope = Scope.for_user(admin)
    held_entry = Chat.append(project, :assistant, text: "held answer")
    Chat.append(project, :assistant, text: "ordinary answer")
    held = Repo.get_by!(Event, event_id: held_entry["id"])
    {:ok, private} = Chat.append_private(project, text: "held request")
    Chat.append_private(project, text: "ordinary request")
    screening = decision(project.id, "held screening")
    decision(project.id, "ordinary screening")

    assert {:error, :forbidden} = Retention.hold(scope, :chat, held.id, "case")
    assert {:error, :invalid_hold} = Retention.hold(admin_scope, :chat, held.id, "")

    assert {:error, :forbidden} = Retention.hold(admin_scope, :chat, -1, "case")

    Chat.persist_draft(project, "draft answer")
    draft = Repo.get_by!(Event, project_id: project.id, draft: true)
    assert {:error, :invalid_hold} = Retention.hold(admin_scope, :chat, draft.id, "case")

    for {type, id} <- [chat: held.id, private_chat: private["id"], screening: screening.id] do
      assert {:ok, :updated} = Retention.hold(admin_scope, type, id, "case reference")
    end

    Chat.clear(project)
    assert Repo.get!(Event, held.id).legal_hold
    assert Repo.get!(PrivateEntry, private["id"]).legal_hold
    assert {:ok, _} = Accounts.delete_account(scope)
    ready(scope.tenant_id)
    assert {:ok, :deleted} = Retention.purge(scope.tenant_id, [backend])
    assert Repo.get!(Event, held.id).entry["text"] == "held answer"
    assert Repo.get!(PrivateEntry, private["id"]).entry["text"] == "held request"
    assert Repo.get!(Decision, screening.id).text == "held screening"
    assert Repo.aggregate(Event, :count) == 1
    assert Repo.aggregate(PrivateEntry, :count) == 1
    assert Repo.aggregate(Decision, :count) == 1
    assert {:error, :forbidden} = Authz.authorize(scope, :read, project)

    for {type, id} <- [chat: held.id, private_chat: private["id"], screening: screening.id] do
      assert {:error, :forbidden} = Retention.release_hold(scope, type, id)
      assert {:ok, :updated} = Retention.release_hold(admin_scope, type, id)
    end

    assert Repo.aggregate(Event, :count) == 0
    assert Repo.aggregate(PrivateEntry, :count) == 0
    assert Repo.aggregate(Decision, :count) == 0
  end

  test "a storage failure leaves retryable ownership rows and a later purge completes", context do
    %{scope: scope, project: project, backend: backend, tmp_dir: tmp} = context
    link_root = Path.join(tmp, "unsafe-store")
    File.ln_s!(project.dir, link_root)
    key = "checkpoints/#{project.id}/old"
    assert :ok = Storage.call(backend, :put, [key, "owned"])
    assert {:ok, _} = Accounts.delete_account(scope)
    ready(scope.tenant_id)

    assert {:error, :unsafe_project_file} =
             Retention.purge(scope.tenant_id, [backend, {Storage.Local, %{root: link_root}}])

    assert {:error, :enoent} = Storage.call(backend, :get, [key])
    assert Repo.get!(Tenant, scope.tenant_id).deletion_requested_at
    assert Repo.get!(Record, project.id)
    assert File.exists?(project.dir)
    assert {:ok, :deleted} = Retention.purge(scope.tenant_id, [backend])
  end

  test "the export includes every chat record, settings, screening, ledger, project file and STL",
       context do
    %{scope: scope, project: project, backend: backend, tmp_dir: tmp} = context
    {_other, other_project} = project_fixture(Path.join(tmp, "other"))
    File.mkdir_p!(other_project.dir)
    File.write!(Path.join(other_project.dir, "part.stl"), "other tenant")
    Chat.append(other_project, :assistant, text: "other conversation")

    Repo.get!(Tenant, scope.tenant_id)
    |> change(settings: %{"printer" => "x1c", "fits" => %{"gap" => 0.2}})
    |> Repo.update!()

    for n <- 1..205, do: Chat.append(project, :assistant, text: "answer #{n}")
    {:ok, _} = Chat.append_private(project, text: "rejected private request")
    decision(project.id, "screening evidence")
    session = sandbox_session(scope, project)
    seed_usage(scope.tenant_id, session.id)
    seed_billing(scope)
    assert :ok = Clay.Reservations.reserve(%{email: scope.user.email})
    checkpoint = "opaque current checkpoint"
    sha = Storage.sha256(checkpoint)
    Repo.get!(Record, project.id) |> change(checkpoint_sha256: sha) |> Repo.update!()
    assert :ok = Storage.call(backend, :put, ["checkpoints/#{project.id}/#{sha}", checkpoint])

    assert {:ok, zip} = Export.build(scope, backend)
    {:ok, contents} = :zip.extract(zip, [:memory])
    files = Map.new(contents, fn {name, data} -> {List.to_string(name), data} end)
    manifest = Jason.decode!(files["account.json"])
    assert manifest["user"]["email"] == scope.user.email
    assert manifest["settings"]["fits"] == %{"gap" => 0.2}
    assert [exported_project] = manifest["projects"]
    assert length(exported_project["records"]["chat_events"]) == 205

    assert [%{"entry" => %{"text" => "rejected private request"}}] =
             exported_project["records"]["private_chat_entries"]

    assert [%{"text" => "screening evidence"}] = exported_project["records"]["screen_decisions"]
    assert length(manifest["records"]["ledger_entries"]) == 26
    assert length(manifest["records"]["usage_allocations"]) == 1
    assert [%{"email" => email}] = manifest["records"]["reservations"]
    assert email == scope.user.email
    assert [%{"id" => "in_" <> _}] = manifest["records"]["billing_invoices"]
    assert [%{"id" => session_id} = exported_session] = manifest["records"]["sessions"]
    assert session_id == session.id
    refute Map.has_key?(exported_session, "attempt_token")
    assert files["projects/#{project.id}/export/part.stl"] == "solid part\nendsolid part\n"
    assert files["projects/#{project.id}/main.scad"] == "cube(10);"
    assert files["checkpoints/#{project.id}.tar.zst"] == checkpoint
    refute Enum.any?(Map.keys(files), &String.contains?(&1, other_project.id))
    refute String.contains?(files["account.json"], "other conversation")
    refute String.contains?(files["account.json"], project.dir)
  end

  test "missing or unsafe files fail the export rather than return partial data", context do
    %{scope: scope, project: project, backend: backend, tmp_dir: tmp} = context
    File.write!(Path.join(tmp, "private"), "outside")
    File.ln_s!(Path.join(tmp, "private"), Path.join(project.dir, "linked.stl"))
    assert {:error, :unsafe_project_file} = Export.build(scope, backend)
    File.rm!(Path.join(project.dir, "linked.stl"))

    Repo.get!(Record, project.id)
    |> change(checkpoint_sha256: String.duplicate("a", 64))
    |> Repo.update!()

    assert {:error, :enoent} = Export.build(scope, backend)
    sha = String.duplicate("a", 64)
    assert :ok = Storage.call(backend, :put, ["checkpoints/#{project.id}/#{sha}", "wrong bytes"])
    assert {:error, :checkpoint_mismatch} = Export.build(scope, backend)

    assert {:error, :forbidden} = Export.build(nil, backend)
    assert {:error, :forbidden} = Accounts.delete_account(nil)
    assert {:error, :deletion_not_requested} = Retention.purge(scope.tenant_id, [backend])
  end

  test "storage is read with no database connection or transaction held", context do
    %{scope: scope, project: project, backend: {Storage.Local, local} = backend} = context
    checkpoint = "opaque checkpoint"
    sha = Storage.sha256(checkpoint)
    Repo.get!(Record, project.id) |> change(checkpoint_sha256: sha) |> Repo.update!()
    assert :ok = Storage.call(backend, :put, ["checkpoints/#{project.id}/#{sha}", checkpoint])

    assert Repo.transact(fn -> {:ok, Repo.checked_out?()} end) == {:ok, true}
    assert {:ok, _zip} = Export.build(scope, {Storage.ObservedGet, %{local: local, test: self()}})
    key = "checkpoints/#{project.id}/#{sha}"
    assert_received {:storage_get, ^key, false, false}
  end

  test "temporary exports are private and removed after the download consumer returns", context do
    %{scope: scope, backend: backend} = context

    result =
      Export.with_archive(
        scope,
        fn path ->
          assert File.regular?(path)
          assert Bitwise.band(File.stat!(Path.dirname(path)).mode, 0o777) == 0o700
          {:export_consumed, path}
        end,
        backend
      )

    assert {:export_consumed, path} = result
    refute File.exists?(Path.dirname(path))
  end

  defp ready(tenant_id),
    do:
      Repo.get!(Tenant, tenant_id)
      |> change(purge_after: DateTime.add(DateTime.utc_now(), -1))
      |> Repo.update!()

  # Purge needs an archived decision, without Screening.screen/3 calling live providers.
  defp decision(project_id, text),
    do:
      Repo.insert!(%Decision{
        project_slug: project_id,
        text: text,
        mode: "shadow",
        account_kind: "trial",
        categories: %{},
        providers: %{},
        action: "allow",
        review_required: false
      })

  defp sandbox_session(scope, project) do
    {:ok, session} =
      Clay.Sessions.create(%{
        tenant_id: scope.tenant_id,
        project_id: project.id,
        reservation_id: Ecto.UUID.generate(),
        task_arn: "local-#{Ecto.UUID.generate()}",
        source_ip: "127.0.0.1",
        image_digest: "sha256:" <> String.duplicate("a", 64),
        tool_profile: "design-v1",
        payer: :clay,
        model: "gpt-6.1-sol",
        max_request_credits: 25,
        lease_expires_at:
          DateTime.add(DateTime.utc_now(:second), to_timeout(minute: 60), :millisecond)
      })

    session
  end

  defp seed_usage(tenant_id, session_id) do
    start = DateTime.utc_now() |> DateTime.add(-1)
    finish = DateTime.add(start, to_timeout(day: 30), :millisecond)
    assert {:ok, _} = Usage.configure_account(tenant_id, :pro, start, finish)
    assert {:ok, _} = Usage.grant(tenant_id, :allowance, 500, "test-period", start, finish)
    assert {:ok, _} = Usage.reserve(tenant_id, session_id, Ecto.UUID.generate(), 5)
  end

  defp seed_billing(scope) do
    alias Clay.Billing
    alias Clay.BillingFixtures, as: Fixture
    original = Billing.Stripe.config()
    state = start_supervised!({Agent, fn -> %{requests: [], subscriptions: %{}} end})

    Application.put_env(
      :clay,
      :stripe,
      Keyword.merge(original,
        secret_key: "sk_test_local_fixture",
        webhook_secret: "whsec_local_fixture",
        plug: {Fixture, state}
      )
    )

    on_exit(fn -> Application.put_env(:clay, :stripe, original) end)

    assert {:ok, _} = Billing.invite_founder(scope.user, "founding_pro")
    assert {:ok, %{id: id}} = Billing.checkout(scope, "founding_pro")
    checkout = Repo.get_by!(Billing.Checkout, stripe_id: id)
    customer = Repo.get!(Billing.Customer, scope.tenant_id)
    subscription = Fixture.subscription(checkout, customer)
    Agent.update(state, &put_in(&1, [:subscriptions, subscription["id"]], subscription))

    for {type, object} <- [
          {"checkout.session.completed", Fixture.session(checkout, customer)},
          {"customer.subscription.created", subscription},
          {"invoice.paid", Fixture.invoice(subscription)}
        ] do
      body = Fixture.event(type, object) |> Jason.encode!()
      assert {:ok, :processed} = Billing.receive_webhook(body, Fixture.sign(body))
    end
  end

  defp refute_owned(schema, project_id) when schema in [PrivateEntry, Decision],
    do: refute(Repo.exists?(from(r in schema, where: r.project_slug == ^project_id)))

  defp refute_owned(schema, project_id),
    do: refute(Repo.exists?(from(r in schema, where: r.project_id == ^project_id)))

  test "the deletion worker reports a failed purge rather than success", %{scope: scope} do
    assert {:error, :account_purge_failed} =
             DeletionJob.perform(%Oban.Job{args: %{"tenant_id" => scope.tenant_id}})
  end

  test "a failed export is reported once before a fresh job is queued", %{scope: scope} do
    alias Clay.Retention.ExportJob
    assert {:ok, :pending} = ExportJob.request(scope)
    job = Repo.one!(from j in Oban.Job, where: j.worker == "Clay.Retention.ExportJob")
    job |> change(state: "discarded", attempted_at: DateTime.utc_now()) |> Repo.update!()
    assert {:error, :export_failed} = ExportJob.request(scope)
    assert {:ok, :pending} = ExportJob.request(scope)
  end
end
