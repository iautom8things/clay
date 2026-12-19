defmodule Clay.Gates.FrameFuzz do
  @moduledoc """
  A bounded fuzz target for the future :444 decoder, without choosing its wire format.

  The caller normalizes decode results to `{:ok, frames, remainder}` or
  `{:error, reason}` and supplies the real encoder's valid frames as seeds.
  """

  def corpus(opts \\ []) do
    limit = Keyword.get(opts, :max_bytes, 4096)
    count = Keyword.get(opts, :cases, 256)
    seed = Keyword.get(opts, :seed, 36)
    seeds = Keyword.get(opts, :seeds, [])

    unless limit in 1..1_048_576 and count in 0..10_000 and length(seeds) <= 16 and
             Enum.all?(seeds, &(is_binary(&1) and byte_size(&1) <= limit)) do
      raise ArgumentError, "fuzz corpus exceeds its input limits"
    end

    fixed = [
      <<>>,
      <<0>>,
      <<255, 254, 192, 128>>,
      <<0xFFFFFFFF::32>>,
      <<limit + 1::32>>,
      "{\"type\":\"unknown\"}",
      "{\"type\":\"progress\",\"type\":\"usage\"}",
      "{\"text\":\"<script>alert(1)</script>\"}",
      String.duplicate("[", 100) <> String.duplicate("]", 100),
      :binary.copy(<<0>>, limit),
      :binary.copy(<<255>>, limit + 1)
    ]

    mutations =
      Enum.flat_map(seeds, fn frame ->
        size = byte_size(frame)
        lengths = Enum.uniq([0, min(1, size), div(size, 2), max(size - 1, 0)])
        truncated = for n <- lengths, do: binary_part(frame, 0, n)
        [frame, frame <> frame, frame <> <<255>> | truncated]
      end)

    {random, _state} =
      Enum.map_reduce(
        List.duplicate(nil, count),
        :rand.seed_s(:exsss, {seed, seed + 1, seed + 2}),
        fn _, state ->
          {size, state} = :rand.uniform_s(limit + 2, state)
          :rand.bytes_s(size - 1, state)
        end
      )

    Enum.uniq(fixed ++ mutations ++ random)
  end

  def run(decoder, supervisor, opts \\ []) when is_function(decoder, 1) do
    timeout = Keyword.get(opts, :timeout, to_timeout(millisecond: 100))
    max_output = Keyword.get(opts, :max_output_bytes, 65_536)

    opts
    |> corpus()
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, 0}, fn {input, index}, {:ok, count} ->
      task = Task.Supervisor.async_nolink(supervisor, fn -> invoke(decoder, input) end)

      result =
        case Task.yield(task, timeout) do
          nil ->
            Task.shutdown(task, :brutal_kill)
            nil

          result ->
            result
        end

      case check(result, input, max_output) do
        :ok -> {:cont, {:ok, count + 1}}
        reason -> {:halt, {:error, %{index: index, input: Base.encode16(input), reason: reason}}}
      end
    end)
  end

  defp invoke(decoder, input) do
    try do
      {:decoded, decoder.(input)}
    rescue
      error -> {:crashed, Exception.message(error)}
    catch
      kind, reason -> {:crashed, {kind, reason}}
    end
  end

  defp check({:ok, {:decoded, result}}, input, max) do
    if :erlang.external_size(result) > max do
      :output_budget_exceeded
    else
      validate(result, input)
    end
  end

  defp check({:ok, {:crashed, error}}, _input, _max), do: {:decoder_crashed, error}
  defp check(nil, _input, _max), do: :decoder_timeout
  defp check({:exit, reason}, _input, _max), do: {:decoder_exit, reason}
  defp check(_result, _input, _max), do: :invalid_decoder_result

  defp validate({:error, _}, _input), do: :ok

  defp validate({:ok, frames, rest}, input)
       when is_list(frames) and is_binary(rest) do
    cond do
      byte_size(rest) > byte_size(input) ->
        :invalid_remainder

      binary_part(input, byte_size(input) - byte_size(rest), byte_size(rest)) != rest ->
        :invalid_remainder

      true ->
        :ok
    end
  end

  defp validate(_result, _input), do: :invalid_decoder_result
end
