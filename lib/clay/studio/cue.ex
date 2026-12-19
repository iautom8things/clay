defmodule Clay.Studio.Cue do
  @moduledoc "An admitted row in an authenticated studio turn. Sequence is shared by its feeds."
  @derive Jason.Encoder
  @enforce_keys [
    :project_id,
    :feed_id,
    :turn_id,
    :generation,
    :seq,
    :at_ms,
    :kind,
    :targets,
    :result
  ]
  defstruct @enforce_keys ++ [tool_call_id: nil]

  @kinds ~w(usage phase tool_started tool_completed tool_failed render_started part_completed part_failed render_completed render_failed turn_completed turn_stopped turn_failed sheet check note ask copy reply measure look)a

  def validate(attrs) when is_map(attrs) do
    with turn when is_binary(turn) and byte_size(turn) in 1..128 <- attrs[:turn_id],
         feed when is_binary(feed) and byte_size(feed) in 1..64 <- attrs[:feed_id],
         gen when is_integer(gen) and gen in 0..9_007_199_254_740_991 <- attrs[:generation],
         kind when kind in @kinds <- attrs[:kind],
         targets when is_list(targets) and length(targets) <= 100 <- attrs[:targets],
         true <- Map.has_key?(attrs, :result),
         call <- attrs[:tool_call_id],
         true <- is_nil(call) or (is_binary(call) and byte_size(call) in 1..128),
         {:ok, bytes} <- Jason.encode(Map.take(attrs, [:result, :targets])),
         true <- byte_size(bytes) <= 8192 do
      {:ok,
       Map.take(attrs, [:turn_id, :feed_id, :generation, :kind, :targets, :result, :tool_call_id])}
    else
      _ -> {:error, :invalid_cue}
    end
  end

  def validate(_attrs), do: {:error, :invalid_cue}

  def terminal?(kind), do: kind in [:turn_completed, :turn_stopped, :turn_failed]
end
