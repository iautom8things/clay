defmodule Clay.TestTiers do
  @moduledoc false
  @integration_tags ~w(openscad clay_py codex minio codex_worker_container hosted_worker_container clay_local_compose)a

  defmacro __before_compile__(_env) do
    quote do
      defoverridable __ex_unit__: 0

      def __ex_unit__ do
        Clay.TestTiers.classify(super())
      end
    end
  end

  def classify(test_module) do
    %{test_module | tests: Enum.map(test_module.tests, &%{&1 | tags: classify_tags(&1.tags)})}
  end

  defp classify_tags(tags) do
    if Enum.any?(@integration_tags, &Map.get(tags, &1, false)),
      do: Map.put(tags, :integration, true),
      else: tags
  end
end

# Tests tagged :openscad shell out to OpenSCAD (and clay-py); skip them where it isn't installed.
# Tests tagged :clay_py run only clay-py, which CI has: they need uv.
openscad? = System.find_executable(Application.fetch_env!(:clay, :openscad)) != nil
uv? = System.find_executable("uv") != nil

codex = Clay.Agent.Backend.find(Application.fetch_env!(:clay, :codex), "/opt/homebrew/bin/codex")
codex? = File.regular?(codex)

exclude = if openscad?, do: [], else: [:openscad]
exclude = if uv?, do: exclude, else: [:clay_py | exclude]
exclude = if codex?, do: exclude, else: [:codex | exclude]

# Only worker turns require an isolated profile. A managed CLI can allow
# normal turns but explicitly refuse that mode to preserve the user's hooks.
exclude =
  if codex? do
    case System.cmd(codex, ["--ignore-user-config", "--version"], stderr_to_stdout: true) do
      {"BLOCKED: codex --ignore-user-config" <> _ = reason, 2} ->
        IO.puts("Skipping isolated Codex integrations. " <> String.trim(reason))
        [:isolated_codex | exclude]

      _ ->
        exclude
    end
  else
    exclude
  end

exclude = if System.get_env("CLAY_MINIO_ENDPOINT"), do: exclude, else: [:minio | exclude]

exclude =
  if System.get_env("CLAY_CODEX_WORKER_IMAGE"),
    do: exclude,
    else: [:codex_worker_container | exclude]

exclude =
  if System.get_env("CLAY_HOSTED_WORKER_IMAGE"),
    do: exclude,
    else: [:hosted_worker_container | exclude]

exclude =
  if System.get_env("CLAY_LOCAL_COMPOSE") == "true",
    do: exclude,
    else: [:clay_local_compose | exclude]

# Memory measurements for gateway requests and page loads; run them with --only.
exclude = [:gateway_memory, :page_load_memory | exclude]

# A project page asks for the mat PDFs on every connected mount. Stand-ins newer
# than mat.py answer at once, so no test waits on clay-py making them.
mat_dir = Application.fetch_env!(:clay, :mat_dir)
File.mkdir_p!(mat_dir)

for paper <- ~w(letter a4),
    do: File.write!(Path.join(mat_dir, "clay-mat-#{paper}.pdf"), "%PDF-1.4\n")

ExUnit.configure(exclude: exclude)
# Slow CI runners deliver messages late. A passing assert_receive still returns at once,
# and refute_receive keeps its own timeout.
ExUnit.start(
  assert_receive_timeout: to_timeout(second: 1),
  formatters: [ExUnit.CLIFormatter, Clay.TimingsFormatter]
)

:ok = Clay.RuntimeRecovery.await()
Ecto.Adapters.SQL.Sandbox.mode(Clay.Repo, :manual)
