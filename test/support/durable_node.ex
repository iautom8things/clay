defmodule Clay.DurableNode do
  @moduledoc false
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  # Trapping exits runs terminate/2, which kills the VM, when the test's
  # supervisor stops this process.
  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    port =
      Port.open({:spawn_executable, System.find_executable("mix")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 1_000_000},
        args: [
          "run",
          "--no-compile",
          "--no-start",
          Keyword.get(opts, :script, "test/support/durable_node.exs")
        ],
        env:
          Enum.map(Keyword.fetch!(opts, :env), fn {k, v} ->
            {String.to_charlist(k), String.to_charlist(v)}
          end)
      ])

    {:ok, %{port: port, owner: Keyword.fetch!(opts, :owner)}}
  end

  @impl GenServer
  def handle_info({port, {:data, {:eol, "DURABLE " <> json}}}, %{port: port} = state) do
    send(state.owner, {:durable_node, self(), Jason.decode!(json)})
    {:noreply, state}
  end

  def handle_info({port, {:data, {:eol, line}}}, %{port: port} = state) do
    send(state.owner, {:durable_log, self(), line})
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    send(state.owner, {:durable_exit, self(), status})
    {:stop, :normal, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_, state) do
    case Port.info(state.port, :os_pid) do
      {:os_pid, pid} ->
        System.cmd("/bin/kill", ["-KILL", Integer.to_string(pid)])
        Port.close(state.port)

      nil ->
        :ok
    end
  end
end
