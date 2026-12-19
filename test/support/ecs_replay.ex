defmodule Clay.ECSReplay do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn
  @fixtures Path.expand("../fixtures/sandbox/ecs", __DIR__)

  @impl Plug
  def init(state), do: state

  @impl Plug
  def call(conn, state) do
    {:ok, body, conn} = read_body(conn)

    if signed?(conn, body) do
      action = conn |> get_req_header("x-amz-target") |> hd() |> String.split(".") |> List.last()

      response =
        Agent.get_and_update(state, fn data ->
          data = %{data | calls: [{action, Jason.decode!(body)} | data.calls]}

          case action do
            "DescribeTaskDefinition" ->
              {fixture("task-definition.json"), data}

            "RunTask" ->
              {fixture("run-task.json"), data}

            "ListTasks" ->
              stopped? = Jason.decode!(body)["desiredStatus"] == "STOPPED"
              tasks = if stopped? == data.stopped, do: [task_id()], else: []
              {%{"taskArns" => tasks}, data}

            "DescribeTasks" ->
              {fixture(if(data.stopped, do: "stopped-task.json", else: "run-task.json")), data}

            "StopTask" ->
              {%{"task" => hd(fixture("stopped-task.json")["tasks"])}, %{data | stopped: true}}
          end
        end)

      conn
      |> put_resp_content_type("application/x-amz-json-1.1")
      |> send_resp(200, Jason.encode!(response))
    else
      send_resp(conn, 403, "invalid local signature")
    end
  end

  def fixture(name), do: @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!()
  def task_id, do: fixture("run-task.json")["tasks"] |> hd() |> Map.fetch!("taskArn")

  defp signed?(conn, body) do
    with [authorization] <- get_req_header(conn, "authorization"),
         [_, scope, names, signature] <-
           Regex.run(
             ~r/^AWS4-HMAC-SHA256 Credential=LOCAL_REPLAY\/([^,]+),\s*SignedHeaders=([^,]+),\s*Signature=([0-9a-f]+)$/,
             authorization
           ),
         [date, "us-east-1", "ecs", "aws4_request"] <- String.split(scope, "/"),
         [timestamp] <- get_req_header(conn, "x-amz-date"),
         ["local-session-token"] <- get_req_header(conn, "x-amz-security-token") do
      canonical_headers =
        names
        |> String.split(";")
        |> Enum.map_join(fn name ->
          name <>
            ":" <> (conn |> get_req_header(name) |> Enum.map_join(",", &String.trim/1)) <> "\n"
        end)

      canonical = "POST\n/\n\n" <> canonical_headers <> "\n" <> names <> "\n" <> digest(body)
      string = "AWS4-HMAC-SHA256\n" <> timestamp <> "\n" <> scope <> "\n" <> digest(canonical)

      key =
        "AWS4local-replay-secret"
        |> hmac(date)
        |> hmac("us-east-1")
        |> hmac("ecs")
        |> hmac("aws4_request")

      Base.encode16(hmac(key, string), case: :lower) == signature
    else
      _ -> false
    end
  end

  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
  defp digest(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
end
