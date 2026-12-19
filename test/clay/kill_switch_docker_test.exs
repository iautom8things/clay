defmodule Clay.KillSwitchDockerTest do
  # shared: application config sandbox, session_signing_key is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  @moduletag :integration
  alias Clay.Accounts.Scope
  alias Clay.Sandbox.Launcher
  @moduletag skip: System.get_env("CLAY_DOCKER_TEST") != "true"

  test "one admin action exits real design and export containers within 60 seconds" do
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
    profile = %{image: image, image_digest: digest, command: ["sleep", "3600"]}

    previous =
      for key <- [:sandbox, :session_signing_key],
          into: %{},
          do: {key, Application.fetch_env(:clay, key)}

    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    Application.put_env(:clay, :sandbox, %{
      adapter: :docker,
      endpoint: "http://localhost",
      unix_socket: socket,
      profiles: %{design: profile, export: profile}
    })

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    {:ok, admin} = Clay.Accounts.set_user_role(Clay.AccountsFixtures.user_fixture(), :admin)

    attempts =
      for kind <- [:design, :export] do
        {scope, project} = Clay.SandboxAPI.paid_project()
        {:ok, attempt} = apply(Launcher, kind, [scope, project])
        name = "clay-" <> attempt.id
        on_exit(fn -> System.cmd("docker", ["rm", "-f", name], stderr_to_stdout: true) end)
        assert {:ok, running} = Launcher.reconcile(attempt.id)
        assert running.state == :running
        {:ok, bootstrap} = Clay.Sandbox.Bootstrap.decrypt(attempt.bootstrap_ciphertext)
        {:ok, %{capability: token}} = Launcher.exchange(bootstrap, "127.0.0.1")
        {running, token}
      end

    started = System.monotonic_time(:millisecond)
    assert {:ok, %{pending_attempts: []}} = Clay.KillSwitch.activate(Scope.for_user(admin))

    for {attempt, token} <- attempts do
      [id] = attempt.task_ids
      {status, 0} = System.cmd("docker", ["inspect", "--format", "{{.State.Status}}", id])
      assert String.trim(status) == "exited"
      assert {:error, :inactive_session} = Clay.Sessions.verify(token, "127.0.0.1")
      assert {:error, :inactive_session} = Clay.Runner.session_state(Repo, attempt.session_id)
    end

    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed < to_timeout(second: 60)
    IO.puts("KILL SWITCH DOCKER VERIFIED elapsed_ms=#{elapsed}")
  end
end
