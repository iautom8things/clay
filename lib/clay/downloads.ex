defmodule Clay.Downloads do
  @moduledoc "URLs of a project's files, to save or to load in the page."

  alias Clay.Project

  @doc "The URL that saves `relative` as `name`, its own name by default."
  def file_url(project, relative, name \\ nil),
    do:
      path(project, relative) <>
        "?download=" <> URI.encode_www_form(name || Path.basename(relative))

  @doc "The URL that shows `relative`, cache-busted by `version`."
  def fetch_url(project, relative, version),
    do: path(project, relative) <> "?v=" <> URI.encode_www_form(to_string(version))

  defp path(project, relative) do
    path =
      relative
      |> String.split("/")
      |> Enum.map_join("/", fn segment -> URI.encode(segment, &URI.char_unreserved?/1) end)

    "/files/#{Project.key(project)}/#{path}"
  end
end
