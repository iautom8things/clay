defmodule Clay.Sandbox.ECSReplayTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Sandbox.ECS

  test "signed ECS requests replay recorded Fargate provisioning and terminal responses" do
    state = start_supervised!({Agent, fn -> %{calls: [], stopped: false} end})

    server =
      start_supervised!({Bandit, plug: {Clay.ECSReplay, state}, port: 0, ip: {127, 0, 0, 1}})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    [task] = Clay.ECSReplay.fixture("run-task.json")["tasks"]
    definition = Clay.ECSReplay.fixture("task-definition.json")["taskDefinition"]
    [container] = definition["containerDefinitions"]

    config = %{
      endpoint: "http://127.0.0.1:#{port}",
      cluster: task["clusterArn"],
      subnets: ["subnet-0123456789abcdef0"],
      security_groups: ["sg-0123456789abcdef0"],
      signing: [
        service: :ecs,
        region: "us-east-1",
        credentials: [
          access_key_id: "LOCAL_REPLAY",
          secret_access_key: "local-replay-secret",
          token: "local-session-token"
        ]
      ]
    }

    profile = %{
      image: container["image"],
      task_definition: definition["taskDefinitionArn"],
      container: "worker"
    }

    identity = %{
      id: task["startedBy"],
      session_id: "26669077-b74b-4ae9-af73-e46d6824eaf7",
      lease_expires_at: ~U[2026-10-06 06:00:00Z]
    }

    assert {:ok, request} = ECS.prepare(config, profile, identity)
    assert {:ok, [started]} = ECS.start(config, request, "local-bootstrap-token")
    assert started.status == "PROVISIONING"
    assert started.id != "arn:aws:ecs:us-east-1:000000000000:task/replay/" <> identity.id
    assert started.created_at == 1_708_877_946_123_000
    assert {:ok, [^started]} = ECS.observe(config, request, [started.id])
    assert :ok = ECS.stop(config, request, started.id)
    assert {:error, :uncertain_stop} = ECS.stop(config, request, "another-task")

    assert {:ok, [stopped]} = ECS.observe(config, request, [started.id])
    assert stopped.status == "STOPPED"
    assert stopped.id == started.id
    assert stopped.stopped_at == 1_708_878_007_234_000

    calls = Agent.get(state, & &1.calls)
    [{"RunTask", run}] = Enum.filter(calls, &(elem(&1, 0) == "RunTask"))
    assert run["clientToken"] == identity.id
    assert run["startedBy"] == identity.id
    assert run["taskDefinition"] == definition["taskDefinitionArn"]
    assert run["networkConfiguration"]["awsvpcConfiguration"]["assignPublicIp"] == "DISABLED"

    for {"ListTasks", body} <- calls, body["startedBy"] do
      refute Map.has_key?(body, "desiredStatus")
    end

    assert {:error, {:ecs_response, 403}} =
             ECS.start(%{config | signing: nil}, request, "local-bootstrap-token")
  end

  test "the published multi-container definition is rejected as unsuitable for Clay" do
    definition = Clay.ECSReplay.fixture("task-definition.example.json")["taskDefinition"]
    assert length(definition["containerDefinitions"]) == 2
    {state, config} = Clay.SandboxAPI.start(:ecs)
    Agent.update(state, &%{&1 | definition: definition})
    profile = %{config.profiles.design | task_definition: definition["taskDefinitionArn"]}

    identity = %{
      id: Ecto.UUID.generate(),
      session_id: Ecto.UUID.generate(),
      lease_expires_at: DateTime.utc_now()
    }

    assert {:error, :invalid_task_definition} = ECS.prepare(config, profile, identity)
  end
end
