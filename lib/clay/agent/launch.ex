defmodule Clay.Agent.Launch do
  @moduledoc """
  Opens one agent turn's process the same way for `Clay.Agent` and
  `Clay.Eval.Turn`: the backend's command under `Clay.Process`, in the
  project folder, with stdout read as lines.

  A command is `{exe, args, env}`, which runs with stdin from `/dev/null`
  (`codex exec` reads a piped stdin to its end), or `{exe, args, env, extra}`,
  whose `extra.input` lines go to an open stdin. Only Claude's SDK sidecar
  (`Clay.Agent.Claude`) and Codex app-server keep stdin open.
  """

  @type command ::
          Clay.Agent.Backend.command()
          | {String.t(), [String.t()], [{String.t(), String.t() | false}], map()}

  @doc "Starts the command with `timeout` ms to live."
  @spec open(command(), Path.t(), pos_integer()) :: port()
  def open({exe, args, env}, dir, timeout),
    do: spawn_port(["-c", ~s(exec "$0" "$@" < /dev/null), exe | args], env, dir, timeout)

  def open({exe, args, env, extra}, dir, timeout) do
    port =
      spawn_port(
        ["-c", ~s(exec "$0" "$@"), exe | args],
        env,
        dir,
        timeout,
        Map.get(extra, :stdin_eof, false)
      )

    Enum.each(Map.get(extra, :input, []), &send_line(port, &1))
    port
  end

  defp spawn_port(argv, env, dir, timeout, stdin_eof \\ false) do
    Clay.Process.open("/bin/sh", argv,
      line: Clay.Process.agent_line(),
      max_output: Clay.Process.agent_output(),
      agent_stream: true,
      cd: dir,
      env: env,
      timeout: timeout,
      stdin_eof: stdin_eof
    )
  end

  @doc """
  Writes one JSON line to the process. A port that is gone, or closed while
  the line was on its way, gives `:closed`, never a raise.
  """
  @spec send_line(port() | nil, map()) :: :ok | :closed
  def send_line(port, message) when is_port(port) do
    Port.command(port, Clay.Agent.Codex.AppServer.encode(message))
    :ok
  rescue
    ArgumentError -> :closed
  end

  def send_line(_port, _message), do: :closed

  @doc "The command's environment."
  def env(command), do: elem(command, 2)

  @doc "Binds `CLAY_MCP_TOKEN` in the command's environment to a specific turn id."
  def with_turn_token(command, project, turn_id) when is_binary(turn_id) do
    token = Clay.MCP.Auth.token_for_turn!(project, turn_id)

    env =
      command
      |> env()
      |> Enum.map(fn
        {"CLAY_MCP_TOKEN", _} -> {"CLAY_MCP_TOKEN", token}
        pair -> pair
      end)

    put_elem(command, 2, env)
  end

  def with_turn_token(command, _project, _turn_id), do: command

  @doc "What `Clay.Agent.Usage.new/3` reads the model and effort from."
  def passed({_exe, args, _env}), do: args
  def passed({_exe, args, _env, extra}), do: Map.get(extra, :passed, args)

  @doc "The settings Claude's SDK turn must report loaded (`Clay.Agent.Claude.settings_check/2`), or nil."
  def settings({_exe, _args, _env, %{settings: settings}}), do: settings
  def settings(_command), do: nil

  @doc false
  def codex({_exe, _args, _env, %{codex: state}}), do: state
  def codex(_command), do: nil
end
