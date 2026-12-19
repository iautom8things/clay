defmodule Clay.Gates.FakeOpenAI do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn

  @max_body_bytes 40 * 1024 * 1024

  def child_spec(opts) do
    Bandit.child_spec(
      plug: {__MODULE__, opts},
      ip: {127, 0, 0, 1},
      port: 0,
      startup_log: false
    )
    |> Map.put(:id, {__MODULE__, make_ref()})
  end

  def port(server) do
    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    port
  end

  @impl Plug
  def init(opts), do: Map.new(opts)

  @impl Plug
  def call(%{method: "POST", request_path: path} = conn, opts)
      when path in [
             "/v1/responses",
             "/openai/v1/responses",
             "/api/v1/responses",
             "/v1/moderations"
           ] do
    limit = Map.get(opts, :max_body_bytes, @max_body_bytes)

    case read_json(conn, limit) do
      {:ok, body, conn} -> respond(conn, body, opts, path)
      {:error, :too_large, conn} -> json(conn, 413, %{"error" => %{"type" => "body_too_large"}})
      {:error, :bad_body, conn} -> json(conn, 400, %{"error" => %{"type" => "invalid_body"}})
    end
  end

  def call(conn, _opts), do: send_resp(conn, 404, "unknown fake OpenAI endpoint")

  defp read_json(conn, remaining, chunks \\ []) do
    case read_body(conn,
           length: min(remaining + 1, 1_048_576),
           read_timeout: to_timeout(second: 2)
         ) do
      {status, chunk, conn} when status in [:ok, :more] ->
        remaining = remaining - byte_size(chunk)

        cond do
          remaining < 0 ->
            {:error, :too_large, conn}

          status == :more ->
            read_json(conn, remaining, [chunk | chunks])

          true ->
            body = [chunk | chunks] |> Enum.reverse() |> IO.iodata_to_binary()

            case Jason.decode(body) do
              {:ok, body} -> {:ok, body, conn}
              {:error, _} -> {:error, :bad_body, conn}
            end
        end

      {:error, _} ->
        {:error, :bad_body, conn}
    end
  end

  defp respond(conn, body, opts, path) do
    request_id = "resp_gate_#{System.unique_integer([:positive])}"
    owner = Map.fetch!(opts, :owner)

    send(
      owner,
      {:openai_request, self(), request_id, path, body, conn.req_headers}
    )

    conn =
      if Map.get(opts, :request_id_header, true),
        do:
          put_resp_header(
            conn,
            Map.get(opts, :request_id_header_name, "x-request-id"),
            request_id
          ),
        else: conn

    case {path, Map.get(opts, :mode, :complete)} do
      {"/v1/moderations", _} ->
        json(conn, 200, %{
          "id" => request_id,
          "results" => [%{"flagged" => Map.get(opts, :flagged, false)}]
        })

      {_, :error} ->
        json(conn, Map.fetch!(opts, :error_status), Map.fetch!(opts, :error_body))

      {_, :rate_limit} ->
        json(conn, 429, %{"error" => %{"type" => "rate_limit_exceeded"}})

      {_, :stream_error} ->
        conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
        {:ok, conn} = chunk(conn, event("response.created", request_id, nil))

        failed = %{
          "type" => "response.failed",
          "response" =>
            Map.merge(Map.fetch!(opts, :error_body), %{"id" => request_id, "status" => "failed"})
        }

        {:ok, conn} = chunk(conn, "data: " <> Jason.encode!(failed) <> "\n\n")
        conn

      {_, :scripted} ->
        receive do
          {:openai_response, ^request_id, output} -> scripted(conn, request_id, output)
        after
          to_timeout(second: 10) -> json(conn, 504, %{"error" => "fixture response missing"})
        end

      {_, mode} when mode in [:complete, :paused, :abrupt] ->
        stream(conn, opts, owner, request_id, mode)
    end
  end

  defp scripted(conn, id, output) do
    response = %{
      "id" => id,
      "object" => "response",
      "status" => "completed",
      "output" => output,
      "usage" => usage()
    }

    events =
      [
        %{
          "type" => "response.created",
          "response" => %{response | "status" => "in_progress", "output" => []}
        }
      ] ++
        Enum.with_index(output, fn item, index ->
          %{"type" => "response.output_item.done", "output_index" => index, "item" => item}
        end) ++ [%{"type" => "response.completed", "response" => response}]

    body = Enum.map_join(events, "", fn event -> "data: " <> Jason.encode!(event) <> "\n\n" end)
    conn |> put_resp_content_type("text/event-stream") |> send_resp(200, body)
  end

  defp stream(conn, opts, owner, request_id, mode) do
    response_id = Map.get(opts, :response_id, request_id)
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
    {:ok, conn} = chunk(conn, event("response.created", response_id, nil))

    complete? =
      case mode do
        :complete ->
          true

        :abrupt ->
          false

        :paused ->
          send(owner, {:openai_paused, self(), request_id})

          receive do
            {:finish_openai, ^request_id} -> true
          after
            to_timeout(second: 2) -> false
          end
      end

    if complete? do
      usage = Map.get(opts, :usage, usage())

      result =
        chunk(
          conn,
          event(Map.get(opts, :terminal_type, "response.completed"), response_id, usage)
        )

      send(owner, {:openai_terminal_sent, request_id, result_status(result)})

      case result do
        {:ok, conn} -> conn
        {:error, _} -> conn
      end
    else
      send(owner, {:openai_without_terminal, request_id})
      conn
    end
  end

  def usage do
    %{
      "input_tokens" => 120,
      "input_tokens_details" => %{"cached_tokens" => 80},
      "output_tokens" => 12,
      "output_tokens_details" => %{"reasoning_tokens" => 4},
      "total_tokens" => 132
    }
  end

  defp event(type, id, usage) do
    data = %{
      "type" => type,
      "response" => %{
        "id" => id,
        "object" => "response",
        "status" => if(usage, do: "completed", else: "in_progress"),
        "usage" => usage
      }
    }

    "event: #{type}\ndata: #{Jason.encode!(data)}\n\n"
  end

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end

  defp result_status({:ok, _}), do: :ok
  defp result_status({:error, reason}), do: {:error, reason}
end
