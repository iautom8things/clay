defmodule ClayWeb.MCPController do
  @moduledoc """
  MCP over streamable HTTP (`Clay.MCP.Server`). Ordinary requests get a plain
  JSON response. A `tools/call` whose client accepts `text/event-stream` and
  passes `_meta.progressToken` streams `notifications/progress` SSE events
  while the tool runs (from `Clay.MCP.Progress` and a periodic heartbeat)
  before sending the final JSON-RPC response, so long exports and plugins stay
  active across MCP idle timeouts. A batch, which older clients send, gets one
  reply per request in it.
  """

  use ClayWeb, :controller

  alias Clay.MCP.{Progress, Server, Tools}

  @default_heartbeat_ms to_timeout(second: 25)

  def handle(conn, _params) do
    slug = conn.path_params["slug"]
    actor = conn.assigns.mcp_actor
    call = fn name, args -> Tools.call(name, args, slug, actor) end

    case conn.body_params do
      %{"_json" => batch} when is_list(batch) ->
        replies = batch |> Enum.map(&Server.rpc(&1, :control, call)) |> Enum.reject(&is_nil/1)
        if replies == [], do: send_resp(conn, 202, ""), else: json(conn, replies)

      message ->
        dispatch(conn, message, call)
    end
  end

  def not_allowed(conn, _params), do: send_resp(conn, 405, "")

  @doc false
  def dispatch(conn, message, call) do
    case sse_progress_token(conn, message) do
      {:ok, token} ->
        stream_tool_call(conn, message, call, token)

      :none ->
        case Server.rpc(message, :control, call) do
          nil -> send_resp(conn, 202, "")
          reply -> json(conn, reply)
        end
    end
  end

  defp sse_progress_token(conn, %{"id" => _id, "method" => "tools/call", "params" => params})
       when is_map(params) do
    token = get_in(params, ["_meta", "progressToken"])

    if (is_binary(token) or is_integer(token)) and accepts_sse?(conn),
      do: {:ok, token},
      else: :none
  end

  defp sse_progress_token(_conn, _message), do: :none

  defp accepts_sse?(conn) do
    conn
    |> get_req_header("accept")
    |> Enum.any?(fn value ->
      value |> String.downcase() |> String.contains?("text/event-stream")
    end)
  end

  defp stream_tool_call(conn, message, call, token) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)

    caller = self()
    ref = make_ref()

    on_progress = fn stage, fraction ->
      send(caller, {:mcp_progress, ref, stage, fraction})
      :ok
    end

    task =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        Progress.with_progress(on_progress, fn ->
          Server.rpc(message, :control, call)
        end)
      end)

    heartbeat_ms =
      Application.get_env(:clay, :mcp_progress_heartbeat_ms, @default_heartbeat_ms)

    stream_loop(conn, task, message["id"], ref, token, 1, nil, true, heartbeat_ms)
  end

  defp stream_loop(conn, task, id, ref, token, seq, last_stage, open?, heartbeat_ms) do
    task_ref = task.ref

    receive do
      {:mcp_progress, ^ref, stage, fraction} ->
        label = progress_message(stage, fraction)
        {conn, open?} = maybe_chunk(conn, open?, progress_event(token, seq, label))
        stream_loop(conn, task, id, ref, token, seq + 1, label, open?, heartbeat_ms)

      {^task_ref, reply} ->
        Process.demonitor(task_ref, [:flush])
        {conn, _open?} = maybe_chunk(conn, open?, sse_event(reply))
        conn

      {:DOWN, ^task_ref, :process, _pid, reason} ->
        reply = %{
          jsonrpc: "2.0",
          id: id,
          result: Server.tool_error("Clay error: #{inspect(reason)}")
        }

        {conn, _open?} = maybe_chunk(conn, open?, sse_event(reply))
        conn
    after
      heartbeat_ms ->
        label = last_stage || "Working..."
        {conn, open?} = maybe_chunk(conn, open?, progress_event(token, seq, label))
        stream_loop(conn, task, id, ref, token, seq + 1, last_stage, open?, heartbeat_ms)
    end
  end

  defp progress_event(token, seq, label) do
    params =
      %{progressToken: token, progress: seq}
      |> then(fn map ->
        if is_binary(label) and label != "", do: Map.put(map, :message, label), else: map
      end)

    sse_event(%{jsonrpc: "2.0", method: "notifications/progress", params: params})
  end

  defp progress_message(stage, fraction) when is_binary(stage) and is_number(fraction) do
    pct = fraction |> max(0) |> min(1) |> Kernel.*(100) |> round()
    "#{stage} (#{pct}%)"
  end

  defp progress_message(stage, _fraction) when is_binary(stage), do: stage
  defp progress_message(_stage, _fraction), do: nil

  defp sse_event(payload) do
    "event: message\ndata: " <> Jason.encode!(payload) <> "\n\n"
  end

  defp maybe_chunk(conn, false, _data), do: {conn, false}

  defp maybe_chunk(conn, true, data) do
    case chunk(conn, data) do
      {:ok, conn} -> {conn, true}
      {:error, _reason} -> {conn, false}
    end
  end
end
