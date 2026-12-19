defmodule Clay.ServiceLog do
  @moduledoc false
  use GenServer
  require Logger

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl GenServer
  def init(opts) do
    opts = Keyword.merge(Application.get_env(:clay, __MODULE__, []), opts)

    state = %{
      path: Keyword.fetch!(opts, :path),
      max_bytes: Keyword.get(opts, :max_bytes, 10 * 1024 * 1024),
      keep: Keyword.get(opts, :keep, 5),
      interval: Keyword.get(opts, :interval, to_timeout(minute: 1))
    }

    send(self(), :rotate)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:rotate, state) do
    try do
      case File.stat(state.path) do
        {:ok, %{size: size}} when size >= state.max_bytes -> rotate(state)
        _ -> :ok
      end
    rescue
      _error in [File.Error, File.CopyError, File.RenameError] ->
        Logger.warning("Clay service log rotation failed")
    end

    Process.send_after(self(), :rotate, state.interval)
    {:noreply, state}
  end

  defp rotate(state) do
    for index <- state.keep..1//-1 do
      archive = "#{state.path}.#{index}"

      if File.exists?(archive) do
        if index == state.keep,
          do: File.rm!(archive),
          else: File.rename!(archive, "#{state.path}.#{index + 1}")
      end
    end

    # launchd keeps stdout/stderr open. Truncate their inode instead of renaming it.
    File.cp!(state.path, "#{state.path}.1")
    File.write!(state.path, "")
  end
end
