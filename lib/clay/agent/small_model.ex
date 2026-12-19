defmodule Clay.Agent.SmallModel do
  @moduledoc """
  One quick question to the small, fast model beside a project's agent:
  `claude-haiku-5-5` beside Claude, `gpt-6-luna` beside Codex, run by the
  same CLI with no tools (`c:Clay.Agent.Backend.ask/4`). The narrator
  (`Clay.Agent.Narrator`) and the namer (`Clay.Agent.Namer`) use it.

  Configured with `config :clay, :small_model, claude: "claude-haiku-5-5",
  codex: "gpt-6-luna"`.
  """

  require Logger

  alias Clay.Project

  @doc """
  The model's answer, or nil: a failure here never costs the caller more
  than the answer. `timeout` defaults to 30 s; Codex takes 15 s or more.
  """
  @spec ask(module(), Project.t(), String.t(), String.t(), keyword()) :: String.t() | nil
  def ask(backend, %Project{} = project, system, prompt, opts \\ []) do
    with {:ok, {exe, args, env}} <- backend.ask(project, prompt, system, model(backend)),
         # The CLIs wait for stdin to close before they start.
         {output, 0} <-
           Clay.Process.cmd("/bin/sh", ["-c", ~s(exec "$0" "$@" < /dev/null), exe | args],
             cd: System.tmp_dir!(),
             env: env,
             timeout: Keyword.get(opts, :timeout, 30_000)
           ) do
      backend.answer(output)
    else
      other ->
        Logger.debug("#{project.id}: no answer from the small model: #{inspect(other, limit: 3)}")
        nil
    end
  end

  defp model(Clay.Agent.Antigravity), do: config(:antigravity, "gemini-3.8-flash-low")
  defp model(Clay.Agent.Grok), do: config(:grok, "grok-4.7-build-fast")
  defp model(Clay.Agent.Codex), do: config(:codex, "gpt-6-luna")
  defp model(_claude), do: config(:claude, "claude-haiku-5-5")

  defp config(key, default),
    do: Keyword.get(Application.get_env(:clay, :small_model, []), key, default)
end
