defmodule Clay.Gates.DiscardUpstream do
  @moduledoc false
  # Provider and screening fake for memory measurement: request bodies are read
  # in 64 KiB pieces and dropped, so the fake adds almost nothing to the VM.
  # With `tls: credentials` it serves HTTPS on localhost, as the real ones do.
  @behaviour Plug
  import Plug.Conn

  def child_spec(opts) do
    {tls, opts} = Keyword.pop(opts, :tls)

    [plug: {__MODULE__, opts}, ip: {127, 0, 0, 1}, port: 0, startup_log: false]
    |> Keyword.merge(https(tls))
    |> Bandit.child_spec()
    |> Map.put(:id, {__MODULE__, make_ref()})
  end

  def port(server) do
    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    port
  end

  @impl Plug
  def init(opts), do: Map.new(opts)

  @impl Plug
  def call(conn, opts) do
    conn = discard(conn)
    # The handler idles on a kept-alive connection, so drop the read pieces now.
    :erlang.garbage_collect()

    case conn.request_path do
      "/v1/responses" -> stream(conn, opts.owner)
      path -> json(conn, Map.fetch!(opts.answers, path))
    end
  end

  defp https(nil), do: []

  defp https(credentials) do
    [
      scheme: :https,
      thousand_island_options: [
        transport_options: [
          cert: credentials[:cert],
          key: credentials[:key],
          hibernate_after: to_timeout(millisecond: 100)
        ]
      ]
    ]
  end

  defp discard(conn) do
    case read_body(conn, length: 65_536, read_length: 65_536) do
      {:ok, _, conn} -> conn
      {:more, _, conn} -> discard(conn)
    end
  end

  defp stream(conn, owner) do
    id = "resp_discard_#{System.unique_integer([:positive])}"

    conn =
      conn
      |> put_resp_header("x-request-id", id)
      |> put_resp_content_type("text/event-stream")
      |> send_chunked(200)

    {:ok, conn} = chunk(conn, event("response.created", id, nil))
    send(owner, {:upstream_paused, self()})

    receive do
      :finish -> :ok
    end

    {:ok, conn} = chunk(conn, event("response.completed", id, Clay.Gates.FakeOpenAI.usage()))
    conn
  end

  defp event(type, id, usage) do
    status = if usage, do: "completed", else: "in_progress"
    data = %{"type" => type, "response" => %{"id" => id, "status" => status, "usage" => usage}}
    "event: #{type}\ndata: #{Jason.encode!(data)}\n\n"
  end

  defp json(conn, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
  end
end
