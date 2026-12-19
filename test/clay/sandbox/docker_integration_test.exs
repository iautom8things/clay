defmodule Clay.Sandbox.DockerIntegrationTest do
  # shared: application config sandbox, session_signing_key is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  @moduletag :integration
  alias Clay.Sandbox.Launcher
  @moduletag skip: System.get_env("CLAY_DOCKER_TEST") != "true"

  test "both worker images boot their release with cleared workload capabilities" do
    {endpoint, 0} =
      System.cmd("docker", ["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"])

    socket = endpoint |> String.trim() |> String.replace_prefix("unix://", "")
    old = Application.get_env(:clay, :sandbox)
    key = Application.get_env(:clay, :session_signing_key)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    on_exit(fn ->
      if old,
        do: Application.put_env(:clay, :sandbox, old),
        else: Application.delete_env(:clay, :sandbox)

      if key,
        do: Application.put_env(:clay, :session_signing_key, key),
        else: Application.delete_env(:clay, :session_signing_key)
    end)

    command = [
      "env",
      "ERL_FLAGS=+JMsingle true +S 2:2",
      "python3",
      "-c",
      """
      import os
      assert os.getuid() == os.getgid() == 10001
      assert os.stat('/work').st_uid == os.stat('/work').st_gid == 10001
      def status(pid):
          with open('/proc/' + pid + '/status') as source:
              return dict(line.split(':', 1) for line in source if ':' in line)
      worker = status('self')
      for key in ['CapInh', 'CapPrm', 'CapEff', 'CapBnd', 'CapAmb']:
          assert int(worker[key], 16) == 0, key
      assert int(worker['NoNewPrivs']) == 1
      watchdog = status('1')
      for key in ['CapPrm', 'CapEff', 'CapBnd']:
          assert int(watchdog[key], 16) == 0x1e2, key
      print('worker capabilities verified', flush=True)
      os.execv('/opt/clay/release/bin/clay', ['clay', 'eval',
        '{:ok, _} = Application.ensure_all_started(:clay); '
        'unless Process.whereis(Clay.AgentSup), do: raise("worker missing"); '
        'if Process.whereis(Clay.Repo), do: raise("worker started Repo"); '
        'IO.puts("worker release booted")'])
      """
    ]

    supervisor = start_supervised!(Task.Supervisor)

    for kind <- [:design, :export] do
      {image, 0} =
        System.cmd("docker", [
          "image",
          "inspect",
          "clay-worker-#{kind}:local",
          "--format",
          "{{index .RepoDigests 0}}"
        ])

      image = String.trim(image)
      [_, digest] = String.split(image, "@")
      profile = %{image: image, image_digest: digest, command: command}

      Application.put_env(:clay, :sandbox, %{
        adapter: :docker,
        endpoint: "http://localhost",
        unix_socket: socket,
        profiles: %{design: profile, export: profile}
      })

      {scope, project} = Clay.SandboxAPI.paid_project()
      {:ok, attempt} = apply(Launcher, kind, [scope, project])
      name = "clay-" <> attempt.id
      on_exit(fn -> System.cmd("docker", ["rm", "-f", name], stderr_to_stdout: true) end)
      assert {:ok, _} = Launcher.reconcile(attempt.id)

      wait =
        Task.Supervisor.async_nolink(supervisor, fn -> System.cmd("docker", ["wait", name]) end)

      assert {exit_code, 0} = Task.await(wait, to_timeout(second: 30))
      {logs, 0} = System.cmd("docker", ["logs", name], stderr_to_stdout: true)
      assert String.trim(exit_code) == "0", logs
      assert logs =~ "worker capabilities verified"
      assert logs =~ "worker release booted"
      assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)
      assert {:ok, :settled} = Launcher.settle_compute(attempt.id)
    end
  end

  test "real Docker Engine retains one task across a lost start reply and repeated stops" do
    {image, 0} =
      System.cmd("docker", [
        "image",
        "inspect",
        "alpine:3.22",
        "--format",
        "{{index .RepoDigests 0}}"
      ])

    image = String.trim(image)
    [_, digest] = String.split(image, "@")

    {endpoint, 0} =
      System.cmd("docker", ["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"])

    socket = endpoint |> String.trim() |> String.replace_prefix("unix://", "")
    state = start_supervised!({Agent, fn -> %{socket: socket, lost_reply: true, calls: []} end})

    server =
      start_supervised!({Bandit, plug: {Clay.DockerProxy, state}, port: 0, ip: {127, 0, 0, 1}})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    profile = %{image: image, image_digest: digest, command: ["sleep", "3600"]}

    config = %{
      adapter: :docker,
      endpoint: "http://127.0.0.1:#{port}",
      profiles: %{design: profile, export: profile}
    }

    old = Application.get_env(:clay, :sandbox)
    key = Application.get_env(:clay, :session_signing_key)
    Application.put_env(:clay, :sandbox, config)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    on_exit(fn ->
      if old,
        do: Application.put_env(:clay, :sandbox, old),
        else: Application.delete_env(:clay, :sandbox)

      if key,
        do: Application.put_env(:clay, :session_signing_key, key),
        else: Application.delete_env(:clay, :session_signing_key)
    end)

    {scope, project} = Clay.SandboxAPI.paid_project()
    {:ok, attempt} = Launcher.design(scope, project)

    on_exit(fn ->
      System.cmd("docker", ["rm", "-f", "clay-" <> attempt.id], stderr_to_stdout: true)
    end)

    assert {:error, :docker_start} = Launcher.reconcile(attempt.id)
    assert :ok = Launcher.recover()
    supervisor = start_supervised!(Task.Supervisor)
    recovery = Task.Supervisor.async_nolink(supervisor, fn -> Launcher.reconcile(attempt.id) end)
    assert {:ok, running} = Task.await(recovery)
    assert running.state == :running
    assert [task_id] = running.task_ids

    {ids, 0} =
      System.cmd("docker", [
        "ps",
        "-aq",
        "--no-trunc",
        "--filter",
        "label=clay:attempt-id=" <> attempt.id
      ])

    assert String.split(ids, "\n", trim: true) == [task_id]
    Launcher.stop(attempt.id)
    Launcher.stop(attempt.id)
    assert {:ok, stopped} = Launcher.reconcile(attempt.id)
    assert stopped.state == :stopped
    assert {:ok, ^stopped} = Launcher.reconcile(attempt.id)
    assert Repo.aggregate("sandbox_terminals", :count) == 1
    assert {:ok, :settled} = Launcher.settle_compute(attempt.id)
    {status, 0} = System.cmd("docker", ["inspect", "--format", "{{.State.Status}}", task_id])
    assert String.trim(status) == "exited"

    assert Agent.get(
             state,
             &Enum.count(&1.calls, fn path -> String.starts_with?(path, "/containers/create") end)
           ) == 1
  end
end
