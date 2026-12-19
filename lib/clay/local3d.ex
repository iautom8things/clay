defmodule Clay.Local3D do
  @moduledoc """
  Single photo to 3D on this Mac, through a resident `clay-local3d --serve`
  worker (Hunyuan3D-2mini on the Apple GPU).

  Loading the model costs about a minute, so the worker starts on the first
  request, keeps the model in memory, and exits after 15 idle minutes to give
  the memory back. Requests run one at a time; later ones wait in line.
  """

  use GenServer

  require Logger

  @idle to_timeout(minute: 15)

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Returns `{:ok, done_event}` or `{:error, message}`. Progress events go to `on_event`."
  def generate(image, out, on_event \\ fn _ -> :ok end) do
    with :ok <- Clay.Hosted.mac_only() do
      GenServer.call(__MODULE__, {:generate, image, out, on_event}, to_timeout(minute: 20))
    end
  end

  def available?,
    do: Clay.Hosted.mac?() and File.exists?(Path.join(project(), "vendor/Hunyuan3D-2"))

  defp project, do: Application.fetch_env!(:clay, :local3d_project)

  @impl GenServer
  def init(:ok),
    do: {:ok, %{port: nil, current: nil, queue: :queue.new(), partial: "", idle: nil, timer: nil}}

  @impl GenServer
  def handle_call({:generate, image, out, on_event}, from, state) do
    case Clay.Hosted.mac_only() do
      :ok ->
        state = %{state | queue: :queue.in({from, image, out, on_event}, state.queue)}
        {:noreply, next(state)}

      error ->
        {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    if byte_size(state.partial) + byte_size(chunk) > Clay.Process.max_line() do
      {:noreply, fail(state, "local 3D stdout line limit exceeded")}
    else
      {:noreply, %{state | partial: state.partial <> chunk}}
    end
  end

  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    if byte_size(state.partial) + byte_size(chunk) > Clay.Process.max_line() do
      {:noreply, fail(state, "local 3D stdout line limit exceeded")}
    else
      line = state.partial <> chunk
      state = %{state | partial: ""}

      case {Jason.decode(line), state.current} do
        {{:ok, %{"event" => "done"} = done}, {from, _}} ->
          if state.timer, do: Process.cancel_timer(state.timer)
          GenServer.reply(from, {:ok, done})
          {:noreply, next(%{state | current: nil})}

        {{:ok, %{"event" => "error", "message" => msg}}, {from, _}} ->
          if state.timer, do: Process.cancel_timer(state.timer)
          GenServer.reply(from, {:error, msg})
          {:noreply, next(%{state | current: nil})}

        {{:ok, %{"event" => _} = event}, {_, on_event}} ->
          on_event.(event)
          {:noreply, state}

        _ ->
          {:noreply, state}
      end
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    Logger.warning("clay-local3d exited with status #{status}")

    if state.current,
      do: GenServer.reply(elem(state.current, 0), {:error, "local 3D worker exited (#{status})"})

    {:noreply, next(%{state | port: nil, current: nil, partial: ""})}
  end

  def handle_info({:request_deadline, from}, %{current: {from, _}} = state) do
    {:noreply, fail(state, "local 3D request timed out")}
  end

  def handle_info(:idle, %{current: nil} = state) do
    if state.port, do: Clay.Process.stop(state.port)
    {:noreply, %{state | port: nil, idle: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp next(%{current: nil} = state) do
    if state.idle, do: Process.cancel_timer(state.idle)
    state = %{state | idle: nil}

    case :queue.out(state.queue) do
      {{:value, {from, image, out, on_event}}, queue} ->
        state = ensure_port(%{state | queue: queue})
        Port.command(state.port, [Jason.encode!(%{image: image, out: out}), "\n"])

        timer =
          Process.send_after(
            self(),
            {:request_deadline, from},
            Application.get_env(:clay, :local3d_timeout, to_timeout(minute: 15))
          )

        %{state | current: {from, on_event}, timer: timer}

      {:empty, _} ->
        %{state | idle: if(state.port, do: Process.send_after(self(), :idle, @idle))}
    end
  end

  defp next(state), do: state

  defp ensure_port(%{port: nil} = state) do
    uv = System.find_executable("uv") || Path.expand("~/.local/bin/uv")

    port =
      Clay.Process.open(uv, ["run", "--quiet", "--project", project(), "clay-local3d", "--serve"],
        line: Clay.Process.max_line(),
        timeout: to_timeout(hour: 1)
      )

    %{state | port: port}
  end

  defp ensure_port(state), do: state

  defp fail(state, message) do
    if state.timer, do: Process.cancel_timer(state.timer)
    if state.port, do: Clay.Process.stop(state.port)
    if state.current, do: GenServer.reply(elem(state.current, 0), {:error, message})
    next(%{state | port: nil, current: nil, partial: "", timer: nil})
  end

  @impl GenServer
  def terminate(_reason, state) do
    if state.port, do: Clay.Process.stop(state.port)
    :ok
  end
end
