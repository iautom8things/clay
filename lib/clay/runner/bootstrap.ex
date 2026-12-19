defmodule Clay.Runner.Bootstrap do
  @moduledoc "Exchanges the task environment token over TLS and returns in-memory runner credentials."

  @doc """
  Removes CLAY_BOOTSTRAP_TOKEN from the environment, then exchanges it. With
  `attempts: n` a refused or failed exchange is sent again, `:interval` apart
  (five seconds): a launched task can start before control opens its session,
  and the gateway takes one exchange at a time. A consumed token is refused
  for good, so a retry can't mint a second capability.
  """
  def exchange(url, opts \\ []) do
    token = System.get_env("CLAY_BOOTSTRAP_TOKEN")
    System.delete_env("CLAY_BOOTSTRAP_TOKEN")

    with %URI{scheme: "https", host: host} when is_binary(host) <- URI.parse(url),
         true <- is_binary(token),
         {:ok, credentials} <- post(url, token, opts, Keyword.get(opts, :attempts, 1)),
         :ok <- bind_worker(credentials, url) do
      {:ok, credentials}
    else
      _ -> {:error, :bootstrap_unavailable}
    end
  end

  defp post(url, token, opts, attempts) do
    case request(url, token, opts) do
      {:ok, credentials} ->
        {:ok, credentials}

      :error when attempts > 1 ->
        Process.sleep(Keyword.get(opts, :interval, to_timeout(second: 5)))
        post(url, token, opts, attempts - 1)

      :error ->
        :error
    end
  end

  defp request(url, token, opts) do
    with {:ok, %{status: 200, body: %{"capability" => capability, "session_id" => id}}}
         when is_binary(capability) and byte_size(capability) in 1..8192 <-
           Req.post(url,
             headers: [{"authorization", "Bearer " <> token}],
             retry: false,
             redirect: false,
             receive_timeout: to_timeout(second: 5),
             connect_options: [
               timeout: to_timeout(second: 5),
               transport_opts: Keyword.get(opts, :transport_opts, [])
             ]
           ),
         {:ok, _} <- Ecto.UUID.cast(id) do
      {:ok, %{"capability" => capability, "session_id" => id}}
    else
      _ -> :error
    end
  end

  defp bind_worker(credentials, url) do
    if Clay.Hosted.role() == :worker do
      gateway_url = %{URI.parse(url) | path: "/v1", query: nil, fragment: nil} |> URI.to_string()
      Clay.Runner.Worker.authenticate(credentials, gateway_url)
    else
      :ok
    end
  end
end
