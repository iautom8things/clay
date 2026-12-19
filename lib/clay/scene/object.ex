defmodule Clay.Scene.Object do
  @moduledoc """
  One object in a scene: a part, a fixture, context, a reference, hardware,
  a plugin's `source`, or a volume that changes a part. Fields follow
  docs/SCENES.md; hardware's `holes` and `tolerance` and a part's `print`
  follow docs/ASSEMBLY.md, a laser-cut part's `laser` docs/LASER.md; `derived`
  and role `source` follow docs/PLUGINS.md 4.5.2; a cut connector's
  `cut_connection` follows docs/SCENES.md; role `volume` and its `volume` map
  follow `Clay.Scene.Volume`. `volume`, `source`, `transform`, `motion`,
  `holes`, `print`, `laser`, `derived` and `cut_connection` are string-keyed
  maps, as they are in `.clay/scene.json`.

  `implicit?` marks objects Clay adds at load time (the main part of a project
  without `scene.json`, and the reference scan). They are never written as-is;
  see `Clay.Scene.save/2`.
  """

  @roles ~w(part fixture context reference hardware source volume)
  @colors %{
    "part" => "#f59e0b",
    "fixture" => "#60a5fa",
    "context" => "#a8a29e",
    "reference" => "#a78bfa",
    "hardware" => "#cbd5e1",
    "source" => "#d6d3d1",
    "volume" => "#a1a1aa"
  }
  # Parts after the first get the next of these, so two parts never read as one.
  # No blues or greys: those are fixtures and context.
  @part_colors ~w(#f59e0b #10b981 #ec4899 #f97316 #14b8a6 #eab308 #8b5cf6)
  @default_clearance 0.4
  @fields ~w(id name role volume source parent anchor at transform clearance motion color visible holes tolerance print laser derived cut_connection)

  @enforce_keys [:id]
  defstruct [
    :id,
    :name,
    :role,
    :volume,
    :parent,
    :anchor,
    :at,
    :clearance,
    :motion,
    :color,
    :holes,
    :tolerance,
    :print,
    :laser,
    :derived,
    :cut_connection,
    source: %{},
    transform: %{"translate" => [0, 0, 0], "rotate" => [0, 0, 0]},
    visible: true,
    implicit?: false
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          role: String.t(),
          volume: map() | nil,
          source: map(),
          parent: String.t() | nil,
          anchor: String.t() | nil,
          at: String.t() | nil,
          transform: %{String.t() => [number()]},
          clearance: number() | nil,
          motion: %{String.t() => list()} | nil,
          color: String.t() | nil,
          visible: boolean(),
          holes: %{String.t() => String.t()} | nil,
          tolerance: number() | nil,
          print: map() | nil,
          laser: map() | nil,
          derived: %{String.t() => String.t()} | nil,
          cut_connection: map() | nil,
          implicit?: boolean()
        }

  def roles, do: @roles

  @doc """
  The roles the app offers as a choice: all but `source`, which only a plugin
  run makes, and `volume`, which never changes role.
  """
  @spec pickable_roles() :: [String.t()]
  def pickable_roles, do: @roles -- ~w(source volume)

  def fields, do: @fields
  def default_color(role), do: Map.get(@colors, role, "#a1a1aa")

  # Signal's role colours (docs/DESIGN.md 3.1), light theme.
  @kiln %{
    "part" => "#61a6a6",
    "fixture" => "#384b56",
    "context" => "#86909b",
    "hardware" => "#384b56",
    "reference" => "#86909b",
    "volume" => "#5f5a55"
  }

  @doc """
  The colour pictures draw an object in, as the viewer does: a row that still
  carries its role's default (the amber part, the sky fixture) shows Signal's
  role colour; any other colour is someone's choice and wins. The stored
  colour is untouched, so the 3MF's filament slots don't change.
  """
  def shown_color(%{role: role, color: color}) do
    if is_binary(color) and String.downcase(color) == default_color(role),
      do: Map.get(@kiln, role, color),
      else: color
  end

  def part_colors, do: @part_colors

  @doc "Whether `color` is one Clay picked for `role`, rather than one the user chose."
  def default_color?("part", color), do: String.downcase(color || "") in @part_colors
  def default_color?(role, color), do: color == default_color(role)
  def default_clearance, do: @default_clearance

  @doc "Builds an object from a string-keyed map (JSON), filling defaults. Doesn't validate."
  @spec from_map(map()) :: t()
  def from_map(map) when is_map(map) do
    %__MODULE__{
      id: map["id"],
      name: map["name"],
      role: map["role"],
      volume: map["volume"],
      source: Map.get(map, "source", %{}),
      parent: map["parent"],
      anchor: map["anchor"],
      at: map["at"],
      transform: Map.get(map, "transform", %{}),
      clearance: map["clearance"],
      motion: map["motion"],
      color: map["color"],
      visible: Map.get(map, "visible", true),
      holes: map["holes"],
      tolerance: map["tolerance"],
      print: map["print"],
      laser: map["laser"],
      derived: map["derived"],
      cut_connection: map["cut_connection"],
      implicit?: Map.get(map, "implicit", false) == true
    }
    |> with_defaults()
  end

  @doc """
  Fills the name, a full transform, the role's colour and a fixture's
  clearance. Hardware takes its catalog item's title and colour; an unnamed
  volume takes a friendly name from its kind ("Hole", "Block").
  """
  @spec with_defaults(t()) :: t()
  def with_defaults(%__MODULE__{} = o) do
    %{
      o
      | name:
          o.name || volume_default_name(o) || hardware_default(o, &Clay.Hardware.title/1) || o.id,
        transform: full_transform(o.transform),
        color: o.color || hardware_default(o, &item_color/1) || default_color(o.role),
        clearance: o.clearance || if(o.role == "fixture", do: @default_clearance),
        visible: if(is_nil(o.visible), do: true, else: o.visible)
    }
  end

  defp volume_default_name(%__MODULE__{role: "volume", volume: %{"kind" => "carve"}}), do: "Hole"
  defp volume_default_name(%__MODULE__{role: "volume", volume: %{"kind" => "add"}}), do: "Block"

  defp volume_default_name(%__MODULE__{role: "volume", volume: %{"kind" => "settings"}}),
    do: "Stronger here"

  defp volume_default_name(%__MODULE__{role: "volume", volume: %{"kind" => "supports"}}),
    do: "Supports here"

  defp volume_default_name(%__MODULE__{role: "volume", volume: %{"kind" => "no_supports"}}),
    do: "No supports here"

  defp volume_default_name(_o), do: nil

  defp hardware_default(%__MODULE__{role: "hardware", source: %{"type" => "hardware"} = s}, fun),
    do: fun.(s)

  defp hardware_default(_o, _fun), do: nil

  defp item_color(source), do: (Clay.Hardware.item(source["item"]) || %{})["color"]

  @doc """
  JSON-ready map. `volume`, `at`, `clearance`, `motion`, `holes`,
  `tolerance`, `print`, `laser`, `derived` and `cut_connection` only when set,
  `implicit` only when true.
  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = o) do
    %{
      "id" => o.id,
      "name" => o.name,
      "role" => o.role,
      "source" => o.source,
      "parent" => o.parent,
      "anchor" => o.anchor,
      "transform" => o.transform,
      "color" => o.color,
      "visible" => o.visible
    }
    |> put_some("volume", o.volume)
    |> put_some("at", o.at)
    |> put_some("clearance", o.clearance)
    |> put_some("motion", o.motion)
    |> put_some("holes", o.holes)
    |> put_some("tolerance", o.tolerance)
    |> put_some("print", o.print)
    |> put_some("laser", o.laser)
    |> put_some("derived", o.derived)
    |> put_some("cut_connection", o.cut_connection)
    |> put_some("implicit", o.implicit? || nil)
  end

  @doc """
  How many spare copies of a part print beside the installed one: `print.spares`,
  or 1 for a cut connector (a wear part) and 0 for anything else when absent.
  """
  @spec spares(t()) :: non_neg_integer()
  def spares(%__MODULE__{print: %{"spares" => n}}) when is_integer(n), do: n
  def spares(%__MODULE__{derived: %{"cut_role" => "connector"}}), do: 1
  def spares(%__MODULE__{}), do: 0

  @doc """
  A cut connection's pair fingerprint: SHA256 over the connector's mesh hash and then
  its hosts' mesh hashes, in order, one per line.
  """
  @spec pair_sha256(String.t(), [String.t()]) :: String.t()
  def pair_sha256(connector, hosts),
    do: :crypto.hash(:sha256, Enum.join([connector | hosts], "\n")) |> Base.encode16(case: :lower)

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  defp full_transform(t) when is_map(t) do
    t
    |> Map.put_new("translate", [0, 0, 0])
    |> Map.put_new("rotate", [0, 0, 0])
  end

  defp full_transform(nil), do: full_transform(%{})
  defp full_transform(other), do: other
end
