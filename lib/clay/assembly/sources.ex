defmodule Clay.Assembly.Sources do
  @moduledoc """
  What gets rendered for each kind of object `source` (docs/SCENES.md,
  "Sources"), and the inputs its cache key depends on. `library`, `primitive`,
  `outline` and `hardware` sources become small generated files in
  `.clay/out/gen/`.
  """

  alias Clay.{Project, Scad, ScadLib, Tracing}
  alias Clay.Scene.Object

  @include ~r/^\s*(?:include|use)\s*<([^>]+)>/m
  @import ~r/\b(?:import|surface)\s*\(\s*(?:file\s*=\s*)?"([^"]+)"/

  @doc """
  `{:ok, job}` or `{:error, reason}`. A job is one of

    * `%{kind: :scad, file:, defines:, inputs:, clay?:}`: render `file` with
      `defines`, which carry `clay_self`. `clay?` says whether the source or
      anything it includes mentions the generated library, which is when it
      can publish anchors or use other objects.
    * `%{kind: :mesh, file:, inputs:}`: copy `file` as it is.

  `inputs` is everything the output depends on, apart from other objects.

  `gap` is a fit carve's growth (`Clay.Scene.Volume.gap/3`): its primitive is
  made bigger by it, so its STL is the cutter, and the scene keeps the
  nominal size.
  """
  def prepare(%Project{} = project, %Object{id: id, source: source}, gap \\ nil) do
    case source do
      %{"type" => "scad", "file" => rel} ->
        scad(project, Path.expand(rel, project.dir), Map.get(source, "defines") || %{}, id)

      %{"type" => "library", "name" => name} ->
        library(project, id, name, Map.get(source, "params") || %{})

      %{"type" => "primitive"} ->
        primitive(project, id, source, gap)

      %{"type" => "outline", "points" => [_ | _]} ->
        outline(project, id, source)

      %{"type" => "mesh", "file" => rel} ->
        mesh(Path.expand(rel, project.dir))

      %{"type" => "hardware"} ->
        hardware(project, id, source)

      _ ->
        {:error, "unsupported source #{inspect(source)}"}
    end
  end

  defp scad(project, file, defines, id) do
    clay_lib = ScadLib.path(project)

    case deps(file, clay_lib) do
      [] ->
        {:error, "#{Path.relative_to(file, project.dir)} doesn't exist"}

      deps ->
        {:ok,
         %{
           kind: :scad,
           file: file,
           defines: Map.put(defines, "clay_self", id),
           inputs:
             {:scad, Path.relative_to(file, project.dir), digest(deps),
              imports(deps, project.dir), defines, ScadLib.version(),
              Clay.Plugins.library_fingerprint()},
           clay?: Enum.any?(deps, &clay?(&1, clay_lib))
         }}
    end
  end

  defp library(project, id, name, params) do
    lib = Path.join(library_dir(), "#{name}.scad")

    if File.regular?(lib) do
      args =
        params |> Enum.sort() |> Enum.map_join(", ", fn {k, v} -> "#{k} = #{Scad.format(v)}" end)

      # The generated file only defines this call; the rest of its inputs are the library's.
      with {:ok, job} <-
             scad(project, generate(project, id, "use <#{lib}>\n#{name}(#{args});\n"), %{}, id) do
        {:ok, %{job | inputs: put_elem(job.inputs, 1, {:library, name})}}
      end
    else
      {:error,
       "no library model #{inspect(name)}; available: #{Enum.join(library_names(), ", ")}"}
    end
  end

  # A catalog item through its generator in priv/hardware/, with the item's
  # fixed params, its length and the instance's params (docs/ASSEMBLY.md 2.1).
  defp hardware(project, id, source) do
    case Clay.Hardware.item(source["item"]) do
      %{"render" => %{"module" => module} = render} = item ->
        declared = Map.keys(item["params"] || %{})

        params =
          (render["params"] || %{})
          |> Map.merge(Map.take(Clay.Hardware.params(source), declared))
          |> then(fn p ->
            if item["lengths"], do: Map.put(p, "length", Clay.Hardware.length_mm(source)), else: p
          end)

        lib = Application.app_dir(:clay, "priv/hardware/#{module}.scad")

        args =
          params
          |> Enum.sort()
          |> Enum.map_join(", ", fn {k, v} -> "#{k} = #{Scad.format(v)}" end)

        with {:ok, job} <-
               scad(
                 project,
                 generate(project, id, "use <#{lib}>\n#{module}(#{args});\n"),
                 %{},
                 id
               ) do
          {:ok, %{job | inputs: put_elem(job.inputs, 1, {:hardware, module})}}
        end

      _ ->
        {:error, "no hardware item #{inspect(source["item"])} in the catalog"}
    end
  end

  defp primitive(project, id, source, gap) do
    case primitive_body(source, gap) do
      nil ->
        {:error, "primitive needs box size [x, y, z], cylinder d and h, or sphere d"}

      body ->
        text = "$fa = 3;\n$fs = 0.5;\n#{body}\n"

        {:ok,
         %{
           kind: :scad,
           file: generate(project, id, text),
           defines: %{},
           inputs: {:primitive, text},
           clay?: false
         }}
    end
  end

  @doc """
  The OpenSCAD statement that makes a primitive `source`, or nil when it isn't
  one. Boxes and cylinders sit on z = 0, centred in XY; a sphere is centred on
  the origin.

  With a fit `gap` of `g > 0` it is grown by `g` on every face, and a
  cylinder's diameter also by the fit's `hole` allowance, as catalog holes
  are. Without one, or with nothing to grow by, the text is what it always
  was, so no existing primitive's cache key changes.
  """
  @spec primitive_body(map(), %{g: number(), hole: number()} | nil) :: String.t() | nil
  def primitive_body(source, %{g: g, hole: hole}) when g > 0 do
    f = &Scad.format/1

    case source do
      %{"shape" => "box", "size" => [x, y, z]} ->
        "translate([#{f.(-x / 2 - g)}, #{f.(-y / 2 - g)}, #{f.(-g)}]) " <>
          "cube(#{f.([x + 2 * g, y + 2 * g, z + 2 * g])});"

      %{"shape" => "cylinder", "d" => d, "h" => h} ->
        "translate([0, 0, #{f.(-g)}]) cylinder(d = #{f.(d + 2 * g + hole)}, h = #{f.(h + 2 * g)});"

      %{"shape" => "sphere", "d" => d} ->
        "sphere(d = #{f.(d + 2 * g)});"

      _ ->
        nil
    end
  end

  def primitive_body(source, _gap) do
    f = &Scad.format/1

    case source do
      %{"shape" => "box", "size" => [x, y, z]} ->
        "translate([#{f.(-x / 2)}, #{f.(-y / 2)}, 0]) cube(#{f.([x, y, z])});"

      %{"shape" => "cylinder", "d" => d, "h" => h} ->
        "cylinder(d = #{f.(d)}, h = #{f.(h)});"

      %{"shape" => "sphere", "d" => d} ->
        "sphere(d = #{f.(d)});"

      _ ->
        nil
    end
  end

  # A traced shape standing on z = 0 (docs/TRACING.md). The outer ring is the
  # first path and each hole another one, which polygon() cuts out. With the
  # trace's camera and `sides`, the parallax of the tool's height comes back
  # out as clay_py.trace.footprint takes it (`Tracing.parallax_scale/1`): the
  # intersection of the copies scaled for its near and its far sides, or their
  # union when the near sides move further. An intersection keeps every piece,
  # where footprint keeps the largest.
  defp outline(project, id, source) do
    rings = [source["points"] | Map.get(source, "holes") || []]
    extrude = "linear_extrude(height = #{Scad.format(source["thickness"] || 10)})\n"

    {paths, _next} =
      Enum.map_reduce(rings, 0, fn ring, first ->
        {Enum.to_list(first..(first + length(ring) - 1)), first + length(ring)}
      end)

    polygon =
      "polygon(points = #{Scad.format(Enum.concat(rings))},\n" <>
        "        paths = #{Scad.format(paths)});\n"

    text =
      case Tracing.parallax_scale(source) do
        nil ->
          extrude <> polygon

        {near, far, nadir} when near == far ->
          extrude <> toward(nadir, near) <> polygon

        {near, far, nadir} ->
          "module shape() " <>
            polygon <>
            extrude <>
            if(near > far, do: "intersection() {\n", else: "union() {\n") <>
            "  #{toward(nadir, near)}shape();\n" <>
            "  #{toward(nadir, far)}shape();\n}\n"
      end

    {:ok,
     %{
       kind: :scad,
       file: generate(project, id, text),
       defines: %{},
       inputs: {:outline, text},
       clay?: false
     }}
  end

  # Scales what follows by `k` about the point under the lens. `k` keeps every
  # digit: Scad.format's four decimals would move a point 300 mm out by 0.015 mm.
  defp toward([nx, ny], k),
    do:
      "translate(#{Scad.format([nx, ny])}) scale(#{Float.to_string(k)}) " <>
        "translate(#{Scad.format([-nx, -ny])}) "

  defp mesh(file) do
    case File.stat(file, time: :posix) do
      {:ok, %{type: :regular, size: size, mtime: mtime}} ->
        {:ok, %{kind: :mesh, file: file, inputs: {:mesh, file, size, mtime}}}

      _ ->
        {:error, "#{file} doesn't exist"}
    end
  end

  defp generate(project, id, text) do
    path = Project.path(project, "out/gen/#{id}.scad")

    unless File.read(path) == {:ok, text} do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    path
  end

  defp digest(deps), do: for({path, text} <- deps, do: {path, :crypto.hash(:sha256, text)})

  @doc "A render hash shared across project folders, with file inputs hashed by content."
  def portable(%Project{dir: dir}, inputs) do
    inputs
    |> portable_inputs(dir)
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp portable_inputs({:mesh, file, _size, _mtime}, dir),
    do: {:mesh, portable_inputs(file, dir)}

  defp portable_inputs({file, size, mtime}, dir)
       when is_binary(file) and is_integer(size) and is_integer(mtime),
       do: portable_inputs(file, dir)

  defp portable_inputs(tuple, dir) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&portable_inputs(&1, dir)) |> List.to_tuple()

  defp portable_inputs(list, dir) when is_list(list),
    do: Enum.map(list, &portable_inputs(&1, dir))

  defp portable_inputs(map, dir) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, portable_inputs(value, dir)} end)

  defp portable_inputs(file, dir) when is_binary(file) do
    if String.valid?(file) and String.starts_with?(file, "/") do
      content = with {:ok, bytes} <- File.read(file), do: :crypto.hash(:sha256, bytes)
      {Path.relative_to(file, dir), content}
    else
      file
    end
  end

  defp portable_inputs(value, _dir), do: value

  # Meshes and height maps the sources read with a literal path. A path built
  # at run time can't be seen here, so a change to that file needs a re-save.
  def imports(deps, project_dir) do
    for {path, text} <- deps,
        [_, rel] <- Regex.scan(@import, text),
        candidate <-
          Enum.uniq([Path.expand(rel, Path.dirname(path)), Path.expand(rel, project_dir)]),
        {:ok, %{size: size, mtime: mtime}} <- [File.stat(candidate, time: :posix)],
        do: {candidate, size, mtime}
  end

  @doc "Rewrites literal file references using a map of old absolute paths to new absolute paths."
  def rewrite_paths(text, file, paths) do
    directory = Path.dirname(Map.get(paths, file, file))

    for regex <- [@include, @import], reduce: text do
      rewritten ->
        Regex.replace(regex, rewritten, fn match, rel ->
          original = Path.expand(rel, Path.dirname(file))

          case Map.fetch(paths, original) do
            {:ok, target} ->
              String.replace(match, rel, relative_reference(target, directory), global: false)

            :error ->
              match
          end
        end)
    end
  end

  defp relative_reference(target, directory) do
    {target, directory} = common_prefix(Path.split(target), Path.split(directory))
    Path.join(List.duplicate("..", length(directory)) ++ target)
  end

  defp common_prefix([part | target], [part | directory]), do: common_prefix(target, directory)
  defp common_prefix(target, directory), do: {target, directory}

  @doc """
  `file` and every file it includes or uses, transitively, as `[{path, text}]`.
  Includes resolve against the including file's directory, as OpenSCAD does;
  ones that don't (libraries on OpenSCAD's own path) are left out, and so is
  `skip`. Empty when `file` can't be read.
  """
  def deps(file, skip), do: walk([file], MapSet.new([skip]), [])

  defp walk([], _seen, acc), do: Enum.reverse(acc)

  defp walk([file | rest], seen, acc) do
    with false <- MapSet.member?(seen, file),
         {:ok, text} <- File.read(file) do
      next =
        for [_, inc] <- Regex.scan(@include, text),
            path = Path.expand(inc, Path.dirname(file)),
            File.regular?(path),
            do: path

      walk(rest ++ next, MapSet.put(seen, file), [{file, text} | acc])
    else
      _ -> walk(rest, MapSet.put(seen, file), acc)
    end
  end

  # A file uses the generated library when it names it (clay_anchor, clay_fit)
  # or includes it: a library plugin's module can publish the anchors for it.
  defp clay?({path, text}, clay_lib) do
    String.contains?(text, "clay_") or
      Enum.any?(
        Regex.scan(@include, text),
        fn [_, inc] -> Path.expand(inc, Path.dirname(path)) == clay_lib end
      )
  end

  def library_dir, do: Application.app_dir(:clay, "priv/library")

  def library_names do
    library_dir()
    |> Path.join("*.scad")
    |> Path.wildcard()
    |> Enum.map(&Path.basename(&1, ".scad"))
    |> Enum.sort()
  end

  @doc "The `priv/library/index.json` entry for `name`, or `nil`."
  def library_entry(name) do
    with {:ok, json} <- File.read(Path.join(library_dir(), "index.json")),
         {:ok, entries} when is_list(entries) <- Jason.decode(json) do
      Enum.find(entries, &(is_map(&1) and &1["name"] == name))
    else
      _ -> nil
    end
  end
end
