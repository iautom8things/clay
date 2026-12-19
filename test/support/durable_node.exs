# This fixture runs in a separate VM so SIGKILL cannot affect the test runner.
mode = System.fetch_env!("CLAY_DURABLE_MODE")
workspace = System.fetch_env!("CLAY_WORKSPACE")
Application.put_env(:clay, :screen_chat, false)
Application.put_env(:clay, :local_owner, true)
Application.put_env(:clay, :claude, Path.join(workspace, "fake-agent"))
Application.put_env(:clay, :openscad, Path.join(workspace, "fake-openscad"))
Application.put_env(:clay, :bambu_cli, nil)
Application.put_env(:clay, :settings_file, Path.join(workspace, "settings.json"))

Application.put_env(
  :clay,
  ClayWeb.Endpoint,
  Keyword.put(Application.fetch_env!(:clay, ClayWeb.Endpoint), :server, false)
)

Application.put_env(
  :clay,
  Oban,
  Keyword.put(Application.fetch_env!(:clay, Oban), :testing, :disabled)
)

Application.put_env(
  :clay,
  Clay.Repo,
  Keyword.merge(Application.fetch_env!(:clay, Clay.Repo),
    queue_target: to_timeout(minute: 1),
    timeout: to_timeout(minute: 2),
    pool_size: 2,
    pool: DBConnection.ConnectionPool
  )
)

Mix.Task.run("ecto.create", ["--quiet", "--no-compile"])
Mix.Task.run("ecto.migrate", ["--quiet", "--no-compile"])
{:ok, _} = Application.ensure_all_started(:clay)
:ok = Clay.RuntimeRecovery.await()
Logger.configure(level: :warning)

alias Clay.{Agent, Chat, Export, Jobs, Projects, Scene}

if mode == "seed" do
  {:ok, project} = Projects.create("Crash acceptance #{Ecto.UUID.generate()}")
  File.write!(Path.join(project.dir, "part.scad"), "cube(10);\n")

  Scene.save(project, %Scene{
    objects: [
      Clay.Scene.Object.from_map(%{
        "id" => "part",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "part.scad"}
      })
    ]
  })

  Chat.subscribe(project.id)
  job_id = Export.start(project)

  receive do
    {:job, %{id: ^job_id, stage: "rendering parts", fraction: fraction}} when fraction == 0.0 ->
      :ok
  after
    to_timeout(second: 30) -> raise "Export did not start"
  end

  :erlang.trace_pattern({Chat, :persist_draft, 2}, true, [:local])
  :erlang.trace(:new_processes, true, [:call])
  :ok = Agent.send_message(project.id, "Acknowledged request before crash")

  receive do
    {:chat_draft, "Partial answer before crash"} -> :ok
    {:chat_delta, "Partial answer before crash"} -> :ok
  after
    to_timeout(second: 30) -> raise "Missing partial answer"
  end

  receive do
    {:trace, agent, :call, {Chat, :persist_draft, [_, "Partial answer before crash"]}} ->
      # The trace marks entry; a call waits for the timer's database commit.
      :running = GenServer.call(agent, :status)
      "Partial answer before crash" = Chat.draft(project)
  after
    to_timeout(second: 30) -> raise "Stream persistence timer did not flush"
  end

  :erlang.trace(:all, false, [:call])
  :erlang.trace_pattern({Chat, :persist_draft, 2}, false, [:local])

  IO.puts(
    "DURABLE " <> Jason.encode!(%{pid: System.pid(), project_id: project.id, job_id: job_id})
  )

  receive do
    :never -> :ok
  end
else
  project = Projects.get!(System.fetch_env!("CLAY_DURABLE_PROJECT"))

  IO.puts(
    "DURABLE " <>
      Jason.encode!(%{
        pid: System.pid(),
        jobs: Jobs.list(project.id),
        chat: Chat.conversation(project),
        draft: Chat.draft(project),
        status: Agent.status(project.id)
      })
  )

  Chat.clear(project)
  import Ecto.Query
  Clay.Repo.delete_all(from j in Clay.Jobs.Record, where: j.project_id == ^project.id)
  Clay.Repo.delete_all(from l in Clay.Chat.Log, where: l.project_id == ^project.id)

  Clay.Repo.delete_all(
    from o in Oban.Job,
      where: fragment("?->>'id'", o.args) == ^System.fetch_env!("CLAY_DURABLE_JOB")
  )

  Clay.Repo.delete_all(from p in Clay.Projects.Record, where: p.id == ^project.id)
end
