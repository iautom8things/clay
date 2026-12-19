defmodule Clay.Screening.HTTP do
  @moduledoc false

  @doc "The default deadline for the whole screening request, in milliseconds."
  def default_timeout, do: to_timeout(second: 10)

  @doc "Uses `:timeout` for the request, pool, connection and response. Defaults to 10 seconds."
  def post(url, key, body, options) when is_binary(key) and key != "" do
    timeout = Keyword.get(options, :timeout, default_timeout())

    request =
      Req.new(
        url: url,
        auth: {:bearer, key},
        json: body,
        receive_timeout: timeout,
        finch: [
          pool_timeout: timeout,
          conn_opts: [
            transport_opts: [timeout: timeout] ++ Clay.Outbound.transport_opts(url)
          ]
        ],
        retry: false,
        redirect: false
      )

    request = if plug = options[:plug], do: Req.merge(request, plug: plug), else: request

    task = Task.async(fn -> perform(request) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, :unavailable}
    end
  end

  def post(_, _, _, _), do: {:error, :not_configured}

  defp perform(request) do
    case Req.post(request) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %Req.Response{status: status}} -> {:error, {:http, status}}
      {:error, _} -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end
end
