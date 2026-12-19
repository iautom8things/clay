defmodule ClayGateway.Responses do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn
  require Logger

  @max_bytes Clay.Gateway.Body.max_bytes()

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{request_path: "/v1/responses", method: "POST"} = conn, _) do
    with ["Bearer " <> token] when byte_size(token) <= 8192 <-
           get_req_header(conn, "authorization"),
         length = declared_length(conn),
         {:ok, lease, session} <-
           Clay.Gateway.Streams.admit(token, conn.remote_ip, self(), length) do
      try do
        case start(conn, lease, length, session) do
          {:ok, owner, conn} ->
            # The stream has the body now. Collect, so this process keeps none of it
            # while the response streams.
            :erlang.garbage_collect()
            relay(conn, owner)

          {:error, reason, conn} ->
            # The session is busy while its slot is held: free it before answering.
            Clay.Gateway.Streams.release(lease)
            error(conn, reason)
        end
      catch
        # Submitting frees the slot, so only a failure has one left to free.
        kind, reason ->
          Clay.Gateway.Streams.release(lease)
          :erlang.raise(kind, reason, __STACKTRACE__)
      after
        # A keep-alive connection reuses this process. Collect now so the body's
        # binaries do not outlive the request until some later collection.
        :erlang.garbage_collect()
      end
    else
      {:error, reason} -> error(conn, reason)
      _ -> error(conn, :unauthorized)
    end
  end

  # The worker stopped the agent that sent the session's request, which nothing
  # reads now. 204 waits for its settlement, so the next one is admitted; 202
  # says it was still settling after five seconds.
  def call(%{request_path: "/v1/responses", method: "DELETE"} = conn, _) do
    with ["Bearer " <> token] when byte_size(token) <= 8192 <-
           get_req_header(conn, "authorization"),
         {:ok, owners} <- Clay.Gateway.Streams.cancel(token, conn.remote_ip) do
      deadline =
        System.monotonic_time(:millisecond) +
          Application.get_env(:clay, :gateway_cut_wait, to_timeout(second: 5))

      status = if await_exits(owners, deadline), do: 204, else: 202
      conn |> send_resp(status, "") |> halt()
    else
      {:error, reason} -> error(conn, reason)
      _ -> error(conn, :unauthorized)
    end
  end

  def call(%{request_path: "/v1/responses"} = conn, _),
    do: conn |> send_resp(405, "POST required") |> halt()

  def call(conn, _), do: conn

  # Returns only the stream's owner, so no frame of the caller keeps the body.
  defp start(conn, lease, length, session) do
    case read_json(conn, length) do
      {:ok, body, bytes, conn} ->
        with {:ok, rewritten, cost} <- Clay.Gateway.Request.rewrite(body, session, bytes),
             {:ok, owner} <-
               Clay.Gateway.Streams.submit(lease, rewritten, Map.put(cost, :bytes, bytes)) do
          {:ok, owner, conn}
        else
          {:error, reason} -> {:error, reason, conn}
        end

      error ->
        error
    end
  end

  defp relay(conn, owner) do
    monitor = Process.monitor(owner)
    conn = consume(conn, monitor)
    Process.demonitor(monitor, [:flush])
    halt(conn)
  end

  defp await_exits(pids, deadline) do
    Enum.all?(pids, fn pid ->
      monitor = Process.monitor(pid)

      receive do
        {:DOWN, ^monitor, :process, _, _} -> true
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          Process.demonitor(monitor, [:flush])
          false
      end
    end)
  end

  # The cap stands in for the length of a chunked body.
  defp declared_length(conn) do
    with [value] <- get_req_header(conn, "content-length"),
         {bytes, ""} when bytes >= 0 <- Integer.parse(value) do
      bytes
    else
      _ -> @max_bytes
    end
  end

  # ClayGateway.BodyGuard closes the connection unless the body was read to its end.
  defp read_json(conn, remaining, chunks \\ []) do
    case read_body(conn,
           length: min(remaining + 1, 1_048_576),
           read_timeout: to_timeout(second: 2)
         ) do
      {_status, bytes, conn} when byte_size(bytes) > remaining ->
        {:error, :body_too_large, conn}

      {:more, bytes, conn} ->
        read_json(conn, remaining - byte_size(bytes), [bytes | chunks])

      {:ok, bytes, conn} ->
        conn = ClayGateway.BodyGuard.read(conn)
        json = [bytes | chunks] |> Enum.reverse() |> IO.iodata_to_binary()

        case Clay.Gateway.Body.decode(json) do
          {:ok, body} -> {:ok, body, byte_size(json), conn}
          {:error, reason} -> {:error, reason, conn}
        end

      {:error, _} ->
        {:error, :invalid_request, conn}
    end
  end

  defp consume(conn, monitor) do
    receive do
      {:gateway_screened, action} when action in ~w(block hold) ->
        if conn.state == :chunked do
          case chunk(conn, "event: clay.screening\ndata: {\"error\":\"screening_held\"}\n\n") do
            {:ok, conn} -> conn
            {:error, _} -> conn
          end
        else
          error(conn, :screening_held)
        end

      {:gateway_headers, status} ->
        conn
        |> put_resp_content_type("text/event-stream")
        |> put_resp_header("cache-control", "no-cache")
        |> send_chunked(status)
        |> consume(monitor)

      {:gateway_chunk, upstream, ref, bytes} ->
        case chunk(conn, bytes) do
          {:ok, conn} ->
            send(upstream, {:gateway_ack, ref})
            consume(conn, monitor)

          {:error, _} ->
            conn
        end

      {:gateway_done, :ok} ->
        if conn.state == :chunked, do: conn, else: error(conn, :upstream_unavailable)

      {:gateway_done, _} ->
        if conn.state == :chunked, do: conn, else: error(conn, :settlement_failed)

      {:DOWN, ^monitor, :process, _, _} ->
        if conn.state == :chunked, do: conn, else: error(conn, :upstream_unavailable)
    end
  end

  @context_full "data: " <>
                  Jason.encode!(%{
                    type: "response.failed",
                    response: %{
                      object: "response",
                      status: "failed",
                      error: %{
                        code: "context_length_exceeded",
                        message: "This conversation is too large for Clay's model gateway."
                      }
                    }
                  }) <> "\n\n"

  @doc "The event stream that tells Codex a thread is full, as its 200 answer's body."
  def context_full, do: @context_full

  # Codex 0.160 compacts a thread only after a response fails this way; it
  # reports a 400 as it is.
  defp error(conn, :context_length_exceeded) do
    thread_full(200)

    conn
    |> put_resp_content_type("text/event-stream")
    |> put_resp_header("cache-control", "no-cache")
    |> send_resp(200, @context_full)
    |> halt()
  end

  defp error(conn, reason) do
    status =
      case reason do
        :unauthorized ->
          401

        :request_in_flight ->
          409

        :screening_held ->
          403

        :body_too_large ->
          413

        r when r in [:rate_limited, :byo_screening_limited] ->
          429

        {:quota, _} ->
          402

        :reservation_exceeded ->
          402

        r
        when r in [
               :overloaded,
               :admission_expired,
               :provider_unavailable,
               :payer_unavailable,
               :database_unavailable,
               :draining,
               :recovery_required,
               :settlement_failed,
               :request_exceeds_tpm_budget,
               :budget_unavailable
             ] ->
          503

        :upstream_unavailable ->
          502

        _ ->
          400
      end

    if reason in [:context_limit, :body_too_large], do: thread_full(status)
    message = if is_atom(reason), do: Atom.to_string(reason), else: "quota_exceeded"

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: message}))
    |> halt()
  end

  # How often threads fill up: told to compact (200), or refused, so the
  # worker starts over (400, 413).
  defp thread_full(status), do: Logger.info(%{event: :gateway_thread_full, status: status})
end
