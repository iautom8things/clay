defmodule Clay.Runner.PromotionTest do
  # shared: application config project_storage is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  @moduletag :integration
  use Oban.Testing, repo: Clay.Repo

  import Clay.RunnerFixtures
  import Clay.StorageFixtures

  alias Clay.{Chat, Runner, Storage, Usage}
  alias Clay.Runner.{Cursors, Promotion}
  alias Clay.Storage.{Archive, Checkpoint, Checkpoints, Mirror, S3}

  @moduletag :minio
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)
    on_exit(fn -> delete_bucket(config) end)

    previous = Application.fetch_env(:clay, :project_storage)
    Application.put_env(:clay, :project_storage, {S3, config})

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :project_storage, value)
        :error -> Application.delete_env(:clay, :project_storage)
      end
    end)

    {scope, project} = project_fixture(Path.join(tmp, "project"))
    File.mkdir_p!(project.dir)
    File.write!(Path.join(project.dir, "main.scad"), "cube(10);\n")
    session = session_fixture(%{tenant_id: scope.tenant_id, project_id: project.id})
    {:ok, lease} = Checkpoints.acquire(session, project, session.id)
    restore = %{"version" => lease.base_version, "slug" => "box", "main" => "main.scad"}
    {:ok, _} = Runner.command(session.id, "restore", restore)
    ack(session)

    %{config: config, scope: scope, project: project, session: session, lease: lease, tmp: tmp}
  end

  # The worker's side of a turn: the command, then the packed project.
  defp turn(ctx, text \\ "Make a cube") do
    {:ok, _} = Runner.command(ctx.session.id, "turn", %{"text" => text})
    pack(ctx, text)
  end

  defp pack(ctx, text) do
    File.write!(Path.join(ctx.project.dir, "main.scad"), "cube(#{byte_size(text)});\n")
    path = Path.join(ctx.tmp, "checkpoint-#{System.unique_integer([:positive])}.tar.zst")
    {:ok, archive} = Archive.pack(ctx.project.dir, path)
    archive
  end

  # As the driver does: once a command is done it is acknowledged, in order,
  # and a turn's acknowledgement and every later one wait for its end.
  defp ack(session, through \\ nil) do
    %{acked: acked, latest: latest} =
      Repo.one!(
        from s in "sessions",
          where: s.id == type(^session.id, Ecto.UUID),
          select: %{acked: s.worker_command_ack, latest: s.worker_command_seq}
      )

    for command <- (acked + 1)..(through || latest)//1,
        do: emit(session, "command_ack", %{"command_seq" => command})
  end

  defp complete(ctx, through \\ nil) do
    emit(ctx.session, "turn_completed", %{})
    ack(ctx.session, through)
  end

  defp emit(session, kind, payload) do
    seq =
      Repo.one!(
        from s in "sessions",
          where: s.id == type(^session.id, Ecto.UUID),
          select: s.worker_event_seq
      ) + 1

    assert {:ok, ^seq} = Runner.append(Repo, session.id, seq, kind, payload)
    seq
  end

  defp checkpoint(ctx, archive),
    do: emit(ctx.session, "checkpoint", %{"sha256" => archive.sha256, "size" => archive.size})

  defp commands(session, kind) do
    {:ok, commands} = Runner.commands(Repo, session.id, 0)
    for %{"kind" => ^kind} = command <- commands, do: command
  end

  # What the worker does with a stage: POST the archive, then claim it.
  defp post_and_claim(ctx, archive) do
    %{"payload" => %{"url" => url, "fields" => fields}} =
      List.last(commands(ctx.session, "stage"))

    fields = Jason.decode!(fields)
    assert %{status: 204} = post(%{url: url, fields: fields}, File.read!(archive.path))
    claim(ctx, fields["key"], archive)
  end

  defp claim(ctx, key, archive) do
    emit(ctx.session, "artifact", %{
      "key" => key,
      "sha256" => archive.sha256,
      "size" => archive.size,
      "name" => "checkpoint"
    })

    key
  end

  defp version(ctx), do: Repo.get!(Clay.Projects.Record, ctx.project.id).storage_version

  defp caught_up?(session),
    do: Cursors.get("checkpoints", session.id) == session_seq(session)

  defp session_seq(session),
    do:
      Repo.one!(
        from s in "sessions",
          where: s.id == type(^session.id, Ecto.UUID),
          select: s.worker_event_seq
      )

  test "a turn gets one stage under its lease, and its staged checkpoint is promoted before turn_completed",
       ctx do
    %{session: session, project: project, lease: lease} = ctx
    archive = turn(ctx)
    emit(session, "progress", %{"text" => "shell: cat main.scad"})
    checkpoint(ctx, archive)
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)

    assert [%{"payload" => %{"url" => url, "fields" => fields}}] = commands(session, "stage")
    assert url == S3.url(ctx.config, "")
    key = Jason.decode!(fields)["key"]
    assert String.starts_with?(key, "staging/#{session.id}/#{project.id}/#{lease.token}/")
    assert caught_up?(session)

    key = post_and_claim(ctx, archive)
    refute_enqueued(worker: Mirror)
    assert :ok = Promotion.consume(session.id)

    assert version(ctx) == 1
    assert [%{"payload" => %{"version" => 1}}] = commands(session, "checkpoint")
    # Control's copy of the project follows the promotion.
    assert [%{args: %{"project_id" => project_id}}] = all_enqueued(worker: Mirror)
    assert project_id == project.id
    assert {:error, :not_found} = S3.head(ctx.config, key)

    assert {:ok, %{size: size}} =
             S3.head(ctx.config, Checkpoints.checkpoint_key(project.id, archive.sha256))

    assert size == archive.size

    # The worker ends the turn once it has the answer.
    seq = emit(session, "turn_completed", %{})
    ack(session)
    %Checkpoint{inserted_at: promoted} = Repo.get_by!(Checkpoint, project_id: project.id)

    written =
      Repo.one!(
        from e in "worker_events",
          where: e.session_id == type(^session.id, Ecto.UUID) and e.seq == ^seq,
          select: type(e.inserted_at, :utc_datetime_usec)
      )

    assert DateTime.compare(promoted, written) == :lt
    assert :ok = Promotion.consume(session.id)
    assert caught_up?(session)

    # The next turn starts from the version it promoted.
    archive = turn(ctx, "Make it bigger")
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    post_and_claim(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    assert version(ctx) == 2

    assert Enum.map(commands(session, "checkpoint"), & &1["payload"]) == [
             %{"version" => 1},
             %{"version" => 2}
           ]

    # A checkpoint with no turn running gets nothing.
    complete(ctx)
    checkpoint(ctx, pack(ctx, "No turn"))
    assert :ok = Promotion.consume(session.id)
    assert [_, _] = commands(session, "stage")
    assert caught_up?(session)
  end

  test "another key, an artifact that fails its HEAD, a repeat and an inactive session promote nothing, and the cursor moves on",
       ctx do
    %{session: session} = ctx

    archive = turn(ctx)
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    [%{"payload" => %{"fields" => fields}}] = commands(session, "stage")
    key = Jason.decode!(fields)["key"]

    # A key the stage didn't name, and the staged key before anything was POSTed.
    claim(ctx, String.replace(key, ~r/[^\/]+$/, Ecto.UUID.generate()), archive)
    assert :ok = Promotion.consume(session.id)
    assert commands(session, "checkpoint") == []
    assert caught_up?(session)

    claim(ctx, key, archive)
    assert :ok = Promotion.consume(session.id)
    assert [%{"payload" => %{"reason" => "not_found"}}] = commands(session, "checkpoint")
    assert version(ctx) == 0
    assert caught_up?(session)

    # That stage has its answer, so the bytes arriving now change nothing.
    post(%{url: S3.url(ctx.config, ""), fields: Jason.decode!(fields)}, File.read!(archive.path))
    claim(ctx, key, archive)
    assert :ok = Promotion.consume(session.id)
    assert length(commands(session, "checkpoint")) == 1
    assert version(ctx) == 0

    # A session that stopped can't promote what it staged.
    complete(ctx)
    archive = turn(ctx, "Again")
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    key = post_and_claim(ctx, archive)
    {:ok, _} = Clay.Sessions.set_state(session.id, :stopped)
    assert :ok = Promotion.consume(session.id)
    assert version(ctx) == 0
    assert length(commands(session, "checkpoint")) == 1
    assert caught_up?(session)
    assert {:error, :not_found} = S3.head(ctx.config, key)
  end

  test "without instance-role keys the stage and the promotion wait for the next run", ctx do
    %{session: session, config: config} = ctx

    # No Clay.AWS.InstanceRole runs here, so the role has no keys to sign with.
    role =
      {S3,
       config
       |> Map.drop([:access_key_id, :secret_access_key])
       |> Map.put(:credentials, :instance_role)}

    archive = turn(ctx)
    checkpoint(ctx, archive)
    Application.put_env(:clay, :project_storage, role)
    assert {:error, :aws_credentials_unavailable} = Promotion.consume(session.id)
    assert commands(session, "stage") == []
    assert commands(session, "checkpoint") == []
    refute caught_up?(session)

    Application.put_env(:clay, :project_storage, {S3, config})
    assert :ok = Promotion.consume(session.id)
    post_and_claim(ctx, archive)

    Application.put_env(:clay, :project_storage, role)
    assert {:error, :aws_credentials_unavailable} = Promotion.consume(session.id)
    assert commands(session, "checkpoint") == []
    assert version(ctx) == 0

    Application.put_env(:clay, :project_storage, {S3, config})
    assert :ok = Promotion.consume(session.id)
    assert [%{"payload" => %{"version" => 1}}] = commands(session, "checkpoint")
  end

  test "a crash after promote but before commit promotes once on replay", ctx do
    %{session: session} = ctx
    archive = turn(ctx)
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    key = post_and_claim(ctx, archive)
    cursor = Cursors.get("checkpoints", session.id)

    Repo.query!("""
    CREATE OR REPLACE FUNCTION public.promotion_test_crash() RETURNS trigger
    LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'crashed before commit'; END $$
    """)

    Repo.query!("""
    CREATE TRIGGER promotion_test_crash BEFORE INSERT ON worker_commands
    FOR EACH ROW WHEN (NEW.kind = 'checkpoint') EXECUTE FUNCTION public.promotion_test_crash()
    """)

    assert_raise Postgrex.Error, ~r/crashed before commit/, fn ->
      Promotion.consume(session.id)
    end

    assert version(ctx) == 0
    assert Cursors.get("checkpoints", session.id) == cursor
    assert {:ok, _} = S3.head(ctx.config, key)
    refute_enqueued(worker: Mirror)

    Repo.query!("DROP TRIGGER promotion_test_crash ON worker_commands")
    assert :ok = Promotion.consume(session.id)
    assert :ok = Promotion.consume(session.id)
    assert version(ctx) == 1

    assert Repo.aggregate(from(c in Checkpoint, where: c.project_id == ^ctx.project.id), :count) ==
             1

    assert [%{"payload" => %{"version" => 1}}] = commands(session, "checkpoint")
    assert [_job] = all_enqueued(worker: Mirror)
  end

  test "a storage cap or a stale base answers with a reason; the cap also tells the chat", ctx do
    %{session: session, scope: scope, project: project, lease: lease} = ctx
    now = DateTime.utc_now()

    {:ok, account} =
      Usage.configure_account(scope.tenant_id, :pro, now, DateTime.add(now, 30, :day))

    account |> Ecto.Changeset.change(storage_limit_bytes: 1) |> Repo.update!()

    archive = turn(ctx)
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    key = post_and_claim(ctx, archive)
    assert :ok = Promotion.consume(session.id)

    assert [%{"payload" => %{"reason" => "storage_cap"}}] = commands(session, "checkpoint")
    assert version(ctx) == 0
    assert {:error, :not_found} = S3.head(ctx.config, key)

    assert Enum.any?(Chat.history(project), fn entry ->
             entry["kind"] == "status" and entry["text"] =~ "out of storage"
           end)

    account |> Ecto.Changeset.change(storage_limit_bytes: 1_000_000_000) |> Repo.update!()

    # Something else promoted under the lease since the restore's version 0.
    {:ok, staged} = Checkpoints.stage(session, project, lease.token, "other bytes")
    {:ok, %{version: 1}} = Checkpoints.promote(session, project, lease.token, 0, staged)

    complete(ctx)
    archive = turn(ctx, "Again")
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    post_and_claim(ctx, archive)
    assert :ok = Promotion.consume(session.id)

    assert [_, %{"payload" => %{"reason" => "stale_version"}}] = commands(session, "checkpoint")
    assert version(ctx) == 1
  end

  test "an answer comes only while its turn runs: a late artifact promotes nothing, and the next turn gets its own stage",
       ctx do
    %{session: session} = ctx
    archive = turn(ctx)
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    late = post_and_claim(ctx, archive)

    # The driver stopped waiting for the answer before the consumer read the
    # artifact; then control wrote the next turn.
    emit(session, "turn_completed", %{})
    assert :ok = Promotion.consume(session.id)
    assert commands(session, "checkpoint") == []
    ack(session)

    archive = turn(ctx, "Make it bigger")
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    assert [_late, _next] = commands(session, "stage")
    key = post_and_claim(ctx, archive)
    refute key == late
    assert :ok = Promotion.consume(session.id)

    assert version(ctx) == 1
    assert [%{"payload" => %{"version" => 1}}] = commands(session, "checkpoint")
    assert caught_up?(session)
  end

  test "a turn written while the last one still runs gets its own stage and promotion", ctx do
    %{session: session} = ctx
    archive = turn(ctx)
    {:ok, _} = Runner.command(session.id, "stop", %{})
    {:ok, next} = Runner.command(session.id, "turn", %{"text" => "Make it bigger"})

    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    post_and_claim(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    assert version(ctx) == 1

    # The stopped turn ends; the next one runs, its acknowledgement held.
    complete(ctx, next - 1)
    archive = pack(ctx, "Make it bigger")
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    assert [_first, _next] = commands(session, "stage")
    post_and_claim(ctx, archive)
    assert :ok = Promotion.consume(session.id)

    assert version(ctx) == 2

    assert Enum.map(commands(session, "checkpoint"), & &1["payload"]) == [
             %{"version" => 1},
             %{"version" => 2}
           ]
  end

  test "a stage the worker never answers is deleted once its turn is acknowledged", ctx do
    %{session: session} = ctx

    # The worker POSTs, then ends the turn without claiming the object.
    archive = turn(ctx)
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    [%{"payload" => %{"url" => url, "fields" => fields}}] = commands(session, "stage")
    key = Jason.decode!(fields)["key"]

    assert %{status: 204} =
             post(%{url: url, fields: Jason.decode!(fields)}, File.read!(archive.path))

    emit(session, "turn_completed", %{})
    assert :ok = Promotion.consume(session.id)
    assert {:ok, _} = S3.head(ctx.config, key)

    ack(session)
    assert :ok = Promotion.consume(session.id)
    assert {:error, :not_found} = S3.head(ctx.config, key)
    assert caught_up?(session)

    # One that acknowledges the turn without completing it loses its stage too.
    archive = turn(ctx, "Again")
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    [_, %{"payload" => %{"url" => url, "fields" => fields}}] = commands(session, "stage")
    key = Jason.decode!(fields)["key"]

    assert %{status: 204} =
             post(%{url: url, fields: Jason.decode!(fields)}, File.read!(archive.path))

    ack(session)
    assert :ok = Promotion.consume(session.id)
    assert {:error, :not_found} = S3.head(ctx.config, key)
    assert version(ctx) == 0
    assert commands(session, "checkpoint") == []
  end

  test "an append between the plan and its transaction is seen under the session lock", ctx do
    %{session: session} = ctx

    # The turn ends after the consumer planned its stage, before it commits.
    archive = turn(ctx)
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id, planning: once(fn -> complete(ctx) end))
    assert commands(session, "stage") == []
    assert caught_up?(session)

    # Or after it planned the promotion: nothing is promoted, and the stage,
    # which nothing can answer now, is deleted.
    archive = turn(ctx, "Again")
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(session.id)
    key = post_and_claim(ctx, archive)

    planning = once(fn -> emit(session, "turn_completed", %{}) end)
    assert :ok = Promotion.consume(session.id, planning: planning)
    assert version(ctx) == 0
    assert commands(session, "checkpoint") == []
    assert {:error, :not_found} = S3.head(ctx.config, key)
    assert caught_up?(session)
  end

  test "a cursor_moved race retries without staging the checkpoint twice", ctx do
    archive = turn(ctx)
    checkpoint(ctx, archive)

    planning =
      once(fn ->
        assert :ok = Promotion.consume(ctx.session.id)
        emit(ctx.session, "progress", %{})
      end)

    assert :ok = Promotion.consume(ctx.session.id, planning: planning)
    assert [_stage] = commands(ctx.session, "stage")
    assert caught_up?(ctx.session)
  end

  # A planning hook that runs `fun` the first time only.
  defp once(fun) do
    ref = make_ref()

    fn _seq ->
      unless Process.get(ref) do
        Process.put(ref, true)
        fun.()
      end
    end
  end

  test "the consumer stages from a sweep under its own cursors", ctx do
    {:ok, _first?} = Cursors.start("checkpoints")
    archive = turn(ctx)
    checkpoint(ctx, archive)
    pid = start_supervised!(Promotion)
    idle(pid)
    assert :global.whereis_name(Promotion) == pid
    assert [_stage] = commands(ctx.session, "stage")
    assert caught_up?(ctx.session)

    # A wakeup reads the session's new events without waiting for the sweep.
    emit(ctx.session, "progress", %{})
    wakeup = {:runner_wakeup, "worker_events", ctx.session.id}
    :ok = Phoenix.PubSub.broadcast(Clay.PubSub, Clay.Runner.Notifications.topic(), wakeup)
    idle(pid)
    assert caught_up?(ctx.session)
  end

  defp idle(pid) do
    Clay.TestTasks.await_state(pid, fn state ->
      state.queue == [] and state.running == %{} and state.standby == nil
    end)
  end

  describe "acquire" do
    test "returns the lease its session holds, replaces one an inactive session holds, and refuses an active one's",
         ctx do
      %{session: session, project: project, lease: lease} = ctx
      assert {:ok, %{token: token}} = Checkpoints.acquire(session, project, session.id)
      assert token == lease.token

      other = session_fixture(%{tenant_id: session.tenant_id, project_id: project.id})
      assert {:error, :writer_conflict} = Checkpoints.acquire(other, project, other.id)

      {:ok, _} = Clay.Sessions.set_state(session.id, :stopped)

      assert {:ok, %{token: replaced, session_id: id}} =
               Checkpoints.acquire(other, project, other.id)

      assert id == other.id
      refute replaced == lease.token
      assert {:ok, %{token: ^replaced}} = Checkpoints.acquire(other, project, other.id)
    end

    test "a lease whose session expired can be replaced", ctx do
      %{session: session, project: project} = ctx

      Repo.update_all(from(s in Clay.Sessions.Session, where: s.id == ^session.id),
        set: [
          lease_expires_at: DateTime.add(DateTime.utc_now(), -1) |> DateTime.truncate(:second)
        ]
      )

      other = session_fixture(%{tenant_id: session.tenant_id, project_id: project.id})
      assert {:ok, %{session_id: id}} = Checkpoints.acquire(other, project, other.id)
      assert id == other.id
      assert Storage.valid_key?("staging/#{id}/#{project.id}/x/y")
    end
  end

  test "a promotion without a retained restore command refuses with no_restore", ctx do
    archive = turn(ctx)
    checkpoint(ctx, archive)
    assert :ok = Promotion.consume(ctx.session.id)
    # Model a lost restore command in recovery after the worker already staged bytes.
    Repo.delete_all(
      from c in "worker_commands",
        where: c.session_id == type(^ctx.session.id, Ecto.UUID) and c.kind == "restore"
    )

    post_and_claim(ctx, archive)
    assert :ok = Promotion.consume(ctx.session.id)
    assert [%{"payload" => %{"reason" => "no_restore"}}] = commands(ctx.session, "checkpoint")
    assert version(ctx) == 0
  end
end
