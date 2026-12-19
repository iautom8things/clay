defmodule Clay.MCP.Server do
  @moduledoc """
  MCP's JSON-RPC methods, for both transports: control's `/mcp` route
  (`ClayWeb.MCPController`) and the hosted worker's loopback
  (`Clay.MCP.Loopback`). Each answers `initialize`, `ping`, `tools/list` and
  `tools/call`, and any other method with -32601. A crashing tool comes back
  as a tool error.

  A profile picks the tools and the `initialize` text: `:control` offers every
  tool (`Clay.MCP.Tools.definitions/0`), `:worker` the hosted worker's
  (`Clay.MCP.Tools.worker_profile/0`), and its text names no other.
  """

  require Logger

  alias Clay.MCP.Tools

  @protocol "2025-06-18"

  @type profile :: :control | :worker
  @type call :: (name :: String.t(), arguments :: term() -> Clay.MCP.ToolGroup.result())

  @intro "Clay: scenes of printable OpenSCAD parts, the fixtures they hold and the context they mount to. " <>
           "Start with `scene`; `look` is your eyes. "

  @instructions %{
    control:
      @intro <>
        "Flat tools are traced from one photo on the Clay mat " <>
        "(`mat`, `trace`, `add_traced`); parts start from `templates` with `new_part`, which copies the " <>
        "template into the project directory as `<id>.scad`, the part's file from then on. `variants` " <>
        "pictures a design choice for `ask_user`, and `history` with `restore` undoes changes.",
    worker:
      @intro <>
        "Parts start from `templates` with `new_part`, which copies the template into the project " <>
        "directory as `<id>.scad`, the part's file from then on. `ask_user` asks the user a question, " <>
        "and `history` with `restore` undoes changes."
  }

  @doc "The `initialize` instructions for a profile."
  @spec instructions(profile()) :: String.t()
  def instructions(profile), do: Map.fetch!(@instructions, profile)

  @doc """
  The reply to one JSON-RPC message, or nil for a notification. `call` runs a
  tool for `tools/call`.
  """
  @spec rpc(term(), profile(), call()) :: map() | nil
  def rpc(%{"id" => id, "method" => method} = message, profile, call) do
    params = if is_map(message["params"]), do: message["params"], else: %{}

    case dispatch(method, params, profile, call) do
      {:ok, result} -> %{jsonrpc: "2.0", id: id, result: result}
      {:error, code, text} -> %{jsonrpc: "2.0", id: id, error: %{code: code, message: text}}
    end
  end

  def rpc(_notification, _profile, _call), do: nil

  @doc "A JSON-RPC error with no request id, such as -32600 for a batch."
  @spec error(integer(), String.t()) :: map()
  def error(code, text), do: %{jsonrpc: "2.0", id: nil, error: %{code: code, message: text}}

  @doc """
  Runs one tool call. A tool that raises comes back as a tool error the agent
  can read and recover from, not a failed request that aborts its turn.
  """
  @spec run_tool(String.t(), (-> Clay.MCP.ToolGroup.result())) :: Clay.MCP.ToolGroup.result()
  def run_tool(name, fun) do
    fun.()
  rescue
    e ->
      Logger.error("mcp #{name} crashed: " <> Exception.format(:error, e, __STACKTRACE__))
      tool_error("Clay error in #{name}: #{Exception.message(e)}")
  end

  @doc "A tool result that is an error."
  @spec tool_error(String.t()) :: Clay.MCP.ToolGroup.result()
  def tool_error(text), do: %{content: [%{type: "text", text: text}], isError: true}

  defp dispatch("initialize", params, profile, _call) do
    {:ok,
     %{
       protocolVersion: params["protocolVersion"] || @protocol,
       capabilities: %{tools: %{listChanged: false}},
       serverInfo: %{name: "clay", version: "0.2.0"},
       instructions: instructions(profile)
     }}
  end

  defp dispatch("ping", _params, _profile, _call), do: {:ok, %{}}

  defp dispatch("tools/list", _params, profile, _call),
    do: {:ok, %{tools: definitions(profile)}}

  defp dispatch("tools/call", %{"name" => name} = params, _profile, call) when is_binary(name) do
    started = System.monotonic_time(:millisecond)
    result = run_tool(name, fn -> call.(name, params["arguments"] || %{}) end)

    Logger.info(
      "mcp #{name} #{if result.isError, do: "error", else: "ok"} in #{System.monotonic_time(:millisecond) - started} ms"
    )

    {:ok, result}
  end

  defp dispatch(method, _params, _profile, _call) when is_binary(method),
    do: {:error, -32601, "Method not found: #{method}"}

  defp dispatch(_method, _params, _profile, _call), do: {:error, -32600, "Invalid request"}

  defp definitions(:control), do: Tools.definitions()
  defp definitions(:worker), do: Tools.definitions(:worker)
end
