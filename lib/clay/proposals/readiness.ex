defmodule Clay.Proposals.Readiness do
  @moduledoc "Short, cached sign-in checks. They never start an agent turn."
  alias Clay.Agent.Backend

  def reason(backend) when backend in ~w(claude codex) do
    configured = Application.fetch_env!(:clay, if(backend == "claude", do: :claude, else: :codex))

    executable =
      Backend.find(
        configured,
        if(backend == "claude", do: "~/.local/bin/claude", else: "/opt/homebrew/bin/codex")
      )

    key = {__MODULE__, backend, executable, System.get_env("CLAUDE_CONFIG_DIR")}
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(__MODULE__, key) do
      [{^key, until, reason}] when until > now ->
        reason

      _ ->
        reason = check(backend, executable)
        :ets.insert(__MODULE__, {key, now + to_timeout(second: 30), reason})
        reason
    end
  end

  def reason("antigravity") do
    # The backend offers itself only when its local setup is usable.
    if "antigravity" in Backend.names(), do: nil, else: "Set up Antigravity first"
  end

  def reason("grok") do
    if Clay.Agent.Grok.available?(), do: nil, else: "Install and sign in to Grok first"
  end

  def reason(_), do: "This agent is not available here"

  defp check(backend, executable) do
    if File.regular?(executable) do
      args = if backend == "claude", do: ["auth", "status", "--json"], else: ["login", "status"]

      {output, exit} =
        Clay.Process.cmd(executable, args,
          timeout: to_timeout(second: 3),
          max_output: 8192,
          env: [{"CLAUDECODE", false}, {"CLAUDE_CODE_ENTRYPOINT", false}]
        )

      cond do
        exit != 0 -> "Sign in to #{label(backend)} before comparing"
        backend == "claude" and not logged_in?(output) -> "Sign in to Claude before comparing"
        true -> nil
      end
    else
      "Install #{label(backend)} before comparing"
    end
  rescue
    _ -> "Could not check #{label(backend)} sign-in. Try again"
  end

  defp logged_in?(output) do
    case Jason.decode(output) do
      {:ok, %{"loggedIn" => true}} -> true
      _ -> false
    end
  end

  defp label("claude"), do: "Claude"
  defp label("codex"), do: "Codex"
end
