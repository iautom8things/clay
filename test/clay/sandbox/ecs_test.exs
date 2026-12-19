defmodule Clay.Sandbox.ECSTest do
  # shared: application config sandbox, session_signing_key is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  @moduletag :integration
  alias Clay.Sandbox.{Attempt, ECS, Launcher}

  setup do
    {state, config} = Clay.SandboxAPI.start(:ecs)
    original = Application.get_env(:clay, :sandbox)
    key = Application.get_env(:clay, :session_signing_key)
    Application.put_env(:clay, :sandbox, config)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    on_exit(fn ->
      if original,
        do: Application.put_env(:clay, :sandbox, original),
        else: Application.delete_env(:clay, :sandbox)

      if key,
        do: Application.put_env(:clay, :session_signing_key, key),
        else: Application.delete_env(:clay, :session_signing_key)
    end)

    {scope, project} = Clay.SandboxAPI.paid_project()
    %{state: state, config: config, scope: scope, project: project}
  end

  test "ECS lost reply retries exactly the same admitted token and request", ctx do
    Agent.update(ctx.state, &%{&1 | lost_reply: true, hidden: true})
    {:ok, attempt} = Launcher.speculative(ctx.scope, ctx.project)
    assert {:error, {:ecs_response, 503}} = Launcher.reconcile(attempt.id)
    assert Repo.get!(Attempt, attempt.id).state == :launch_unknown
    assert {:ok, %{state: :running}} = Launcher.reconcile(attempt.id)
    requests = Agent.get(ctx.state, fn data -> for {"RunTask", body} <- data.calls, do: body end)
    assert [first, second] = requests
    assert first == second
    assert first["clientToken"] == attempt.id
    assert first["startedBy"] == attempt.id
    assert map_size(Agent.get(ctx.state, & &1.tasks)) == 1
    assert Enum.any?(first["tags"], &(&1 == %{"key" => "clay:managed", "value" => "true"}))

    assert Enum.any?(
             first["tags"],
             &(&1 == %{
                 "key" => "clay:expires-at",
                 "value" => Integer.to_string(DateTime.to_unix(attempt.lease_expires_at))
               })
           )

    [container] = first["overrides"]["containerOverrides"]
    assert Enum.any?(container["environment"], &(&1["name"] == "CLAY_BOOTSTRAP_TOKEN"))
    refute Map.has_key?(first["overrides"], "taskRoleArn")
  end

  test "restart discovery adopts task by startedBy without a second RunTask", ctx do
    Agent.update(ctx.state, &%{&1 | lost_reply: true})
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    assert {:error, {:ecs_response, 503}} = Launcher.reconcile(attempt.id)
    supervisor = start_supervised!(Task.Supervisor)
    task = Task.Supervisor.async_nolink(supervisor, fn -> Launcher.reconcile(attempt.id) end)
    assert {:ok, running} = Task.await(task)
    assert length(running.task_ids) == 1
    assert call_count(ctx.state, "RunTask") == 1
    Launcher.stop(attempt.id)
    Launcher.stop(attempt.id)
    assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)
    assert Repo.aggregate("sandbox_terminals", :count) == 1
  end

  test "empty, malformed and partial listings cannot fabricate terminal success", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, running} = Launcher.reconcile(attempt.id)

    for response <- [
          %{},
          %{"tasks" => nil, "failures" => []},
          %{"tasks" => [nil], "failures" => []},
          %{"tasks" => [], "failures" => []},
          %{"tasks" => [], "failures" => [%{"reason" => "MISSING"}]}
        ] do
      Agent.update(ctx.state, &%{&1 | describe_response: response})
      assert {:error, :invalid_observation} = Launcher.reconcile(attempt.id)
      assert Repo.get!(Attempt, attempt.id).terminal_at == nil
    end

    Agent.update(ctx.state, &%{&1 | describe_response: nil, list_response: %{}})
    assert {:error, :invalid_listing} = Launcher.reconcile(attempt.id)
    assert Repo.get!(Attempt, attempt.id).task_ids == running.task_ids
  end

  test "a task listed under a different attempt cannot replace a known task", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, running} = Launcher.reconcile(attempt.id)
    [id] = running.task_ids
    Agent.update(ctx.state, &put_in(&1, [:tasks, id, "startedBy"], Ecto.UUID.generate()))

    assert {:error, :missing_known_task} = Launcher.reconcile(attempt.id)
    assert Repo.get!(Attempt, attempt.id).terminal_at == nil
    assert Repo.get!(Attempt, attempt.id).task_ids == [id]
  end

  test "a successful HTTP reply without exactly one launched task remains uncertain", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)

    for response <- [
          %{},
          %{"tasks" => [], "failures" => []},
          %{"tasks" => [], "failures" => [%{"reason" => "CAPACITY"}]}
        ] do
      server =
        start_supervised!({Bandit, plug: {__MODULE__, response}, port: 0, ip: {127, 0, 0, 1}},
          id: make_ref()
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      config = %{ctx.config | endpoint: "http://127.0.0.1:#{port}"}
      assert {:error, :uncertain_launch} = ECS.start(config, attempt.request, "bootstrap")
    end
  end

  def init(response), do: response

  def call(conn, response) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(response))
  end

  test "pagination cycles fail within a bounded number of ECS requests", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    Agent.update(ctx.state, &%{&1 | list_response: %{"taskArns" => [], "nextToken" => "repeat"}})
    assert {:error, :pagination_cycle} = Launcher.reconcile(attempt.id)
    assert call_count(ctx.state, "ListTasks") == 2
    assert call_count(ctx.state, "RunTask") == 0
  end

  test "role-bearing, unpinned and mismatched definitions reject before admission", ctx do
    definition = Agent.get(ctx.state, & &1.definition)

    for invalid <- [
          Map.put(definition, "taskRoleArn", "arn:aws:iam::000000000000:role/no"),
          Map.put(definition, "containerDefinitions", [
            %{"name" => "worker", "image" => "clay:latest"}
          ]),
          nil
        ] do
      Agent.update(ctx.state, &%{&1 | definition: invalid})
      assert {:error, :invalid_task_definition} = Launcher.export(ctx.scope, ctx.project)
      assert Repo.aggregate(Attempt, :count) == 0
    end

    identity = %{
      id: Ecto.UUID.generate(),
      session_id: Ecto.UUID.generate(),
      lease_expires_at: DateTime.add(DateTime.utc_now(), 3600)
    }

    profile = %{ctx.config.profiles.design | task_definition: "clay:latest"}
    assert {:error, :invalid_task_definition} = ECS.prepare(ctx.config, profile, identity)
  end

  test "a reaper stop terminalizes from ECS evidence even when StopTask fails", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    Launcher.stop(attempt.id)

    Agent.update(ctx.state, fn data ->
      %{
        data
        | stop_error: true,
          tasks:
            Map.new(data.tasks, fn {id, task} -> {id, Map.put(task, "lastStatus", "STOPPED")} end)
      }
    end)

    assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)
    assert Repo.aggregate("sandbox_terminals", :count) == 1
  end

  @tag :tmp_dir
  test "both adapters give the task the gateway and its CA; ECS overrides stay under 8 KiB",
       ctx do
    # An RSA 4096 CA is the largest the gateway would chain to.
    ca = Path.join(ctx.tmp_dir, "ca.pem")

    {_, 0} =
      System.cmd(
        "openssl",
        ~w(req -x509 -nodes -newkey rsa:4096 -days 1 -subj /CN=gateway-ca -keyout) ++
          [Path.join(ctx.tmp_dir, "ca.key"), "-out", ca],
        stderr_to_stdout: true
      )

    pem = File.read!(ca)
    gateway = %{gateway_url: "https://10.0.1.5:444", gateway_ca_pem: pem}

    for adapter <- [:ecs, :docker] do
      config =
        %{ctx.config | adapter: adapter}
        |> update_in([:profiles, :design], &Map.merge(&1, gateway))

      Application.put_env(:clay, :sandbox, config)
      {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
      {:ok, _} = Launcher.reconcile(attempt.id)

      environment =
        case adapter do
          :ecs ->
            [body] = for {"RunTask", body} <- Agent.get(ctx.state, & &1.calls), do: body
            assert byte_size(Jason.encode!(body["overrides"])) < 8_192
            [container] = body["overrides"]["containerOverrides"]
            Map.new(container["environment"], &{&1["name"], &1["value"]})

          :docker ->
            [body] =
              for {"/containers/create", body} <- Agent.get(ctx.state, & &1.calls), do: body

            Map.new(body["Env"], &(&1 |> String.split("=", parts: 2) |> List.to_tuple()))
        end

      assert environment["CLAY_GATEWAY_URL"] == "https://10.0.1.5:444"
      assert environment["CLAY_GATEWAY_CA_PEM"] == pem
      assert environment["CLAY_BOOTSTRAP_TOKEN"]
      {:ok, _} = Launcher.stop(attempt.id)
      {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)
    end
  end

  defp call_count(state, action),
    do: Agent.get(state, &Enum.count(&1.calls, fn {name, _} -> name == action end))
end
