# The worker role in a VM of its own, since Clay.Hosted.role/0 is global. It
# starts from the task environment the launcher gave it (CLAY_ROLE,
# CLAY_GATEWAY_URL, CLAY_GATEWAY_CA_PEM, CLAY_BOOTSTRAP_TOKEN); the test adds a
# work directory and a stand-in codex. It runs until its driver exits, or
# until its stdin closes: the test VM that holds it is gone.
Logger.configure(level: :warning)

spawn(fn ->
  IO.read(:eof)
  System.halt(1)
end)

Application.put_env(:clay, :codex, System.fetch_env!("CLAY_FAKE_CODEX"))
driver = Application.fetch_env!(:clay, Clay.Runner.Driver)
work = System.fetch_env!("CLAY_WORK")
Application.put_env(:clay, Clay.Runner.Driver, Keyword.put(driver, :work, work))

{:ok, _} = Application.ensure_all_started(:clay)
supervisor = Process.whereis(Clay.Supervisor)
ref = Process.monitor(supervisor)
IO.puts("DURABLE " <> Jason.encode!(%{pid: System.pid(), role: Clay.Hosted.role()}))

receive do
  {:DOWN, ^ref, :process, ^supervisor, reason} ->
    IO.puts("DURABLE " <> Jason.encode!(%{stopped: inspect(reason)}))
end
