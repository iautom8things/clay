defmodule Mix.Tasks.Gallery.Build do
  @moduledoc "Build the static public pages after updating seed assets or Kiln templates."
  @shortdoc "Build the static no-signup gallery"
  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("compile")

    for {path, rendered} <- ClayWeb.GalleryPages.pages() do
      target = Path.join("priv/static/gallery", path)
      File.mkdir_p!(Path.dirname(target))
      File.write!(target, ClayWeb.GalleryPages.static_html(rendered))
    end

    Mix.shell().info("Built six static public pages")
  end
end
