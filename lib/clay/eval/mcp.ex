defmodule Clay.Eval.MCP do
  @moduledoc """
  Calls the running service's MCP tools over HTTP, as the agent does
  (`POST /mcp/<slug>`, JSON-RPC `tools/call`), so the eval scores with the
  same checks the agent sees.
  """

  alias Clay.Agent.Backend
  alias Clay.Project

  # A render or a printability check can take minutes on a loaded machine.
  @timeout to_timeout(minute: 15)
  # Other work restarts the service now and then; ride that out.
  @retries 12
  @retry_wait to_timeout(second: 10)

  @doc """
  Calls `tool` on `project`: `{:ok, text}`, or `{:error, text}` when the tool
  reports an error or the service can't be reached. `text` is the result's
  text content; images are left out (look saves its own).
  """
  @spec call(Project.t(), String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def call(%Project{} = project, tool, args \\ %{}) do
    case rpc(Backend.mcp_url(project), "tools/call", %{name: tool, arguments: args}) do
      {:ok, %{"result" => %{} = result}} -> result(result)
      {:ok, %{"error" => %{"message" => msg}}} -> {:error, msg}
      {:ok, other} -> {:error, "unexpected reply: #{inspect(other, limit: 5)}"}
      {:error, msg} -> {:error, msg}
    end
  end

  @doc "A `tools/call` result (JSON, string keys) as `{:ok, text}` or `{:error, text}`."
  @spec result(map()) :: {:ok, String.t()} | {:error, String.t()}
  def result(%{"content" => content} = result) when is_list(content) do
    text = for(%{"type" => "text", "text" => t} <- content, do: t) |> Enum.join("\n")
    if result["isError"], do: {:error, text}, else: {:ok, text}
  end

  @doc "`:ok` when the service answers, else `{:error, msg}`. Doesn't retry."
  @spec ping() :: :ok | {:error, String.t()}
  def ping do
    url = Backend.mcp_url(%Project{slug: "eval", dir: File.cwd!()})

    case rpc(url, "ping", %{}, 1) do
      {:ok, %{"result" => _}} -> :ok
      {:ok, other} -> {:error, "Clay at #{url} answered #{inspect(other, limit: 5)}"}
      {:error, msg} -> {:error, "#{msg} Is the service up? bin/clay status"}
    end
  end

  defp rpc(url, method, params, attempts \\ @retries) do
    body =
      %{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: method,
        params: params
      }

    case Req.post(url,
           json: body,
           headers: Clay.MCP.Auth.headers(),
           receive_timeout: @timeout,
           connect_options: [timeout: to_timeout(second: 10)],
           retry: false,
           redirect: false,
           decode_body: false
         ) do
      {:ok, %Req.Response{status: 200, body: reply}} ->
        case Jason.decode(reply) do
          {:ok, %{} = decoded} -> {:ok, decoded}
          _ -> {:error, "Clay answered #{method} with something that isn't JSON-RPC."}
        end

      {:ok, %Req.Response{status: status, body: reply}} ->
        {:error, "Clay answered #{method} with HTTP #{status}: #{String.slice(reply, 0, 300)}"}

      {:error, reason} when attempts > 1 ->
        if unreachable?(reason) do
          Process.sleep(@retry_wait)
          rpc(url, method, params, attempts - 1)
        else
          {:error, "#{method} failed: #{inspect(reason)}"}
        end

      {:error, reason} ->
        {:error, "Clay didn't answer at #{url}: #{inspect(reason)}."}
    end
  end

  defp unreachable?(%Req.TransportError{reason: reason})
       when reason in [:econnrefused, :closed, :timeout, :nxdomain],
       do: true

  defp unreachable?(_), do: false
end
