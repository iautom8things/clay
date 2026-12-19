defmodule Clay.Project do
  @moduledoc """
  A design directory in the workspace. Clay's own state lives in `<dir>/.clay`.
  """

  @enforce_keys [:slug, :dir]
  defstruct [
    :id,
    :tenant_id,
    :parent_id,
    :slug,
    :dir,
    :title,
    :main,
    :created_at,
    :area,
    agent_backend: "claude",
    agent_sessions: %{},
    agent_settings: %{},
    allowance_pause: nil,
    agent_usage: [],
    auto_title: nil,
    move_folder: false,
    moved_from: nil,
    agent_pick_note: nil,
    archived: false
  ]

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          area: %{id: String.t(), of: String.t()} | nil,
          tenant_id: Ecto.UUID.t() | nil,
          parent_id: Ecto.UUID.t() | nil,
          slug: String.t(),
          dir: Path.t(),
          title: String.t(),
          main: String.t() | nil,
          created_at: String.t() | nil,
          agent_backend: String.t(),
          agent_sessions: %{optional(String.t()) => String.t()},
          agent_settings: %{optional(String.t()) => map()},
          allowance_pause: map() | nil,
          agent_usage: [map()],
          auto_title: boolean() | nil,
          move_folder: boolean(),
          moved_from: Path.t() | nil,
          agent_pick_note: String.t() | nil,
          archived: boolean()
        }

  @doc "Runtime UUID, with a directory-derived UUID for unsaved scratch projects."
  def key(%__MODULE__{id: id}) when is_binary(id), do: id

  def key(%__MODULE__{dir: dir}) do
    <<uuid::binary-size(16), _::binary>> = :crypto.hash(:sha256, Path.expand(dir))
    Ecto.UUID.load!(uuid)
  end

  @doc "The real project topic for a draft shown on screen."
  def screen_key(%__MODULE__{area: %{of: id}}), do: id
  def screen_key(project), do: key(project)

  @doc """
  The name the project's export files start with: its title as a slug, so
  they follow a rename, or its folder's name when the title has no letters.
  """
  def stem(%__MODULE__{title: title, slug: slug}) do
    case Clay.Projects.slugify(title || "") |> String.slice(0, 60) |> String.trim("_") do
      "" -> slug
      stem -> stem
    end
  end

  def clay_dir(%__MODULE__{dir: dir}), do: Path.join(dir, ".clay")
  def path(project, rel), do: Path.join(clay_dir(project), rel)

  def main_path(%__MODULE__{main: nil}), do: nil
  def main_path(%__MODULE__{dir: dir, main: main}), do: Path.join(dir, main)

  def model_stl(project), do: path(project, "out/model.stl")
  def views_png(project), do: path(project, "out/views.png")
  def reference_stl(project), do: path(project, "reference.stl")
  def reference_glb(project), do: path(project, "reference.glb")
  def analysis_json(project), do: path(project, "analysis.json")
  def media_dir(project), do: path(project, "media")

  def reference?(project), do: File.exists?(reference_stl(project))
  def model?(project), do: File.exists?(model_stl(project))

  @doc "URL for a file inside the project, cache-busted by mtime."
  def url(%__MODULE__{} = project, abs_path) do
    with {:ok, rel} <- Clay.Projects.relative_path(project, abs_path),
         {:ok, %{mtime: mtime}} <- File.stat(Path.join(project.dir, rel), time: :posix) do
      Clay.Downloads.fetch_url(project, rel, mtime)
    else
      _ -> nil
    end
  end
end
