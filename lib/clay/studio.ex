defmodule Clay.Studio do
  @moduledoc """
  Actions shared by the UI and the agent's MCP tools. Every change to the
  model or reference is broadcast so open viewers update immediately.
  """

  alias Clay.{Assembly, Chat, Cli, History, Project, Projects, Scad, Scene}
  alias Clay.Scene.{Math, Object, Volume}

  @doc """
  Renders the whole scene with `Clay.Assembly.render/2`, which also pushes it to
  every open viewer. Answers in the shape single-file projects always had: the
  first part's `stats`, `echo`, `warnings` and `bbox`, `stl` (`model.stl`) and
  `views`, plus the assembly's `manifest`, `objects` and `anchors`.
  """
  def render(%Project{} = project, opts \\ []) do
    case Assembly.render(project, opts) do
      {:ok, result} ->
        case Enum.find(
               result.manifest["objects"],
               &(&1["role"] == "part" and result.objects[&1["id"]])
             ) do
          nil ->
            {:error, "nothing to print: the scene has no parts"}

          %{"id" => id} ->
            {:ok,
             result.objects[id]
             |> Map.take([:stats, :echo, :warnings, :bbox])
             |> Map.merge(%{stl: Project.model_stl(project), views: result.views})
             |> Map.merge(Map.take(result, [:manifest, :objects, :anchors]))}
        end

      {:error, errors} ->
        {:error, Enum.map_join(errors, "\n\n", fn {id, log} -> "#{id}: #{log}" end)}
    end
  end

  @doc "Writes views.png, a look at the whole scene. Returns its path, or nil."
  def views(%Project{} = project) do
    case Assembly.look(project, out: Project.views_png(project)) do
      {:ok, path} -> path
      {:error, _} -> nil
    end
  end

  @doc """
  Opens the design in Bambu Studio on this Mac (`Clay.Export.open_path/1`).
  Two or more printed parts open as the exported 3MF, with plates, exporting
  first when the last export is stale. A single part opens as an STL named
  after the project. Returns the path it opened. Hosted Clay and Clay Local
  have no Mac to open it on, so it fails before rendering.
  """
  def open_in_slicer(%Project{} = project) do
    with :ok <- Clay.Hosted.mac_only() do
      case path_for_slicer(project) do
        {:export, _path} ->
          Clay.Export.open(project)

        {:stl, path} ->
          with {:ok, _} <- render(project, views: false) do
            File.mkdir_p!(Path.dirname(path))
            File.cp!(Project.model_stl(project), path)
            Clay.Export.open_path(path)
          end
      end
    end
  end

  @doc """
  What `open_in_slicer/1` opens: `{:export, 3mf}` when the scene has two or
  more parts that print (test prints don't count) or when any printed part
  carries a print/support zone volume, else `{:stl, path}`.
  """
  def path_for_slicer(%Project{} = project) do
    scene = Scene.load(project)

    printed =
      Enum.filter(scene.objects, fn o ->
        o.role == "part" and not Clay.Laser.part?(o) and (o.print || %{})["test"] != true
      end)

    has_zone? =
      Enum.any?(printed, fn part ->
        Enum.any?(Volume.on(scene, part.id), &Volume.zone?/1)
      end)

    if length(printed) >= 2 or has_zone?,
      do: {:export, Clay.Export.file(project)},
      else: {:stl, Project.path(project, "out/#{project.slug}.stl")}
  end

  def compare(%Project{} = project) do
    cond do
      not Project.reference?(project) ->
        {:error, "no reference mesh yet"}

      not Project.model?(project) ->
        {:error, "render the model first"}

      true ->
        Cli.py([
          "compare",
          "--model",
          Project.model_stl(project),
          "--ref",
          Project.reference_stl(project)
        ])
    end
  end

  @doc """
  Customizer parameters of a scad object's source file, `nil` meaning the first
  scad part. A value the object sets in `source.defines` overrides the file's.
  """
  def params(%Project{} = project, object_id \\ nil) do
    with {:ok, _o, path, defines} <- scad_object(project, object_id),
         {:ok, source} <- File.read(path) do
      for p <- Scad.params(source) do
        case Map.fetch(defines, p.name) do
          {:ok, v} when is_number(v) and p.type == :number -> %{p | value: v}
          {:ok, v} when is_boolean(v) and p.type == :bool -> %{p | value: v}
          {:ok, v} when is_binary(v) and p.type == :string -> %{p | value: v}
          _ -> p
        end
      end
    else
      _ -> []
    end
  end

  @doc """
  Sets parameters of a scad object (`nil`: the first scad part). New defaults
  go into its .scad file, except for names the object overrides in
  `source.defines`, which are updated there so the change takes effect. The
  special `holds` list is validated against the current scene and written with
  the defaults in the same operation.
  Resolution and writes share History's lock so a restore cannot replace a
  successful parameter edit between its validation and input replacement.
  """
  def set_params(%Project{} = project, values, object_id \\ nil) when is_map(values) do
    History.hold(project, "user", fn _save ->
      with {:ok, o, path, defines} <- scad_object(project, object_id) do
        values = Map.new(values, fn {k, v} -> {to_string(k), v} end)
        {holds, values} = Map.pop(values, "holds")

        {defined, in_file} =
          Enum.split_with(values, fn {k, _} -> Map.has_key?(defines, to_string(k)) end)

        with :ok <- validate_holds(project, o, holds),
             :ok <- write_params(path, in_file, holds),
             :ok <- write_defines(project, o, defines, defined) do
          Chat.broadcast(Clay.Project.key(project), {:project, :changed})
          :ok
        end
      end
    end)
  end

  defp validate_holds(_project, _obj, nil), do: :ok

  defp validate_holds(project, obj, holds) when is_list(holds) do
    scene = Scene.load(project)

    missing =
      for h <- holds, h == obj.id or not is_binary(h) or is_nil(Scene.get(scene, h)), do: h

    if missing == [] do
      :ok
    else
      known = for o <- scene.objects, o.id != obj.id, do: o.id

      {:error,
       "holds: no object #{Enum.map_join(missing, ", ", &inspect/1)} (objects: #{Enum.join(known, ", ")}). Nothing was changed."}
    end
  end

  defp validate_holds(_project, _obj, other),
    do: {:error, "holds is a list of object ids, not #{inspect(other)}."}

  defp write_params(_path, [], nil), do: :ok

  defp write_params(path, values, holds) do
    with {:ok, source} <- File.read(path),
         {:ok, source} <- set_holds(source, holds, path),
         {:ok, source} <-
           Enum.reduce_while(values, {:ok, source}, fn {name, value}, {:ok, source} ->
             case Scad.set_param(source, to_string(name), value) do
               {:ok, source} -> {:cont, {:ok, source}}
               error -> {:halt, error}
             end
           end) do
      File.write(path, source)
    else
      {:error, reason} when is_atom(reason) ->
        {:error, "Can't update #{Path.basename(path)}: #{:file.format_error(reason)}"}

      error ->
        error
    end
  end

  defp set_holds(source, nil, _path), do: {:ok, source}

  defp set_holds(source, holds, path) do
    case Scad.set_holds(source, holds) do
      :error -> {:error, "#{Path.basename(path)} has no `holds = [...]` list."}
      result -> result
    end
  end

  defp write_defines(_project, _o, _defines, []), do: :ok

  defp write_defines(project, o, defines, values) do
    new = Enum.reduce(values, defines, fn {k, v}, acc -> Map.put(acc, to_string(k), v) end)

    with {:ok, _} <- Scene.update_object(project, o.id, %{"source" => %{"defines" => new}}),
         do: :ok
  end

  defp scad_object(project, id) do
    scene = Scene.load(project)

    object =
      if id,
        do: Scene.get(scene, id),
        else:
          Enum.find(
            scene.objects,
            &match?(%Object{role: "part", source: %{"type" => "scad"}}, &1)
          )

    case object do
      %Object{source: %{"type" => "scad", "file" => file} = source} = o ->
        {:ok, o, Path.join(project.dir, file), source["defines"] || %{}}

      nil ->
        {:error, if(id, do: "no object #{inspect(id)}", else: "the scene has no scad part")}

      %Object{id: id, source: source} ->
        {:error, "#{id} is a #{source["type"]} object, not a .scad file"}
    end
  end

  @doc """
  Re-normalizes the reference so its extent along `axis` equals `mm`.
  Used when the scan or photo reconstruction has no real-world scale.
  """
  def rescale_reference(%Project{} = project, axis, mm) do
    prepare_reference(
      project,
      fn ->
        case reference_meta(project) do
          {:ok, %{"source" => source}} -> {:ok, source}
          _ -> {:error, "no reference source recorded"}
        end
      end,
      ["--known-length", to_string(mm), "--axis", axis]
    )
  end

  def normalize_reference(%Project{} = project, source, extra \\ []) do
    prepare_reference(project, fn -> {:ok, source} end, extra)
  end

  defp prepare_reference(project, resolve, extra) do
    stage = %{project | dir: Project.path(project, "out/reference-#{Ecto.UUID.generate()}")}
    File.mkdir_p!(Project.path(stage, ""))

    try do
      prepared =
        History.hold(project, "user", fn _save ->
          Scene.hold(project, fn _replace ->
            with {:ok, source} <- resolve.() do
              snapshot = History.snapshot(project)
              # Saved Main sources can be replaced during normalization. Keep our
              # own bytes; uploads and reconstruction sources are outside restore.
              input =
                case Enum.find(snapshot.files, fn {rel, _} ->
                       Path.expand(rel, project.dir) == Path.expand(source)
                     end) do
                  {_, bytes} ->
                    input = Path.join(stage.dir, Path.basename(source))
                    File.write!(input, bytes)
                    input

                  nil ->
                    source
                end

              {:ok, source, input, snapshot.hash, reference_meta(project)}
            end
          end)
        end)

      with {:ok, source, input, baseline, meta_before} <- prepared,
           {:ok, done} <-
             Cli.py(
               [
                 "normalize",
                 "--input",
                 input,
                 "--out-stl",
                 Project.reference_stl(stage),
                 "--out-glb",
                 Project.reference_glb(stage)
               ] ++ extra
             ),
           {:ok, analysis} <- analyze(stage) do
        History.hold(project, "user", fn _save ->
          Scene.hold(project, fn _replace ->
            if History.fingerprint(project) == baseline and reference_meta(project) == meta_before do
              publish_reference(project, stage, source, extra, done, analysis)
            else
              {:error, "Main changed while preparing the reference. Try again."}
            end
          end)
        end)
      end
    after
      File.rm_rf(stage.dir)
    end
  end

  defp publish_reference(project, stage, source, extra, done, analysis) do
    done =
      Map.merge(done, %{
        "stl" => Project.reference_stl(project),
        "glb" => Project.reference_glb(project)
      })

    meta = %{"source" => source, "normalize" => done, "args" => extra}
    File.write!(Project.path(stage, "reference.json"), Jason.encode!(meta, pretty: true))
    # Analysis includes absolute paths. Rewrite those before publishing its JSON.
    body = File.read!(Project.analysis_json(stage))
    File.write!(Project.analysis_json(stage), String.replace(body, stage.dir, project.dir))

    files =
      ~w(reference.stl reference.glb reference.json analysis.json) ++
        Enum.map(
          Path.wildcard(Project.path(stage, "analysis/*")),
          &Path.relative_to(&1, Project.path(stage, ""))
        )

    Enum.each(files, fn rel ->
      dest = Project.path(project, rel)
      File.mkdir_p!(Path.dirname(dest))
      File.rename!(Project.path(stage, rel), dest)
    end)

    Chat.broadcast(
      Project.key(project),
      {:viewer, :ref, Project.url(project, Project.reference_glb(project))}
    )

    Clay.Projects.refresh_card(project)
    Chat.broadcast(Project.key(project), {:project, :changed})
    {:ok, Map.put(done, "summary", analysis["summary"])}
  end

  def analyze(%Project{} = project) do
    Cli.py([
      "analyze",
      "--mesh",
      Project.reference_stl(project),
      "--out-json",
      Project.analysis_json(project),
      "--out-dir",
      Project.path(project, "analysis")
    ])
  end

  def reference_meta(project) do
    with {:ok, body} <- File.read(Project.path(project, "reference.json")), do: Jason.decode(body)
  end

  def reference_summary(project) do
    with {:ok, body} <- File.read(Project.analysis_json(project)),
         {:ok, analysis} <- Jason.decode(body) do
      {:ok, analysis}
    end
  end

  @doc """
  Builds new volume attrs for `part` of `kind` (`"carve"` or `"add"`), sized
  from `bbox` (the part's own-frame box from the manifest) and seated on `hit`
  (`%{"p" => [x, y, z], "n" => [nx, ny, nz], "wall" => mm | nil}` in the
  part's own frame) when present, else on the top of `bbox`.

  Pass `shape: "box" | "cylinder" | "sphere"` in `opts` (or in `hit["shape"]`)
  to pick a form; defaults to `"cylinder"` for `"carve"` and `"box"` for
  `"add"`.
  """
  @spec volume_attrs(Scene.t(), Object.t(), String.t(), map() | nil, map() | nil, keyword()) ::
          map()
  def volume_attrs(%Scene{} = scene, %Object{} = part, kind, bbox, hit \\ nil, opts \\ []) do
    {sx, sy, sz, cx, cy, cz, zmax} = bbox_metrics(bbox)
    shape = opts[:shape] || (is_map(hit) && hit["shape"]) || default_volume_shape(kind)
    wall = if is_map(hit) and is_number(hit["wall"]) and hit["wall"] > 0, do: hit["wall"] * 1.0
    {source, offset} = volume_source_and_offset(kind, shape, sx, sy, sz, wall)

    transform =
      case parse_hit(hit) do
        {:ok, p, n} ->
          snapped = snap_axis(n)
          origin = vec_sub(p, vec_scale(snapped, offset))
          rotate = frame_rotate(snapped)

          %{
            "translate" => Enum.map(origin, &round1/1),
            "rotate" => Enum.map(rotate, &round1/1)
          }

        :none ->
          z =
            case kind do
              "carve" -> zmax - offset
              "add" -> zmax - offset
              _ -> cz - offset
            end

          %{
            "translate" => Enum.map([cx, cy, z], &round1/1),
            "rotate" => [0, 0, 0]
          }
      end

    {base_id, base_name, volume_map} =
      case kind do
        "carve" ->
          {"hole", "Hole", %{"kind" => "carve"}}

        "add" ->
          {"block", "Block", %{"kind" => "add"}}

        "settings" ->
          preset = opts[:preset] || "stronger"
          settings = Map.get(Volume.presets(), preset, Volume.presets()["stronger"])
          {"stronger", "Stronger here", %{"kind" => "settings", "settings" => settings}}

        "supports" ->
          {"supports", "Supports here", %{"kind" => "supports"}}

        "no_supports" ->
          {"no_supports", "No supports here", %{"kind" => "no_supports"}}

        _ ->
          {"volume", "Volume", %{"kind" => kind}}
      end

    taken = MapSet.new(scene.objects, & &1.id)
    id = free_id("#{part.id}_#{base_id}", taken)

    %{
      "id" => id,
      "name" => base_name,
      "role" => "volume",
      "volume" => volume_map,
      "parent" => part.id,
      "anchor" => nil,
      "source" => source,
      "transform" => transform
    }
  end

  defp default_volume_shape("carve"), do: "cylinder"
  defp default_volume_shape(_), do: "box"

  defp bbox_metrics(%{"min" => [x0, y0, z0], "max" => [x1, y1, z1], "size" => [sx, sy, sz]})
       when is_number(x0) and is_number(y0) and is_number(z0) and is_number(x1) and
              is_number(y1) and is_number(z1) and is_number(sx) and is_number(sy) and
              is_number(sz) do
    {max(sx * 1.0, 1.0), max(sy * 1.0, 1.0), max(sz * 1.0, 1.0), (x0 + x1) / 2, (y0 + y1) / 2,
     (z0 + z1) / 2, z1 * 1.0}
  end

  defp bbox_metrics(_), do: {10.0, 10.0, 10.0, 0.0, 0.0, 5.0, 10.0}

  defp volume_source_and_offset("carve", shape, sx, sy, sz, wall) do
    d = clamp_num(Float.round(min(sx, sy) / 4, 0), 3.0, 20.0)
    wall_ref = if wall, do: wall / 2, else: sz / 2
    depth = round1(max(1.0, min(d, wall_ref)))
    h = round1(depth + 0.2)

    case shape do
      "box" ->
        {%{"type" => "primitive", "shape" => "box", "size" => [round1(d), round1(d), h]}, depth}

      "sphere" ->
        {%{"type" => "primitive", "shape" => "sphere", "d" => round1(d)}, round1(d / 4)}

      _ ->
        {%{"type" => "primitive", "shape" => "cylinder", "d" => round1(d), "h" => h}, depth}
    end
  end

  defp volume_source_and_offset("add", shape, sx, sy, _sz, _wall) do
    s = clamp_num(Float.round(min(sx, sy) / 3, 0), 4.0, 20.0) |> round1()

    case shape do
      "cylinder" ->
        {%{"type" => "primitive", "shape" => "cylinder", "d" => s, "h" => s}, 0.2}

      "sphere" ->
        {%{"type" => "primitive", "shape" => "sphere", "d" => s}, round1(-(s / 2 - 0.2))}

      _ ->
        {%{"type" => "primitive", "shape" => "box", "size" => [s, s, s]}, 0.2}
    end
  end

  defp volume_source_and_offset(_zone, shape, sx, sy, sz, _wall) do
    x = round1(max(5.0, sx / 3))
    y = round1(max(5.0, sy / 3))
    z = round1(max(5.0, sz / 3))

    case shape do
      "cylinder" ->
        {%{"type" => "primitive", "shape" => "cylinder", "d" => min(x, y), "h" => z}, z / 2}

      "sphere" ->
        {%{"type" => "primitive", "shape" => "sphere", "d" => min(min(x, y), z)}, 0.0}

      _ ->
        {%{"type" => "primitive", "shape" => "box", "size" => [x, y, z]}, z / 2}
    end
  end

  defp parse_hit(%{"p" => [px, py, pz], "n" => [nx, ny, nz]})
       when is_number(px) and is_number(py) and is_number(pz) and is_number(nx) and
              is_number(ny) and is_number(nz) do
    len = :math.sqrt(nx * nx + ny * ny + nz * nz)

    if len > 1.0e-6 do
      {:ok, [px * 1.0, py * 1.0, pz * 1.0], [nx / len, ny / len, nz / len]}
    else
      :none
    end
  end

  defp parse_hit(_), do: :none

  # Snap a unit normal to a part axis when within 2 degrees (cos 2° ≈ 0.9993908).
  @snap_cos :math.cos(2 * :math.pi() / 180)
  @cardinals [
    [1.0, 0.0, 0.0],
    [-1.0, 0.0, 0.0],
    [0.0, 1.0, 0.0],
    [0.0, -1.0, 0.0],
    [0.0, 0.0, 1.0],
    [0.0, 0.0, -1.0]
  ]

  defp snap_axis(n) do
    Enum.find(@cardinals, n, fn axis -> vec_dot(n, axis) >= @snap_cos end)
  end

  # Orthonormal frame with +Z = n and X = part X (or Y when X ∥ n) projected onto the face.
  defp frame_rotate(z) do
    ref = if abs(vec_dot([1.0, 0.0, 0.0], z)) > 0.99, do: [0.0, 1.0, 0.0], else: [1.0, 0.0, 0.0]
    x = ref |> vec_sub(vec_scale(z, vec_dot(ref, z))) |> vec_norm()
    y = vec_cross(z, x) |> vec_norm()

    [x0, x1, x2] = x
    [y0, y1, y2] = y
    [z0, z1, z2] = z

    m = [
      x0,
      y0,
      z0,
      0.0,
      x1,
      y1,
      z1,
      0.0,
      x2,
      y2,
      z2,
      0.0,
      0.0,
      0.0,
      0.0,
      1.0
    ]

    Math.decompose(m)["rotate"]
  end

  defp vec_dot([a, b, c], [x, y, z]), do: a * x + b * y + c * z
  defp vec_sub([a, b, c], [x, y, z]), do: [a - x, b - y, c - z]
  defp vec_scale([a, b, c], s), do: [a * s, b * s, c * s]
  defp vec_cross([a, b, c], [x, y, z]), do: [b * z - c * y, c * x - a * z, a * y - b * x]

  defp vec_norm([a, b, c]) do
    l = :math.sqrt(a * a + b * b + c * c)
    if l > 1.0e-9, do: [a / l, b / l, c / l], else: [1.0, 0.0, 0.0]
  end

  defp clamp_num(v, lo, hi), do: v |> max(lo) |> min(hi)

  defp round1(v) do
    r = Float.round(v * 1.0, 1)
    if abs(r) < 1.0e-9, do: 0, else: whole(r)
  end

  @doc """
  A copy of `o` as new attrs with id `id`: the same source, settings and pin,
  named "<name> copy" and set beside it, its rendered `size` plus 10 mm along X
  (20 mm before a render), so it shows at once. A volume shifts along its own
  local X axis so a side-face copy stays on that face. `copy_family/4` adds
  the object's volumes.
  """
  def copy_attrs(%Object{role: "volume"} = o, id, size) do
    dx =
      case o.source do
        %{"shape" => "box", "size" => [w, _, _]} when is_number(w) ->
          Float.round(w + 4.0, 1)

        %{"shape" => "cylinder", "d" => d} when is_number(d) ->
          Float.round(d + 4.0, 1)

        %{"shape" => "sphere", "d" => d} when is_number(d) ->
          Float.round(d + 4.0, 1)

        _ ->
          case size do
            [x, _, _] when is_number(x) -> Float.round(x + 4.0, 1)
            _ -> 12.0
          end
      end

    # Offset along the volume's own local X axis (first column of its rotation matrix).
    [r00, _, _, _, r10, _, _, _, r20 | _] =
      Math.from_transform(%{"rotate" => o.transform["rotate"] || [0, 0, 0]})

    [x, y, z] =
      case o.transform["translate"] do
        [_, _, _] = t -> t
        _ -> [0, 0, 0]
      end

    next = [round1(x + r00 * dx), round1(y + r10 * dx), round1(z + r20 * dx)]

    o
    |> Object.to_map()
    |> Map.delete("implicit")
    |> Map.merge(%{
      "id" => id,
      "name" => "#{o.name} copy",
      "transform" => Map.put(o.transform, "translate", next)
    })
  end

  def copy_attrs(%Object{} = o, id, size) do
    dx =
      case size do
        [x, _, _] when is_number(x) -> Float.round(x + 10.0, 1)
        _ -> 20
      end

    [x, y, z] =
      case o.transform["translate"] do
        [_, _, _] = t -> t
        _ -> [0, 0, 0]
      end

    o
    |> Object.to_map()
    |> Map.delete("implicit")
    |> Map.merge(%{
      "id" => id,
      "name" => "#{o.name} copy",
      "transform" => Map.put(o.transform, "translate", Enum.map([x + dx, y, z], &whole/1))
    })
  end

  @doc """
  A copy of `o` as `copy_attrs/3` makes it, followed by a copy of each volume
  on it (`Clay.Scene.Volume.on/2`) pinned to the copy where it sits on `o`.
  A volume's id takes the copy's in place of `o`'s (`stand_hole` becomes
  `stand_2_hole`), made unique in `scene`. Add them together with
  `Clay.Scene.add_objects/3`, so the copy comes with all its holes or not at
  all. Duplicate in the Objects tab and `add_object`'s `copy` both use it.
  """
  @spec copy_family(Scene.t(), Object.t(), String.t(), [number()] | nil) :: [map()]
  def copy_family(%Scene{} = scene, %Object{} = o, id, size) do
    taken = MapSet.new([id | Enum.map(scene.objects, & &1.id)])

    {volumes, _taken} =
      Enum.map_reduce(Volume.on(scene, o.id), taken, fn v, taken ->
        new = free_id(volume_id(v.id, o.id, id), taken)

        attrs = v |> Object.to_map() |> Map.merge(%{"id" => new, "parent" => id})

        {attrs, MapSet.put(taken, new)}
      end)

    [copy_attrs(o, id, size) | volumes]
  end

  defp volume_id(vid, from, to), do: "#{to}_#{String.replace_prefix(vid, from <> "_", "")}"

  defp free_id(base, taken) do
    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&if(&1 == 1, do: base, else: "#{base}_#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  defp whole(v) when is_float(v) and v == trunc(v), do: trunc(v)
  defp whole(v), do: v

  @doc "Reference photos and frames, newest first, as project-relative paths."
  def media(%Project{} = project) do
    ["media/*", "frames/*/*"]
    |> Enum.flat_map(&Path.wildcard(Path.join(Project.clay_dir(project), &1)))
    |> Enum.filter(
      &(Path.extname(&1)
        |> String.downcase()
        |> Kernel.in(~w(.jpg .jpeg .png .webp)))
    )
    |> Enum.sort_by(&File.stat!(&1, time: :posix).mtime, :desc)
    |> Enum.map(&Path.relative_to(&1, project.dir))
  end

  @doc "Axis-aligned bounding box of an STL, `%{min:, max:, size:}`, or nil."
  def stl_bbox(path) do
    case Clay.Assembly.Stl.stats(path) do
      %{bbox: bbox} -> bbox
      nil -> nil
    end
  end

  def reload(%Project{id: id}) when is_binary(id), do: Projects.get!(id)
  def reload(%Project{slug: slug}), do: Projects.get!(slug)
end
