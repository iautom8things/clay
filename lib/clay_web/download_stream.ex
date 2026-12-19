defmodule ClayWeb.DownloadStream do
  @moduledoc "Stream opaque object bytes on the isolated host without accumulating the body."

  import Plug.Conn

  @max_bytes 300_000_000

  def send(conn, url) do
    conn = put_resp_content_type(conn, "application/octet-stream", nil)
    key = {__MODULE__, :conn}
    previous = Process.get(key)
    Process.put(key, conn)

    try do
      stream(conn, url, key)
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  defp stream(conn, url, key) do
    case Req.get(url,
           decode_body: false,
           retry: false,
           redirect: false,
           receive_timeout: to_timeout(second: 30),
           into: fn {:data, data}, {request, response} ->
             bytes = Req.Response.get_private(response, :bytes, 0) + byte_size(data)

             if response.status == 200 and bytes <= @max_bytes do
               current = Req.Response.get_private(response, :conn) || send_chunked(conn, 200)
               Process.put(key, current)

               case chunk(current, data) do
                 {:ok, current} ->
                   response =
                     response
                     |> Req.Response.put_private(:conn, current)
                     |> Req.Response.put_private(:bytes, bytes)

                   {:cont, {request, response}}

                 {:error, _} ->
                   {:halt, {request, Req.Response.put_private(response, :failed, true)}}
               end
             else
               {:halt, {request, Req.Response.put_private(response, :failed, true)}}
             end
           end
         ) do
      {:ok, %{status: 200} = response} ->
        if Req.Response.get_private(response, :failed),
          do: failed(Process.get(key)),
          else: Req.Response.get_private(response, :conn) || send_resp(conn, 200, "")

      _ ->
        failed(Process.get(key))
    end
  end

  defp failed(%{state: :chunked}), do: raise("Download stream interrupted")
  defp failed(conn), do: send_resp(conn, 404, "not found")
end
