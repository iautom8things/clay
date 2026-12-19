defmodule Clay.Test.FakeGateway do
  @moduledoc """
  `POST /v1/responses` with the gateway's answers, for hosted thread tests.
  Each request is checked by `Clay.Gateway.Request.rewrite/3` against the
  captured worker request's shape, which can compact (`registry/0`; the test
  points `:gateway_shapes_file` at it and sets `:gateway_safety_key`):

    * A declared length over `Clay.Gateway.Body.max_bytes/0` gets 413
      `body_too_large`. The gateway answers it before reading the body, and
      over its HTTP/2 Codex still reads it whole; over this fake's HTTP/1.1
      the body is read first, so its client reads it too.
    * A request that lists tools and is over the input bound or 6 MiB gets
      the gateway's own `response.failed` event bytes, `context_length_exceeded`
      (`ClayGateway.Responses.context_full/0`).
    * Any other refusal gets 400 with its reason (`context_limit` for one
      over the bound), and the rest get 200.

  Each request goes to the test as `{:gateway, outcome, bytes, pictures}`:
  `:ok`, `:compaction` (Codex's compaction request, accepted),
  `:context_full`, `:body_too_large` or the refusal's reason, the declared
  length, and each forwarded picture as `{mime, {width, height}}`.

  `DELETE /v1/responses`, the worker's cancel, goes to the test as
  `{:gateway_cancel, handler, authorization}` and gets 204 once the test
  sends `handler` `:answer`, or the status in `{:answer, status}`.
  """

  @behaviour Plug

  import Plug.Conn

  alias Clay.Gateway.{Request, Shapes}

  @digest "sha256:" <> String.duplicate("f", 64)
  @session %{
    "image_digest" => @digest,
    "tenant_id" => "00000000-0000-4000-8000-00000000f00d",
    "model" => "gpt-6.1-sol"
  }

  @doc "The shape registry this fake checks requests against."
  def registry do
    [tools | messages] =
      prefix =
      Path.expand("../fixtures/gateway/codex-worker-0.160.0.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()
      |> get_in(["request", "input"])
      |> Enum.take(3)

    %{
      @digest => %{
        "request_format" => "codex_input",
        "image_digest" => @digest,
        "codex_version" => "0.160.0",
        "input_prefix_sha256" => Shapes.input_hash(prefix),
        "compaction_input_prefix_sha256" =>
          Shapes.input_hash([Map.put(tools, "tools", []) | messages]),
        "tools_sha256" => Shapes.hash(tools["tools"])
      }
    }
  end

  @impl Plug
  def init(test), do: test

  @impl Plug
  def call(%{method: "POST", request_path: "/v1/responses"} = conn, test) do
    length = conn |> get_req_header("content-length") |> hd() |> String.to_integer()
    {json, conn} = read_all(conn, [])

    if length > Clay.Gateway.Body.max_bytes() do
      send(test, {:gateway, :body_too_large, length, []})
      refuse(conn, 413, "body_too_large")
    else
      body = Jason.decode!(json)

      case Request.rewrite(body, @session, length) do
        {:ok, _rewritten, _cost} ->
          outcome = if compaction?(body), do: :compaction, else: :ok
          send(test, {:gateway, outcome, length, pictures(body)})
          send_resp(conn, 200, "{}")

        {:error, :context_length_exceeded} ->
          send(test, {:gateway, :context_full, length, pictures(body)})
          full(conn)

        {:error, reason} ->
          send(test, {:gateway, reason, length, pictures(body)})
          refuse(conn, 400, Atom.to_string(reason))
      end
    end
  end

  def call(%{method: "DELETE", request_path: "/v1/responses"} = conn, test) do
    send(test, {:gateway_cancel, self(), get_req_header(conn, "authorization")})

    receive do
      :answer -> send_resp(conn, 204, "")
      {:answer, status} -> send_resp(conn, status, "")
    end
  end

  def call(conn, _test), do: send_resp(conn, 404, "")

  defp read_all(conn, chunks) do
    case read_body(conn, length: 1_048_576) do
      {:ok, data, conn} -> {IO.iodata_to_binary(Enum.reverse([data | chunks])), conn}
      {:more, data, conn} -> read_all(conn, [data | chunks])
    end
  end

  defp compaction?(%{"input" => [%{"type" => "additional_tools", "tools" => []} | _]}), do: true
  defp compaction?(_body), do: false

  defp full(conn) do
    conn
    |> put_resp_content_type("text/event-stream")
    |> send_resp(200, ClayGateway.Responses.context_full())
  end

  defp refuse(conn, status, error) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: error}))
  end

  defp pictures(body) do
    for %{"type" => "custom_tool_call_output", "output" => [_ | _] = output} <- body["input"],
        %{"type" => "input_image", "image_url" => "data:" <> url} <- output do
      [mime, data] = String.split(url, ";base64,", parts: 2)
      {mime, data |> Base.decode64!() |> Clay.Gateway.Image.dimensions()}
    end
  end
end
