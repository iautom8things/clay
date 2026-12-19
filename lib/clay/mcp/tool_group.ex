defmodule Clay.MCP.ToolGroup do
  @moduledoc """
  A set of MCP tools in a module of its own, so `Clay.MCP.Tools` stays a
  dispatcher. List the module in `Clay.MCP.Tools`'s `@groups`; its tools then
  appear in `tools/list`, and calls to them arrive at `run/3` with the project
  loaded and the arguments' JSON strings decoded.

  Build results with `text/1`, `ok/1`, `image/1` and `error/1`.
  """

  alias Clay.Project

  @type result :: %{
          required(:content) => [map()],
          required(:isError) => boolean(),
          optional(:check) => map()
        }

  @doc "The tools' MCP definitions; `tool/4` builds one."
  @callback definitions() :: [map()]

  @doc "Runs the tool `name`, one of this group's."
  @callback run(name :: String.t(), args :: map(), Project.t()) :: result()

  @project_arg %{
    type: "string",
    description: "Project slug. Optional when the server URL names the project."
  }

  def tool(name, description, props, required \\ []) do
    %{
      name: name,
      description: description,
      inputSchema: %{
        type: "object",
        properties: Map.put(props, :project, @project_arg),
        required: required
      }
    }
  end

  def text(text), do: ok([%{type: "text", text: text}])
  def ok(content), do: %{content: content, isError: false}
  def error(msg), do: %{content: [%{type: "text", text: msg}], isError: true}

  @doc "A PNG on disk as image content."
  def image(path),
    do: %{type: "image", data: Base.encode64(File.read!(path)), mimeType: "image/png"}
end
