defmodule Clay.Observability.Reporter do
  @moduledoc "Local bounded aggregates and optional configured metric sinks."
  use GenServer
  require Logger
  alias Clay.Observability.{Aggregate, Metrics}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def snapshot, do: GenServer.call(__MODULE__, :snapshot)
  def flush, do: GenServer.call(__MODULE__, :flush)
  def stats, do: GenServer.call(__MODULE__, :stats)

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    :telemetry.detach(__MODULE__)

    queue = %{
      table: :ets.new(__MODULE__, [:ordered_set, :public]),
      counters: :atomics.new(2, signed: false),
      capacity: Keyword.get(opts, :capacity, 1024)
    }

    {:ok, supervisor} = Task.Supervisor.start_link(name: Clay.Observability.SinkSupervisor)
    drain_interval = Keyword.get(opts, :drain_interval, to_timeout(millisecond: 100))
    export_interval = Keyword.get(opts, :export_interval, to_timeout(minute: 1))
    Process.send_after(self(), :drain, drain_interval)
    Process.send_after(self(), :export, export_interval)

    :ok =
      :telemetry.attach_many(
        __MODULE__,
        [
          [:clay, :metric],
          [:clay, :stage, :stop],
          [:clay, :provider, :usage],
          [:clay, :usage, :breaker, :page],
          [:clay, :fit_claims, :limit_breach],
          [:clay, :template_router, :route],
          [:clay, :template_router, :answer],
          [:phoenix, :endpoint, :stop],
          [:phoenix, :error_rendered]
        ],
        &__MODULE__.handle_event/4,
        queue
      )

    {:ok,
     %{
       series: %{},
       batch: %{},
       running: %{},
       queue: queue,
       supervisor: supervisor,
       drain_interval: drain_interval,
       export_interval: export_interval,
       sink_timeout: Keyword.get(opts, :sink_timeout, to_timeout(second: 5)),
       sinks: Keyword.get(opts, :sinks, Application.get_env(:clay, :metrics_sinks, []))
     }}
  end

  def handle_event([:clay, :metric], %{value: value}, %{metric: id} = metadata, queue) do
    definition = Metrics.fetch!(id)

    sample = %{
      name: definition.name,
      value: value,
      unit: definition.unit,
      labels: Metrics.labels(definition, metadata)
    }

    enqueue(queue, sample)
  end

  def handle_event([:clay, :stage, :stop], measurements, metadata, _pid) do
    Logger.info(
      %{
        event: :stage_finished,
        duration_ms:
          System.convert_time_unit(measurements.duration, :native, :microsecond) / 1000,
        stage: metadata.stage,
        outcome: metadata.outcome
      }
      |> Map.merge(Map.take(metadata, [:upstream_outcome, :settlement_outcome]))
      |> Map.merge(Clay.Observability.context(metadata))
    )
  end

  def handle_event([:clay, :provider, :usage], measurements, metadata, _pid) do
    Logger.info(
      Map.merge(measurements, Clay.Observability.context(metadata))
      |> Map.put(:event, :provider_usage)
    )
  end

  def handle_event([:clay, :usage, :breaker, :page], %{count: count}, _metadata, queue) do
    enqueue(queue, %{name: "UsageBreakerTrips", value: count, unit: :unit, labels: %{}})
  end

  def handle_event([:clay, :fit_claims, :limit_breach], %{count: count}, _metadata, queue) do
    enqueue(queue, %{name: "FitCreditClaimLimitBreaches", value: count, unit: :unit, labels: %{}})
  end

  def handle_event([:clay, :template_router, :route], _measurements, %{outcome: outcome}, queue) do
    enqueue(queue, %{name: "TemplateRoutes", value: 1, unit: :unit, labels: %{}})

    if outcome == :template,
      do: enqueue(queue, %{name: "TemplateOffers", value: 1, unit: :unit, labels: %{}})
  end

  def handle_event([:clay, :template_router, :answer], _measurements, %{answer: answer}, queue) do
    name = if answer == :used, do: "TemplateOffersUsed", else: "TemplateOffersDeclined"
    enqueue(queue, %{name: name, value: 1, unit: :unit, labels: %{}})
  end

  def handle_event([:phoenix, :endpoint, :stop], measurements, %{conn: conn}, _pid) do
    if is_integer(conn.status) and conn.status in 500..599 and not rendered_error?(conn),
      do: Clay.Observability.record(:web_5xx, 1)

    Logger.info(%{
      event: :request_finished,
      method: conn.method,
      status: conn.status,
      duration_ms: System.convert_time_unit(measurements.duration, :native, :microsecond) / 1000
    })
  end

  def handle_event([:phoenix, :error_rendered], _measurements, %{status: status}, _pid)
      when is_integer(status) and status in 500..599,
      do: Clay.Observability.record(:web_5xx, 1)

  def handle_event(_, _, _, _), do: :ok

  defp rendered_error?(%{assigns: %{kind: kind, reason: _, stack: _}})
       when kind in [:error, :exit, :throw], do: true

  defp rendered_error?(_conn), do: false

  defp enqueue(queue, sample) do
    if :atomics.add_get(queue.counters, 1, 1) <= queue.capacity do
      :ets.insert(queue.table, {System.unique_integer([:monotonic, :positive]), sample})
    else
      :atomics.sub(queue.counters, 1, 1)
      :atomics.add(queue.counters, 2, 1)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp drain(state) do
    Enum.reduce(1..state.queue.capacity, state, fn _, state ->
      case :ets.first(state.queue.table) do
        :"$end_of_table" ->
          state

        key ->
          [{^key, sample}] = :ets.take(state.queue.table, key)
          :atomics.sub(state.queue.counters, 1, 1)

          %{
            state
            | series: Aggregate.add(state.series, sample),
              batch: Aggregate.add(state.batch, sample)
          }
      end
    end)
  end

  defp export(state) do
    if state.batch == %{} do
      state
    else
      running =
        Enum.reduce(Enum.with_index(state.sinks), state.running, fn {{sink, opts}, index},
                                                                    running ->
          if Enum.any?(running, fn {_, export} -> export.index == index end) do
            running
          else
            batch = Map.values(state.batch)

            exporter = fn ->
              try do
                sink.emit_batch(batch, opts)
              catch
                _, _ -> {:error, :sink_failed}
              end
            end

            task =
              Task.Supervisor.async_nolink(state.supervisor, exporter, shutdown: :brutal_kill)

            timer = Process.send_after(self(), {:deadline, task.ref}, state.sink_timeout)
            Map.put(running, task.ref, %{task: task, timer: timer, index: index})
          end
        end)

      %{state | batch: %{}, running: running}
    end
  end

  @impl GenServer
  def handle_info(:drain, state) do
    Process.send_after(self(), :drain, state.drain_interval)
    {:noreply, drain(state)}
  end

  def handle_info(:export, state) do
    Process.send_after(self(), :export, state.export_interval)
    {:noreply, state |> drain() |> export()}
  end

  def handle_info({:deadline, ref}, state) when is_map_key(state.running, ref) do
    Process.exit(state.running[ref].task.pid, :kill)
    complete(ref, {:error, :timeout}, state)
  end

  def handle_info({ref, result}, state) when is_map_key(state.running, ref),
    do: complete(ref, result, state)

  def handle_info({:DOWN, ref, :process, _, _}, state) when is_map_key(state.running, ref),
    do: complete(ref, {:error, :sink_failed}, state)

  def handle_info({:EXIT, supervisor, reason}, %{supervisor: supervisor} = state),
    do: {:stop, reason, state}

  def handle_info(_, state), do: {:noreply, state}

  defp complete(ref, result, state) do
    Process.cancel_timer(state.running[ref].timer)
    Process.demonitor(ref, [:flush])
    if result != :ok, do: Logger.warning(%{event: :metric_sink_failed})
    {:noreply, %{state | running: Map.delete(state.running, ref)}}
  end

  @impl GenServer
  def handle_call(:flush, _from, state), do: {:reply, :ok, state |> drain() |> export()}

  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       pending: :atomics.get(state.queue.counters, 1),
       dropped: :atomics.get(state.queue.counters, 2),
       capacity: state.queue.capacity,
       exports: map_size(state.running)
     }, state}
  end

  @impl GenServer
  def handle_call(:snapshot, _from, state) do
    state = drain(state)

    snapshot =
      Map.new(state.series, fn {key, aggregate} ->
        sorted = Enum.sort(aggregate.samples)
        quantile = fn q -> Enum.at(sorted, max(ceil(length(sorted) * q) - 1, 0)) end

        {key,
         aggregate
         |> Map.drop([:samples, :name, :unit, :labels])
         |> Map.merge(%{p50: quantile.(0.5), p95: quantile.(0.95)})}
      end)

    {:reply, snapshot, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    :telemetry.detach(__MODULE__)
    Supervisor.stop(state.supervisor)
    :ok
  catch
    :exit, _ -> :ok
  end
end
