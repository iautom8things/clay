defmodule Clay.Test.ObjectStorePlug do
  @moduledoc """
  A loopback stand-in for S3 in driver and export tests. `GET /objects/<path>`
  serves `<root>/<path>`, or 404, or 403 for `expired`; `GET
  /objects/slow/<name>` holds it until released, and `GET /objects/held/<name>`
  once the test answers its `{:held, pid}` with `:release`. `GET
  /objects/endless` streams zeros until the client hangs up (or 100 MB), then
  sends the test `{:streamed, bytes}`. `POST /bucket` takes a multipart
  form as S3's POST Object does, refuses a key containing `refuse` with 403,
  and otherwise sends the test `{:posted, fields, bytes}` and answers 204.
  """

  @endless 100_000_000
  @chunk 1_000_000

  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{method: "GET", path_info: ["objects", "expired"]} = conn, _opts),
    do: Plug.Conn.send_resp(conn, 403, "<Error><Code>AccessDenied</Code></Error>")

  def call(%Plug.Conn{method: "GET", path_info: ["objects", "slow", name]} = conn, opts) do
    call(%{conn | path_info: ["objects", "held", name]}, opts)
  end

  def call(%Plug.Conn{method: "GET", path_info: ["objects", "held", name]} = conn, opts) do
    send(opts.test, {:held, self()})

    receive do
      :release -> call(%{conn | path_info: ["objects", name]}, opts)
    end
  end

  def call(%Plug.Conn{method: "GET", path_info: ["objects", "endless"]} = conn, %{test: test}) do
    conn = Plug.Conn.send_chunked(conn, 200)
    send(test, {:streamed, stream(conn, :binary.copy(<<0>>, @chunk), 0)})
    conn
  end

  def call(%Plug.Conn{method: "GET", path_info: ["objects" | path]} = conn, %{root: root}) do
    case File.read(Path.join([root | path])) do
      {:ok, data} -> Plug.Conn.send_resp(conn, 200, data)
      {:error, _} -> Plug.Conn.send_resp(conn, 404, "")
    end
  end

  def call(%Plug.Conn{method: "POST", path_info: ["bucket"]} = conn, %{test: test}) do
    parsers = Plug.Parsers.init(parsers: [:multipart], length: 400_000_000)
    conn = Plug.Parsers.call(conn, parsers)
    {%Plug.Upload{path: path}, fields} = Map.pop(conn.body_params, "file")

    if String.contains?(fields["key"] || "", "refuse") do
      Plug.Conn.send_resp(conn, 403, "<Error><Code>AccessDenied</Code></Error>")
    else
      send(test, {:posted, fields, File.read!(path)})
      Plug.Conn.send_resp(conn, 204, "")
    end
  end

  defp stream(_conn, _chunk, bytes) when bytes >= @endless, do: bytes

  defp stream(conn, chunk, bytes) do
    case Plug.Conn.chunk(conn, chunk) do
      {:ok, conn} -> stream(conn, chunk, bytes + @chunk)
      {:error, _closed} -> bytes
    end
  end
end
