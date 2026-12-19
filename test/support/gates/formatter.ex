defmodule Clay.Gates.Formatter do
  @moduledoc false
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl GenServer
  def init(_opts), do: {:ok, []}

  @impl GenServer
  def handle_cast({:test_finished, %{tags: %{gate_check: _}} = test}, tests) do
    {:noreply, [test | tests]}
  end

  def handle_cast({:suite_finished, _times}, tests) do
    IO.puts("\nLaunch gates")

    for test <- Enum.sort_by(tests, & &1.tags.gate_check) do
      {status, reason} = status(test.state)

      title =
        String.replace_prefix(Atom.to_string(test.name), "test #{test.tags.gate_check} ", "")

      IO.puts("#{test.tags.gate_check} #{status} #{title}#{reason}")
    end

    counts = Enum.frequencies_by(tests, fn test -> elem(status(test.state), 0) end)
    IO.puts("Gate checks: #{inspect(counts)}")
    {:noreply, tests}
  end

  def handle_cast(_event, tests), do: {:noreply, tests}

  defp status(nil), do: {"PASS", ""}
  defp status({:skipped, reason}), do: {"PENDING", " | #{reason}"}
  defp status({:excluded, reason}), do: {"EXCLUDED", " | #{inspect(reason)}"}
  defp status(_), do: {"FAIL", ""}
end
