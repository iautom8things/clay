defmodule Clay.Runner.Outbox do
  @moduledoc false

  def load(path, session_id) do
    case File.read(path) do
      {:ok, json} ->
        case Jason.decode!(json) do
          %{"session_id" => ^session_id, "next_seq" => _, "event_ack" => _, "pending" => _} =
              state ->
            state

          _ ->
            raise "Runner outbox belongs to a different session"
        end

      {:error, :enoent} ->
        %{"session_id" => session_id, "next_seq" => 1, "event_ack" => 0, "pending" => []}

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: path
    end
  end

  def save(path, state) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path <> ".tmp", Jason.encode!(state), [:sync])
    File.chmod!(path <> ".tmp", 0o600)
    File.rename!(path <> ".tmp", path)
    state
  end

  def acknowledge(state, reply, sent_sequence) do
    with :ok <- Clay.Runner.Protocol.acknowledgement(reply, state["event_ack"], sent_sequence) do
      ack = reply["event_ack"]

      {:ok,
       state
       |> Map.put("event_ack", ack)
       |> Map.update!("pending", &Enum.reject(&1, fn event -> event["seq"] <= ack end))}
    end
  end
end
