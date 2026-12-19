defmodule Clay.Observability.CloudWatch.ReqClient do
  @moduledoc "SigV4-signed CloudWatch Query requests with the keys `Clay.AWS.sigv4/1` resolves."
  @behaviour Clay.Observability.CloudWatch.Client

  @impl Clay.Observability.CloudWatch.Client
  def put_metric_data(payload, opts) do
    with region when is_binary(region) <- opts[:region],
         true <- Regex.match?(~r/\A[a-z0-9-]+\z/, region),
         credentials when credentials not in [nil, []] <- opts[:credentials],
         {:ok, signing} <-
           Clay.AWS.sigv4(credentials: credentials, region: region, service: :monitoring) do
      request_options = Keyword.take(Keyword.get(opts, :request_options, []), [:plug])

      case Req.post(
             "https://monitoring.#{region}.amazonaws.com/",
             request_options ++
               [
                 form: [
                   {"Action", "PutMetricData"},
                   {"Version", "2010-08-01"} | encode(payload, "")
                 ],
                 aws_sigv4: signing,
                 retry: false,
                 redirect: false,
                 decode_body: false,
                 receive_timeout: to_timeout(second: 4),
                 connect_options: [timeout: to_timeout(second: 4)]
               ]
           ) do
        {:ok, %{status: status}} when status in 200..299 -> :ok
        {:ok, %{status: status}} -> {:error, {:cloud_watch, status}}
        {:error, _} -> {:error, :transport}
      end
    else
      {:error, :aws_credentials_unavailable} = error -> error
      _ -> {:error, :invalid_config}
    end
  rescue
    _ -> {:error, :invalid_config}
  end

  defp encode(map, prefix) when is_map(map) do
    map
    |> Enum.sort()
    |> Enum.flat_map(fn {key, value} ->
      encode(value, if(prefix == "", do: key, else: prefix <> "." <> key))
    end)
  end

  defp encode(list, prefix) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {value, index} -> encode(value, "#{prefix}.member.#{index}") end)
  end

  defp encode(value, prefix), do: [{prefix, to_string(value)}]
end
