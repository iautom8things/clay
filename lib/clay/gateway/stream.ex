defmodule Clay.Gateway.Stream do
  @moduledoc "Drains a reserved upstream request and commits its settlement independently of the client."

  @doc """
  The trusted upstream returns credits, provider_request_id and optional
  Responses API usage at its terminal event. `upstream` is `:cancelled` for a
  request cut before it was forwarded.
  """
  def run(reservation, upstream, supervisor, timeout) do
    report =
      Clay.Observability.stage(
        :model,
        reservation,
        fn ->
          do_run(reservation, upstream, supervisor, timeout)
        end,
        result_metadata: fn report ->
          Map.take(report, [:outcome, :upstream_outcome, :settlement_outcome])
        end
      )

    report.result
  end

  @doc """
  Cuts the stream `owner` runs (the process in `run/4`): its upstream is
  killed, which closes the provider connection. A reservation that carries
  `:cut_bound` (its counted input and output limit) settles
  `Clay.Gateway.Tokens.cut_credits/3` for the time since it was sent, any other
  its full hold, as for a timeout. A terminal reply already in settles as
  usual, and a request not yet forwarded settles zero.
  """
  def cancel(owner), do: send(owner, :gateway_cancel)

  defp do_run(reservation, upstream, supervisor, timeout) do
    {outcome, known_provider} = forward(upstream, supervisor, timeout)

    {credits, provider, upstream_outcome} =
      case outcome do
        {:ok, {:ok, %{credits: credits, provider_request_id: provider}}} ->
          {credits, provider, :ok}

        {:ok, {:error, %{provider_request_id: provider}}} ->
          {reservation.credits, provider, :error}

        :unsent ->
          {Decimal.new(0), nil, :cancelled}

        {:cancelled, elapsed} ->
          {cut_credits(reservation, elapsed), known_provider, :cancelled}

        nil ->
          {reservation.credits, known_provider, :timeout}

        {:exit, _} ->
          {reservation.credits, known_provider, :exception}

        _ ->
          {reservation.credits, known_provider, :error}
      end

    result =
      case Clay.Gateway.Repo.query(
             "SELECT public.settle($1::uuid, $2::uuid, $3::numeric, 0::bigint, $4::text)",
             [
               Ecto.UUID.dump!(reservation.tenant_id),
               Ecto.UUID.dump!(reservation.id),
               credits,
               provider
             ]
           ) do
        {:ok, %{rows: [[%{"state" => "settled"}]]}} -> :ok
        _ -> {:error, {:settlement_failed, %{credits: credits, provider_request_id: provider}}}
      end

    case outcome do
      {:ok, {:ok, terminal}} -> Clay.Gateway.Usage.record(reservation, terminal)
      _ -> :ok
    end

    settlement_outcome = if result == :ok, do: :ok, else: :error

    %{
      result: result,
      outcome: if(upstream_outcome == :ok, do: settlement_outcome, else: upstream_outcome),
      upstream_outcome: upstream_outcome,
      settlement_outcome: settlement_outcome
    }
  end

  defp cut_credits(%{cut_bound: %{input_tokens: input, max_output_tokens: output}} = r, elapsed),
    do: Decimal.min(r.credits, Clay.Gateway.Tokens.cut_credits(input, output, elapsed))

  defp cut_credits(reservation, _elapsed), do: reservation.credits

  defp forward(:cancelled, _supervisor, _timeout), do: {:unsent, nil}

  # A cancel that comes before the upstream starts forwards nothing.
  defp forward(upstream, supervisor, timeout) do
    receive do
      :gateway_cancel -> {:unsent, nil}
    after
      0 ->
        owner = self()
        sent = System.monotonic_time(:millisecond)

        task =
          Task.Supervisor.async_nolink(supervisor, fn ->
            if is_function(upstream, 1), do: upstream.(owner), else: upstream.()
          end)

        outcome = await(task, timeout, sent)

        known_provider =
          receive do
            {:gateway_provider, pid, id} when pid == task.pid -> id
          after
            0 -> nil
          end

        {outcome, known_provider}
    end
  end

  defp await(%Task{ref: ref} = task, timeout, sent) do
    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {:ok, result}

      {:DOWN, ^ref, :process, _pid, reason} ->
        {:exit, reason}

      :gateway_cancel ->
        elapsed = System.monotonic_time(:millisecond) - sent
        Task.shutdown(task, :brutal_kill) || {:cancelled, elapsed}
    after
      timeout -> Task.shutdown(task, :brutal_kill)
    end
  end
end
