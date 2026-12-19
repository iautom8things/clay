defmodule Clay.Assembly.Compose do
  @moduledoc """
  A part's volumes, baked into it with `clay-py compose` (docs/SCENES.md,
  "Volumes"). A part with volumes renders its source to `<id>.body.stl` and
  `<id>.body.json` under the key it always had, and its `<id>.stl` and
  `<id>.json` are that body with every add joined and every carve cut out.
  A part without volumes renders as it always did. A plugin's source that
  carries its part's volumes (docs/PLUGINS.md 4.5.2) is changed the same
  way, and what goes wrong names the part made from it.

  No add fills a cut the part's code makes with the Clay library: its
  `clay_negative` pockets, the swept STLs at their seats, and, when it calls
  `clay_holes()`, its hardware holes, redrawn alone by a holes-only render
  (`holes/3`) to `<id>.holes.stl`. These protected cuts trim the adds only,
  so material the code put back inside a pocket stays.

  The final key is the body's key, each volume's seat in the part's frame
  and its own render key (so a fit's growth too), with adds the protected
  cuts' rows and the holes render's key, and this engine's code
  (`version/0`), in an order that doesn't depend on the scene's. Moving a
  volume reruns only the compose; moving the part with its volumes reruns
  nothing, because seats are part-relative.

  The first volume on a rendered part copies its files to the body's
  (`promote/3`), so it costs only the compose, and removing the last copies
  them back (`demote/3`). Both copy, never rename, and only when the source
  sidecar's key is the body key, which a final key never is, so a carved STL
  never comes back as a body. Each STL goes in with its old sidecar removed
  and its new one written after it, so a write cut short leaves an STL no
  key vouches for, which the next render makes again.

  A failure writes nothing, so the part keeps its last good STL. The final
  sidecar keeps the body's echo, warnings, notes and rows, takes its box and
  stats from the final STL, and adds `body_key` with what compose measured:
  `pieces`, `repaired` and each volume's raw effects under `volumes`, which
  `Clay.Scene.Volume.notes/2` words.
  """

  alias Clay.{Cli, Project, Scad, ScadLib, Scene}
  alias Clay.Assembly.Stl
  alias Clay.Scene.{Object, Volume}

  @timeout to_timeout(minute: 10)
  @identity [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0]
  # The clay_py modules on compose's path whose change should recompose a part, for
  # version/0. printability, which pieces loads, also imports look, fonts and negative:
  # none of them changes what compose makes (look and fonts draw, and negative, frozen
  # byte for byte, serves only printability's fused-piece check), so they're left out.
  @code ~w(compose mesh_repair events mesh_input pieces printability upload_validation)

  @doc """
  What `part`'s volumes need from a render: each volume and its seat in the
  part's frame, or nil when no volume changes it.
  """
  @spec inputs(map(), Object.t()) :: [%{volume: Object.t(), seat: [float()]}] | nil
  def inputs(%{scene: scene, anchors: anchors, volumes: volumes}, %Object{id: id}) do
    case Map.get(volumes, id, []) do
      [] ->
        nil

      ids ->
        for vid <- ids do
          [seat | _] = Scene.relative_frames(scene, vid, id, anchors, 1)
          %{volume: Scene.get(scene, vid), seat: round_matrix(seat)}
        end
    end
  end

  @doc "Copies `id`'s render to its body files when that render's key is `key`."
  @spec promote(Project.t(), String.t(), String.t()) :: :ok
  def promote(project, id, key), do: copy(project, id, "", ".body", key)

  @doc "Copies `id`'s body files back to its render when the body's key is `key`."
  @spec demote(Project.t(), String.t(), String.t()) :: :ok
  def demote(project, id, key), do: copy(project, id, ".body", "", key)

  defp copy(project, id, from, to, key) do
    meta = read_json(path(project, id <> from, "json"))

    if match?(%{"key" => ^key}, meta) and
         not match?(%{"key" => ^key}, read_json(path(project, id <> to, "json"))) do
      File.rm(path(project, id <> to, "json"))

      # A body's cached check cannot vouch for the part's later final geometry or image.
      with :ok <- cp(path(project, id <> from, "stl"), path(project, id <> to, "stl")),
           do: write_json(path(project, id <> to, "json"), Map.delete(meta, "printability"))
    end

    :ok
  end

  # A copy cut short leaves a .tmp.stl, which prune removes and no checkpoint carries.
  defp cp(from, to) do
    tmp = "#{to}.#{System.unique_integer([:positive])}.tmp.stl"
    with :ok <- File.cp(from, tmp), do: File.rename(tmp, to)
  end

  @doc """
  Bakes `inputs` (`inputs/2`) into `body`, the body's render info, unless
  the final files already have this key. Returns the final sidecar with what
  changed in each volume's effects since the last bake, which no later
  cache hit repeats, or the part's error in words.

  It writes nothing while a volume's anchor isn't published: the scene would
  put it at the part's origin.
  """
  @spec apply(map(), Object.t(), map(), [map()]) :: {:ok, map(), [map()]} | {:error, String.t()}
  def apply(%{project: project} = ctx, %Object{} = part, body, inputs) do
    # A plugin's source bakes its volumes for the part made from it, so the words name that part.
    shown = Scene.owner(ctx.scene, part)

    with :ok <- placed(ctx, shown, inputs) do
      rows =
        Enum.sort(
          for %{volume: v, seat: seat} <- inputs,
              do: {v.id, v.volume, seat, read_json(path(project, v.id, "json"))["key"]}
        )

      adds? = Enum.any?(inputs, &(&1.volume.volume["kind"] == "add"))
      holes = holes(ctx, part, body.rows)

      # Sorted, so neither the key nor an add's trimmed_by follows the order the code cuts them in.
      negatives = body.rows |> negatives() |> Enum.sort_by(&{&1.id, &1.seat})

      # Only adds use the protected cuts. The nil is catalog holes, which this build doesn't cut.
      protect_key =
        if adds?,
          do: {for(n <- negatives, do: {n.id, n.seat, Path.basename(n.stl)}), holes[:key]},
          else: []

      key = hash({:compose, body.key, rows, protect_key, nil, version()})
      old = read_json(path(project, part.id, "json"))

      cond do
        match?(%{"key" => ^key}, old) and File.regular?(path(project, part.id, "stl")) ->
          {:ok, old, []}

        not adds? ->
          compose(project, part, body, inputs, [], key, old, shown)

        true ->
          with {:ok, cut} <- render_holes(project, part, shown, holes) do
            protected =
              for n <- negatives, do: %{"id" => n.id, "stl" => n.stl, "matrix" => n.seat}

            compose(project, part, body, inputs, protected ++ List.wrap(cut), key, old, shown)
          end
      end
    end
  end

  # The part's clay_negative pockets, once a fixture.
  defp negatives(rows) do
    for [_self, id, seat, stl] <- rows.negatives,
        uniq: true,
        do: %{id: id, seat: round_matrix(seat), stl: stl}
  end

  @doc """
  The holes-only render `part`'s adds need (docs/SCENES.md, "Volumes"): its
  own `clay_holes()` calls that draw something (`clay_holes()` for all, or
  one naming a hole row's hardware), drawn alone with the hole rows its body
  rendered with (`rows`, the body's rows), so an add never fills a hardware
  hole. Its key covers the rows, those calls and the library they draw
  with. Nil unless the part has an add and its calls cut something.
  """
  @spec holes(map(), Object.t(), map()) ::
          %{calls: [String.t()], rows: [list()], key: String.t()} | nil
  def holes(ctx, %Object{id: id}, rows) do
    hardware = for [_self, hw, _matrix, _shapes] <- rows.holes, do: hw

    calls =
      Enum.sort(
        for {"holes", call} <- ctx.uses[id] || [],
            call == "*" or call in hardware,
            uniq: true,
            do: call
      )

    adds? =
      Enum.any?(Map.get(ctx.volumes, id, []), &(Scene.get(ctx.scene, &1).volume["kind"] == "add"))

    if adds? and calls != [] and hardware != [] do
      %{
        calls: calls,
        rows: rows.holes,
        key:
          hash({:holes, rows.holes, calls, ScadLib.version(), Clay.Plugins.library_fingerprint()})
      }
    end
  end

  # The part's hardware holes as one STL in its frame, rendered again only when their key changes.
  defp render_holes(_project, _part, _shown, nil), do: {:ok, nil}

  defp render_holes(project, part, shown, %{calls: calls, rows: rows, key: key}) do
    stl = path(project, part.id <> ".holes", "stl")
    sidecar = path(project, part.id <> ".holes", "json")

    if match?(%{"key" => ^key}, read_json(sidecar)) and File.regular?(stl) do
      {:ok, holes_entry(stl)}
    else
      File.rm(sidecar)
      scad = Project.path(project, "out/gen/#{part.id}.holes.scad")
      File.mkdir_p!(Path.dirname(scad))

      draw =
        for call <- calls,
            do: if(call == "*", do: "clay_holes();", else: "clay_holes(#{Scad.format(call)});")

      File.write!(scad, """
      // Generated by Clay: #{part.id}'s hardware holes, so its volumes never fill them.
      include <#{ScadLib.path(project)}>
      #{Enum.join(draw, "\n")}
      """)

      defines = Map.put(ScadLib.defines(%{holes: rows}), "clay_self", part.id)

      case Scad.render_file(scad, stl, defines: defines, cd: project.dir) do
        {:ok, _out} ->
          write_json(sidecar, %{"key" => key})
          {:ok, holes_entry(stl)}

        {:error, log} ->
          {:error, "Clay couldn't keep #{the(shown)}'s screw holes open: #{log}"}
      end
    end
  end

  defp holes_entry(stl), do: %{"id" => Volume.holes_cut(), "stl" => stl, "matrix" => @identity}

  defp placed(ctx, part, inputs) do
    ids = MapSet.new(inputs, & &1.volume.id)

    case for {id, _parent, anchor} <- Scene.missing_anchors(ctx.scene, ctx.anchors),
             MapSet.member?(ids, id),
             do: {Scene.get(ctx.scene, id), anchor} do
      [] ->
        :ok

      [{v, anchor} | _] ->
        {:error,
         "#{name(v)} lost its spot: #{the(part)} no longer has #{a(humanize(anchor))} anchor. " <>
           "Pin it again, or ask in the chat to put the anchor back."}
    end
  end

  defp compose(project, part, body, inputs, protected, key, old, shown) do
    stl = path(project, part.id, "stl")
    out = "#{stl}.#{System.unique_integer([:positive])}.tmp.stl"
    spec = Project.path(project, "out/gen/#{part.id}.compose.json")
    {adds, carves} = Enum.split_with(inputs, &(&1.volume.volume["kind"] == "add"))
    {verb, _doing} = Volume.verb(for %{volume: v} <- inputs, do: v.volume["kind"])
    made = if adds == [], do: "carved", else: "new"

    write_json(spec, %{
      "body" => body.stl,
      "carve" => Enum.map(carves, &carve(project, &1)),
      "add" => Enum.map(adds, &add(project, &1)),
      "protect" => protected,
      "holes" => nil,
      "out" => out
    })

    with {:ok, done} <- Cli.py(["compose", "--spec", spec], timeout: @timeout, error_event: true),
         %{} = stats <- Stl.stats(out) || {:error, "its #{made} STL came out empty or unreadable"} do
      meta = %{
        "key" => key,
        "body_key" => body.key,
        "bbox" => stats.bbox,
        "stats" =>
          Map.merge(body.stats, %{
            "triangles" => stats.triangles,
            "volume_mm3" => stats.volume_mm3
          }),
        "echo" => body.echo,
        "warnings" => body.warnings,
        "notes" => body.notes,
        "rows" => body.rows,
        "pieces" => done["pieces"],
        "repaired" => done["repaired"],
        "volumes" => done["effects"]
      }

      File.rm(path(project, part.id, "json"))
      File.rename!(out, stl)
      write_json(path(project, part.id, "json"), meta)
      meta = Jason.decode!(Jason.encode!(meta))
      {:ok, meta, changed(old, meta)}
    else
      {:error, error} ->
        File.rm(out)
        {:error, failure(shown, verb, error)}
    end
  end

  defp add(project, %{volume: v, seat: seat}),
    do: %{"id" => v.id, "stl" => path(project, v.id, "stl"), "matrix" => seat}

  defp carve(project, %{volume: v, seat: seat}) do
    entry = %{"id" => v.id, "stl" => path(project, v.id, "stl"), "matrix" => seat}

    # A fit carve's STL is grown; its nominal shape says whether the part already has that hole.
    if v.volume["fit"],
      do: Map.put(entry, "exact", Map.take(v.source, ~w(shape size d h))),
      else: entry
  end

  # clay-py's error event says what failed (`code`) with the numbers to word it. A
  # timeout or a stopped helper is only its message. `verb` is what the part's volumes
  # do to it (Volume.verb/1). The manifest keeps this copy for every host, so it never
  # names the agent: Claude locally, Clay hosted.
  defp failure(part, verb, error) do
    the = the(part)

    case error do
      %{"code" => "not_closed", "open_edges" => n} ->
        "Clay can't #{verb} #{the}: its surface has gaps it couldn't close (#{n} open edges). " <>
          "Ask in the chat to repair it, or remove what's carved and added."

      %{"code" => "inverted"} ->
        "Clay can't #{verb} #{the}: its surface is inside out. Ask in the chat to repair it."

      %{"code" => "too_large", "mb" => mb} ->
        "The #{name(part)} is too big to #{verb} in hosted Clay (#{mb} MB)."

      %{"code" => "self_intersecting"} ->
        "Clay couldn't #{verb} #{the} cleanly: its surface crosses itself. " <>
          "Ask in the chat to repair it."

      # Only carves take material away.
      %{"code" => "empty"} ->
        "Carving takes away all of #{the}."

      %{"message" => message} ->
        "Clay couldn't #{verb} #{the}: #{message}"

      message ->
        "Clay couldn't #{verb} #{the}: #{message}"
    end
  end

  # Each volume's effects that differ from the last bake's, field by field.
  # Volumes are compared within compose's own tolerance, so a move that
  # changes nothing says nothing. A field the last bake didn't measure (a
  # carve made an add) is news for the volume's own notes, not a change.
  defp changed(%{"volumes" => %{} = was}, %{"volumes" => %{} = now}) do
    for {id, effect} <- Enum.sort(now),
        %{} = before <- [was[id]],
        {field, value} <- Enum.sort(effect),
        Map.has_key?(before, field),
        not same?(before[field], value),
        do: %{"id" => id, "field" => field, "was" => before[field], "now" => value}
  end

  defp changed(_old, _meta), do: []

  defp same?(a, b) when is_number(a) and is_number(b), do: abs(a - b) <= 0.01 + 0.001 * abs(b)
  defp same?(a, b), do: a == b

  @doc """
  Measures how much of each zone volume (`settings`, `supports`, `no_supports`)
  overlaps its parent part's final STL, without touching the part's STL or
  render key. Cached in `<part_id>.zones.json` keyed on the part's final key,
  the sorted zone rows, and `version/0`. Returns `%{part_id => %{"volumes" => effects}}`.
  """
  @spec measure_zones(map(), map()) :: %{String.t() => map()}
  def measure_zones(%{project: project, scene: scene, anchors: anchors, zones: zones}, rendered) do
    for {part_id, zone_ids} <- zones,
        zone_ids != [],
        %{stl: body_stl, key: final_key} <- [rendered[part_id]],
        File.regular?(body_stl),
        ready =
          for(
            zid <- zone_ids,
            %Object{} = v <- [Scene.get(scene, zid)],
            %{stl: zstl, key: zkey} <- [rendered[zid]],
            File.regular?(zstl),
            do: {v, zstl, zkey}
          ),
        ready != [],
        effects = run_zone_measure(project, scene, anchors, part_id, body_stl, final_key, ready),
        effects != %{},
        into: %{} do
      {part_id, %{"volumes" => effects}}
    end
  end

  defp run_zone_measure(project, scene, anchors, part_id, body_stl, final_key, ready) do
    entries =
      for {v, zstl, zkey} <- ready do
        [seat | _] = Scene.relative_frames(scene, v.id, part_id, anchors, 1)
        %{id: v.id, stl: zstl, key: zkey, seat: round_matrix(seat)}
      end

    rows = Enum.sort(for e <- entries, do: {e.id, e.seat, e.key})
    key = hash({:zones, final_key, rows, version()})
    sidecar = path(project, part_id <> ".zones", "json")

    case read_json(sidecar) do
      %{"key" => ^key, "volumes" => %{} = effects} ->
        effects

      _ ->
        spec = Project.path(project, "out/gen/#{part_id}.zones.compose.json")

        write_json(spec, %{
          "body" => body_stl,
          "zones" => Enum.map(entries, &%{"id" => &1.id, "stl" => &1.stl, "matrix" => &1.seat})
        })

        case Cli.py(["compose", "--spec", spec], timeout: @timeout, error_event: true) do
          {:ok, %{"effects" => %{} = effects}} ->
            write_json(sidecar, %{"key" => key, "volumes" => effects})
            effects

          _ ->
            %{}
        end
    end
  end

  @doc """
  The hash of compose's code: compose.py, the clay_py modules on its path
  that change what it makes, and `py/uv.lock`, which pins manifold3d. A
  change to any of them recomposes every part with volumes, and nothing else.
  """
  @spec version() :: String.t()
  def version do
    py = Application.fetch_env!(:clay, :py_project)

    hash(
      for file <- Enum.map(@code, &"src/clay_py/#{&1}.py") ++ ["uv.lock"] do
        with {:ok, code} <- File.read(Path.join(py, file)),
             do: :crypto.hash(:sha256, code),
             else: (_ -> nil)
      end
    )
  end

  defp name(%Object{name: name, id: id}), do: name || id
  defp the(%Object{} = o), do: "the #{name(o)}"

  defp humanize(anchor),
    do: anchor |> String.replace(~r/[_-]+/, " ") |> String.trim() |> String.capitalize(:ascii)

  defp a(word), do: if(word =~ ~r/\A[aeiou]/i, do: "an #{word}", else: "a #{word}")

  defp path(project, id, ext), do: Project.path(project, "out/objects/#{id}.#{ext}")

  defp read_json(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{} = map} <- Jason.decode(body),
         do: map,
         else: (_ -> nil)
  end

  defp write_json(path, map) do
    File.mkdir_p!(Path.dirname(path))
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, Jason.encode_to_iodata!(map))
    File.rename!(tmp, path)
  end

  defp hash(term),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
      |> Base.encode16(case: :lower)

  defp round_matrix(m), do: Enum.map(m, &(Float.round(&1 * 1.0, 6) + 0.0))
end
