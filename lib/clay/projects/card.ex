defmodule Clay.Projects.Card do
  @moduledoc """
  What a project's card on the projects page shows: its title, picture, part
  and object counts, collision flag and when it last changed. `read/1` takes
  them from the project's files, about ten file calls, when Clay changes the
  project (`Clay.Projects.refresh_card/1`), and the row keeps them, so
  listing projects reads no project files. `view/1` turns a row into the card
  the page draws.
  """

  alias Clay.{Assembly, Downloads, Project, Projects, Thumbnails}
  alias Clay.Projects.Record

  # A card read by an older version of read/1 is read again.
  @version 1

  @doc "The facts a card shows, from the project's files."
  @spec read(Project.t()) :: map()
  def read(%Project{} = project) do
    manifest = Assembly.manifest(project) || %{}
    objects = if is_list(manifest["objects"]), do: manifest["objects"], else: []
    picture = picture(project)

    %{
      "v" => @version,
      "title" => project.title,
      "parts" => Enum.count(objects, &match?(%{"role" => "part"}, &1)),
      "objects" => length(objects),
      "collision" => (manifest["collisions"] || []) != [],
      "picture" => picture[:rel],
      "picture_mtime" => picture[:mtime],
      "photo" => picture[:photo] == true,
      "touched" => Projects.touched_at(project),
      "drawn" => mtime(Thumbnails.path(project)),
      "sources" => Thumbnails.sources_mtime(project),
      "archived" => project.archived == true
    }
  end

  @doc "`card` when the current version of `read/1` wrote it, else `nil`."
  @spec current(map() | nil) :: map() | nil
  def current(%{"v" => @version} = card), do: card
  def current(_card), do: nil

  @doc """
  The card the projects page draws for `record`. A row with no current card
  shows its folder's name and no picture until it is read.
  """
  @spec view(Record.t()) :: map()
  def view(%Record{} = record) do
    card = current(record.card) || %{}

    %{
      id: record.id,
      slug: record.slug,
      title: card["title"] || Projects.humanize(record.slug),
      thumb: thumb(record, card),
      photo: card["photo"] == true,
      parts: card["parts"] || 0,
      objects: card["objects"] || 0,
      collision: card["collision"] == true,
      touched: card["touched"] || 0,
      archived: card["archived"] == true
    }
  end

  @doc """
  Whether the card picture was missing or older than its sources when the card
  was read: `Clay.Thumbnails.stale?/1` without the file calls.
  """
  @spec stale_thumb?(map() | nil) :: boolean()
  def stale_thumb?(%{"drawn" => nil, "sources" => sources}), do: not is_nil(sources)

  def stale_thumb?(%{"drawn" => drawn, "sources" => sources}) when is_integer(sources),
    do: sources > drawn

  def stale_thumb?(_card), do: false

  # The URL is versioned by the mtime the card read; the file route still checks
  # the path when it serves the picture.
  defp thumb(%Record{} = record, %{"picture" => rel, "picture_mtime" => mtime})
       when is_binary(rel),
       do:
         Downloads.fetch_url(
           %Project{id: record.id, dir: record.dir, slug: record.slug},
           rel,
           mtime
         )

  defp thumb(_record, _card), do: nil

  # The card picture, else the last views or the reference's profile (photos of the
  # real thing, which fill the frame). A picture behind a link shows none.
  defp picture(project) do
    [
      {Thumbnails.path(project), false},
      {Project.views_png(project), false},
      {Project.path(project, "analysis/profile.png"), true}
    ]
    |> Enum.find(fn {path, _photo} -> File.exists?(path) end)
    |> case do
      {path, photo} ->
        with {:ok, rel} <- Projects.relative_path(project, path),
             mtime when is_integer(mtime) <- mtime(Path.join(project.dir, rel)) do
          %{rel: rel, mtime: mtime, photo: photo}
        else
          _ -> %{}
        end

      nil ->
        %{}
    end
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      _ -> nil
    end
  end
end
