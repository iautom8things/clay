defmodule Clay.Runner.DispatchTest do
  # shared: application config sandbox, upload_s3 is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  use Oban.Testing, repo: Clay.Repo

  import ExUnit.CaptureLog

  alias Clay.{Chat, Runner, Settings}
  alias Clay.FitClaims.PhotoJob
  alias Clay.Runner.{Dispatch, Turn}
  alias Clay.Sandbox.{Attempt, Launcher}
  alias Clay.Storage.Checkpoints

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    owner = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:clay, :repo, :query],
        fn _, _, metadata, _ ->
          if metadata.query == "commit" or
               (String.contains?(metadata.query, "sandbox_attempts") and
                  String.starts_with?(metadata.query, ["INSERT", "UPDATE"])),
             do: send(owner, :attempt_changed)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    for {key, value} <- [
          session_signing_key: :crypto.strong_rand_bytes(32),
          sandbox: nil,
          # Signing a GET makes no request.
          upload_s3: %{
            bucket: "clay-uploads",
            region: "us-east-1",
            access_key_id: "AKIDFIXTURE",
            secret_access_key: "fixture-secret"
          }
        ] do
      previous = Application.fetch_env(:clay, key)
      if value, do: Application.put_env(:clay, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:clay, key, old)
          :error -> Application.delete_env(:clay, key)
        end
      end)
    end

    {state, config} = Clay.SandboxAPI.start()
    Application.put_env(:clay, :sandbox, config)
    {scope, project} = Clay.SandboxAPI.paid_project()

    dir = Path.join(tmp, "project")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "box.scad"), "cube(7);\n")
    Repo.update_all(from(p in Clay.Projects.Record, where: p.id == ^project.id), set: [dir: dir])
    project = %{project | dir: dir, main: "box.scad", title: "Box"}

    %{state: state, scope: scope, project: project}
  end

  # The launch job's work, then the worker's bootstrap: the session is active.
  defp activate(ctx, attempt_id) do
    {:ok, _} = Launcher.reconcile(attempt_id)
    task = Agent.get(ctx.state, & &1.tasks["clay-" <> attempt_id])

    "CLAY_BOOTSTRAP_TOKEN=" <> token =
      Enum.find(task["Config"]["Env"], &String.starts_with?(&1, "CLAY_BOOTSTRAP_TOKEN="))

    {:ok, %{session_id: session_id}} = Launcher.exchange(token, "127.0.0.1")
    session_id
  end

  defp admitted(ctx) do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {attempt.id, activate(ctx, attempt.id)}
  end

  # The open attempt, once `fun` holds for it.
  defp attempt(ctx, fun \\ fn _attempt -> true end) do
    await_attempt(ctx, fun, System.monotonic_time(:millisecond) + 5_000)
  end

  defp await_attempt(ctx, fun, deadline) do
    attempt =
      Repo.one(
        from a in Attempt, where: a.user_id == ^ctx.scope.user.id and is_nil(a.terminal_at)
      )

    if attempt && fun.(attempt) do
      attempt
    else
      receive do
        :attempt_changed -> await_attempt(ctx, fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> flunk("no matching attempt")
      end
    end
  end

  defp commands(session_id) do
    {:ok, commands} = Runner.commands(Repo, session_id, 0)
    Enum.map(commands, &{&1["kind"], &1["payload"]})
  end

  defp dispatch(ctx, opts \\ []),
    do: Task.async(fn -> Dispatch.turn(ctx.project, "Make a cube", [interval: 10] ++ opts) end)

  test "the turn is written once the session is active, after a restore of the main file", ctx do
    task = dispatch(ctx)
    attempt = attempt(ctx)
    refute Task.yield(task, 50)

    # Launched, its session open but its worker not bootstrapped: still waiting.
    {:ok, _} = Launcher.reconcile(attempt.id)

    assert %{state: :active, source_ip: nil} =
             Repo.get!(Clay.Sessions.Session, attempt.session_id)

    refute Task.yield(task, 50)
    assert commands(attempt.session_id) == []

    session_id = activate(ctx, attempt.id)
    assert {:ok, %{session_id: ^session_id, seq: 2}} = Task.await(task)

    assert commands(session_id) == [
             {"restore",
              %{
                "version" => 0,
                "slug" => ctx.project.slug,
                "main" => "box.scad",
                "source" => "cube(7);\n",
                "settings" => "{}"
              }},
             {"turn", %{"text" => "Make a cube"}}
           ]
  end

  test "the restore carries the tenant's own printer and fits, as the session starts", ctx do
    {other, _project} = Clay.SandboxAPI.paid_project()
    :ok = Settings.put_preferences(ctx.scope, %{"printer" => "a1mini"})
    {:ok, _} = Settings.put_fit(ctx.scope, "a1mini", "pla", %{"slip" => 0.35})
    {:ok, _} = Settings.put_fit(other, "x1c", "pla", %{"slip" => 0.1})

    {_attempt_id, session_id} = admitted(ctx)
    assert {:ok, _} = Dispatch.turn(ctx.project, "Make a cube")
    assert [{"restore", %{"settings" => json}}, {"turn", _}] = commands(session_id)

    assert %{"printer" => "a1mini", "fits" => fits} = Jason.decode!(json)
    assert [{"a1mini/pla", %{"slip" => 0.35}}] = Map.to_list(fits)

    # A fit saved mid-session reaches the next session, not this one.
    {:ok, _} = Settings.put_fit(ctx.scope, "a1mini", "pla", %{"slip" => 0.25})
    assert {:ok, _} = Dispatch.turn(ctx.project, "Make it bigger")
    assert [{"restore", %{"settings" => ^json}}, {"turn", _}, {"turn", _}] = commands(session_id)
  end

  test "settings with no room beside a large main file are left out, and the turn still goes",
       ctx do
    {_attempt_id, session_id} = admitted(ctx)
    note = String.duplicate("n", 20_000)
    {:ok, _} = Settings.put_fit(ctx.scope, "x1c", "pla", %{"slip" => 0.3, "note" => note})
    source = String.duplicate("a", 48_000)
    File.write!(Path.join(ctx.project.dir, "box.scad"), source)

    log = capture_log(fn -> assert {:ok, _} = Dispatch.turn(ctx.project, "Make a cube") end)

    assert [{"restore", restore}, {"turn", _}] = commands(session_id)
    assert restore["source"] == source
    refute Map.has_key?(restore, "settings")
    assert log =~ "worker_settings_left_out"
  end

  test "a restore invalid without settings too fails as it is, with no settings left out", ctx do
    {_attempt_id, session_id} = admitted(ctx)
    project = %{ctx.project | main: String.duplicate("m", 252) <> ".scad"}

    log =
      capture_log(fn ->
        assert {:error, :invalid_payload} = Dispatch.turn(project, "Make a cube")
      end)

    refute log =~ "worker_settings_left_out"
    assert commands(session_id) == []
  end

  test "an export refused after the lease ends the dispatch with nothing written", ctx do
    {_attempt_id, session_id} = admitted(ctx)

    # The tenant is marked for deletion just after the lease is taken, so the
    # export, and only it, sees that.
    Repo.query!("""
    CREATE FUNCTION pg_temp.mark_tenant_deleted() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN UPDATE tenants SET deletion_requested_at = now() WHERE id = NEW.tenant_id; RETURN NEW; END
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER dispatch_test_tenant_deleted AFTER UPDATE OF storage_lease_token ON projects
    FOR EACH ROW EXECUTE FUNCTION pg_temp.mark_tenant_deleted()
    """)

    assert {:error, :forbidden} = Dispatch.turn(ctx.project, "Make a cube")
    assert commands(session_id) == []
    assert Repo.get!(Clay.Projects.Record, ctx.project.id).storage_lease_session_id == session_id
  end

  test "restore is written once a session, and again after a crash between acquire and restore",
       ctx do
    {attempt_id, session_id} = admitted(ctx)
    assert {:ok, %{seq: 2}} = Dispatch.turn(ctx.project, "Make a cube", fresh: true)
    assert {:ok, %{seq: 3}} = Dispatch.turn(ctx.project, "Make it bigger")

    assert [
             {"restore", %{"version" => 0}},
             {"turn", %{"text" => "Make a cube", "fresh" => true}},
             {"turn", %{"text" => "Make it bigger"}}
           ] = commands(session_id)

    # The next session took its lease, then control stopped before restoring.
    {:ok, _} = Launcher.stop(attempt_id)
    {:ok, %{state: :stopped}} = Launcher.reconcile(attempt_id)
    {_attempt_id, next} = admitted(ctx)
    session = Repo.get!(Clay.Sessions.Session, next)
    {:ok, lease} = Checkpoints.acquire(session, ctx.project, next)

    # A main file that isn't text goes as the starter.
    File.write!(Path.join(ctx.project.dir, "box.scad"), <<0xFF, 0xFE>>)
    assert {:ok, %{session_id: ^next, seq: 2}} = Dispatch.turn(ctx.project, "Again")
    assert [{"restore", restore}, {"turn", _}] = commands(next)
    assert restore["version"] == lease.base_version
    assert restore["source"] == Clay.Projects.starter_scad("Box")
    assert {:ok, %{token: token}} = Checkpoints.acquire(session, ctx.project, next)
    assert token == lease.token

    # A main file over 48 KiB also goes as the starter.
    {other_scope, other_project} = Clay.SandboxAPI.paid_project()
    other_dir = Path.join(ctx.tmp_dir, "big_project")
    File.mkdir_p!(other_dir)
    File.write!(Path.join(other_dir, "box.scad"), String.duplicate("a", 49_153))

    Repo.update_all(from(p in Clay.Projects.Record, where: p.id == ^other_project.id),
      set: [dir: other_dir]
    )

    other_project = %{other_project | dir: other_dir, main: "box.scad", title: "Box"}
    {:ok, big_attempt} = Launcher.design(other_scope, other_project)
    big = activate(ctx, big_attempt.id)
    assert {:ok, _} = Dispatch.turn(other_project, "Make a cube")
    assert [{"restore", big_restore}, {"turn", _}] = commands(big)
    assert big_restore["source"] == Clay.Projects.starter_scad("Box")
  end

  test "a stopping attempt is waited out, then a new one admitted", ctx do
    {attempt_id, session_id} = admitted(ctx)
    {:ok, _} = Launcher.stop(attempt_id)

    task = dispatch(ctx)
    refute Task.yield(task, 50)
    {:ok, %{state: :stopped}} = Launcher.reconcile(attempt_id)

    next = attempt(ctx, &(&1.id != attempt_id))
    next_session = activate(ctx, next.id)
    assert {:ok, %{session_id: ^next_session, seq: 2}} = Task.await(task)
    refute next_session == session_id
    assert commands(session_id) == []
  end

  test "a lease under five minutes is stopped and replaced; the deadline stops short of the lease",
       ctx do
    {attempt_id, session_id} = admitted(ctx)
    short = DateTime.utc_now() |> DateTime.add(4, :minute) |> DateTime.truncate(:second)

    Repo.update_all(from(s in Clay.Sessions.Session, where: s.id == ^session_id),
      set: [lease_expires_at: short]
    )

    task = dispatch(ctx)
    stopping = attempt(ctx, & &1.stop_requested_at)
    assert stopping.id == attempt_id
    {:ok, %{state: :stopped}} = Launcher.reconcile(attempt_id)

    next = attempt(ctx, &(&1.id != attempt_id))
    next_session = activate(ctx, next.id)

    assert {:ok, %{session_id: ^next_session, deadline: deadline, limit: :lease}} =
             Task.await(task)

    lease = Repo.get!(Clay.Sessions.Session, next_session).lease_expires_at
    lease_left = DateTime.diff(lease, DateTime.utc_now(), :millisecond)
    now = System.monotonic_time(:millisecond)
    assert_in_delta deadline, now + lease_left - to_timeout(minute: 3), 5_000

    # An agent deadline before that stands.
    agent = now + to_timeout(minute: 10)

    assert {:ok, %{deadline: ^agent, limit: :turn}} =
             Dispatch.turn(ctx.project, "Again", deadline: agent)
  end

  test "a session whose worker said stopped is stopped and replaced", ctx do
    {attempt_id, session_id} = admitted(ctx)
    assert {:ok, _} = Dispatch.turn(ctx.project, "Make a cube")
    {:ok, 1} = Runner.append(Repo, session_id, 1, "stopped", %{"reason" => "restore_failed"})

    # Its row is still active until reconcile sees the task go; no turn goes to it.
    task = dispatch(ctx)
    assert attempt(ctx, & &1.stop_requested_at).id == attempt_id
    {:ok, %{state: :stopped}} = Launcher.reconcile(attempt_id)

    next = attempt(ctx, &(&1.id != attempt_id))
    next_session = activate(ctx, next.id)
    assert {:ok, %{session_id: ^next_session, seq: 2}} = Task.await(task)
    assert [{"restore", _}, {"turn", _}] = commands(session_id)
  end

  test "a session whose worker never bootstrapped is stopped and replaced", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    opened = DateTime.utc_now() |> DateTime.add(-6, :minute) |> DateTime.truncate(:second)

    Repo.update_all(from(s in Clay.Sessions.Session, where: s.id == ^attempt.session_id),
      set: [inserted_at: opened]
    )

    task = dispatch(ctx)
    assert attempt(ctx, & &1.stop_requested_at).id == attempt.id
    {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)

    next = attempt(ctx, &(&1.id != attempt.id))
    next_session = activate(ctx, next.id)
    assert {:ok, %{session_id: ^next_session}} = Task.await(task)
  end

  test "a dispatch that runs out of time posts fixed copy, as does another project's session",
       ctx do
    Chat.subscribe(ctx.project.id)
    {:ok, pid} = Turn.start(ctx.project, "Make a cube", bound: 50, interval: 10)
    assert_receive {Turn, ^pid, {:ended, :refused, nil}}, 5_000
    assert_received {:chat, %{"kind" => "status", "text" => copy}}
    assert copy == "Clay couldn't start a design session. Try again in a moment."

    {:ok, other} = Clay.Projects.create(ctx.scope, "Other", workspace: ctx.tmp_dir)

    attempt = attempt(ctx)
    {:ok, _} = Launcher.stop(attempt.id)
    {:ok, _} = Launcher.reconcile(attempt.id)
    {:ok, _} = Launcher.design(ctx.scope, other)

    {:ok, pid} = Turn.start(ctx.project, "Make a cube", interval: 20)
    assert_receive {Turn, ^pid, {:ended, :refused, nil}}, 5_000

    assert_received {:chat,
                     %{
                       "kind" => "status",
                       "text" => "Another project is using your design session." <> _
                     }}
  end

  describe "the fit-photo job" do
    # The browser staged a photo for a claim on `part`, as the project page records it.
    defp stage_photo(project, part \\ "main", signed_at \\ DateTime.utc_now()) do
      key = "staging/#{project.id}/#{Ecto.UUID.generate()}.png"
      metadata = %{key: key, signed_at: DateTime.to_iso8601(signed_at)}
      entry = %{client_name: "mat.png", client_size: 1_000}
      :ok = PhotoJob.stage(project, metadata, entry, part)
      key
    end

    defp photo_job(project, key, part \\ "main"),
      do: perform_job(PhotoJob, %{project_id: project.id, key: key, part: part})

    defp refusals(project),
      do:
        for(
          %{"kind" => "fit_claim", "opened" => false} = entry <- Chat.history(project),
          do: entry["text"]
        )

    test "writes fit_photo with a five-minute GET and no restore, then waits for the worker's answer",
         ctx do
      {_attempt_id, session_id} = admitted(ctx)
      key = stage_photo(ctx.project)

      assert {:snooze, 30} = photo_job(ctx.project, key)

      assert [
               {"fit_photo",
                %{"key" => ^key, "url" => url, "name" => "mat.png", "part" => "main"}}
             ] =
               commands(session_id)

      assert %URI{scheme: "https", host: "clay-uploads.s3.us-east-1.amazonaws.com", query: query} =
               URI.parse(url)

      assert %{"X-Amz-Expires" => "300"} = URI.decode_query(query)
      assert URI.parse(url).path == "/" <> key
      refute Repo.get!(Clay.Projects.Record, ctx.project.id).storage_lease_token

      # No answer yet: it waits, and writes nothing more.
      assert {:snooze, 30} = photo_job(ctx.project, key)
      assert length(commands(session_id)) == 1

      refused = %{"key" => key, "part" => "main", "reason" => "no_mat"}
      {:ok, 1} = Runner.append(Repo, session_id, 1, "fit_claim_refused", refused)
      assert :ok = photo_job(ctx.project, key)
      assert refusals(ctx.project) == []
    end

    test "looks again in 2 seconds while the session launches, never waiting in a run, then writes fit_photo",
         ctx do
      key = stage_photo(ctx.project)
      assert [%Oban.Job{queue: "photos", args: %{"key" => ^key}}] = all_enqueued(worker: PhotoJob)

      # Admitted, not launched: the run returns at once.
      assert {:snooze, 2} = photo_job(ctx.project, key)
      attempt = attempt(ctx)
      {:ok, _} = Launcher.reconcile(attempt.id)
      assert {:snooze, 2} = photo_job(ctx.project, key)
      assert commands(attempt.session_id) == []

      session_id = activate(ctx, attempt.id)
      assert {:snooze, 30} = photo_job(ctx.project, key)
      assert [{"fit_photo", %{"key" => ^key}}] = commands(session_id)
    end

    test "posts the refusal once the session hasn't started 3 minutes after the upload, launching none",
         ctx do
      key = stage_photo(ctx.project)
      args = %{project_id: ctx.project.id, key: key, part: "main"}
      four_minutes_ago = DateTime.add(DateTime.utc_now(), -4, :minute)

      assert :ok = perform_job(PhotoJob, args, inserted_at: four_minutes_ago)
      assert refusals(ctx.project) == [Dispatch.refusal(:timeout)]
      refute Repo.exists?(from a in Attempt, where: a.user_id == ^ctx.scope.user.id)
    end

    test "looks again when the session ends between the look and the write", ctx do
      {_attempt_id, session_id} = admitted(ctx)
      key = stage_photo(ctx.project)

      # The write finds the session inactive, as it does once one ends after
      # the look: the trigger keeps its command count from moving.
      Repo.query!("""
      CREATE FUNCTION pg_temp.ended() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN RETURN NULL; END
      $$
      """)

      Repo.query!(
        "CREATE TRIGGER dispatch_test_ended BEFORE UPDATE OF worker_command_seq ON sessions FOR EACH ROW EXECUTE FUNCTION pg_temp.ended()"
      )

      assert {:snooze, 2} = photo_job(ctx.project, key)
      assert commands(session_id) == []
      assert refusals(ctx.project) == []

      Repo.query!("DROP TRIGGER dispatch_test_ended ON sessions")
      assert {:snooze, 30} = photo_job(ctx.project, key)
      assert [{"fit_photo", %{"key" => ^key}}] = commands(session_id)
    end

    test "a photo it can't send posts the photo's own copy, not a message's", ctx do
      {_attempt_id, session_id} = admitted(ctx)
      key = stage_photo(ctx.project)

      # Instance-role keys this control doesn't have: the GET can't be signed.
      Application.put_env(:clay, :upload_s3, %{
        bucket: "clay-uploads",
        region: "us-east-1",
        credentials: :instance_role
      })

      assert :ok = photo_job(ctx.project, key)
      assert commands(session_id) == []

      assert refusals(ctx.project) == [
               "Clay couldn't send that photo to the design session. Try again in a moment."
             ]
    end

    test "queues the job and records the upload together, or neither", ctx do
      # The record fails after the job is queued.
      Repo.query!("""
      CREATE FUNCTION pg_temp.refuse_entry() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN RAISE EXCEPTION 'no entries'; END
      $$
      """)

      Repo.query!(
        "CREATE TRIGGER dispatch_test_no_entries BEFORE INSERT ON chat_events FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse_entry()"
      )

      assert_raise Postgrex.Error, ~r/no entries/, fn -> stage_photo(ctx.project) end
      assert all_enqueued(worker: PhotoJob) == []
    end

    @tag spec: "clay.local_service.recovery"
    test "a run control stopped midway is due again at boot once any run of it would have timed out",
         ctx do
      orphan = stage_photo(ctx.project)
      recent = stage_photo(ctx.project)
      live = stage_photo(ctx.project)
      {:ok, other} = Oban.insert(Clay.Storage.PruneWorker.new(%{}))
      now = DateTime.utc_now()
      booted_at = DateTime.add(now, -5, :second)

      executing = fn key, attempted_at ->
        Repo.update_all(
          from(j in Oban.Job, where: fragment("?->>'key'", j.args) == ^key or j.id == ^other.id),
          set: [state: "executing", attempted_at: attempted_at]
        )
      end

      executing.(orphan, DateTime.add(now, -2, :minute))
      executing.(recent, DateTime.add(now, -10, :second))
      # Fetched by this boot's Oban before recovery ran: still going.
      executing.(live, DateTime.add(now, -1, :second))

      recovery = start_supervised!(Clay.RuntimeRecovery.child_spec(booted_at: booted_at))
      monitor = Process.monitor(recovery)
      assert_receive {:DOWN, ^monitor, :process, ^recovery, reason}
      assert reason in [:normal, :noproc]

      jobs =
        Map.new(
          Repo.all(from j in Oban.Job, where: j.worker == "Clay.FitClaims.PhotoJob"),
          &{&1.args["key"], &1}
        )

      assert %{state: "scheduled"} = jobs[orphan]
      assert %{state: "scheduled"} = jobs[recent]
      assert DateTime.compare(jobs[orphan].scheduled_at, now) == :lt
      assert DateTime.diff(jobs[recent].scheduled_at, now, :second) in 49..50
      assert %{state: "executing"} = jobs[live]
      assert %{state: "executing"} = Repo.get!(Oban.Job, other.id)
    end

    test "uses a session with under five minutes of lease rather than stop it", ctx do
      {attempt_id, session_id} = admitted(ctx)
      short = DateTime.utc_now() |> DateTime.add(4, :minute) |> DateTime.truncate(:second)

      Repo.update_all(from(s in Clay.Sessions.Session, where: s.id == ^session_id),
        set: [lease_expires_at: short]
      )

      key = stage_photo(ctx.project)
      assert {:snooze, 30} = photo_job(ctx.project, key)
      assert [{"fit_photo", %{"key" => ^key}}] = commands(session_id)
      refute Repo.get!(Attempt, attempt_id).stop_requested_at
    end

    test "cancels a key never recorded, or recorded by another project, writing and posting nothing",
         ctx do
      {_attempt_id, session_id} = admitted(ctx)
      {_other_scope, other} = Clay.SandboxAPI.paid_project()
      theirs = stage_photo(other)
      unrecorded = "staging/#{ctx.project.id}/#{Ecto.UUID.generate()}.png"
      for_another_part = stage_photo(ctx.project, "lid")

      for key <- [unrecorded, theirs] do
        assert {:cancel, :not_staged} = photo_job(ctx.project, key)
      end

      assert {:cancel, :not_staged} = photo_job(ctx.project, for_another_part, "main")

      assert {:cancel, :not_staged} =
               photo_job(Map.put(ctx.project, :id, Ecto.UUID.generate()), unrecorded)

      assert commands(session_id) == []
      assert refusals(ctx.project) == []
    end

    test "posts the refusal at once when admission is refused, or the upload has expired", ctx do
      Chat.subscribe(ctx.project.id)

      {:ok, other} = Clay.Projects.create(ctx.scope, "Other", workspace: ctx.tmp_dir)

      {:ok, _} = Launcher.design(ctx.scope, other)
      assert :ok = photo_job(ctx.project, stage_photo(ctx.project))

      assert_received {:chat,
                       %{"kind" => "fit_claim", "opened" => false, "part" => "main"} = entry}

      assert entry["text"] =~ "Another project is using your design session"

      old = DateTime.add(DateTime.utc_now(), -8, :day)
      assert :ok = photo_job(ctx.project, stage_photo(ctx.project, "main", old))

      assert [_busy, "That photo expired before Clay could check it. Take it again."] =
               refusals(ctx.project)
    end

    test "posts the refusal when the session ends, or 10 minutes pass, with no answer", ctx do
      {attempt_id, session_id} = admitted(ctx)
      late = stage_photo(ctx.project)
      assert {:snooze, 30} = photo_job(ctx.project, late)

      eleven_minutes_ago = DateTime.add(DateTime.utc_now(), -11, :minute)

      Repo.update_all(
        from(c in "worker_commands", where: c.session_id == type(^session_id, Ecto.UUID)),
        set: [inserted_at: eleven_minutes_ago]
      )

      assert :ok = photo_job(ctx.project, late)
      assert refusals(ctx.project) == ["Clay couldn't check that photo in time. Try again."]

      closed = stage_photo(ctx.project)
      assert {:snooze, 30} = photo_job(ctx.project, closed)
      {:ok, _} = Launcher.stop(attempt_id)
      {:ok, %{state: :stopped}} = Launcher.reconcile(attempt_id)
      assert :ok = photo_job(ctx.project, closed)

      assert List.last(refusals(ctx.project)) ==
               "The design session closed before Clay checked that photo. Try again."
    end
  end
end
