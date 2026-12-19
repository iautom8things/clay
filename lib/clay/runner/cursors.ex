defmodule Clay.Runner.Cursors do
  @moduledoc """
  Each control-plane consumer's place in every session's worker events
  (`worker_event_cursors`, keyed by session and consumer name). A consumer
  moves its cursor in the same transaction as the work its events caused, so a
  run that stops keeps every event it acted on, and moves it past the events
  it skips too, so `pending/2` never offers one session forever. The chat
  consumer keeps its running totals on the same row (`Clay.Runner.Replies`).
  """

  import Ecto.Query

  alias Clay.Repo

  @doc """
  Starts `consumer`'s cursors when it turns on: every session's cursor moves
  to its latest event (`worker_event_seq`), so nothing written before is read.
  Sessions made later have none and are read from their first event. The
  consumer stays on (`worker_event_consumers`) until `stop/1`, so starting it
  again before then moves nothing. Returns whether the cursors moved.
  """
  @spec start(String.t()) :: {:ok, boolean()}
  def start(consumer) do
    Repo.transact(fn ->
      {first, _} =
        Repo.insert_all("worker_event_consumers", [%{consumer: consumer}], on_conflict: :nothing)

      if first == 1 do
        sessions =
          from s in "sessions",
            select: %{session_id: s.id, consumer: ^consumer, seq: s.worker_event_seq}

        Repo.insert_all("worker_event_cursors", sessions,
          on_conflict: {:replace, [:seq]},
          conflict_target: [:session_id, :consumer]
        )
      end

      {:ok, first == 1}
    end)
  end

  @doc """
  Records that `consumer` is off, so the next `start/1` moves its cursors
  past every event written meanwhile.
  """
  @spec stop(String.t()) :: :ok
  def stop(consumer) do
    Repo.delete_all(from c in "worker_event_consumers", where: c.consumer == ^consumer)
    :ok
  end

  @doc """
  Sessions with committed events past `consumer`'s cursor. With `since`, only
  those whose lease ran past it: a worker appends events only under a live
  lease, so no other session has one written since.
  """
  @spec pending(String.t(), DateTime.t() | nil) :: [Ecto.UUID.t()]
  def pending(consumer, since \\ nil) do
    sessions =
      from s in "sessions",
        left_join: c in "worker_event_cursors",
        on: c.session_id == s.id and c.consumer == ^consumer,
        where: s.worker_event_seq > coalesce(c.seq, 0),
        select: type(s.id, Ecto.UUID)

    sessions =
      if since,
        do: where(sessions, [s], s.lease_expires_at > type(^since, :utc_datetime_usec)),
        else: sessions

    Repo.all(sessions)
  end

  @doc "The last event of the session `consumer` has passed."
  @spec get(String.t(), Ecto.UUID.t()) :: non_neg_integer()
  def get(consumer, session_id) do
    Repo.one(
      from c in "worker_event_cursors",
        where: c.session_id == type(^session_id, Ecto.UUID) and c.consumer == ^consumer,
        select: c.seq
    ) || 0
  end

  @doc """
  Runs `fun` in a transaction that first locks the session's cursor, which
  must still be at `from`, and moves it to `to` when `fun` returns
  `{:ok, result}`. A cursor another run moved is `{:error, :cursor_moved}`;
  any other `{:error, reason}` from `fun` rolls back. Lock the cursor before
  the project and session rows, as everything that takes both does.
  """
  @spec advance(String.t(), Ecto.UUID.t(), non_neg_integer(), pos_integer(), (-> term())) ::
          {:ok, term()} | {:error, term()}
  def advance(consumer, session_id, from, to, fun) do
    id = Ecto.UUID.dump!(session_id)

    cursor =
      from c in "worker_event_cursors", where: c.session_id == ^id and c.consumer == ^consumer

    Repo.transact(fn ->
      Repo.insert_all("worker_event_cursors", [%{session_id: id, consumer: consumer, seq: 0}],
        on_conflict: :nothing
      )

      if Repo.one!(from c in cursor, select: c.seq, lock: "FOR UPDATE") == from do
        with {:ok, result} <- fun.() do
          Repo.update_all(cursor, set: [seq: to])
          {:ok, result}
        end
      else
        {:error, :cursor_moved}
      end
    end)
  end
end
