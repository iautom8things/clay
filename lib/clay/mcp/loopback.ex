defmodule Clay.MCP.Loopback do
  @moduledoc """
  Clay's MCP tools for the hosted worker's Codex, on loopback.
  `Clay.Runner.Driver` starts and
  links it after bootstrap: Bandit on 127.0.0.1 with port 0, serving only
  `POST /mcp/<project key>` (`Clay.MCP.Loopback.Plug`) to a client that sends
  the session capability as its bearer token.

  Tool calls run one at a time, each in a task, in arrival order. Up to four
  wait behind the running one and any more get a busy error. Each has a
  deadline counted from its arrival, ten minutes by default, so a call queued
  behind a long one never starts after Codex has given up on it. `tools/call`
  is accepted only between `open/2` and `close/1`, while a turn's Codex runs;
  `initialize`, `ping` and `tools/list` are always answered. A result's
  pictures go out as small JPEGs (`Clay.MCP.Loopback.Pictures`).

  Options: `:key` (the project key in the path) and `:capability` (the
  bearer), both required; `:name` (this module; nil for none); `:deadline`
  and `:waiting`;
  and `:call`, a `fun.(name, args, key, project)` in place of
  `Clay.MCP.Tools.call/4` with a `Clay.MCP.WorkerActor`.
  """

  use GenServer

  alias Clay.MCP.{Server, Tools, WorkerActor}
  alias Clay.MCP.Loopback.Pictures

  @deadline to_timeout(minute: 10)
  @waiting 4

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "The listener's port, or nil when no loopback runs."
  @spec port(GenServer.server()) :: :inet.port_number() | nil
  def port(server \\ __MODULE__) do
    if GenServer.whereis(server), do: settings(server).port
  end

  @doc false
  def settings(server), do: GenServer.call(server, :settings)

  @doc "Accepts tool calls on `project`, the driver's restored project, until `close/1`."
  @spec open(GenServer.server(), Clay.Project.t()) :: :ok
  def open(server, project), do: GenServer.call(server, {:open, project})

  @doc "Refuses new tool calls, and fails the ones still waiting."
  @spec close(GenServer.server()) :: :ok
  def close(server), do: GenServer.call(server, :close)

  @doc """
  Returns once no call runs: the running one gets up to `grace` ms to
  finish, then its task is killed. Returns the OS pids of the commands open
  as each call since `open/2` or the last `await/2` was killed
  (`Clay.Process.os_pids/0`), whether by this wait, `kill/1` or a deadline:
  their ports close with the task, and their supervisors may still be
  stopping them.
  """
  @spec await(GenServer.server(), non_neg_integer()) :: [pos_integer()]
  def await(server, grace), do: GenServer.call(server, {:await, grace}, :infinity)

  @doc "Closes as `close/1` does and kills the running call now."
  @spec kill(GenServer.server()) :: :ok
  def kill(server), do: GenServer.cast(server, :kill)

  @doc false
  def call(server, key, name, args),
    do: GenServer.call(server, {:call, key, name, args}, :infinity)

  @impl GenServer
  def init(opts) do
    {:ok, listener} =
      Bandit.start_link(
        plug: {Clay.MCP.Loopback.Plug, self()},
        ip: {127, 0, 0, 1},
        port: 0,
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)

    {:ok,
     %{
       port: port,
       key: Keyword.fetch!(opts, :key),
       capability: Keyword.fetch!(opts, :capability),
       call: Keyword.get(opts, :call, &call_tool/4),
       deadline: Keyword.get(opts, :deadline, @deadline),
       max_waiting: Keyword.get(opts, :waiting, @waiting),
       project: nil,
       running: nil,
       waiting: [],
       awaiting: nil,
       stopped: []
     }}
  end

  defp call_tool(name, args, key, project),
    do: Tools.call(name, args, key, %WorkerActor{project: project})

  @impl GenServer
  def handle_call(:settings, _from, state),
    do: {:reply, Map.take(state, [:port, :key, :capability]), state}

  def handle_call({:open, project}, _from, state),
    do: {:reply, :ok, %{state | project: project, stopped: []}}

  def handle_call(:close, _from, state), do: {:reply, :ok, closed(state)}

  def handle_call({:await, _grace}, _from, %{running: nil} = state),
    do: {:reply, state.stopped, %{state | stopped: []}}

  def handle_call({:await, grace}, from, state) do
    ref = make_ref()
    timer = Process.send_after(self(), {:grace_over, ref}, grace)
    {:noreply, %{state | awaiting: {from, ref, timer}}}
  end

  def handle_call({:call, _key, _name, _args}, _from, %{project: nil} = state),
    do: {:reply, Server.tool_error("Clay's tools run only while a turn runs."), state}

  def handle_call({:call, key, name, args}, from, state) do
    id = make_ref()
    timer = Process.send_after(self(), {:deadline, id}, state.deadline)
    call = %{id: id, from: from, key: key, name: name, args: args, timer: timer, task: nil}

    cond do
      is_nil(state.running) ->
        {:noreply, run(call, state)}

      length(state.waiting) < state.max_waiting ->
        {:noreply, %{state | waiting: state.waiting ++ [call]}}

      true ->
        Process.cancel_timer(timer)

        {:reply, Server.tool_error("Clay is busy with other tool calls. Try again shortly."),
         state}
    end
  end

  @impl GenServer
  def handle_cast(:kill, state),
    do: {:noreply, state |> closed() |> stop_running(:ended) |> next()}

  @impl GenServer
  def handle_info({ref, result}, %{running: %{task: %Task{ref: ref}} = running} = state) do
    Process.demonitor(ref, [:flush])
    answer(running, result)
    {:noreply, next(%{state | running: nil})}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{running: %{task: %Task{ref: ref}} = running} = state
      ) do
    answer(running, Server.tool_error("Clay error in #{running.name}: #{inspect(reason)}"))
    {:noreply, next(%{state | running: nil})}
  end

  def handle_info({:deadline, id}, %{running: %{id: id}} = state),
    do: {:noreply, state |> stop_running(:deadline) |> next()}

  def handle_info({:deadline, id}, state) do
    {late, waiting} = Enum.split_with(state.waiting, &(&1.id == id))
    for call <- late, do: answer(call, stopped(call, :deadline, state))
    {:noreply, %{state | waiting: waiting}}
  end

  def handle_info({:grace_over, ref}, %{awaiting: {_from, ref, _timer}} = state),
    do: {:noreply, state |> stop_running(:ended) |> next()}

  def handle_info(_message, state), do: {:noreply, state}

  defp closed(state) do
    for waiting <- state.waiting,
        do: answer(waiting, Server.tool_error("The turn ended before `#{waiting.name}` ran."))

    %{state | project: nil, waiting: []}
  end

  defp run(call, %{call: fun, project: project} = state) do
    task =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        call.name
        |> Server.run_tool(fn -> fun.(call.name, call.args, call.key, project) end)
        |> Pictures.shrink()
      end)

    %{state | running: %{call | task: task}}
  end

  # A call that finished as it was stopped keeps its result.
  defp stop_running(%{running: nil} = state, _why), do: state

  # Killing the task closes the ports of the commands it started, so the
  # next caller of await gets their pids from just before.
  defp stop_running(%{running: running} = state, why) do
    pids = Clay.Process.os_pids()

    result =
      case Task.shutdown(running.task, :brutal_kill) do
        {:ok, result} -> result
        _ -> stopped(running, why, state)
      end

    answer(running, result)
    %{state | running: nil, stopped: state.stopped ++ pids}
  end

  defp stopped(call, :ended, _state),
    do: Server.tool_error("The turn ended, so `#{call.name}` was stopped.")

  defp stopped(call, :deadline, state),
    do:
      Server.tool_error(
        "`#{call.name}` was stopped: it didn't finish within #{div(state.deadline, 1000)} s of the call."
      )

  defp answer(call, result) do
    Process.cancel_timer(call.timer)
    GenServer.reply(call.from, result)
  end

  defp next(%{running: nil, awaiting: {from, _ref, timer}} = state) do
    Process.cancel_timer(timer)
    GenServer.reply(from, state.stopped)
    next(%{state | awaiting: nil, stopped: []})
  end

  defp next(%{running: nil, project: %{}, waiting: [call | waiting]} = state),
    do: run(call, %{state | waiting: waiting})

  defp next(state), do: state
end
