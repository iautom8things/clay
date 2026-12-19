defmodule Clay.KillSwitch do
  @moduledoc "Durable emergency admission closure, capability revocation and sandbox stops."
  import Ecto.Query
  alias Clay.{Authz, Repo}
  alias Clay.KillSwitch.State
  alias Clay.Sandbox.{Attempt, Launcher, Worker}
  alias Clay.Sessions.Session

  @containment_timeout to_timeout(second: 40)

  @doc "Holds the admission lock until the caller's transaction commits."
  def admit! do
    if Repo.one!(from s in State, where: s.id == 1, lock: "FOR SHARE").closed,
      do: Repo.rollback(:admission_disabled)

    :ok
  end

  @doc "Commits containment before requesting stops. Unconfirmed tasks remain pending."
  def activate(scope) do
    deadline = System.monotonic_time(:millisecond) + to_timeout(second: 45)

    with :ok <- control_role(),
         {:ok, {state, tasks}} <- contain(scope) do
      Clay.TaskSup
      |> Task.Supervisor.async_stream_nolink(
        tasks,
        &stop_until(&1, deadline),
        max_concurrency: 10,
        timeout: to_timeout(second: 45),
        on_timeout: :kill_task
      )
      |> Stream.run()

      {:ok, report(state)}
    end
  end

  defp stop_until(id, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      task = Task.async(fn -> Launcher.reconcile(id) end)
      Task.yield(task, remaining) || Task.shutdown(task, :brutal_kill)
    end
  end

  defp contain(scope) do
    deadline = System.monotonic_time(:millisecond) + @containment_timeout

    Repo.transaction(
      fn ->
        state =
          Repo.one!(from(s in State, where: s.id == 1, lock: "FOR UPDATE"),
            timeout: @containment_timeout,
            deadline: deadline
          )

        authorize!(scope)
        now = DateTime.utc_now()

        state =
          if state.closed do
            state
          else
            state
            |> Ecto.Changeset.change(
              closed: true,
              activated_at: now,
              activated_by: scope.user.id
            )
            |> Repo.update!()
          end

        Repo.update_all(
          from(a in Attempt, where: is_nil(a.terminal_at) and is_nil(a.stop_requested_at)),
          set: [state: :stopping, stop_requested_at: now, updated_at: now]
        )

        Repo.update_all(from(s in Session, where: s.state == :active),
          set: [state: :inactive, updated_at: now]
        )

        tasks =
          Repo.all(from a in Attempt, where: is_nil(a.terminal_at), order_by: a.id, select: a.id)

        Enum.each(tasks, fn id -> %{"attempt_id" => id} |> Worker.new() |> Oban.insert!() end)

        {state, tasks}
      end,
      timeout: @containment_timeout,
      deadline: deadline
    )
  end

  @doc "Reopens admission only after every attempt has terminal evidence. Old sessions stay revoked."
  def resume(scope) do
    with :ok <- control_role() do
      Repo.transaction(fn ->
        state = Repo.one!(from s in State, where: s.id == 1, lock: "FOR UPDATE")
        authorize!(scope)

        if Repo.exists?(from a in Attempt, where: is_nil(a.terminal_at)),
          do: Repo.rollback(:tasks_pending)

        state |> Ecto.Changeset.change(closed: false) |> Repo.update!() |> report()
      end)
    end
  end

  def status(scope) do
    with :ok <- control_role(),
         :ok <- Authz.authorize(scope, :write, :kill_switch) do
      {:ok, report(Repo.get!(State, 1))}
    end
  end

  defp report(state) do
    %{
      admission_disabled: state.closed,
      activated_at: state.activated_at,
      activated_by: state.activated_by,
      pending_attempts:
        Repo.all(from a in Attempt, where: is_nil(a.terminal_at), order_by: a.id, select: a.id)
    }
  end

  defp authorize!(scope) do
    case Authz.authorize(scope, :write, :kill_switch) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp control_role do
    if Clay.Hosted.role() == :control, do: :ok, else: {:error, :forbidden}
  end
end
