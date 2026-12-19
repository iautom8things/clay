defmodule Mix.Tasks.OpenscadWasm.Fetch do
  @moduledoc """
  Installs the pinned OpenSCAD WebAssembly build into `priv/static/vendor/openscad/`
  for the Sketch spike page (`/dev/sketch`). Skips the download when it is there.
  """
  @shortdoc "Download the pinned OpenSCAD WebAssembly build"
  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.config")
    Application.ensure_all_started(:req)
    dir = Path.expand("priv/static/vendor/openscad")

    if Clay.OpenscadWasm.installed?(dir) do
      Mix.shell().info("OpenSCAD #{Clay.OpenscadWasm.version()} WebAssembly is in #{dir}")
    else
      case Clay.OpenscadWasm.fetch(dir) do
        :ok ->
          Mix.shell().info(
            "Installed OpenSCAD #{Clay.OpenscadWasm.version()} WebAssembly in #{dir}"
          )

        {:error, reason} ->
          Mix.raise("Couldn't install #{Clay.OpenscadWasm.url()}: #{reason}")
      end
    end
  end
end
