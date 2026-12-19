defmodule Clay.Sandbox.HTTP do
  @moduledoc false

  def request(config, method, path, body, headers \\ []) do
    options = [
      method: method,
      url: String.trim_trailing(config.endpoint, "/") <> path,
      headers: headers,
      retry: false,
      redirect: false,
      receive_timeout: config[:receive_timeout] || to_timeout(second: 10),
      connect_options: [timeout: to_timeout(second: 5)]
    ]

    options = if body, do: Keyword.put(options, :json, body), else: options

    options =
      if config[:unix_socket],
        do: Keyword.put(options, :unix_socket, config.unix_socket),
        else: options

    with {:ok, options} <- sign(options, config[:signing]) do
      case Req.request(Keyword.merge(options, config[:request_options] || [])) do
        {:ok, %{status: status, body: body, headers: headers}} ->
          decode_response(status, body, headers)

        {:error, _} ->
          {:error, :transport}
      end
    end
  end

  defp sign(options, nil), do: {:ok, options}

  defp sign(options, signing) do
    with {:ok, sigv4} <- Clay.AWS.sigv4(signing),
         do: {:ok, Keyword.put(options, :aws_sigv4, sigv4)}
  end

  defp decode_response(status, body, headers) when is_binary(body) do
    if Enum.any?(
         Map.get(headers, "content-type", []),
         &String.starts_with?(&1, "application/x-amz-json-")
       ) do
      case Jason.decode(body) do
        {:ok, response} -> {:ok, status, response}
        {:error, _} -> {:error, :invalid_json_response}
      end
    else
      {:ok, status, body}
    end
  end

  defp decode_response(status, body, _headers), do: {:ok, status, body}
end
