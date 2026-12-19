defmodule Clay.MCP.Progress do
  @moduledoc """
  Process-scoped progress callback for streaming MCP `tools/call` requests.
  Long tools (`export_print`, `plugin_run`) read `callback/0` and forward
  their stage updates into `notifications/progress` SSE events.
  """

  @key :clay_mcp_progress

  @type callback :: (String.t(), number() | nil -> any())

  @doc "Runs `fun` with `callback` installed for this process and its task descendants."
  @spec with_progress(callback(), (-> result)) :: result when result: var
  def with_progress(callback, fun) when is_function(callback, 2) and is_function(fun, 0) do
    previous = Process.put(@key, callback)

    try do
      fun.()
    after
      if is_nil(previous), do: Process.delete(@key), else: Process.put(@key, previous)
    end
  end

  @doc "Returns the active progress callback for the current process or its callers, or nil."
  @spec callback() :: callback() | nil
  def callback do
    Process.get(@key) ||
      Enum.find_value(Process.get(:"$callers", []), fn pid ->
        case Process.info(pid, :dictionary) do
          {:dictionary, entries} -> Keyword.get(entries, @key)
          _ -> nil
        end
      end)
  end

  @doc "Reports a progress stage and optional fraction (0..1) if a callback is active."
  @spec report(String.t(), number() | nil) :: :ok
  def report(stage, fraction \\ nil) when is_binary(stage) do
    if cb = callback(), do: cb.(stage, fraction)
    :ok
  end
end
