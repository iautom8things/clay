defmodule Clay.SandboxAPI do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn

  @impl Plug
  def init(state), do: state

  @impl Plug
  def call(conn, state) do
    {:ok, body, conn} = read_body(conn)
    input = if body == "", do: %{}, else: Jason.decode!(body)
    action = List.first(get_req_header(conn, "x-amz-target"))
    action = if action, do: action |> String.split(".") |> List.last(), else: conn.request_path

    if String.ends_with?(action, "/start") do
      if owner = Agent.get(state, &Map.get(&1, :start_gate)) do
        send(owner, {:dispatch_waiting, self()})
        receive do: (:continue -> :ok)
      end
    end

    # Who signed each call, as {action, SigV4 authorization, session token}.
    signature =
      {action, List.first(get_req_header(conn, "authorization")),
       List.first(get_req_header(conn, "x-amz-security-token"))}

    {status, output} =
      Agent.get_and_update(state, fn data ->
        data =
          data
          |> Map.update!(:calls, &[{action, input} | &1])
          |> Map.update(:signed, [signature], &[signature | &1])

        respond(conn, action, input, data)
      end)

    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(output))
  end

  defp respond(_conn, "DescribeTaskDefinition", _input, data),
    do: {{200, %{"taskDefinition" => data.definition}}, data}

  defp respond(_conn, "RunTask", input, data) do
    id = "arn:aws:ecs:us-east-1:000000000000:task/local/" <> input["clientToken"]

    task = %{
      "taskArn" => id,
      "clusterArn" => input["cluster"],
      "startedBy" => input["startedBy"],
      "lastStatus" => "RUNNING",
      "createdAt" => System.system_time(:second)
    }

    data = put_in(data, [:tasks, id], Map.get(data.tasks, id, task))

    result =
      if data.lost_reply, do: {503, %{}}, else: {200, %{"tasks" => [task], "failures" => []}}

    {result, %{data | lost_reply: false}}
  end

  defp respond(_conn, "ListTasks", input, data) do
    ids =
      if data.hidden,
        do: [],
        else:
          data.tasks
          |> Map.values()
          |> Enum.filter(fn task ->
            if input["desiredStatus"] == "STOPPED",
              do: task["lastStatus"] == "STOPPED",
              else: task["startedBy"] == input["startedBy"] and task["lastStatus"] != "STOPPED"
          end)
          |> Enum.map(& &1["taskArn"])

    {{200, data.list_response || %{"taskArns" => ids}}, data}
  end

  defp respond(_conn, "DescribeTasks", input, data) do
    tasks = Enum.map(input["tasks"], &data.tasks[&1]) |> Enum.reject(&is_nil/1)
    response = data.describe_response || %{"tasks" => tasks, "failures" => []}
    {{200, response}, data}
  end

  defp respond(_conn, "StopTask", input, data) do
    id = input["task"]

    if data.stop_error do
      {{503, %{}}, data}
    else
      task = Map.fetch!(data.tasks, id)

      task =
        if data.delayed_stop,
          do: task,
          else:
            Map.merge(task, %{
              "lastStatus" => "STOPPED",
              "stoppedAt" => System.system_time(:second)
            })

      {{200, %{"task" => task}}, put_in(data, [:tasks, id], task)}
    end
  end

  defp respond(conn, "/containers/create", input, data) do
    name = URI.decode_query(conn.query_string)["name"]

    case data.tasks[name] do
      nil ->
        task = %{
          "Id" => name,
          "Created" => DateTime.to_iso8601(DateTime.utc_now()),
          "State" => %{"Status" => "created"},
          "Config" => input
        }

        {{201, %{"Id" => name}}, put_in(data, [:tasks, name], task)}

      _ ->
        {{409, %{}}, data}
    end
  end

  defp respond(_conn, "/containers/" <> suffix, _input, data) do
    [id, operation] = String.split(suffix, "/")
    task = data.tasks[id]

    case operation do
      "start" ->
        task = put_in(task, ["State", "Status"], "running")
        result = if data.lost_reply, do: {503, %{}}, else: {204, %{}}
        {result, %{put_in(data, [:tasks, id], task) | lost_reply: false}}

      "stop" ->
        if data.stop_error do
          {{503, %{}}, data}
        else
          task =
            if data.delayed_stop,
              do: task,
              else:
                Map.put(task, "State", %{
                  "Status" => "exited",
                  "FinishedAt" => DateTime.to_iso8601(DateTime.utc_now())
                })

          {{204, %{}}, put_in(data, [:tasks, id], task)}
        end

      "json" ->
        if task && not data.hidden, do: {{200, task}, data}, else: {{404, %{}}, data}
    end
  end

  def start(adapter \\ :docker) do
    digest = "sha256:" <> String.duplicate("a", 64)
    image = "clay-test@" <> digest

    definition = %{
      "taskDefinitionArn" => "arn:aws:ecs:us-east-1:000000000000:task-definition/clay:1",
      "networkMode" => "awsvpc",
      "requiresCompatibilities" => ["FARGATE"],
      "containerDefinitions" => [%{"name" => "worker", "image" => image}]
    }

    state =
      ExUnit.Callbacks.start_supervised!(
        {Agent,
         fn ->
           %{
             tasks: %{},
             calls: [],
             signed: [],
             definition: definition,
             lost_reply: false,
             hidden: false,
             stop_error: false,
             delayed_stop: false,
             list_response: nil,
             describe_response: nil
           }
         end}
      )

    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {__MODULE__, state}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    profile = %{
      image: image,
      image_digest: digest,
      task_definition: definition["taskDefinitionArn"],
      container: "worker"
    }

    config = %{
      adapter: adapter,
      endpoint: "http://127.0.0.1:#{port}",
      cluster: "arn:aws:ecs:us-east-1:000000000000:cluster/local",
      subnets: ["local"],
      security_groups: ["local"],
      profiles: %{design: profile, export: profile}
    }

    {state, config}
  end

  def paid_project(credits \\ 750, opts \\ []) do
    user = Clay.AccountsFixtures.user_fixture()
    now = DateTime.utc_now()

    {:ok, account} =
      Clay.Usage.configure_account(
        user.tenant_id,
        :pro,
        DateTime.add(now, -60),
        DateTime.shift(now, month: 1)
      )

    {:ok, _} =
      Clay.Usage.grant(
        user.tenant_id,
        :allowance,
        credits,
        "launcher",
        account.period_start,
        account.period_end
      )

    scope = Clay.Accounts.Scope.for_user(user)
    workspace = Path.join(System.tmp_dir!(), "clay-launcher-" <> user.id)
    register_cleanup = Keyword.get(opts, :on_exit, &ExUnit.Callbacks.on_exit/1)
    register_cleanup.(fn -> Clay.TestTasks.settle_and_rm_rf!(workspace) end)
    {:ok, project} = Clay.Projects.create(scope, "Launcher", workspace: workspace)
    {scope, project}
  end
end
