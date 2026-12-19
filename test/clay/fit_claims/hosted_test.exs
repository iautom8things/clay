defmodule Clay.FitClaims.HostedTest do
  # shared: application config fit_claims, project_storage, upload_s3, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :geometry
  @moduletag :integration

  alias Clay.{Chat, FitClaims, Projects, Runner, Storage, Uploads, Usage}
  alias Clay.Accounts.Scope
  alias Clay.FitClaims.{Claim, Consumer, Hosted}
  alias Clay.Runner.Protocol
  alias Clay.Storage.{Archive, Checkpoints}
  alias Clay.Usage.Grant

  import Clay.AccountsFixtures
  import Clay.RunnerFixtures
  import Clay.StorageFixtures, only: [minio_config: 0, bucket_request: 2, delete_bucket: 1]
  import Ecto.Query

  @moduletag :tmp_dir

  setup_all do
    dir =
      Path.join(System.tmp_dir!(), "clay-fit-hosted-base-#{System.unique_integer([:positive])}")

    proj_dir = Path.join(dir, "proj")
    File.mkdir_p!(Path.join(proj_dir, ".clay"))
    for id <- ~w(lid base), do: File.write!(Path.join(proj_dir, "#{id}.scad"), "cube(5);\n")
    build_scene(%{dir: proj_dir})
    archive = Path.join(dir, "baseline.tar.zst")
    {:ok, _} = Archive.pack(proj_dir, archive)
    bytes = File.read!(archive)
    File.rm_rf!(dir)
    %{baseline_archive: bytes}
  end

  setup %{tmp_dir: tmp, baseline_archive: baseline_archive} = context do
    for key <- [:workspace, :project_storage, :upload_s3] do
      previous = Application.fetch_env(:clay, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end)
    end

    Application.put_env(:clay, :workspace, Path.join(tmp, "workspace"))

    Application.put_env(
      :clay,
      :project_storage,
      {Storage.Local, %{root: Path.join(tmp, "objects")}}
    )

    Application.delete_env(:clay, :upload_s3)

    scope = Scope.for_user(user_fixture())
    tenant = scope.tenant_id
    start = DateTime.add(DateTime.utc_now(), -60, :second)
    finish = DateTime.shift(start, month: 1)
    {:ok, _} = Usage.configure_account(tenant, :pro, start, finish)
    {:ok, _} = Usage.grant(tenant, :allowance, 750, "monthly", start, finish)
    {:ok, _} = Usage.grant(tenant, :fit, 50, "monthly-fit", start, finish)

    project = build_project(scope)
    session = session_fixture(%{tenant_id: tenant, project_id: project.id})
    promote(session, project, tmp, baseline_archive)
    # Hosted fit claims were on before the test's session wrote any event.
    unless context[:first_start], do: {:ok, _} = Hosted.start_cursors()

    %{scope: scope, tenant: tenant, project: project, session: session, tmp: tmp}
  end

  # Parts lid and base, and a fixture, as the worker's checkout has them.
  defp build_project(scope) do
    {:ok, project} = Projects.create(scope, "Tape holder")
    for id <- ~w(lid base), do: File.write!(Path.join(project.dir, "#{id}.scad"), "cube(5);\n")
    build_scene(project)
    project
  end

  defp build_scene(project) do
    objects =
      for id <- ~w(lid base),
          do: %{
            "id" => id,
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "#{id}.scad"}
          }

    tape = %{
      "id" => "tape",
      "role" => "fixture",
      "source" => %{"type" => "primitive", "shape" => "box", "size" => [40, 20, 50]}
    }

    File.write!(
      Path.join(project.dir, ".clay/scene.json"),
      Jason.encode!(%{"version" => 1, "objects" => objects ++ [tape]})
    )
  end

  # The worker saves the project as a new checkpoint version, the trusted way,
  # or promotes `bytes` that aren't an archive at all.
  defp promote(session, project, tmp, bytes \\ nil) do
    {:ok, lease} = Checkpoints.acquire(session, project, session.id)

    payload =
      case bytes do
        nil ->
          archive = Path.join(tmp, "checkpoint-#{System.unique_integer([:positive])}.tar.zst")
          {:ok, _} = Archive.pack(project.dir, archive)
          File.read!(archive)

        bin ->
          bin
      end

    {:ok, staged} = Checkpoints.stage(session, project, lease.token, payload)

    {:ok, %{version: version}} =
      Checkpoints.promote(session, project, lease.token, lease.base_version, staged)

    {:ok, :released} = Checkpoints.release(session, project, lease.token)
    version
  end

  # The browser stages `file` for a claim on `part`; returns the control
  # plane's record of it and the bytes.
  defp stage_photo(project, part, file \\ "clay-mat-a4.png") do
    data =
      File.read!(Path.join(Application.app_dir(:clay, "priv/static/gallery/fit-coupon"), file))

    key = "staging/#{project.id}/#{Ecto.UUID.generate()}.png"
    :ok = Storage.call(Uploads.backend(), :put, [key, data])
    entry = %{client_name: file, client_size: byte_size(data)}
    :ok = Uploads.record(project, %{key: key}, entry, %{"action" => "fit_claim", "part" => part})

    upload =
      Enum.find_value(Chat.history(project), fn entry ->
        if entry["staged_upload"]["key"] == key, do: entry["staged_upload"]
      end)

    {upload, data}
  end

  # The worker's side: the staged bytes in its checkout, then the mat check.
  # Control-plane tests need a valid protocol payload, not another worker mat subprocess.
  defp worker_claim(_project, upload, data) do
    {:ok,
     %{
       "key" => upload["key"],
       "sha256" => Storage.sha256(data),
       "size" => byte_size(data),
       "part" => upload["purpose"]["part"],
       "paper" => "a4"
     }}
  end

  defp checked_worker_claim(project, upload, data) do
    photo = ".clay/media/#{Path.basename(upload["key"])}"
    File.write!(Path.join(project.dir, photo), data)
    Hosted.claim_event(project, upload, photo)
  end

  defp emit(session, kind, payload) do
    message = %{"seq" => next_seq(session), "kind" => kind, "payload" => payload}
    assert :ok = Protocol.event(message)
    assert {:ok, seq} = Runner.append(Repo, session.id, message["seq"], kind, payload)
    seq
  end

  defp next_seq(session),
    do:
      Repo.one!(
        from s in "sessions",
          where: s.id == type(^session.id, Ecto.UUID),
          select: s.worker_event_seq
      ) + 1

  # The run's deadline, sent while its task hangs on storage. A real one could
  # land in a database call and take the sandbox connection this test shares.
  defp deadline(pid) do
    [run] = Map.keys(:sys.get_state(pid).running)
    send(pid, {:deadline, run})
  end

  # Waits for the consumer to run, rather than stand by for one that just
  # stopped, and to have nothing queued or running.
  defp idle(pid) do
    Clay.TestTasks.await_state(pid, fn state ->
      state.queue == [] and state.running == %{} and state.standby == nil
    end)
  end

  defp gate_stalls do
    previous = Application.fetch_env(:clay, :fit_claim_read_wait)
    test = self()

    Clay.Test.Hosted.put_env(:fit_claim_read_wait, fn task, _timeout ->
      send(test, {:awaiting_read, self(), task.pid})
      receive do: (:expire_read -> nil)
    end)

    fn -> Clay.FakeAgentCLI.restore_env([{:fit_claim_read_wait, previous}]) end
  end

  defp expire_read do
    assert_receive {:hanging, reader}, 5_000
    assert_receive {:awaiting_read, waiter, ^reader}, 5_000
    send(waiter, :expire_read)
  end

  defp notices(project),
    do: for(%{"kind" => "fit_claim"} = entry <- Chat.history(project), do: entry)

  defp open_claim(session, project, part) do
    {upload, data} = stage_photo(project, part)
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)
    :ok = Hosted.consume(session.id)
    Repo.get_by!(Claim, project_id: project.id, part_id: part)
  end

  defp request(tenant, session, cost) do
    id = Ecto.UUID.generate()
    {:ok, _} = Usage.reserve(tenant, session.id, id, 20)
    {:ok, _} = Usage.settle(tenant, id, cost, provider_request_id: "response-#{id}")
    id
  end

  defp edit(project, file), do: File.write!(Path.join(project.dir, file), "cube(7);\n", [:append])

  # From here on, storage reads report to the test.
  defp observe_gets(tmp) do
    local = %{root: Path.join(tmp, "objects")}

    Application.put_env(
      :clay,
      :project_storage,
      {Storage.ObservedGet, %{local: local, test: self()}}
    )
  end

  # The GETs reported so far, each made outside any transaction.
  defp gets(count \\ 0) do
    receive do
      {:storage_get, _key, _checked_out?, in_transaction?} ->
        refute in_transaction?
        gets(count + 1)
    after
      0 -> count
    end
  end

  defp put_config(fun) do
    config = Application.fetch_env!(:clay, :fit_claims)
    on_exit(fn -> Application.put_env(:clay, :fit_claims, config) end)
    Application.put_env(:clay, :fit_claims, fun.(config))
  end

  defp write_scene(project, extra) do
    path = Path.join(project.dir, ".clay/scene.json")
    scene = Jason.decode!(File.read!(path))
    File.write!(path, Jason.encode!(%{scene | "objects" => scene["objects"] ++ extra}))
  end

  # One hosted turn whose model requests cost `costs`, that edits `files` and
  # promotes its checkpoint; returns its version.
  defp hosted_turn(session, project, tmp, costs, files) do
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    for cost <- costs, do: request(session.tenant_id, session, cost)
    for file <- files, do: edit(project, file)
    version = promote(session, project, tmp)
    emit(session, "turn_completed", %{})
    version
  end

  defp grant(tenant, kind) do
    Repo.one!(
      from g in Grant, where: g.tenant_id == ^tenant and g.kind == ^kind, select: g.remaining
    )
  end

  # When the session's last turn command was written.
  defp turn_at(session) do
    Repo.one!(
      from c in "worker_commands",
        where: c.session_id == type(^session.id, Ecto.UUID) and c.kind == "turn",
        order_by: [desc: c.seq],
        limit: 1,
        select: type(c.inserted_at, :utc_datetime_usec)
    )
  end

  # When the database wrote event `seq`.
  defp written_at(session, seq) do
    Repo.one!(
      from e in "worker_events",
        where: e.session_id == type(^session.id, Ecto.UUID) and e.seq == ^seq,
        select: type(e.inserted_at, :utc_datetime_usec)
    )
  end

  # Settling a claim fails in the database with SQLSTATE `code`.
  defp fail_settling(code) do
    Repo.query!("""
    CREATE OR REPLACE FUNCTION public.fit_claims_test_fail() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'settling failed' USING ERRCODE = '#{code}'; END
    $$
    """)

    Repo.query!("""
    CREATE OR REPLACE TRIGGER fit_claims_test_fail BEFORE UPDATE ON fit_claims
    FOR EACH ROW WHEN (NEW.settled_at IS NOT NULL)
    EXECUTE FUNCTION public.fit_claims_test_fail()
    """)
  end

  test "a staged mat photo the worker checked opens a claim once the control plane verifies it",
       %{project: project, session: session, tmp: tmp} do
    {upload, data} = stage_photo(project, "lid")
    assert {:ok, claim} = checked_worker_claim(project, upload, data)
    assert claim["sha256"] == Storage.sha256(data)
    assert %{"part" => "lid", "paper" => "a4", "size" => size} = claim
    assert size == byte_size(data)

    {desk, desk_data} = stage_photo(project, "lid", "holes.png")

    assert {:error, "No Clay mat markers found" <> _} =
             checked_worker_claim(project, desk, desk_data)

    # Claims the control plane can't back: a key nobody staged, a key staged
    # for another part, a part that isn't printed, bytes that changed since.
    unstaged = %{claim | "key" => "staging/#{project.id}/#{Ecto.UUID.generate()}.png"}
    emit(session, "fit_claim", unstaged)
    emit(session, "fit_claim", %{claim | "part" => "base"})
    {tape, tape_data} = stage_photo(project, "tape")
    {:ok, tape_claim} = worker_claim(project, tape, tape_data <> "x")
    emit(session, "fit_claim", tape_claim)
    {swapped, swapped_data} = stage_photo(project, "lid")
    {:ok, swapped_claim} = worker_claim(project, swapped, swapped_data)
    :ok = Storage.call(Uploads.backend(), :put, [swapped["key"], swapped_data <> "edited"])
    emit(session, "fit_claim", swapped_claim)

    assert :ok = Hosted.consume(session.id)
    assert FitClaims.by_part(project) == %{}

    assert [
             %{"opened" => false, "text" => "Clay couldn't verify that photo." <> _},
             %{"opened" => false, "text" => "Clay couldn't verify that photo." <> _},
             %{"opened" => false, "text" => "Clay couldn't verify that photo." <> _},
             %{"opened" => false, "text" => "Clay couldn't verify that photo." <> _}
           ] = notices(project)

    # tape's photo was real and staged for it; tape just isn't a printed part.
    {tape, tape_data} = stage_photo(project, "tape")
    {:ok, tape_claim} = worker_claim(project, tape, tape_data)
    emit(session, "fit_claim", tape_claim)
    emit(session, "fit_claim", claim)
    assert :ok = Hosted.consume(session.id)

    assert %{"lid" => %Claim{paper: "a4", settled_at: nil} = opened} = FitClaims.by_part(project)
    assert opened.photo == upload["key"]
    assert opened.photo_sha256 == Storage.sha256(data)

    assert [
             %{"text" => "tape is a fixture, not a printed part" <> _},
             %{"opened" => true, "part" => "lid", "title" => "Fit claim open: lid"}
           ] = Enum.drop(notices(project), 4)

    # Replaying the same events changes nothing: the cursor moved past them,
    # and a claim the session already sent is passed over before any read.
    assert :ok = Hosted.consume(session.id)
    assert length(notices(project)) == 6

    observe_gets(tmp)
    emit(session, "fit_claim", tape_claim)
    emit(session, "fit_claim", claim)
    assert :ok = Hosted.consume(session.id)
    assert length(notices(project)) == 6
    assert gets() == 0
  end

  test "a hosted turn that changed only the claimed part gives its model requests back to the grant they drew on",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    _earlier = request(t, session, "5")
    # Made before the turn, settled during it: not the turn's cost.
    straddling = Ecto.UUID.generate()
    {:ok, _} = Usage.reserve(t, session.id, straddling, 20)

    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    {:ok, _} = Usage.settle(t, straddling, "4", provider_request_id: "response-#{straddling}")
    requests = [request(t, session, "2"), request(t, session, "1.5")]
    # Another session on the same project: not this turn's cost.
    request(t, session_fixture(%{tenant_id: t, project_id: project.id}), "1")
    # The turn's last request, which the gateway settles after the event.
    last = Ecto.UUID.generate()
    {:ok, _} = Usage.reserve(t, session.id, last, 20)
    edit(project, "lid.scad")
    version = promote(session, project, tmp)
    emit(session, "turn_completed", %{})

    # The turn waits for it.
    assert {:error, :turn_requests_open} = Hosted.consume(session.id)
    assert %{settled_at: nil} = Repo.get!(Claim, claim.id)
    assert session.id in Hosted.pending()

    {:ok, _} = Usage.settle(t, last, "0.5", provider_request_id: "response-#{last}")
    assert Decimal.equal?(grant(t, "allowance"), 736)
    assert :ok = Hosted.consume(session.id)

    settled = Repo.get!(Claim, claim.id)
    assert %{revision: ^version, settled_at: %DateTime{}} = settled
    assert Decimal.equal?(settled.credits, 4)
    assert Enum.sort(settled.reservation_ids) == Enum.sort([last | requests])
    assert Decimal.equal?(grant(t, "allowance"), 740)
    assert Decimal.equal?(grant(t, "fit"), 46)

    moves =
      for %{"kind" => "fit_claim", "credits" => credits} <- Usage.entries(t),
          do: Decimal.new(credits)

    assert Enum.map(moves, &Decimal.to_string(Decimal.normalize(&1))) |> Enum.sort() ==
             ["-4", "4"]

    assert %{"tone" => "pass", "title" => "Fit claim settled: lid", "text" => text} =
             List.last(notices(project))

    assert text =~ "came back from your fit credit"
  end

  test "a forged turn_completed can't settle a claim the checkpoint contradicts",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    request(t, session, "8")
    edit(project, "lid.scad")
    edit(project, "base.scad")
    promote(session, project, tmp)

    forged = %{
      "seq" => next_seq(session),
      "kind" => "turn_completed",
      "payload" => %{"changed" => ["lid"]}
    }

    assert {:error, :invalid_event} = Protocol.event(forged)

    assert {:error, :invalid_payload} =
             Runner.append(Repo, session.id, forged["seq"], "turn_completed", forged["payload"])

    # Even a row written past the gateway is replayed as rejected.
    Repo.query!("SELECT public.append_worker_event($1, $2, 'turn_completed', $3)", [
      Ecto.UUID.dump!(session.id),
      forged["seq"],
      Jason.encode!(forged["payload"])
    ])

    assert {:ok, [%{"kind" => "event_rejected"}]} = Runner.events(session.id, forged["seq"] - 1)
    observe_gets(tmp)
    assert :ok = Hosted.consume(session.id)
    assert %{settled_at: nil} = Repo.get!(Claim, claim.id)
    assert gets() == 0

    # Repeats in one page compare the checkpoints once, and the turn starts
    # from the one the claim opened on, which it kept.
    for _ <- 1..3, do: emit(session, "turn_completed", %{})
    assert :ok = Hosted.consume(session.id)
    assert gets() == 1

    assert %{settled_at: nil, credits: credits} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(credits, 0)
    assert Decimal.equal?(grant(t, "fit"), 50)

    assert [%{"tone" => "warn", "text" => "This change also touched base." <> _}] =
             Enum.drop(notices(project), 1)

    # The claim stays open, and later repeats don't fetch and compare the
    # same checkpoints again either.
    assert %{checked_turn_at: checked} = Repo.get!(Claim, claim.id)
    assert checked == turn_at(session)
    count = length(notices(project))

    for _ <- 1..3 do
      emit(session, "turn_completed", %{})
      assert :ok = Hosted.consume(session.id)
    end

    assert length(notices(project)) == count
    assert gets() == 0
  end

  test "a storage error that may pass leaves the event for the next attempt",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    request(t, session, "2")
    edit(project, "lid.scad")
    version = promote(session, project, tmp)
    emit(session, "turn_completed", %{})

    storage = Application.fetch_env!(:clay, :project_storage)
    Application.put_env(:clay, :project_storage, {__MODULE__.Unavailable, %{}})

    assert {:error, {:s3, 503}} = Hosted.consume(session.id)
    assert %{settled_at: nil} = Repo.get!(Claim, claim.id)
    assert session.id in Hosted.pending()

    Application.put_env(:clay, :project_storage, storage)
    assert :ok = Hosted.consume(session.id)
    assert %{revision: ^version, settled_at: %DateTime{}} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(grant(t, "fit"), 48)
  end

  test "a claim opened during a turn settles from the next turn, not that one",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "Make the base wider"})
    claim = open_claim(session, project, "lid")
    request(t, session, "6")
    edit(project, "lid.scad")
    promote(session, project, tmp)
    storage = Application.fetch_env!(:clay, :project_storage)
    observe_gets(tmp)

    # That turn's end, however often it repeats, reads no checkpoint.
    for _ <- 1..3 do
      emit(session, "turn_completed", %{})
      assert :ok = Hosted.consume(session.id)
    end

    assert gets() == 0
    assert %{settled_at: nil, checked_turn_at: nil} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(grant(t, "fit"), 50)
    Application.put_env(:clay, :project_storage, storage)

    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    request(t, session, "2")
    edit(project, "lid.scad")
    version = promote(session, project, tmp)
    emit(session, "turn_completed", %{})

    assert :ok = Hosted.consume(session.id)
    settled = Repo.get!(Claim, claim.id)
    assert %{revision: ^version, settled_at: %DateTime{}} = settled
    assert Decimal.equal?(settled.credits, 2)
    assert Decimal.equal?(grant(t, "fit"), 48)
  end

  test "a storage error that won't pass settles nothing and moves the cursor on",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    request(t, session, "2")
    edit(project, "lid.scad")
    promote(session, project, tmp)
    emit(session, "turn_completed", %{})

    Application.put_env(:clay, :project_storage, {__MODULE__.Forbidden, %{}})

    assert :ok = Hosted.consume(session.id)
    assert %{settled_at: nil} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(grant(t, "fit"), 50)
    refute session.id in Hosted.pending()
  end

  test "a staged photo whose HEAD carries no checksum is refused, not retried",
       %{project: project, session: session} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    Application.put_env(:clay, :project_storage, {__MODULE__.Forbidden, %{}})
    emit(session, "fit_claim", claim)

    assert :ok = Hosted.consume(session.id)
    assert FitClaims.by_part(project) == %{}

    assert [%{"opened" => false, "text" => "Clay couldn't verify that photo." <> _}] =
             notices(project)

    refute session.id in Hosted.pending()
  end

  test "an unreadable checkpoint is fetched once, not on every repeat of the turn's end",
       %{project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    promote(session, project, tmp, <<"not a zstd archive">>)
    observe_gets(tmp)

    emit(session, "turn_completed", %{})
    assert :ok = Hosted.consume(session.id)
    assert gets() == 1
    assert %{settled_at: nil, checked_turn_at: checked} = Repo.get!(Claim, claim.id)
    assert checked == turn_at(session)

    for _ <- 1..3 do
      emit(session, "turn_completed", %{})
      assert :ok = Hosted.consume(session.id)
    end

    assert gets() == 0
  end

  test "a hosted claim's burst alert fires after the claim commits",
       %{project: project, session: session} do
    config = Application.fetch_env!(:clay, :fit_claims)
    on_exit(fn -> Application.put_env(:clay, :fit_claims, config) end)
    Application.put_env(:clay, :fit_claims, Map.put(config, "weekly_alert_after", 0))

    id = "hosted-burst-#{inspect(make_ref())}"
    me = self()

    :telemetry.attach(
      id,
      [:clay, :fit_claims, :limit_breach],
      fn _event, _measurements, _metadata, _ -> send(me, {:breach, Repo.in_transaction?()}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    open_claim(session, project, "lid")
    assert_received {:breach, false}
  end

  test "turn_completed without a turn, or before a new version, settles nothing",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    edit(project, "lid.scad")
    promote(session, project, tmp)
    emit(session, "turn_completed", %{})

    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    request(t, session, "3")
    emit(session, "turn_completed", %{})

    assert :ok = Hosted.consume(session.id)
    assert %{settled_at: nil} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(grant(t, "fit"), 50)
  end

  test "the consumer catches up on every session with unread events", %{
    project: project,
    session: session
  } do
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)
    assert session.id in Hosted.pending()

    pid = start_supervised!(Consumer)
    idle(pid)

    assert %{"lid" => %Claim{settled_at: nil}} = FitClaims.by_part(project)
    refute session.id in Hosted.pending()
  end

  @tag :first_start
  test "hosted fit claims read no event written before they first turned on",
       %{tenant: t, project: project, session: session} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, lid} = worker_claim(project, upload, data)
    emit(session, "fit_claim", lid)

    pid = start_supervised!(Consumer)
    idle(pid)
    assert FitClaims.by_part(project) == %{}
    refute session.id in Hosted.pending()

    # The session's events from then on are read.
    {upload, data} = stage_photo(project, "base", "clay-mat-letter.png")
    {:ok, base} = worker_claim(project, upload, data)
    emit(session, "fit_claim", base)
    send(pid, :sweep)
    idle(pid)
    assert %{"base" => %Claim{}} = FitClaims.by_part(project)

    # A restart starts no cursor again: a session made since is read from its
    # first event.
    stop_supervised!(Consumer)
    later = session_fixture(%{tenant_id: t, project_id: project.id})
    emit(later, "fit_claim", lid)
    pid = start_supervised!(Consumer)
    idle(pid)
    assert %{"lid" => %Claim{}, "base" => %Claim{}} = FitClaims.by_part(project)
  end

  test "turned off and on again, hosted fit claims read no event written while they were off",
       %{project: project, session: session} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, lid} = worker_claim(project, upload, data)
    emit(session, "fit_claim", lid)

    # Off, the consumer reads nothing and records that it is off.
    off = start_supervised!({Consumer, on: false})
    assert %{running: running} = :sys.get_state(off)
    assert running == %{}
    stop_supervised!(Consumer)
    assert session.id in Hosted.pending()

    pid = start_supervised!(Consumer)
    idle(pid)
    assert FitClaims.by_part(project) == %{}
    refute session.id in Hosted.pending()

    # A restart while on moves no cursor: what was written meanwhile is read.
    stop_supervised!(Consumer)
    {upload, data} = stage_photo(project, "base", "clay-mat-letter.png")
    {:ok, base} = worker_claim(project, upload, data)
    emit(session, "fit_claim", base)
    pid = start_supervised!(Consumer)
    idle(pid)
    assert %{"base" => %Claim{}} = FitClaims.by_part(project)
  end

  test "one consumer runs in the cluster; one standing by takes over when it stops",
       %{project: project, session: session} do
    leader = start_supervised!(Consumer, id: :leader)
    idle(leader)
    standby = start_supervised!(Consumer, id: :standby)
    assert :global.whereis_name(Consumer) == leader

    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)

    # While the leader is busy, the one standing by hears no wakeup and
    # doesn't sweep.
    :ok = :sys.suspend(leader)
    wakeup = {:runner_wakeup, "worker_events", session.id}
    :ok = Phoenix.PubSub.broadcast(Clay.PubSub, Clay.Runner.Notifications.topic(), wakeup)
    send(standby, :sweep)
    assert %{queue: [], running: running} = :sys.get_state(standby)
    assert running == %{}
    assert session.id in Hosted.pending()
    :ok = :sys.resume(leader)

    stop_supervised!(:leader)
    idle(standby)
    assert :global.whereis_name(Consumer) == standby
    assert %{"lid" => %Claim{}} = FitClaims.by_part(project)
  end

  test "events read for fit claims skip the artifact check's HEAD",
       %{project: project, session: session} do
    Application.put_env(:clay, :project_storage, {__MODULE__.Heads, %{test: self()}})
    key = "staging/#{session.id}/#{project.id}/#{Ecto.UUID.generate()}/#{Ecto.UUID.generate()}"
    artifact = %{"key" => key, "sha256" => String.duplicate("a", 64), "size" => 10}
    for _ <- 1..3, do: emit(session, "artifact", artifact)

    # The runner's own read checks each one.
    assert {:ok, events} = Runner.events(session.id)
    assert Enum.map(events, & &1["kind"]) == List.duplicate("artifact_rejected", 3)
    for _ <- 1..3, do: assert_received({:head, ^key})

    assert :ok = Hosted.consume(session.id)
    refute_received {:head, _key}
    refute session.id in Hosted.pending()
  end

  test "a worker_events wakeup consumes that session without waiting for the sweep",
       %{project: project, session: session} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    pid = start_supervised!(Consumer)
    idle(pid)

    emit(session, "fit_claim", claim)
    wakeup = {:runner_wakeup, "worker_events", session.id}
    :ok = Phoenix.PubSub.broadcast(Clay.PubSub, Clay.Runner.Notifications.topic(), wakeup)
    idle(pid)

    assert %{"lid" => %Claim{settled_at: nil}} = FitClaims.by_part(project)
  end

  test "a request still open once the wait is over is left out of the turn's cost",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    paid = request(t, session, "2")
    {:ok, _} = Usage.reserve(t, session.id, Ecto.UUID.generate(), 20)
    edit(project, "lid.scad")
    promote(session, project, tmp)
    emit(session, "turn_completed", %{})
    put_config(&Map.put(&1, "late_request_seconds", 0))

    assert :ok = Hosted.consume(session.id)
    assert %{reservation_ids: [^paid], credits: credits} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(credits, 2)
  end

  test "a scene the worker broke settles nothing and doesn't hold up the session",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    # Read as anything but unreadable, a change to peg.scad could pass for lid's alone.
    File.write!(Path.join(project.dir, "peg.scad"), "cube(1);\n")

    peg = %{
      "id" => "peg",
      "role" => "part",
      "source" => %{"type" => "scad", "file" => "peg.scad"}
    }

    # A hardware item whose title takes its length, given one that isn't a number.
    {item, _} = Enum.find(Clay.Hardware.catalog()["by_id"], fn {_, i} -> is_binary(i["size"]) end)

    hardware = %{
      "id" => "bolt",
      "role" => "hardware",
      "source" => %{"type" => "hardware", "item" => item, "length" => %{"mm" => 5}}
    }

    # Ids, roles and names reach queries and the chat as they are.
    long = String.duplicate("p", 257)

    broken = [
      %{peg | "id" => 5},
      %{peg | "id" => "lid"},
      hardware,
      %{peg | "id" => "peg\0"},
      %{peg | "role" => "part\0"},
      Map.put(peg, "name", "peg\0"),
      %{peg | "id" => long},
      Map.put(peg, "name", long)
    ]

    for extra <- broken do
      write_scene(project, [extra])
      hosted_turn(session, project, tmp, ["2"], ["lid.scad", "peg.scad"])

      assert :ok = Hosted.consume(session.id)
      assert %{settled_at: nil, checked_turn_at: checked} = Repo.get!(Claim, claim.id)
      assert checked == turn_at(session)
      refute session.id in Hosted.pending()

      # The next turn starts from a scene that reads.
      build_scene(project)
      promote(session, project, tmp)
    end

    assert Enum.drop(notices(project), 1) == []
    assert Decimal.equal?(grant(t, "fit"), 50)
  end

  test "a database error that won't pass marks the claim compared; one that may pass is retried",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    hosted_turn(session, project, tmp, ["2"], ["lid.scad"])

    # A query canceled as it settles, as a client-side timeout cancels it, is
    # raised too: the consumer counts it against the event.
    for code <- ["40001", "57014"] do
      fail_settling(code)
      assert_raise Postgrex.Error, ~r/settling failed/, fn -> Hosted.consume(session.id) end
      assert %{checked_turn_at: nil} = Repo.get!(Claim, claim.id)
      assert session.id in Hosted.pending()
    end

    # The error a NUL in a part id gives.
    fail_settling("22021")
    assert :ok = Hosted.consume(session.id)
    assert %{settled_at: nil, checked_turn_at: checked} = Repo.get!(Claim, claim.id)
    assert checked == turn_at(session)
    assert Decimal.equal?(grant(t, "fit"), 50)
    refute session.id in Hosted.pending()

    Repo.query!("DROP TRIGGER fit_claims_test_fail ON fit_claims")
    version = hosted_turn(session, project, tmp, ["3"], ["lid.scad"])
    assert :ok = Hosted.consume(session.id)
    assert %{revision: ^version, credits: credits} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(credits, 3)
  end

  test "a worker that promotes and ends one turn again and again gets one comparison",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    observe_gets(tmp)
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    request(t, session, "2")

    for _ <- 1..5 do
      edit(project, "lid.scad")
      edit(project, "base.scad")
      promote(session, project, tmp)
      emit(session, "turn_completed", %{})
      assert :ok = Hosted.consume(session.id)
    end

    # The turn starts from the checkpoint the claim opened on, which isn't read again.
    assert gets() == 1
    assert [%{"text" => "This change also touched base." <> _}] = Enum.drop(notices(project), 1)
    assert %{settled_at: nil} = Repo.get!(Claim, claim.id)
  end

  test "a turn that starts from the checkpoint the last comparison read doesn't read it again",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    observe_gets(tmp)

    hosted_turn(session, project, tmp, ["2"], ["lid.scad", "base.scad"])
    assert :ok = Hosted.consume(session.id)
    assert gets() == 1
    assert %{settled_at: nil} = Repo.get!(Claim, claim.id)

    version = hosted_turn(session, project, tmp, ["3"], ["lid.scad"])
    assert :ok = Hosted.consume(session.id)
    assert gets() == 1
    assert %{revision: ^version} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(grant(t, "fit"), 47)
  end

  test "a claim compared for a later turn command can't settle from an earlier one",
       %{project: project, session: session} do
    claim = open_claim(session, project, "lid")
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "Make the base wider"})
    earlier = turn_at(session)
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    compared = from(c in Claim, where: c.id == ^claim.id)
    Repo.update_all(compared, set: [checked_turn_at: turn_at(session)])

    objects = Clay.Scene.load(project).objects
    assert FitClaims.settle_changed(project, objects, ["lid"], [], 2, earlier) == :none
    assert %{settled_at: nil} = Repo.get!(Claim, claim.id)
  end

  test "a claim the worker sent before the turn command settles at that turn's end, however late it's read",
       %{project: project, session: session, tmp: tmp} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    seq = emit(session, "fit_claim", claim)
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})

    assert :ok = Hosted.consume(session.id)
    opened = Repo.get_by!(Claim, project_id: project.id, part_id: "lid")
    assert opened.inserted_at == written_at(session, seq)

    request(session.tenant_id, session, "2")
    edit(project, "lid.scad")
    version = promote(session, project, tmp)
    emit(session, "turn_completed", %{})

    assert :ok = Hosted.consume(session.id)
    assert %{revision: ^version, credits: credits} = Repo.get!(Claim, opened.id)
    assert Decimal.equal?(credits, 2)
  end

  test "a claim and the turn that fixes it settle when both are read at once",
       %{project: project, session: session, tmp: tmp} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)
    version = hosted_turn(session, project, tmp, ["2"], ["lid.scad"])

    assert :ok = Hosted.consume(session.id)
    assert %{revision: ^version} = Repo.get_by!(Claim, project_id: project.id, part_id: "lid")
  end

  test "an include cycle through a subdirectory settles",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    File.mkdir_p!(Path.join(project.dir, "lib"))
    File.write!(Path.join(project.dir, "lid.scad"), "include <lib/common.scad>\ncube(w);\n")
    File.write!(Path.join(project.dir, "lib/common.scad"), "use <../lid.scad>\nw = 5;\n")
    claim = open_claim(session, project, "lid")
    promote(session, project, tmp)
    version = hosted_turn(session, project, tmp, ["2"], ["lib/common.scad"])

    assert :ok = Hosted.consume(session.id)
    assert %{revision: ^version, credits: credits} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(credits, 2)
    assert Decimal.equal?(grant(t, "fit"), 48)
  end

  test "a claim that raises as it settles is marked compared instead of retried",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    hosted_turn(session, project, tmp, ["2"], ["lid.scad"])
    # A monthly cap that isn't a number raises inside the settling transaction.
    put_config(&put_in(&1, ["monthly_credits", "pro"], "lots"))

    assert :ok = Hosted.consume(session.id)
    assert %{settled_at: nil, checked_turn_at: checked} = Repo.get!(Claim, claim.id)
    assert checked == turn_at(session)
    assert Decimal.equal?(grant(t, "fit"), 50)
    refute session.id in Hosted.pending()

    put_config(&put_in(&1, ["monthly_credits", "pro"], "50"))
    version = hosted_turn(session, project, tmp, ["3"], ["lid.scad"])
    assert :ok = Hosted.consume(session.id)
    assert %{revision: ^version, credits: credits} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(credits, 3)
  end

  test "a session that runs past its deadline gives up its slot until the next sweep",
       %{project: project, session: session} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)
    Application.put_env(:clay, :project_storage, {__MODULE__.Hanging, %{test: self()}})

    pid = start_supervised!(Consumer)
    assert_receive {:hanging, task}, to_timeout(second: 5)
    ref = Process.monitor(task)
    deadline(pid)
    assert_receive {:DOWN, ^ref, :process, ^task, :killed}, to_timeout(second: 5)
    idle(pid)

    assert FitClaims.by_part(project) == %{}
    assert session.id in Hosted.pending()
  end

  test "an event whose reads stall three times is passed over, so it can't hold a slot for good",
       %{project: project, session: session} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)
    Application.put_env(:clay, :project_storage, {__MODULE__.Hanging, %{test: self()}})
    ungate = gate_stalls()
    # A stall that outlasts the database reads before the HEAD: one that cut
    # them off would miss the hang, or take the sandbox connection with it.
    pid = start_supervised!({Consumer, stall: to_timeout(second: 1)})

    for _ <- 1..3 do
      expire_read()
      idle(pid)
      assert session.id in Hosted.pending()
      send(pid, :sweep)
    end

    idle(pid)
    ungate.()
    refute_received {:hanging, _task}
    assert FitClaims.by_part(project) == %{}
    refute session.id in Hosted.pending()

    assert [%{"opened" => false, "text" => "Clay couldn't finish checking" <> _}] =
             notices(project)
  end

  test "an event the deadline stops three runs running is passed over",
       %{project: project, session: session} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)
    Application.put_env(:clay, :project_storage, {__MODULE__.Hanging, %{test: self()}})
    pid = start_supervised!(Consumer)

    for _ <- 1..3 do
      assert_receive {:hanging, task}, to_timeout(second: 5)
      ref = Process.monitor(task)
      deadline(pid)
      assert_receive {:DOWN, ^ref, :process, ^task, _reason}, to_timeout(second: 5)
      idle(pid)
      assert session.id in Hosted.pending()
      send(pid, :sweep)
    end

    idle(pid)
    refute_received {:hanging, _task}
    refute session.id in Hosted.pending()

    assert [%{"opened" => false, "text" => "Clay couldn't finish checking" <> _}] =
             notices(project)
  end

  test "an event that crashes its run three times running is passed over; a database error that may pass doesn't count",
       %{project: project, session: session} do
    pid = start_supervised!(Consumer)
    idle(pid)
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)
    # What a query past the client's timeout raises once Postgrex cancels it.
    canceled = %Postgrex.Error{
      postgres: %{
        code: :query_canceled,
        pg_code: "57014",
        severity: "ERROR",
        message: "canceling statement due to user request"
      }
    }

    refute Hosted.transient?(canceled)
    assert Hosted.transient?(%Postgrex.Error{postgres: %{pg_code: "57P01"}})

    dropped = %DBConnection.ConnectionError{message: "connection dropped"}

    for error <- [dropped, dropped, dropped, %RuntimeError{}, canceled, %RuntimeError{}] do
      config = %{test: self(), error: error}
      Application.put_env(:clay, :project_storage, {__MODULE__.Raising, config})
      send(pid, :sweep)
      assert_receive {:raising, _task}, to_timeout(second: 5)
      idle(pid)
      assert session.id in Hosted.pending()
    end

    send(pid, :sweep)
    idle(pid)
    refute_received {:raising, _task}
    refute session.id in Hosted.pending()

    assert [%{"opened" => false, "text" => "Clay couldn't finish checking" <> _}] =
             notices(project)
  end

  test "the staged photo's record is looked up by an index on its key",
       %{project: project, session: session} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)

    id = "staged-lookup-#{inspect(make_ref())}"
    me = self()

    handler = fn _event, _measurements, %{query: sql, params: params}, _ ->
      if sql =~ "staged_upload", do: send(me, {:staged_lookup, sql, params})
      if sql =~ "worker_events" and sql =~ "->>'key'", do: send(me, {:first_send, sql, params})
    end

    :ok = :telemetry.attach(id, [:clay, :repo, :query], handler, nil)
    on_exit(fn -> :telemetry.detach(id) end)
    assert :ok = Hosted.consume(session.id)
    :telemetry.detach(id)

    assert_received {:staged_lookup, sql, params}
    Repo.query!("SET LOCAL enable_seqscan = off")
    %{rows: plan} = Repo.query!("EXPLAIN " <> sql, params)
    assert Enum.join(List.flatten(plan), "\n") =~ "chat_events_staged_upload_key"
    assert_received {:first_send, sql, params}
    Repo.query!("SET LOCAL enable_seqscan = off")
    %{rows: plan} = Repo.query!("EXPLAIN " <> sql, params)
    assert Enum.join(List.flatten(plan), "\n") =~ "worker_events_fit_claim_key"
  end

  test "a worker's refusal of a staged photo posts Clay's copy for its reason, and nothing for a photo nobody staged",
       %{project: project, session: session} do
    refused = &%{"key" => &1, "part" => &2, "reason" => &3}

    copy = [
      {"no_mat", "Clay couldn't find the mat in that photo."},
      {"not_flat", "The mat wasn't lying flat in that photo."},
      {"unreadable", "Clay couldn't read that photo."},
      {"unavailable", "Clay couldn't check that photo just now."},
      {"melted", "Clay couldn't verify that photo."}
    ]

    keys =
      for {reason, _text} <- copy do
        {upload, _data} = stage_photo(project, "lid")
        emit(session, "fit_claim_refused", refused.(upload["key"], "lid", reason))
        upload["key"]
      end

    # A repeat, a key nobody staged, and a key staged for another part post nothing.
    [key | _] = keys
    emit(session, "fit_claim_refused", refused.(key, "lid", "no_mat"))
    unstaged = "staging/#{project.id}/#{Ecto.UUID.generate()}.png"
    emit(session, "fit_claim_refused", refused.(unstaged, "lid", "no_mat"))
    emit(session, "fit_claim_refused", refused.(key, "base", "not_flat"))
    assert :ok = Hosted.consume(session.id)

    notices = notices(project)
    assert length(notices) == length(copy)

    for {{_reason, opening}, notice} <- Enum.zip(copy, notices) do
      assert %{"opened" => false, "part" => "lid", "title" => "No fit claim yet"} = notice
      assert String.starts_with?(notice["text"], opening), notice["text"]
    end

    assert FitClaims.by_part(project) == %{}
    assert Enum.all?(keys, &Hosted.answered?(session.id, &1, "lid"))
    refute Hosted.answered?(session.id, unstaged <> "x", "lid")

    # An answer naming another part answers nothing the job sent.
    {upload, _data} = stage_photo(project, "lid")
    emit(session, "fit_claim_refused", refused.(upload["key"], "base", "no_mat"))
    assert :ok = Hosted.consume(session.id)
    assert length(notices(project)) == length(copy)
    refute Hosted.answered?(session.id, upload["key"], "lid")
  end

  test "a refusal passed over still posts Clay's copy for its reason",
       %{project: project, session: session} do
    {upload, _data} = stage_photo(project, "lid")
    refused = %{"key" => upload["key"], "part" => "lid", "reason" => "not_flat"}
    seq = emit(session, "fit_claim_refused", refused)

    assert :ok = Hosted.consume(session.id, pass_over: seq)

    assert [%{"opened" => false, "part" => "lid", "text" => "The mat wasn't lying flat" <> _}] =
             notices(project)
  end

  test "an earlier send of the same refusal is looked up by an index on its key",
       %{project: project, session: session} do
    {upload, _data} = stage_photo(project, "lid")
    refused = %{"key" => upload["key"], "part" => "lid", "reason" => "no_mat"}
    emit(session, "fit_claim_refused", refused)

    id = "refused-send-#{inspect(make_ref())}"
    me = self()

    handler = fn _event, _measurements, %{query: sql, params: params}, _ ->
      if sql =~ "fit_claim_refused" and sql =~ "->>'key'",
        do: send(me, {:first_send, sql, params})
    end

    :ok = :telemetry.attach(id, [:clay, :repo, :query], handler, nil)
    on_exit(fn -> :telemetry.detach(id) end)
    assert :ok = Hosted.consume(session.id)
    :telemetry.detach(id)

    assert_received {:first_send, sql, params}
    Repo.query!("SET LOCAL enable_seqscan = off")
    %{rows: plan} = Repo.query!("EXPLAIN " <> sql, params)
    assert Enum.join(List.flatten(plan), "\n") =~ "worker_events_fit_claim_refused_key"
  end

  test "a page of turns the deadline cuts off commits each turn as it goes",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    for _ <- 1..4, do: hosted_turn(session, project, tmp, ["2"], ["lid.scad", "base.scad"])
    gated = %{local: %{root: Path.join(tmp, "objects")}, test: self()}
    Application.put_env(:clay, :project_storage, {__MODULE__.Gated, gated})
    pid = start_supervised!(Consumer)

    # Each turn reads only the checkpoint it ended on. The first turn's read
    # goes through; the deadline comes while the second's waits on storage.
    # A deadline inside a database call would take the sandbox connection
    # this test shares with the run, so the test sends it.
    assert_receive {:gated, first}, to_timeout(second: 5)
    send(first, :go)
    assert_receive {:gated, held}, to_timeout(second: 5)
    ref = Process.monitor(held)
    deadline(pid)
    assert_receive {:DOWN, ^ref, :process, ^held, :killed}, to_timeout(second: 5)
    idle(pid)
    assert gets() == 1
    assert %{checked_turn_at: %DateTime{}} = Repo.get!(Claim, claim.id)
    assert session.id in Hosted.pending()

    observe_gets(tmp)
    send(pid, :sweep)
    idle(pid)

    refute session.id in Hosted.pending()
    assert gets() == 3
    assert %{settled_at: nil, checked_turn_at: checked} = Repo.get!(Claim, claim.id)
    assert checked == turn_at(session)
    assert Decimal.equal?(grant(t, "fit"), 50)
  end

  test "claims on one checkpoint read it once",
       %{project: project, session: session, tmp: tmp} do
    observe_gets(tmp)

    for {part, photo} <- [{"lid", "clay-mat-a4.png"}, {"base", "clay-mat-letter.png"}] do
      {upload, data} = stage_photo(project, part, photo)
      {:ok, claim} = worker_claim(project, upload, data)
      emit(session, "fit_claim", claim)
    end

    assert :ok = Hosted.consume(session.id)
    assert %{"lid" => %Claim{}, "base" => %Claim{}} = FitClaims.by_part(project)
    assert gets() == 1
  end

  test "sweeps after the first skip sessions whose lease ended over a day ago",
       %{project: project, session: session} do
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)
    ended = DateTime.add(DateTime.utc_now(), -2, :day)
    sessions = from(s in "sessions", where: s.id == type(^session.id, Ecto.UUID))
    Repo.update_all(sessions, set: [lease_expires_at: DateTime.truncate(ended, :second)])

    refute session.id in Hosted.pending(DateTime.add(DateTime.utc_now(), -1, :day))
    assert session.id in Hosted.pending()

    # The first sweep reads every session.
    pid = start_supervised!(Consumer)
    idle(pid)
    assert %{"lid" => %Claim{}} = FitClaims.by_part(project)
  end

  test "a sweep the database fails leaves the consumer running", %{session: session} do
    pid = start_supervised!(Consumer)
    idle(pid)
    Repo.query!("ALTER TABLE worker_event_cursors RENAME TO worker_event_cursors_gone")

    send(pid, :sweep)
    idle(pid)
    assert :global.whereis_name(Consumer) == pid

    Repo.query!("ALTER TABLE worker_event_cursors_gone RENAME TO worker_event_cursors")
    emit(session, "progress", %{"text" => "still here"})
    send(pid, :sweep)
    idle(pid)
    refute session.id in Hosted.pending()
  end

  test "a turn's end passed over after its checkpoint read stalls marks the claim compared",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    hosted_turn(session, project, tmp, ["2"], ["lid.scad"])
    seq = next_seq(session) - 1
    storage = Application.fetch_env!(:clay, :project_storage)
    Application.put_env(:clay, :project_storage, {__MODULE__.Hanging, %{test: self()}})

    ungate = gate_stalls()
    supervisor = start_supervised!({Task.Supervisor, []})

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Hosted.consume(session.id, stall: to_timeout(second: 1))
      end)

    expire_read()
    assert {:error, {:stalled, ^seq}} = Task.await(task)
    ungate.()
    assert %{checked_turn_at: nil} = Repo.get!(Claim, claim.id)
    assert session.id in Hosted.pending()

    assert :ok = Hosted.consume(session.id, pass_over: seq)
    refute_received {:hanging, _task}
    assert %{settled_at: nil, checked_turn_at: checked} = Repo.get!(Claim, claim.id)
    assert checked == turn_at(session)
    refute session.id in Hosted.pending()

    Application.put_env(:clay, :project_storage, storage)
    version = hosted_turn(session, project, tmp, ["3"], ["lid.scad"])
    assert :ok = Hosted.consume(session.id)
    assert %{revision: ^version, credits: credits} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(credits, 3)
    assert Decimal.equal?(grant(t, "fit"), 47)
  end

  test "a session waiting on the turn's last request rests until the sweep, whatever wakes it",
       %{tenant: t, project: project, session: session, tmp: tmp} do
    claim = open_claim(session, project, "lid")
    {:ok, _} = Runner.command(session.id, "turn", %{"text" => "The lid is too tight"})
    late = Ecto.UUID.generate()
    {:ok, _} = Usage.reserve(t, session.id, late, 20)
    edit(project, "lid.scad")
    promote(session, project, tmp)
    emit(session, "turn_completed", %{})

    pid = start_supervised!(Consumer)
    idle(pid)
    assert session.id in Hosted.pending()

    # Settled now, but the wakeup a progress event sends doesn't run it again.
    {:ok, _} = Usage.settle(t, late, "2", provider_request_id: "response-#{late}")
    emit(session, "progress", %{"text" => "still here"})
    wakeup = {:runner_wakeup, "worker_events", session.id}
    :ok = Phoenix.PubSub.broadcast(Clay.PubSub, Clay.Runner.Notifications.topic(), wakeup)
    idle(pid)
    assert %{settled_at: nil} = Repo.get!(Claim, claim.id)

    send(pid, :sweep)
    idle(pid)
    assert %{reservation_ids: [^late], credits: credits} = Repo.get!(Claim, claim.id)
    assert Decimal.equal?(credits, 2)
  end

  test "a project too big to compare refuses its claims and says a retry won't help",
       %{project: project, session: session, tmp: tmp} do
    # Generated polyhedron data past the checkpoint reader's 4 MiB per file.
    File.write!(Path.join(project.dir, "lid.scad"), String.duplicate("[0, 0, 0],\n", 400_000))
    promote(session, project, tmp)
    {upload, data} = stage_photo(project, "lid")
    {:ok, claim} = worker_claim(project, upload, data)
    emit(session, "fit_claim", claim)

    assert :ok = Hosted.consume(session.id)
    assert FitClaims.by_part(project) == %{}
    assert [%{"opened" => false, "text" => "This project is too big" <> _}] = notices(project)
  end

  @tag :minio
  test "a photo the browser staged to S3 with its SHA-256 opens a claim once a HEAD matches it",
       %{project: project, session: session} do
    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)
    on_exit(fn -> delete_bucket(config) end)
    Application.put_env(:clay, :upload_s3, config)

    data =
      File.read!(Application.app_dir(:clay, "priv/static/gallery/fit-coupon/clay-mat-a4.png"))

    checksum = :crypto.hash(:sha256, data) |> Base.encode64()

    # As assets/js/uploads.js posts it: the policy's fields, the file's
    # SHA-256 when the policy asks for one, then the file.
    post = fn bytes, checksum ->
      {:ok, policy} = Uploads.PostPolicy.sign(config, Clay.Project.key(project), "mat.png")
      digest = if checksum, do: [{"x-amz-checksum-sha256", checksum}], else: []
      fields = Enum.to_list(policy.fields) ++ digest ++ [{"file", {bytes, filename: "mat.png"}}]
      url = Storage.S3.url(config, "")
      response = Req.post!(url, form_multipart: fields, decode_body: false, retry: false)
      {policy.fields["key"], response.status}
    end

    # S3 refuses bytes that don't match the digest.
    {key, status} = post.(data <> "x", checksum)
    assert status == 400
    assert {:error, :not_found} = Storage.S3.head(config, key)

    # MinIO stages a POST without one despite the policy, but its HEAD has no
    # checksum to match, so the claim is refused; then the real one opens.
    {unchecked, 204} = post.(data, nil)
    assert {:error, :missing_checksum} = Storage.S3.head(config, unchecked)
    {key, 204} = post.(data, checksum)
    entry = %{client_name: "mat.png", client_size: byte_size(data)}
    purpose = %{"action" => "fit_claim", "part" => "lid"}

    for staged <- [unchecked, key] do
      :ok = Uploads.record(project, %{key: staged}, entry, purpose)
      upload = %{"key" => staged, "purpose" => purpose}
      {:ok, claim} = worker_claim(project, upload, data)
      emit(session, "fit_claim", claim)
    end

    assert :ok = Hosted.consume(session.id)
    assert %{"lid" => %Claim{photo: ^key, settled_at: nil}} = FitClaims.by_part(project)

    assert [
             %{"opened" => false, "text" => "Clay couldn't verify that photo." <> _},
             %{"opened" => true}
           ] = notices(project)
  end

  defmodule Unavailable do
    @moduledoc false
    def get(_config, _key), do: {:error, {:s3, 503}}
  end

  defmodule Hanging do
    @moduledoc false
    def head(config, _key), do: hang(config)
    def get(config, _key), do: hang(config)

    defp hang(%{test: test}) do
      send(test, {:hanging, self()})
      receive do: (:release -> :ok)
    end
  end

  defmodule Gated do
    @moduledoc false
    # Each GET waits for the test to send `:go`, then reads and reports as
    # ObservedGet does.
    def get(%{test: test} = config, key) do
      send(test, {:gated, self()})

      receive do
        :go -> Storage.ObservedGet.get(config, key)
      end
    end
  end

  defmodule Raising do
    @moduledoc false
    def head(%{test: test, error: error}, _key) do
      send(test, {:raising, self()})
      raise error
    end
  end

  defmodule Heads do
    @moduledoc false
    # Reports each HEAD to the test; nothing is there.
    def head(%{test: test}, key) do
      send(test, {:head, key})
      {:error, :not_found}
    end
  end

  defmodule Forbidden do
    @moduledoc false
    # S3 refusing the request, or answering a HEAD without a checksum.
    def head(_config, _key), do: {:error, :missing_checksum}
    def get(_config, _key), do: {:error, {:s3, 403}}
  end

  test "a missing checkpoint refuses a claim with the saved-version message", %{
    project: project,
    session: session
  } do
    {upload, data} = stage_photo(project, "lid")
    assert {:ok, claim} = worker_claim(project, upload, data)
    # Keep the photo readable and make only checkpoint GETs return S3's not_found.
    backend = Storage.backend()
    # Uploads.backend uses project_storage locally, so route the checkpoint fault by key.
    Application.put_env(
      :clay,
      :project_storage,
      {Storage.ObservedGet, %{local: elem(backend, 1), test: self(), missing_checkpoints: true}}
    )

    emit(session, "fit_claim", claim)
    assert :ok = Hosted.consume(session.id)

    assert [
             %{
               "opened" => false,
               "text" =>
                 "Clay couldn't read this project's saved version, so this part can't take a fit claim right now."
             }
           ] = notices(project)

    assert FitClaims.by_part(project) == %{}
    assert gets() >= 1
  end
end
