defmodule Clay.Runner do
  @moduledoc "Durable runner commands and events. Notification payloads are only wakeups."

  alias Ecto.Adapters.SQL
  alias Clay.Runner.Payload

  @commands ~w(restore turn stage checkpoint stop fit_photo)
  @events ~w(progress chat artifact fit_claim fit_claim_refused checkpoint turn_completed stopped command_ack)

  def command(session_id, kind, payload) when kind in @commands and is_map(payload) do
    with {:ok, _body} <- Payload.encode(kind, payload, :command) do
      write_command(session_id, kind, payload)
    end
  end

  def command(_, _, _), do: {:error, :invalid_command}

  defp write_command(session_id, kind, payload) do
    Clay.Repo.transact(fn ->
      %{rows: rows} =
        SQL.query!(
          Clay.Repo,
          """
          UPDATE sessions SET worker_command_seq = worker_command_seq + 1
          WHERE id = $1 AND state = 'active' AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
          RETURNING worker_command_seq
          """,
          [Ecto.UUID.dump!(session_id)]
        )

      case rows do
        [[seq]] ->
          SQL.query!(
            Clay.Repo,
            """
            INSERT INTO worker_commands(session_id, seq, kind, payload, inserted_at)
            VALUES ($1, $2, $3, $4, clock_timestamp() AT TIME ZONE 'UTC')
            """,
            [Ecto.UUID.dump!(session_id), seq, kind, payload]
          )

          {:ok, seq}

        [] ->
          {:error, :inactive_session}
      end
    end)
  end

  def session_state(repo, session_id) do
    with {:ok, id} <- Ecto.UUID.dump(session_id),
         {:ok, %{rows: [[state]]}} <- SQL.query(repo, "SELECT public.session_state($1)", [id]),
         true <- is_map(state) do
      {:ok, state}
    else
      false -> {:error, :inactive_session}
      :error -> {:error, :invalid_session}
      {:error, _} -> {:error, :database_unavailable}
    end
  end

  def append(repo, session_id, seq, kind, payload)
      when is_integer(seq) and seq > 0 and seq <= 9_223_372_036_854_775_807 and
             kind in @events and is_map(payload) do
    with {:ok, body} <- Payload.encode(kind, payload) do
      case SQL.query(repo, "SELECT public.append_worker_event($1, $2, $3, $4)", [
             Ecto.UUID.dump!(session_id),
             seq,
             kind,
             body
           ]) do
        {:ok, %{rows: [[ack]]}} ->
          {:ok, ack}

        {:error, %Postgrex.Error{postgres: %{code: :raise_exception, message: message}}} ->
          {:error, message}

        {:error, _} ->
          {:error, :database_unavailable}
      end
    end
  end

  def append(_, _, _, _, _), do: {:error, :invalid_event}

  def commands(repo, session_id, after_seq) do
    rows(repo, "worker_commands", session_id, after_seq)
  end

  @doc """
  Reads committed events after a consumer's last processed sequence, including
  after restart. Each `artifact` event is checked against the object it names
  (`Clay.Runner.Artifacts.verify/2`) unless `verify_artifacts: false`, for a
  consumer that never reads them or checks the one it uses itself (the
  checkpoints consumer, through `Clay.Storage.Checkpoints.promote/6`): those
  come back as the worker wrote them.
  """
  def events(session_id, after_seq \\ 0, opts \\ []) do
    verify_artifacts? = Keyword.get(opts, :verify_artifacts, true)

    with {:ok, events} <- rows(Clay.Repo, "worker_events", session_id, after_seq) do
      {:ok, Enum.map(events, &verified_event(session_id, &1, verify_artifacts?))}
    end
  end

  def subscribe(session_id), do: Phoenix.PubSub.subscribe(Clay.PubSub, "runner:" <> session_id)

  def start_client(opts) do
    DynamicSupervisor.start_child(Clay.Runner.Supervisor, {Clay.Runner.Client, opts})
  end

  defp verified_event(session_id, event, verify_artifacts?) do
    case Clay.Runner.Protocol.event(event) do
      :ok when verify_artifacts? -> Clay.Runner.Artifacts.verify(session_id, event)
      :ok -> event
      {:error, _} -> %{event | "kind" => "event_rejected", "payload" => %{}}
    end
  end

  defp rows(repo, table, session_id, after_seq) do
    case SQL.query(
           repo,
           """
           SELECT seq, kind, payload FROM (
             SELECT seq, kind, payload,
               sum(octet_length(payload::text)) OVER (ORDER BY seq) AS bytes,
               row_number() OVER (ORDER BY seq) AS position
             FROM (
               SELECT seq, kind, payload FROM #{table}
               WHERE session_id = $1 AND seq > $2 ORDER BY seq LIMIT 100
             ) page
           ) bounded WHERE bytes <= 262144 OR position = 1 ORDER BY seq
           """,
           [Ecto.UUID.dump!(session_id), after_seq]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [seq, kind, payload] ->
           %{"seq" => seq, "kind" => kind, "payload" => payload}
         end)}

      {:error, _} ->
        {:error, :database_unavailable}
    end
  end
end
