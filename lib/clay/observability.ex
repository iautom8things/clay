defmodule Clay.Observability do
  @moduledoc "Content-free stage telemetry and Clay's metrics."
  import Ecto.Query
  alias Clay.Observability.Metrics

  @ids ~w(tenant_id project_id session_id job_id)a
  @stages ~w(pipeline export import render normalize convert photogrammetry model)a
  @outcomes ~w(ok error exception timeout cancelled)a

  def context(metadata) do
    Map.new(@ids, fn key ->
      value = Map.get(metadata, key)

      {key,
       case Ecto.UUID.cast(value) do
         {:ok, id} -> id
         :error -> nil
       end}
    end)
  end

  def stage(stage, metadata, fun) when stage in @stages and is_function(fun, 0) do
    started = System.monotonic_time()
    previous = Logger.metadata()

    metadata =
      Map.merge(Map.new(previous), Map.reject(metadata, fn {_, value} -> is_nil(value) end))

    metadata = Map.put(context(metadata), :stage, stage)
    Logger.metadata(Map.to_list(context(metadata)))
    :telemetry.execute([:clay, :stage, :start], %{system_time: System.system_time()}, metadata)

    try do
      result = fun.()

      outcome =
        if match?({:error, _}, result) or match?({:cancel, _}, result), do: :error, else: :ok

      finish(started, Map.put(metadata, :outcome, outcome))
      result
    catch
      kind, reason ->
        finish(started, Map.put(metadata, :outcome, :exception))
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      Logger.reset_metadata(previous)
    end
  end

  def record(metric, value, metadata \\ %{}) when is_number(value) and value >= 0 do
    Metrics.fetch!(metric)
    context = context(Map.merge(Map.new(Logger.metadata()), metadata))

    :telemetry.execute([:clay, :metric], %{value: value}, Map.put(context, :metric, metric))
  end

  def valid_token_count?(value), do: is_integer(value) and value >= 0 and value <= 1_000_000_000

  def provider_usage(metadata, usage) do
    counts =
      for key <- ~w(ordinary_input cache_write cache_read output), into: %{} do
        value = Map.get(usage, key)
        {String.to_existing_atom(key), if(valid_token_count?(value), do: value)}
      end

    input = Enum.map(~w(ordinary_input cache_write cache_read)a, &counts[&1])
    total = if Enum.all?(input, &is_integer/1), do: Enum.sum(input)
    share = if total && total > 0, do: counts.cache_read / total
    cost = usage["estimated_cost_usd"]
    cost = if is_number(cost) and cost >= 0, do: cost

    :telemetry.execute(
      [:clay, :provider, :usage],
      Map.merge(counts, %{cache_read_share: share, cost_usd: cost}),
      context(metadata)
    )
  end

  def poll_queue do
    with_repo(fn ->
      oldest =
        Clay.Repo.one(
          from j in Oban.Job,
            where:
              j.state in ["available", "retryable", "scheduled"] and
                j.scheduled_at <= fragment("now()"),
            select: min(j.scheduled_at)
        )

      age =
        if oldest,
          do: max(DateTime.diff(DateTime.utc_now(), oldest, :millisecond), 0) / 1000,
          else: 0

      record(:queue_age, age)
    end)
  end

  def stages, do: @stages
  def outcomes, do: @outcomes

  # telemetry_poller drops a measurement for good once it raises, so a poll sits
  # out its turn while the repo is still starting or can't reach its database.
  defp with_repo(poll) do
    if Clay.Repo in Ecto.Repo.all_running(), do: poll.()
  rescue
    DBConnection.ConnectionError -> nil
  end

  defp finish(started, metadata) do
    :telemetry.execute(
      [:clay, :stage, :stop],
      %{duration: System.monotonic_time() - started},
      metadata
    )
  end
end
