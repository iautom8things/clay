defmodule Clay.Runner.Turn do
  @moduledoc """
  One hosted turn on control, in place of the local CLI port. `Clay.Agent` starts it under
  `Clay.TaskSup` and keeps its pid where a local turn keeps its port.

  It dispatches the message (`Clay.Runner.Dispatch.turn/3`) and tells the
  agent `{Clay.Runner.Turn, pid, :dispatched}`. Then it waits for the first
  of these, each read from what the chat consumer (`Clay.Runner.Replies`)
  has folded, so the turn's replies are in the chat before it ends:

    * `:done`, its own turn command acknowledged (an earlier turn's
      acknowledgement or `turn_completed` doesn't count);
    * `:stopped`, a `stopped` event, whose copy the consumer posted;
    * `:inactive`, the session no longer active, once the consumer has
      caught up with it or 30 seconds passed;
    * `:unconfirmed`, three minutes since `stop` was written, or since a
      deadline that found the turn acknowledged (the stop grace).

  It posts fixed copy for the last two, as for a refused dispatch
  (`Dispatch.refusal/1`, ending `:refused`), then tells the agent
  `{Clay.Runner.Turn, pid, {:ended, reason, deadline}}` and exits.

  `stop/1` writes `stop`; so does the turn's deadline, after which the
  ending's `deadline` names the limit that set it: `:turn`, the agent's, or
  `:lease`, the session's lease (otherwise it is nil). A deadline that finds
  the worker already acknowledged the turn, with only the fold to come, does
  neither, and waits for the fold for the stop grace at most. A stop before
  the turn is written ends it unwritten (`:stopped`).
  `cancel/1` writes `stop` and exits without a word to the agent, as does
  the agent going down.
  """

  import Ecto.Query

  alias Clay.{Chat, Project, Repo, Runner}
  alias Clay.Runner.{Dispatch, Replies}
  alias Clay.Sessions.Session

  @poll to_timeout(second: 5)
  @stop_grace to_timeout(minute: 3)
  @catch_up to_timeout(second: 30)
  @inactive "The design session closed before this turn finished. Your conversation is saved; send a message to continue."
  @unconfirmed "The design session didn't confirm that this turn ended, so Clay stopped waiting for it."

  @doc """
  Starts a turn for the calling agent. Options are `Dispatch.turn/3`'s, plus
  `:poll`, `:stop_grace` and `:catch_up`; `config :clay, Clay.Runner.Turn`
  gives defaults for any of them, which tests shorten.
  """
  @spec start(Project.t(), String.t(), keyword()) :: DynamicSupervisor.on_start_child()
  def start(%Project{} = project, text, opts \\ []) do
    agent = self()
    opts = Keyword.merge(Application.get_env(:clay, __MODULE__, []), opts)
    Task.Supervisor.start_child(Clay.TaskSup, fn -> run(agent, project, text, opts) end)
  end

  @doc "Writes `stop`; the turn ends as the worker finishes it, or after the stop grace."
  @spec stop(pid()) :: :ok
  def stop(pid) do
    send(pid, {__MODULE__, :stop})
    :ok
  end

  @doc "Writes `stop` and drops the turn without waiting."
  @spec cancel(pid()) :: :ok
  def cancel(pid) do
    send(pid, {__MODULE__, :cancel})
    :ok
  end

  defp run(agent, project, text, opts) do
    ref = Process.monitor(agent)

    state = %{
      agent: agent,
      agent_ref: ref,
      project: project,
      session_id: nil,
      seq: nil,
      limit: nil,
      stopping: false,
      deadline: nil,
      inactive: false,
      poll: Keyword.get(opts, :poll, @poll),
      stop_grace: Keyword.get(opts, :stop_grace, @stop_grace),
      catch_up: Keyword.get(opts, :catch_up, @catch_up)
    }

    case Dispatch.turn(project, text, Keyword.put(opts, :cancelled?, cancelled?(ref))) do
      {:ok, %{session_id: session_id, seq: seq, deadline: deadline, limit: limit}} ->
        send(agent, {__MODULE__, self(), :dispatched})
        :ok = Replies.subscribe(session_id)
        Process.send_after(self(), :deadline, max(deadline - now(), 0))
        wait(%{state | session_id: session_id, seq: seq, limit: limit})

      {:error, :cancelled} ->
        finish(state, :stopped)

      {:error, reason} ->
        Chat.append(project, :status, text: Dispatch.refusal(reason), level: "error")
        finish(state, :refused)
    end
  end

  # Called between the dispatch's polls: any request to stop, or the agent
  # going, abandons a turn not yet written.
  defp cancelled?(ref) do
    fn ->
      receive do
        {__MODULE__, _stop_or_cancel} -> true
        {:DOWN, ^ref, :process, _pid, _reason} -> true
      after
        0 -> false
      end
    end
  end

  defp wait(state) do
    case ending(state) do
      {:end, reason} ->
        finish(state, reason)

      {:wait, state} ->
        receive do
          {__MODULE__, :stop} -> wait(write_stop(state))
          {__MODULE__, :cancel} -> abandon(state)
          {:DOWN, ref, :process, _pid, _reason} when ref == state.agent_ref -> abandon(state)
          :deadline -> wait(at_deadline(state))
          :stop_grace -> settle(state, :unconfirmed)
          :caught_up -> settle(state, :inactive)
          {:runner_replies, _session_id, _folded} -> wait(state)
        after
          state.poll -> wait(state)
        end
    end
  end

  # A timer ran out: unless the turn ended meanwhile, it ends this way.
  defp settle(state, reason) do
    case ending(state) do
      {:end, ended} -> finish(state, ended)
      {:wait, state} -> finish(state, reason)
    end
  end

  defp ending(state) do
    folded = Replies.folded(state.session_id)

    cond do
      folded.acked >= state.seq ->
        {:end, :done}

      folded.stopped ->
        {:end, :stopped}

      active?(state.session_id) ->
        {:wait, state}

      folded.caught_up ->
        {:end, :inactive}

      state.inactive ->
        {:wait, state}

      true ->
        Process.send_after(self(), :caught_up, state.catch_up)
        {:wait, %{state | inactive: true}}
    end
  end

  # A turn the worker acknowledged is over: only its fold is still on the way,
  # so there is nothing to stop, but the stop grace still bounds the wait.
  defp at_deadline(state) do
    if worker_acked?(state) do
      Process.send_after(self(), :stop_grace, state.stop_grace)
      state
    else
      %{write_stop(state) | deadline: state.limit}
    end
  end

  defp worker_acked?(state) do
    acked =
      Repo.one(
        from s in "sessions",
          where: s.id == type(^state.session_id, Ecto.UUID),
          select: s.worker_command_ack
      )

    (acked || 0) >= state.seq
  end

  defp active?(session_id) do
    case Repo.get(Session, session_id) do
      %Session{state: :active, lease_expires_at: expires} ->
        DateTime.compare(expires, DateTime.utc_now()) == :gt

      _ ->
        false
    end
  end

  defp write_stop(%{stopping: true} = state), do: state

  defp write_stop(state) do
    _ = Runner.command(state.session_id, "stop", %{})
    Process.send_after(self(), :stop_grace, state.stop_grace)
    %{state | stopping: true}
  end

  defp abandon(state) do
    _ = write_stop(state)
    :ok
  end

  defp finish(state, reason) do
    copy =
      case reason do
        :inactive -> @inactive
        :unconfirmed -> @unconfirmed
        _ -> nil
      end

    if copy, do: Chat.append(state.project, :status, text: copy, level: "error")
    send(state.agent, {__MODULE__, self(), {:ended, reason, state.deadline}})
    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)
end
