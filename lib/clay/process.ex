defmodule Clay.Process do
  @moduledoc """
  Bounded external commands. A Python 3 supervisor owns the command's process
  group, sends TERM then KILL, and reaps the command before reporting its exit.
  Closing the port or losing its owner also stops the group through stdin EOF.
  Exit 124 means deadline, 125 output limit, and 143 cancellation.

  `:address_space` caps the command's virtual memory in bytes (RLIMIT_AS, set
  in the child before exec); `:infinity` leaves it uncapped. The default is
  config `:command_address_space`, from `CLAY_COMMAND_ADDRESS_SPACE`, and is
  unset outside the design worker.
  """

  @timeout to_timeout(minute: 10)
  @kill_after to_timeout(second: 1)
  @max_output 16 * 1024 * 1024
  @max_line 1024 * 1024
  # Agent CLIs echo each tool result, inline images included, as one JSONL line;
  # a check_assembly result with six pictures is over 3 MiB. Lines are decoded
  # and dropped, so the turn cap only bounds runaway output; 64 MiB fits about
  # 18 such results.
  @agent_line 16 * 1024 * 1024
  @owner_agent_line 64 * 1024 * 1024
  @agent_output 64 * 1024 * 1024
  @owner_agent_output 512 * 1024 * 1024

  def max_line, do: @max_line

  def agent_line do
    default = if Clay.Hosted.owner_mode?(), do: @owner_agent_line, else: @agent_line
    Application.get_env(:clay, :agent_line_limit, default)
  end

  def agent_output do
    default = if Clay.Hosted.owner_mode?(), do: @owner_agent_output, else: @agent_output
    Application.get_env(:clay, :agent_output_limit, default)
  end

  def open(exe, args, opts \\ []) do
    python =
      System.find_executable("python3") || raise "Python 3 is required to supervise commands"

    exe = System.find_executable(exe) || exe
    script = Application.app_dir(:clay, "priv/process/supervise.py")

    # -I: no user site or PYTHON* variables. HOME may be a folder a turn's agent can
    # write, and every command Clay runs, each turn's included, starts here.
    argv =
      [
        "-I",
        script,
        to_string(Keyword.get(opts, :timeout, @timeout)),
        to_string(@kill_after),
        to_string(Keyword.get(opts, :max_output, @max_output)),
        Keyword.get(opts, :stderr, ""),
        address_space(opts)
      ] ++
        if(Keyword.get(opts, :stdin_eof, false), do: ["--stdin-eof"], else: []) ++
        if(Keyword.get(opts, :agent_stream, false), do: ["--agent-stream"], else: []) ++
        [exe | args]

    port_opts = [:binary, :exit_status, :use_stdio, args: argv]
    port_opts = if opts[:line], do: [{:line, opts[:line]} | port_opts], else: port_opts
    port_opts = if opts[:cd], do: [{:cd, opts[:cd]} | port_opts], else: port_opts

    env =
      Enum.map(opts[:env] || [], fn {k, v} ->
        {to_charlist(k), if(v, do: to_charlist(v), else: false)}
      end)

    port = Port.open({:spawn_executable, python}, [{:env, env} | port_opts])
    Clay.Export.PrintJob.command(port)
    port
  end

  defp address_space(opts) do
    case Keyword.get_lazy(opts, :address_space, fn ->
           Application.get_env(:clay, :command_address_space)
         end) do
      bytes when is_integer(bytes) and bytes > 0 -> Integer.to_string(bytes)
      _infinity_or_unset -> ""
    end
  end

  @doc "The OS pids of the open command ports: each one's supervisor."
  @spec os_pids() :: [pos_integer()]
  def os_pids do
    python = System.find_executable("python3")

    for port <- Port.list(),
        {:name, name} <- [Port.info(port, :name)],
        to_string(name) == python,
        {:os_pid, pid} when is_integer(pid) <- [Port.info(port, :os_pid)],
        do: pid
  end

  @doc """
  Waits up to `timeout` ms for the OS processes `pids` to exit. A supervisor
  exits only once its command's process group is gone.
  """
  @spec await_exit([pos_integer()], timeout()) :: :ok | {:error, [pos_integer()]}
  def await_exit(pids, timeout),
    do: poll_exit(pids, System.monotonic_time(:millisecond) + timeout)

  defp poll_exit(pids, deadline) do
    case Enum.filter(pids, &running?/1) do
      [] ->
        :ok

      left ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, left}
        else
          Process.sleep(50)
          poll_exit(left, deadline)
        end
    end
  end

  defp running?(pid) do
    if File.dir?("/proc/self"),
      do: File.exists?("/proc/#{pid}"),
      else: match?({_, 0}, signal(pid, "0"))
  end

  @doc "Asks the command to interrupt while its owner continues reading output."
  def interrupt(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid), do: signal(pid, "INT")
    :ok
  end

  @doc "Asks the command supervisor to terminate the process group without blocking."
  def terminate(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid), do: signal(pid, "TERM")
    :ok
  end

  @doc "Forcefully kills the command supervisor and closes the port without waiting."
  def kill_now(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid), do: signal(pid, "KILL")
    close(port)
  end

  @doc "Closes an opted-in command's stdin after flushing input, while retaining stdout."
  def close_input(port) do
    Port.command(port, <<0>>)
    :ok
  rescue
    ArgumentError -> :closed
  end

  def stop(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid) do
      signal(pid, "TERM")
      await_stop(port, System.monotonic_time(:millisecond) + @kill_after + to_timeout(second: 2))
    end

    close(port)
  end

  # The worker images have no kill(1); every sh has it built in.
  defp signal(pid, name),
    do:
      System.cmd("/bin/sh", ["-c", ~s(kill -s #{name} "$0"), to_string(pid)],
        stderr_to_stdout: true
      )

  defp await_stop(port, deadline) do
    receive do
      {^port, {:exit_status, _}} -> :ok
      {^port, {:data, _}} -> await_stop(port, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :ok
    end
  end

  def close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  def cmd(exe, args, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    deadline = System.monotonic_time(:millisecond) + timeout
    port = open(exe, args, opts)

    try do
      collect(port, deadline, [])
    after
      close(port)
    end
  end

  defp collect(port, deadline, chunks) do
    if System.monotonic_time(:millisecond) >= deadline do
      stop(port)
      {"timed out", 124}
    else
      receive do
        {^port, {:data, data}} ->
          collect(port, deadline, [data | chunks])

        {^port, {:exit_status, 124}} ->
          {"timed out", 124}

        {^port, {:exit_status, 125}} ->
          {"stdout limit exceeded", 125}

        {^port, {:exit_status, status}} ->
          {chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          stop(port)
          {"timed out", 124}
      end
    end
  end
end
