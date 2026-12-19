defmodule Clay.FailingChatRepo do
  @moduledoc false

  def insert(private, log: false, telemetry_event: nil) do
    text = private.entry["text"]

    if String.ends_with?(text, "returned") do
      {:error, Ecto.Changeset.add_error(Ecto.Changeset.change(private), :entry, text)}
    else
      raise text
    end
  end
end
