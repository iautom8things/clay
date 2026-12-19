defmodule Clay.Export.Spec do
  @moduledoc """
  What `clay-py export3mf` and `clay-py orient` need to know about each
  printed part (docs/ASSEMBLY.md 4.2, 4.3), and the process settings every
  export prints with (`process_settings/0`): each part's rendered STL, colour and
  `print` settings, and, in the part's own frame, the axes of flexing beams
  (joints' `flex`), of insert holes and captive pockets (hardware `holes`),
  and where each captive pocket is, for the print's pauses. Also the printer's
  presets (`printer/1`), the export-extra hooks to run (`hooks/3`) and the
  warnings about parts a plugin made (`notes/3`, docs/PLUGINS.md 4.6, 4.10).

  A part prints as its installed copy and `print.spares` spares (`copies/5`), each
  its own build item with id `<id>-spare-<k>`. Scene ids never hold `-`, so a
  spare's id names no scene object. A cut connector has one spare by default
  (`Clay.Scene.Object.spares/1`).
  """

  alias Clay.{Assembly, Hardware, Plugins, Project, Scene}
  alias Clay.Plugins.ExportHooks
  alias Clay.Scene.{Math, Object, Volume}

  @gripped ~w(insert captive)

  # Clay's standard process changes, laid over the X1C 0.4 / 0.20mm Standard /
  # PLA Basic presets in every export (docs/ASSEMBLY.md 4.3). Keys and values are
  # Bambu Studio's own (its project_settings.config); a key it doesn't know stops
  # the export.
  @process_settings %{
    "wall_generator" => "arachne",
    "wall_sequence" => "inner-outer-inner wall",
    "wall_loops" => "4",
    "sparse_infill_pattern" => "crosshatch"
  }

  @doc "The process settings every export lays over Bambu's presets."
  @spec process_settings() :: %{String.t() => String.t()}
  def process_settings, do: @process_settings

  @doc "The printer's bed and presets for the exporter."
  @spec printer(map()) :: map()
  def printer(printer), do: Map.take(printer, ~w(id title bed machine process filaments))

  @doc """
  The export-extra hooks for the exported parts (docs/PLUGINS.md 4.10), as
  `clay-py export3mf` runs them: plugin, version, dir, command, env and the
  parts' entries. Each spare gets its part's entry, so both copies print alike.
  """
  @spec hooks(Scene.t(), [Object.t()], :spares | :one) :: [map()]
  def hooks(%Scene{} = scene, parts, policy \\ :spares) do
    copies = for o <- parts, id <- copy_ids(o, policy), into: %{}, do: {id, o.id}

    for %{plugin: id, command: command, env: env, objects: objects} <- Plugins.export_hooks(scene),
        objects =
          for({copy, o} <- copies, Map.has_key?(objects, o), into: %{}, do: {copy, objects[o]}),
        objects != %{} do
      m = Plugins.get(id) || %{}

      %{
        "plugin" => id,
        "version" => m["version"],
        "dir" => m["dir"],
        "command" => command,
        "env" => Map.new(env),
        "objects" => objects
      }
    end
  end

  @doc """
  Warnings about the exported parts that the exporter can't see: a part a
  plugin made whose source changed since (`plugin_stale`), print extras of
  a plugin that isn't installed (`extras_skipped`) and development connectors
  (`development/1`).
  """
  @spec notes(Project.t(), Scene.t(), [Object.t()]) :: [map()]
  def notes(%Project{} = project, %Scene{} = scene, parts) do
    ids = MapSet.new(parts, & &1.id)
    stale = Plugins.stale(project, scene)

    stale_notes =
      for %Object{id: id, derived: %{} = d} <- parts, reason = stale[id] do
        issue(
          "plugin_stale",
          [id],
          "#{id} is stale: #{reason}, so this export prints the shape #{d["plugin"]} made before.",
          ~s(plugin_run {"rerun": "#{id}"} updates it; then export again.)
        )
      end

    skipped =
      for {id, plugin} <- ExportHooks.skipped(scene), MapSet.member?(ids, id) do
        issue(
          "extras_skipped",
          [id],
          "#{id} has print extras from #{plugin}, which isn't installed: the 3MF leaves them out.",
          "Install #{plugin} again, or take its entry out of #{id}'s print.extras."
        )
      end

    stale_notes ++ skipped ++ development(parts)
  end

  @doc """
  A `connector_development` warning for each cut connector whose profile is still
  development: Clay checked its geometry, and nobody has qualified how it prints or
  how it is repaired.
  """
  @spec development([Object.t()]) :: [map()]
  def development(parts) do
    for %Object{cut_connection: %{"profile" => %{"status" => "development"} = profile}} = o <-
          parts do
      family = profile["family"] && String.capitalize(profile["family"])

      issue(
        "connector_development",
        [o.id],
        "#{o.name || o.id} is a development #{family || "cut"} connector. Geometry checked. Printing and repair are not yet qualified.",
        nil
      )
    end
  end

  @doc "A warning in the shape of the report's issues."
  @spec issue(String.t(), [String.t()], String.t(), String.t() | nil) :: map()
  def issue(code, objects, message, fix) do
    %{
      "code" => code,
      "severity" => "warning",
      "objects" => objects,
      "joint" => nil,
      "state" => nil,
      "message" => message,
      "fix" => fix,
      "where" => nil,
      "direction" => nil,
      "moved" => nil,
      "image" => nil
    }
  end

  @doc "The parts that print: every part not laser cut, or the listed ones (unknown ids are an error)."
  @spec parts(Scene.t(), [String.t()] | nil) :: {:ok, [Object.t()]} | {:error, String.t()}
  def parts(%Scene{} = scene, ids \\ nil) do
    parts = Enum.filter(scene.objects, &(&1.role == "part" and not Clay.Laser.part?(&1)))
    laser = for o <- scene.objects, Clay.Laser.part?(o), do: o.id

    case ids do
      nil ->
        cond do
          parts != [] ->
            {:ok, parts}

          laser != [] ->
            {:error, "nothing to print: every part is laser cut, so export_laser makes its files"}

          true ->
            {:error, "nothing to print: the scene has no parts"}
        end

      ids ->
        known = MapSet.new(parts, & &1.id)

        case Enum.reject(ids, &MapSet.member?(known, &1)) do
          [] ->
            {:ok, Enum.filter(parts, &(&1.id in ids))}

          bad ->
            cut = Enum.filter(bad, &(&1 in laser))

            {:error,
             "not printed parts of this scene: #{Enum.join(bad, ", ")}" <>
               if(cut != [], do: " (#{Enum.join(cut, ", ")} laser cut: export_laser)", else: "")}
        end
    end
  end

  @doc """
  A part's build items: its installed copy (`copy` 0, `copy_role` `use`) and, with
  `:spares`, each of its `Object.spares/1` spares (`copy` k, `copy_role` `spare`),
  which print from the same STL with the same settings. `:one` gives the installed
  copy alone.
  """
  @spec copies(Project.t(), Scene.t(), Scene.anchors(), Object.t(), :spares | :one) :: [map()]
  def copies(%Project{} = project, %Scene{} = scene, anchors, %Object{} = o, policy) do
    use =
      project
      |> part(scene, anchors, o)
      |> Map.merge(%{"source_object_id" => o.id, "copy" => 0, "copy_role" => "use"})

    spares =
      for {id, k} <- Enum.with_index(tl(copy_ids(o, policy)), 1) do
        %{
          use
          | "id" => id,
            "name" => "#{o.name || o.id}, spare #{k}",
            "copy" => k,
            "copy_role" => "spare"
        }
      end

    [use | spares]
  end

  @doc "The ids of a part's build items: its own, then `<id>-spare-<k>` for each spare."
  @spec copy_ids(Object.t(), :spares | :one) :: [String.t()]
  def copy_ids(%Object{id: id} = o, policy \\ :spares) do
    n = if policy == :one, do: 0, else: Object.spares(o)
    [id | for(k <- 1..n//1, do: "#{id}-spare-#{k}")]
  end

  @doc """
  One part's entry: id, name, stl, color, material, rotate, plate, test, flex,
  holes, captive, and `holes_as_modelled`. A part with hardware holes but no
  `print.rotate` prints as modelled: `clay_holes()` shaped its teardrops for
  that (`Clay.Hardware`), and a turned part would print them wrong.
  """
  @spec part(Project.t(), Scene.t(), Scene.anchors(), Object.t()) :: map()
  def part(%Project{} = project, %Scene{} = scene, anchors, %Object{} = o) do
    print = o.print || %{}
    pockets = pockets(scene, anchors, o.id)
    as_modelled = print["rotate"] == nil and holed?(scene, o.id)

    %{
      "id" => o.id,
      "name" => o.name,
      "stl" => Assembly.stl_path(project, o.id),
      "color" => o.color,
      "material" => print["material"] || "pla",
      "rotate" => if(as_modelled, do: [0, 0, 0], else: print["rotate"]),
      "holes_as_modelled" => as_modelled,
      "plate" => print["plate"],
      "test" => print["test"] == true,
      "flex" => flex(scene, o.id),
      "holes" => hole_hints(pockets),
      "captive" =>
        for(
          %{"feature" => "captive"} = p <- pockets,
          do: Map.take(p, ~w(object point axis depth label note))
        ),
      "zones" => zones(project, scene, anchors, o.id)
    }
  end

  defp zones(project, scene, anchors, part_id) do
    case for(v <- Volume.on(scene, part_id), Volume.zone?(v), do: v) do
      [] ->
        []

      list ->
        to_part = scene |> Scene.world_matrix(part_id, anchors, 0.0) |> Math.invert()

        for v <- list do
          world = Scene.world_matrix(scene, v.id, anchors, 0.0)

          matrix =
            Math.multiply(to_part, world)
            |> Enum.map(&(Float.round(&1 * 1.0, 6) + 0.0))

          base = %{
            "id" => v.id,
            "name" => v.name,
            "kind" => v.volume["kind"],
            "stl" => Assembly.stl_path(project, v.id),
            "matrix" => matrix,
            "volume_mm3" => Float.round(Volume.own_mm3(v.source) * 1.0, 3)
          }

          if v.volume["kind"] == "settings",
            do: Map.put(base, "settings", Volume.format_settings(v.volume["settings"] || %{})),
            else: base
        end
    end
  end

  defp holed?(scene, id),
    do: Enum.any?(scene.objects, &(&1.role == "hardware" and Map.has_key?(&1.holes || %{}, id)))

  @doc "Orientation hints for `clay-py orient --spec`: the part's flex and hole axes."
  @spec hints(Scene.t(), Scene.anchors(), String.t()) :: map()
  def hints(%Scene{} = scene, anchors, id) do
    %{"flex" => flex(scene, id), "holes" => hole_hints(pockets(scene, anchors, id))}
  end

  # Copies of one object usually share an axis; score each direction once.
  defp hole_hints(pockets) do
    pockets
    |> Enum.map(&Map.take(&1, ~w(id axis feature)))
    |> Enum.uniq_by(&{&1["id"], Enum.map(&1["axis"], fn v -> Float.round(v * 1.0, 2) end)})
  end

  defp flex(scene, id) do
    for %{"flex" => %{"body" => ^id, "axis" => axis}} = j <- scene.joints,
        do: %{"id" => j["id"], "axis" => axis}
  end

  # One entry per copy of each hardware object that a gripping pocket of this
  # part (an insert hole or a captive pocket) holds: the copy's origin and +Z
  # in the part's frame.
  defp pockets(scene, anchors, id) do
    to_part = scene |> Scene.world_matrix(id, anchors, 0.0) |> Math.invert()

    for %Object{role: "hardware"} = hw <- scene.objects,
        feature_name = (hw.holes || %{})[id],
        item = Hardware.item(hw.source["item"]),
        feature = item && item["features"][feature_name],
        is_map(feature) and feature["type"] in @gripped,
        world <- Scene.instance_matrices(scene, hw.id, anchors, 0.0) do
      [_, _, c, x, _, _, f, y, _, _, i, z | _] = Math.multiply(to_part, world)

      %{
        "id" => hw.id,
        "object" => hw.id,
        "feature" => feature["type"],
        "point" => [x, y, z],
        "axis" => [c, f, i],
        "depth" => feature["depth"] || 0,
        "label" => plural(item["short"] || item["title"]),
        "note" => pole(hw.name)
      }
    end
  end

  defp plural(nil), do: "pieces"
  defp plural(name), do: if(String.ends_with?(name, "s"), do: name, else: name <> "s")

  # A magnet's hardware name says which face goes up ("N up").
  defp pole(name) when is_binary(name) do
    case Regex.run(~r/\b([NS]) up\b/i, name) do
      [_, pole] -> "#{String.upcase(pole)} up"
      nil -> nil
    end
  end

  defp pole(_), do: nil
end
