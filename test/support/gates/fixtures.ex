defmodule Clay.Gates.Fixtures do
  @moduledoc false

  def canary, do: "CLAY_GATE_CANARY_#{System.unique_integer([:positive])}"

  def request do
    %{
      "model" => "gpt-6.1-sol",
      "stream" => true,
      "store" => false,
      "background" => false,
      "instructions" => "You are Clay's design agent. Use only the registered Clay tools.",
      "input" => [%{"role" => "user", "content" => "Design a small storage tray."}],
      "tools" => [
        %{
          "type" => "function",
          "name" => "clay_view",
          "parameters" => %{"type" => "object", "properties" => %{}}
        }
      ],
      "max_output_tokens" => 32_000
    }
  end
end
