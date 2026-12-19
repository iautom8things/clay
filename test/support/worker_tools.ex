defmodule Clay.Test.WorkerTools do
  @moduledoc """
  The hosted worker's tool environment for tests that run Clay's tools as its
  loopback does: hosted, the worker role, the bundled plugins only, a
  settings file of the test's own and a baked `py/.venv` (hosted runs uv with
  `--no-sync`). Everything is put back when the test ends.
  """

  import ExUnit.Callbacks

  alias Clay.Plugins.Registry

  @doc "Syncs `py/.venv` once, as the worker image bakes it."
  def bake_python! do
    uv = System.find_executable("uv") || Path.expand("~/.local/bin/uv")
    project = Application.fetch_env!(:clay, :py_project)
    {_, 0} = System.cmd(uv, ["sync", "--frozen", "--quiet", "--project", project])
    :ok
  end

  @doc "Puts the worker's environment in place for the test; `settings` is its settings file."
  def worker_env!(settings) do
    # Callbacks run last first: the test's own catalog comes back once hosted
    # is off again.
    on_exit(fn -> Registry.reload() end)

    for {key, value} <- [hosted: true, role: :worker, settings_file: settings] do
      previous = Application.fetch_env(:clay, key)
      Application.put_env(:clay, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:clay, key, old)
          :error -> Application.delete_env(:clay, key)
        end
      end)
    end

    # Hosted startup reads only the bundled plugins.
    {:ok, _} = Registry.init([])
    :ok
  end

  @doc "A fake runner client in the driver's place, reporting events to the test."
  def runner_client! do
    test = self()

    start_supervised!(%{
      id: Clay.Test.FakeRunnerClient,
      start:
        {GenServer, :start_link,
         [Clay.Test.FakeRunnerClient, {test, test}, [name: Clay.Runner.Driver.Client]]},
      restart: :temporary
    })
  end
end
