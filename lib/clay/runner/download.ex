defmodule Clay.Runner.Download do
  @moduledoc """
  A signed GET streamed to a file on the worker: a restore's checkpoint
  archive or a staged fit photo (`Clay.Runner.Driver`). S3 requests keep the
  system CA store.
  """

  @doc """
  Streams `url` to `path`, refusing past `limit` bytes with
  `{:error, :too_large}`. Anything but a 200 is `{:error, {:http, status}}`;
  there are no retries or redirects.
  """
  @spec get(String.t(), Path.t(), pos_integer()) :: :ok | {:error, term()}
  def get(url, path, limit) do
    File.mkdir_p!(Path.dirname(path))

    File.open(path, [:write, :binary], fn file ->
      into = fn {:data, data}, {request, response} ->
        bytes = Req.Response.get_private(response, :bytes, 0) + byte_size(data)

        if bytes > limit do
          {:halt, {request, Req.Response.put_private(response, :too_large, true)}}
        else
          IO.binwrite(file, data)
          {:cont, {request, Req.Response.put_private(response, :bytes, bytes)}}
        end
      end

      case Req.get(url,
             into: into,
             retry: false,
             redirect: false,
             decode_body: false,
             receive_timeout: to_timeout(minute: 1)
           ) do
        {:ok, %{status: 200} = response} ->
          if Req.Response.get_private(response, :too_large), do: {:error, :too_large}, else: :ok

        {:ok, %{status: status}} ->
          {:error, {:http, status}}

        {:error, error} ->
          {:error, error}
      end
    end)
    |> case do
      {:ok, result} -> result
      error -> error
    end
  end
end
