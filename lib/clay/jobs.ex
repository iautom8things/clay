defmodule Clay.Jobs do
  @moduledoc """
  Durable pipeline progress, executed by Oban. Only callbacks live in memory.
  Interrupted actions retain their last progress and can be started again through
  their original UI action. They never replay external side effects automatically.
  """
  use GenServer
  import Ecto.Query, except: [update: 2]
  alias Clay.{Chat, Repo}
  alias Clay.Jobs.{Record, Worker}

  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def start(project_id, kind, fun, opts \\ []) when is_function(fun, 1) do
    id = Keyword.get_lazy(opts, :id, &Ecto.UUID.generate/0)
    GenServer.call(__MODULE__, {:register, id, fun})

    try do
      {:ok, record} =
        Repo.transaction(fn ->
          Repo.insert!(%Record{id: id, project_id: project_id, kind: kind})

          oban =
            Oban.insert!(
              Worker.new(%{id: id, session_id: Keyword.get(opts, :session_id)},
                queue: Keyword.get(opts, :queue, :pipeline),
                priority: Keyword.get(opts, :priority, 0)
              )
            )

          Repo.get!(Record, id)
          |> Ecto.Changeset.change(oban_id: oban.id)
          |> Repo.update!()
        end)

      broadcast(record)
      id
    rescue
      error ->
        take_callback(id)
        reraise error, __STACKTRACE__
    end
  end

  def list(project_id) do
    records =
      Repo.all(
        from j in Record,
          left_join: o in Oban.Job,
          on: o.id == j.oban_id,
          where: j.project_id == ^project_id and not j.dismissed,
          order_by: [asc: j.inserted_at, asc: j.id],
          select: {j, o.state}
      )

    Enum.map(records, fn {record, oban_state} ->
      if record.status == :running and oban_state in ["discarded", "cancelled", "completed"] do
        interrupt(record.id)
        present(Repo.get!(Record, record.id))
      else
        present(record)
      end
    end)
  end

  def dismiss(project_id, id) do
    with {:ok, id} <- Ecto.UUID.cast(id) do
      {count, _} =
        Repo.update_all(
          from(j in Record,
            where: j.project_id == ^project_id and j.id == ^id and j.status != :running
          ),
          set: [dismissed: true]
        )

      if count == 1, do: Chat.broadcast(project_id, {:job_dismissed, id})
    end

    :ok
  end

  def update(id, changes) do
    records = update_records(id, changes)
    Enum.each(records, &broadcast/1)
    :ok
  end

  defp update_records(id, changes) do
    {_, records} =
      Repo.update_all(
        from(j in Record, where: j.id == ^id and j.status == :running, select: j),
        set: Keyword.put(changes, :updated_at, DateTime.utc_now())
      )

    records
  end

  def interrupt(id) do
    update(id,
      status: :error,
      stage: "interrupted",
      message: "Interrupted before completion. Start the action again to retry."
    )

    if pid = Process.whereis(Clay.Export.PrintJob), do: send(pid, {:interrupted, id})
    :ok
  end

  def take_callback(id), do: GenServer.call(__MODULE__, {:take, id})

  @impl GenServer
  def init(state), do: {:ok, state}

  @impl GenServer
  def handle_call({:register, id, fun}, _from, state),
    do: {:reply, :ok, Map.put(state, id, fun)}

  def handle_call({:take, id}, _from, state) do
    {fun, state} = Map.pop(state, id)
    {:reply, fun, state}
  end

  @doc false
  def recover(booted_at \\ nil) do
    cutoff = booted_at || DateTime.utc_now()

    live_ids =
      from j in Record,
        where: j.inserted_at >= ^cutoff,
        select: fragment("?::text", j.id)

    {:ok, records} =
      Repo.transaction(fn ->
        Repo.update_all(
          from(o in Oban.Job,
            where:
              o.worker == "Clay.Jobs.Worker" and
                o.state in ["available", "scheduled", "executing", "retryable"] and
                (is_nil(fragment("?->>'id'", o.args)) or
                   fragment("?->>'id'", o.args) not in subquery(live_ids))
          ),
          set: [state: "cancelled", cancelled_at: DateTime.utc_now()]
        )

        jobs =
          Repo.all(
            from j in Record,
              where: j.status == :running and j.inserted_at < ^cutoff,
              lock: "FOR UPDATE"
          )

        Enum.flat_map(jobs, fn job ->
          update_records(job.id,
            status: :error,
            stage: "interrupted",
            message: "Interrupted before completion. Start the action again to retry."
          )
        end)
      end)

    Enum.each(records, &broadcast/1)
    Chat.recover_turns(booted_at)
  end

  defp broadcast(record), do: Chat.broadcast(record.project_id, {:job, present(record)})

  defp present(record) do
    record
    |> Map.take([:id, :kind, :stage, :fraction, :status, :message])
    |> Map.put(:slug, record.project_id)
  end
end
