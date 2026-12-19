defmodule Clay.Scene do
  @moduledoc """
  A project's assembly: the parts you print, the fixtures they hold, the context
  they mount to, and reference scans. Stored in `.clay/scene.json`; the format,
  conventions and world-matrix chain are specified in docs/SCENES.md.

  Anchors are passed in as `%{object_id => %{anchor_name => [16]}}`. They come
  from renders (`clay_anchor` echoes), so this module never evaluates OpenSCAD.

  `joints` (how objects connect, docs/ASSEMBLY.md section 3) are string-keyed
  maps as in the file; `Clay.Scene.Joint` validates them.
  """

  require Logger

  alias Clay.Project
  alias Clay.Scene.Joint
  alias Clay.Scene.Math
  alias Clay.Scene.Object
  alias Clay.Scene.Volume

  defstruct objects: [], joints: [], error: nil, broken: %{}

  @typedoc """
  `broken` holds joints that loaded from scene.json but no longer validate
  (a rule tightened since they were saved), by id: the joint as loaded and its
  errors. The scene still loads and saves with them unchanged, so the agent
  can repair or remove them; `Clay.Mechanics` reports them and skips them.
  """
  @type t :: %__MODULE__{
          objects: [Object.t()],
          joints: [map()],
          error: String.t() | nil,
          broken: %{optional(String.t()) => {map(), String.t()}}
        }
  @type anchors :: %{optional(String.t()) => %{optional(String.t()) => Math.matrix()}}

  @version 1
  # \A and \z, because $ also matches before a trailing newline.
  @id ~r/\A[a-z0-9_]+\z/
  # Six digits: the phone's <input type="color"> takes nothing else.
  @color ~r/\A#[0-9a-fA-F]{6}\z/
  @sha ~r/\A[0-9a-f]{64}\z/
  @candidate ~r/\A[0-9a-f]{64}\.[0-9a-f]{64}\z/
  @cut_connection ~w(candidate run connection hosts connector_sha256 pair_sha256 profile process
                     orientations references)
  @source_keys %{
    "scad" => ~w(type file defines),
    "mesh" => ~w(type file),
    "primitive" => ~w(type shape size d h),
    "library" => ~w(type name params),
    "outline" => ~w(type points holes thickness camera sides),
    "hardware" => ~w(type item length params)
  }
  @reference_file ".clay/reference.stl"
  # The sides an outline's parallax correction knows (Clay.Tracing.parallax_scale/1).
  @outline_sides ~w(straight round uneven)

  @spec path(Project.t()) :: Path.t()
  def path(%Project{} = project), do: Project.path(project, "scene.json")

  @doc "Scene bytes for hashing, with joints ordered by id. Invalid JSON keeps its bytes."
  def hash_input(bytes) do
    with {:ok, %{"joints" => joints} = scene} when is_list(joints) <- Jason.decode(bytes),
         true <- Enum.all?(joints, &is_map/1) do
      scene
      |> Map.put("joints", Enum.sort_by(joints, & &1["id"]))
      |> :erlang.term_to_binary([:deterministic])
    else
      _ -> bytes
    end
  end

  ## Loading and saving

  @doc """
  The project's scene. Without `scene.json` it is implicit: one part `main`
  from the project's main `.scad`. The reference scan is added whenever
  `.clay/reference.stl` exists and no object is called `reference`.

  Never raises: when `scene.json` is broken this logs a warning and returns the
  implicit scene with `error` set. Use `read/1` to get the error as a tuple.
  """
  @spec load(Project.t()) :: t()
  def load(%Project{} = project) do
    case read(project) do
      {:ok, scene} ->
        scene

      {:error, msg} ->
        Logger.warning(%{event: :scene_invalid, project_id: Project.key(project)})
        %__MODULE__{objects: implicit_objects(project, []), error: msg}
    end
  end

  @doc "Like `load/1`, but a broken `scene.json` is `{:error, msg}`."
  @spec read(Project.t()) :: {:ok, t()} | {:error, String.t()}
  def read(%Project{} = project) do
    case File.read(path(project)) do
      {:ok, json} ->
        with {:ok, map} <- decode(json),
             parsed = from_map(map),
             scene = %{parsed | objects: add_reference(project, parsed.objects)},
             scene = %{scene | broken: broken_joints(scene)},
             :ok <- validate(scene) do
          {:ok, scene}
        else
          {:error, msg} -> {:error, ".clay/scene.json: #{msg}"}
        end

      {:error, :enoent} ->
        {:ok, %__MODULE__{objects: implicit_objects(project, [])}}

      {:error, reason} ->
        {:error, ".clay/scene.json: #{:file.format_error(reason)}"}
    end
  end

  # Joints that fail Joint.errors/2 on load, each with its own errors.
  defp broken_joints(%__MODULE__{joints: joints, objects: objects}) do
    errors = Joint.errors(joints, objects)

    for %{"id" => id} = j when is_binary(id) <- joints,
        mine = Enum.filter(errors, &String.starts_with?(&1, id <> ": ")),
        mine != [],
        into: %{},
        do: {id, {j, Enum.join(mine, "; ")}}
  end

  @doc "The joints that loaded but no longer validate, as `{id, errors}`."
  @spec broken(t()) :: [{String.t(), String.t()}]
  def broken(%__MODULE__{joints: joints, broken: broken}) do
    for %{"id" => id} = j <- joints, {^j, msg} <- [broken[id]], do: {id, msg}
  end

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, %{"objects" => objects} = map} when is_list(objects) ->
        cond do
          not Enum.all?(objects, &is_map/1) ->
            {:error, "every object must be a JSON object"}

          Map.get(map, "version", @version) != @version ->
            {:error, "unsupported version #{inspect(map["version"])}"}

          not (is_list(Map.get(map, "joints", [])) and
                   Enum.all?(Map.get(map, "joints", []), &is_map/1)) ->
            {:error, "joints must be a list of JSON objects"}

          true ->
            # A typo such as "clearence" would otherwise vanish without a word.
            case for(o <- objects, {:error, msg} <- [known_fields(o, "#{o["id"]}: ")], do: msg) do
              [] -> {:ok, map}
              errors -> {:error, Enum.join(errors, "; ")}
            end
        end

      {:ok, _} ->
        {:error, ~s(expected {"version": 1, "objects": [...]})}

      {:error, %Jason.DecodeError{} = e} ->
        {:error, Exception.message(e)}
    end
  end

  defp implicit_objects(project, objects),
    do: implicit_main(project) ++ add_reference(project, objects)

  defp implicit_main(%Project{main: nil}), do: []

  defp implicit_main(%Project{} = project) do
    [
      Object.with_defaults(%Object{
        id: "main",
        name: project.title,
        role: "part",
        source: %{"type" => "scad", "file" => project.main, "defines" => %{}},
        implicit?: true
      })
    ]
  end

  defp add_reference(project, objects) do
    if Project.reference?(project) and not Enum.any?(objects, &(&1.id == "reference")) do
      reference =
        Object.with_defaults(%Object{
          id: "reference",
          name: "Reference scan",
          role: "reference",
          source: %{"type" => "mesh", "file" => @reference_file},
          implicit?: true
        })

      objects ++ [reference]
    else
      objects
    end
  end

  @doc """
  Validates and writes `.clay/scene.json` as pretty JSON.

  Implicit objects are not written as such. The implicit main part becomes a
  real object, because once `scene.json` exists the implicit scene no longer
  applies and the part would vanish. The implicit reference is only written
  when something is parented to it; otherwise it is re-added on every load.

  `load/1` then `save/2` can lose a concurrent edit; `put_object/2`,
  `update_object/3` and `remove_object/3` hold a per-project lock and can't.
  """
  @spec save(Project.t(), t()) :: :ok | {:error, String.t()}
  def save(%Project{}, %__MODULE__{error: error}) when is_binary(error),
    do: {:error, "not saving over a broken scene.json (#{error})"}

  def save(%Project{} = project, %__MODULE__{} = scene) do
    with :ok <- validate(scene) do
      parents = MapSet.new(scene.objects, & &1.parent)

      objects =
        for o <- scene.objects,
            not o.implicit? or o.role != "reference" or MapSet.member?(parents, o.id),
            do: %{o | implicit?: false}

      json =
        %__MODULE__{objects: objects, joints: scene.joints}
        |> ordered()
        |> Jason.encode!(pretty: true)
        |> inline_vectors()

      write_file(project, [json, "\n"])
    end
  end

  # Readable key order for a file people and agents edit by hand.
  defp ordered(scene) do
    objects =
      for o <- scene.objects do
        o
        |> Object.to_map()
        |> Map.update!("source", &ordered(&1, ~w(type file name shape thickness points)))
        |> Map.update!("transform", &ordered(&1, ~w(translate rotate)))
        |> ordered_volume()
        |> ordered_motion()
        |> ordered_print()
        |> ordered_laser()
        |> ordered_cut_connection()
        |> ordered(Object.fields())
      end

    joints =
      for j <- scene.joints,
          do:
            ordered(
              j,
              ~w(id type a b hardware axis origin travel removable retained_by flex purpose)
            )

    Jason.OrderedObject.new(
      [{"version", @version}, {"objects", objects}] ++
        if(joints == [], do: [], else: [{"joints", joints}])
    )
  end

  defp ordered(%{} = map, first) do
    firsts = for k <- first, Map.has_key?(map, k), do: {k, map[k]}
    rest = map |> Map.drop(first) |> Enum.sort()
    Jason.OrderedObject.new(firsts ++ rest)
  end

  defp ordered(other, _first), do: other

  defp ordered_volume(%{"volume" => %{} = volume} = map),
    do: %{map | "volume" => ordered(volume, ~w(kind fit settings))}

  defp ordered_volume(map), do: map

  defp ordered_motion(%{"motion" => %{"path" => path} = motion} = map) when is_list(path),
    do: %{
      map
      | "motion" => %{motion | "path" => Enum.map(path, &ordered(&1, ~w(translate rotate)))}
    }

  defp ordered_motion(map), do: map

  defp ordered_print(%{"print" => %{} = print} = map),
    do: %{map | "print" => ordered(print, ~w(rotate plate material test spares))}

  defp ordered_print(map), do: map

  defp ordered_laser(%{"laser" => %{} = laser} = map),
    do: %{map | "laser" => ordered(laser, ~w(material sheet test))}

  defp ordered_laser(map), do: map

  defp ordered_cut_connection(%{"cut_connection" => %{} = c} = map),
    do: %{map | "cut_connection" => ordered(c, @cut_connection)}

  defp ordered_cut_connection(map), do: map

  # Jason puts every array element on its own line; [x, y, z] reads better
  # inline. JSON strings can't hold a raw newline, so this only touches arrays.
  defp inline_vectors(json) do
    Regex.replace(~r/\[\n\s*(-?\d[\d.eE+-]*(?:,\n\s*-?\d[\d.eE+-]*)*)\n\s*\]/, json, fn _, nums ->
      "[" <> (nums |> String.split(~r/,\s*/) |> Enum.join(", ")) <> "]"
    end)
  end

  @doc "JSON-ready map; `joints` only when there are any."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{objects: objects, joints: joints}) do
    map = %{"version" => @version, "objects" => Enum.map(objects, &Object.to_map/1)}
    if joints == [], do: map, else: Map.put(map, "joints", joints)
  end

  @doc """
  The scene's canonical bytes, `to_map/1` as compact JSON: what a cut candidate
  captures as its canonical scene, and what its Apply compares the live scene with.
  """
  @spec canonical(t()) :: String.t()
  def canonical(%__MODULE__{} = scene), do: Jason.encode!(to_map(scene))

  @doc "Builds a scene from its JSON map, filling defaults. Doesn't validate."
  @spec from_map(map()) :: t()
  def from_map(%{} = map) do
    objects = for %{} = o <- List.wrap(map["objects"]), do: Object.from_map(o)
    joints = for %{} = j <- List.wrap(map["joints"]), do: j
    %__MODULE__{objects: objects, joints: joints}
  end

  ## Queries

  @spec get(t(), String.t()) :: Object.t() | nil
  def get(%__MODULE__{objects: objects}, id), do: Enum.find(objects, &(&1.id == id))

  @spec children(t(), String.t()) :: [Object.t()]
  def children(%__MODULE__{objects: objects}, id), do: Enum.filter(objects, &(&1.parent == id))

  @doc "True when the object or any ancestor has motion."
  @spec moving?(t(), String.t()) :: boolean()
  def moving?(scene, id), do: Enum.any?(chain(scene, id), &motion?/1)

  @doc """
  Pins (`{object id, parent id, anchor}`) whose parent doesn't publish that
  anchor, or, for a glob such as `screw_*`, any anchor it matches.
  """
  @spec missing_anchors(t(), anchors()) :: [{String.t(), String.t(), String.t()}]
  def missing_anchors(%__MODULE__{objects: objects}, anchors) do
    for %Object{parent: p, anchor: a} = o <- objects,
        is_binary(p) and is_binary(a),
        anchor_names(anchors, p, a) == [],
        do: {o.id, p, a}
  end

  @doc "True when `anchor` ends in `*`: the object has one copy per matching anchor."
  @spec glob?(String.t() | nil) :: boolean()
  def glob?(anchor), do: is_binary(anchor) and String.ends_with?(anchor, "*")

  @doc """
  The names of `parent`'s published anchors that `anchor` names: itself, or
  for a glob every name with that prefix, in natural order (`screw_2` before
  `screw_10`).
  """
  @spec anchor_names(anchors(), String.t(), String.t()) :: [String.t()]
  def anchor_names(anchors, parent, anchor) do
    published = Map.get(anchors, parent, %{})

    if glob?(anchor) do
      prefix = String.trim_trailing(anchor, "*")

      published
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, prefix))
      |> Enum.sort_by(&natural_key/1)
    else
      if is_map_key(published, anchor), do: [anchor], else: []
    end
  end

  defp natural_key(name) do
    Regex.scan(~r/\d+|\D+/, name)
    |> Enum.map(fn [chunk] ->
      case Integer.parse(chunk) do
        {n, ""} -> {0, n, ""}
        _ -> {1, 0, chunk}
      end
    end)
  end

  @doc "Mates (`{object id, at}`) whose object doesn't publish its own anchor `at`."
  @spec missing_mates(t(), anchors()) :: [{String.t(), String.t()}]
  def missing_mates(%__MODULE__{objects: objects}, anchors) do
    for %Object{id: id, at: at} <- objects,
        is_binary(at),
        not is_map_key(Map.get(anchors, id, %{}), at),
        do: {id, at}
  end

  @doc "Anchors from the last render's manifest (`.clay/out/scene.json`), or `%{}`."
  @spec cached_anchors(Project.t()) :: anchors()
  def cached_anchors(%Project{} = project) do
    with {:ok, json} <- File.read(Project.path(project, "out/scene.json")),
         {:ok, %{"objects" => objects}} when is_list(objects) <- Jason.decode(json) do
      for %{"id" => id, "anchors" => %{} = a} <- objects, into: %{}, do: {id, a}
    else
      _ -> %{}
    end
  end

  ## World matrices

  @doc """
  `world(obj, t) = world(parent, t) · A(anchor) · L(transform) · inverse(S(at)) · D(motion, t)`,
  where `S(at)` is the object's own anchor `at` (a mate). An anchor that isn't
  published counts as the identity; a glob anchor (`screw_*`) is its first
  match, so this is the first copy of `instance_matrices/4`.
  """
  @spec world_matrix(t(), String.t(), anchors(), number()) :: Math.matrix()
  def world_matrix(scene, id, anchors, t \\ 0.0) do
    scene
    |> chain(id)
    |> Enum.reverse()
    |> Enum.reduce(Math.identity(), fn o, acc ->
      acc |> Math.multiply(local_matrix(o, anchors)) |> Math.multiply(motion_matrix(o.motion, t))
    end)
  end

  @doc """
  Every copy's world matrix at `t`, in order (docs/ASSEMBLY.md 2.2):
  `world_i(o, t) = world_i(parent, t) · A(anchor_i) · L(transform) · D(motion, t)`.
  An object pinned to a glob anchor (`screw_*`) has one copy per matching
  anchor, and an object pinned to hardware with copies has one per copy of its
  parent. Anything else has one, equal to `world_matrix/4`. An unmatched glob
  gives one copy at the identity anchor, as a missing anchor does.
  """
  @spec instance_matrices(t(), String.t(), anchors(), number()) :: [Math.matrix()]
  def instance_matrices(scene, id, anchors, t \\ 0.0) do
    %Object{} = o = get(scene, id) || raise ArgumentError, "no object #{inspect(id)}"
    instances(scene, o, anchors, t, MapSet.new([id]))
  end

  defp instances(scene, %Object{} = o, anchors, t, seen) do
    parents =
      case o.parent && get(scene, o.parent) do
        nil ->
          [Math.identity()]

        %Object{role: "hardware"} = p ->
          if MapSet.member?(seen, p.id),
            do: raise(ArgumentError, "parent cycle through #{inspect(p.id)}"),
            else: instances(scene, p, anchors, t, MapSet.put(seen, p.id))

        %Object{} = p ->
          [world_matrix(scene, p.id, anchors, t)]
      end

    own =
      Math.from_transform(o.transform)
      |> Math.multiply(mate_matrix(anchors, o))
      |> Math.multiply(motion_matrix(o.motion, t))

    for parent <- parents, a <- copy_anchors(anchors, o) do
      parent |> Math.multiply(a) |> Math.multiply(own)
    end
  end

  defp copy_anchors(anchors, %Object{parent: p, anchor: a}) when is_binary(p) and is_binary(a) do
    case anchor_names(anchors, p, a) do
      [] -> [Math.identity()]
      names -> Enum.map(names, &anchor_matrix(anchors, p, &1))
    end
  end

  defp copy_anchors(_anchors, _o), do: [Math.identity()]

  @doc "World matrices at `t = 0, 1/samples, ..., 1`: `samples + 1` of them."
  @spec world_frames(t(), String.t(), anchors(), pos_integer()) :: [Math.matrix()]
  def world_frames(scene, id, anchors, samples \\ 24) when is_integer(samples) and samples > 0 do
    for i <- 0..samples, do: world_matrix(scene, id, anchors, i / samples)
  end

  @doc """
  `id`'s pose in `frame_id`'s local frame along the motion:
  `inverse(world(frame_id, t)) · world(id, t)`. Both move at the same `t`, so a
  fixture riding a moving part (a tool in a drawer) keeps one pose, and a part
  that moves past a still fixture sees the fixture move the other way. That is
  the space a part's negative must leave.

  Besides `t = i/samples`, it samples every keyframe time on both chains, so a
  swept negative never cuts the corner of a path whose keyframe falls between
  samples (5 keyframes land at t = 0.2, 0.4, ... which 24 samples miss).
  """
  @spec relative_frames(t(), String.t(), String.t(), anchors(), pos_integer()) :: [Math.matrix()]
  def relative_frames(scene, id, frame_id, anchors, samples \\ 24)
      when is_integer(samples) and samples > 0 do
    for t <- sample_times(scene, [id, frame_id], samples) do
      scene
      |> world_matrix(frame_id, anchors, t)
      |> Math.invert()
      |> Math.multiply(world_matrix(scene, id, anchors, t))
    end
  end

  @doc "`t = i/samples` plus every keyframe time on the chains of `ids`, sorted, without repeats."
  @spec sample_times(t(), String.t() | [String.t()], pos_integer()) :: [float()]
  def sample_times(scene, ids, samples) do
    keyframes =
      for id <- List.wrap(ids),
          %Object{motion: %{"path" => [_ | _] = path}} <- chain(scene, id),
          n = length(path),
          k <- 1..n,
          do: k / n

    Enum.map(0..samples, &(&1 / samples))
    |> Enum.concat(keyframes)
    |> Enum.sort()
    |> Enum.dedup_by(&Float.round(&1 * 1.0, 9))
  end

  @doc """
  The `transform` that puts `id` at `world` (t = 0) under its current parent,
  anchor and mate: `inverse(world(parent, 0) · A(anchor)) · world · S(at)`.
  """
  @spec local_from_world(t(), String.t(), Math.matrix(), anchors()) :: %{String.t() => [float()]}
  def local_from_world(scene, id, world, anchors) do
    %Object{} = o = get(scene, id) || raise ArgumentError, "no object #{inspect(id)}"

    frame_matrix(scene, o, anchors)
    |> Math.invert()
    |> Math.multiply(world)
    |> Math.multiply(anchor_matrix(anchors, o.id, o.at))
    |> Math.decompose()
  end

  # The frame an object's transform is applied in: its parent's world at t = 0,
  # then the anchor.
  defp frame_matrix(_scene, %Object{parent: nil}, _anchors), do: Math.identity()

  defp frame_matrix(scene, %Object{parent: parent, anchor: anchor}, anchors) do
    Math.multiply(
      world_matrix(scene, parent, anchors, 0.0),
      anchor_matrix(anchors, parent, anchor)
    )
  end

  defp local_matrix(%Object{parent: parent, anchor: anchor, transform: transform} = o, anchors) do
    anchor_matrix(anchors, parent, anchor)
    |> Math.multiply(Math.from_transform(transform))
    |> Math.multiply(mate_matrix(anchors, o))
  end

  # A mate keeps the object's own anchor `at` where its transform puts it, so
  # a slider that moves that anchor moves the object instead: a cleat part
  # stays on its rail.
  defp mate_matrix(_anchors, %Object{at: nil}), do: Math.identity()

  defp mate_matrix(anchors, %Object{id: id, at: at}),
    do: Math.invert(anchor_matrix(anchors, id, at))

  defp anchor_matrix(_anchors, _parent, nil), do: Math.identity()

  defp anchor_matrix(anchors, parent, anchor) when is_binary(anchor) do
    if glob?(anchor) do
      case anchor_names(anchors, parent, anchor) do
        [first | _] -> anchor_matrix(anchors, parent, first)
        [] -> Math.identity()
      end
    else
      published_anchor(anchors, parent, anchor)
    end
  end

  defp published_anchor(anchors, parent, anchor) do
    case anchors |> Map.get(parent, %{}) |> Map.get(anchor) do
      [_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _] = m -> Enum.map(m, &(&1 * 1.0))
      _ -> Math.identity()
    end
  end

  @doc """
  The motion offset `D(motion, t)`. Keyframe `i` of `n` is reached at `t = i/n`,
  from the identity at `t = 0`, interpolating linearly in between.
  """
  @spec motion_matrix(map() | nil, number()) :: Math.matrix()
  def motion_matrix(motion, t) do
    case motion do
      %{"path" => [_ | _] = path} ->
        n = length(path)
        s = min(max(t * 1.0, 0.0), 1.0) * n
        i = min(trunc(s), n - 1)
        from = if i == 0, do: nil, else: Enum.at(path, i - 1)
        Math.from_transform(Math.lerp_transform(from, Enum.at(path, i), s - i))

      _ ->
        Math.identity()
    end
  end

  defp motion?(%Object{motion: %{"path" => [_ | _]}}), do: true
  defp motion?(_), do: false

  # The object followed by its ancestors, nearest first. A missing parent ends
  # the chain; a cycle raises (validate/1 rejects both).
  defp chain(scene, id) do
    %Object{} = o = get(scene, id) || raise ArgumentError, "no object #{inspect(id)}"
    chain(scene, o, [o], MapSet.new([id]))
  end

  defp chain(_scene, %Object{parent: nil}, acc, _seen), do: Enum.reverse(acc)

  defp chain(scene, %Object{parent: parent}, acc, seen) do
    cond do
      MapSet.member?(seen, parent) ->
        raise ArgumentError, "parent cycle through #{inspect(parent)}"

      p = get(scene, parent) ->
        chain(scene, p, [p | acc], MapSet.put(seen, parent))

      true ->
        Enum.reverse(acc)
    end
  end

  ## Changes, persisted to scene.json

  @doc """
  Adds an object, or replaces the one with the same id. Fills defaults: name,
  transform, the role's colour, `visible`, and `clearance` 0.4 for fixtures. A
  part without a colour takes the first of a palette no other part uses.
  """
  @spec put_object(Project.t(), map()) :: {:ok, Object.t()} | {:error, String.t()}
  def put_object(%Project{} = project, attrs) when is_map(attrs) do
    attrs = stringify(attrs)

    with :ok <- known_fields(attrs),
         :ok <- require_fields(attrs, ~w(id role source)) do
      change(project, fn scene ->
        obj = Object.from_map(part_color(attrs, scene.objects))

        objects =
          if get(scene, obj.id),
            do: Enum.map(scene.objects, &if(&1.id == obj.id, do: obj, else: &1)),
            else: scene.objects ++ [obj]

        {:ok, %{scene | objects: objects}, obj}
      end)
    end
  end

  @doc """
  Adds several new objects in one change, filling defaults as `put_object/2`
  does, and any `joints` between them. All or nothing, and an id already in
  the scene is an error, never a replacement.
  """
  @spec add_objects(Project.t(), [map()], [map()]) :: {:ok, [Object.t()]} | {:error, String.t()}
  def add_objects(%Project{} = project, attrs, joints \\ []) when is_list(attrs) do
    attrs = Enum.map(attrs, &stringify/1)

    errors =
      for a <- attrs,
          check <- [known_fields(a, "#{a["id"]}: "), require_fields(a, ~w(id role source))],
          {:error, msg} <- [check],
          do: msg

    if errors == [] do
      change(project, fn scene ->
        new =
          Enum.reduce(attrs, [], fn a, acc ->
            acc ++ [Object.from_map(part_color(a, scene.objects ++ acc))]
          end)

        case for(o <- new, get(scene, o.id), do: o.id) do
          [] ->
            {:ok,
             %{scene | objects: scene.objects ++ new, joints: scene.joints ++ stringify(joints)},
             new}

          taken ->
            {:error, "already in the scene: #{Enum.join(taken, ", ")}"}
        end
      end)
    else
      {:error, Enum.join(errors, "; ")}
    end
  end

  @doc """
  Writes `json` as `.clay/scene.json` exactly as given, or deletes the file for
  `nil`, under the lock every change takes. Restoring a saved revision uses it:
  the file comes back as it was saved, even if it didn't validate then.
  """
  @spec replace_file(Project.t(), iodata() | nil) :: :ok | {:error, String.t()}
  def replace_file(%Project{} = project, json) do
    hold(project, fn replace -> replace.(json) end)
  end

  @doc """
  Holds the scene writer lock while `fun.(replace)` checks and replaces inputs.
  `replace.(json)` writes the scene without reentering the lock. History takes
  its own lock first and releases both before rendering.
  """
  @spec hold(Project.t(), ((iodata() | nil -> :ok | {:error, String.t()}) -> result)) :: result
        when result: term()
  def hold(%Project{} = project, fun) when is_function(fun, 1) do
    Clay.CutPlan.Inspections.with_mutation({:project, project}, fn ->
      locked(project, fn -> fun.(fn json -> write_file(project, json) end) end)
    end)
  end

  @doc """
  Runs `fun` holding the lock every scene change takes. A process that holds it already
  just runs `fun`: a nested `:global.trans` on the same id would release it when the inner
  call returns. With a `deadline` (`System.monotonic_time(:millisecond)`), it gives up then
  and answers `{:error, :scene_busy}`.
  """
  def locked(%Project{} = project, fun, deadline \\ nil) when is_function(fun, 0) do
    held = {__MODULE__, :lock, project.dir}

    if Process.get(held) do
      fun.()
    else
      holding = fn ->
        Process.put(held, true)

        try do
          fun.()
        after
          Process.delete(held)
        end
      end

      acquire(project, holding, deadline)
    end
  end

  defp acquire(project, holding, nil),
    do: :global.trans({{__MODULE__, project.dir}, self()}, holding, [node()])

  defp acquire(project, holding, deadline) do
    case :global.trans({{__MODULE__, project.dir}, self()}, holding, [node()], 0) do
      :aborted ->
        left = deadline - System.monotonic_time(:millisecond)

        if left > 0 do
          Process.sleep(min(left, 50))
          acquire(project, holding, deadline)
        else
          {:error, :scene_busy}
        end

      result ->
        result
    end
  end

  defp write_file(project, nil) do
    Clay.CutPlan.Inspections.with_mutation({:project, project}, fn ->
      case File.rm(path(project)) do
        result when result in [:ok, {:error, :enoent}] ->
          :ok

        {:error, reason} ->
          {:error, "can't remove .clay/scene.json: #{:file.format_error(reason)}"}
      end
    end)
  end

  defp write_file(project, json) do
    Clay.CutPlan.Inspections.with_mutation({:project, project}, fn ->
      tmp = "#{path(project)}.#{System.unique_integer([:positive])}.tmp"

      with :ok <- File.mkdir_p(Project.clay_dir(project)),
           :ok <- File.write(tmp, json),
           :ok <- File.rename(tmp, path(project)) do
        :ok
      else
        {:error, reason} ->
          File.rm(tmp)
          {:error, "can't write .clay/scene.json: #{:file.format_error(reason)}"}
      end
    end)
  end

  @doc """
  Merges `attrs` into an object. `transform` and `source` merge shallowly (a
  source with a new `type` or `shape` replaces the old one); other fields are
  replaced, and `nil` clears optional ones such as `motion`.

  Giving an object a plugin made (one with `derived`) a new `source` makes it
  plain again: `derived` goes, and so do its source objects
  (docs/PLUGINS.md 4.5.2). What was pinned to them, such as the volumes they
  carved, moves to the object.

  `volume` merges with `Clay.Scene.Volume.merge/2`. Nothing turns into a
  volume or out of one: that is a new object.
  """
  @spec update_object(Project.t(), String.t(), map()) :: {:ok, Object.t()} | {:error, String.t()}
  def update_object(%Project{} = project, id, attrs) when is_map(attrs) do
    attrs = stringify(attrs)

    with :ok <- known_fields(attrs),
         :ok <- same_id(attrs, id) do
      change(project, fn scene ->
        case get(scene, id) do
          nil ->
            {:error, "no object #{inspect(id)}"}

          old ->
            with :ok <- same_role(old, attrs) do
              obj = merge(old, attrs)

              {scene, obj} =
                if old.derived && Map.has_key?(attrs, "source") &&
                     not Map.has_key?(attrs, "derived"),
                   do: {drop_sources(scene, old), %{obj | derived: nil}},
                   else: {scene, obj}

              {:ok,
               %{scene | objects: Enum.map(scene.objects, &if(&1.id == id, do: obj, else: &1))},
               obj}
            end
        end
      end)
    end
  end

  @doc """
  Applies a batch of object updates atomically in one `.clay/scene.json` write
  under the scene lock so Cmd-Z undo reverts the whole gesture in a single step.

  Accepts either a `%{id => attrs}` map (returning `{:ok, scene}`) or a list of
  `{id, attrs}` pairs (returning `{:ok, updated_objects}`).
  """
  @spec update_objects(Project.t(), %{String.t() => map()}) ::
          {:ok, t()} | {:error, String.t()}
  @spec update_objects(Project.t(), [{String.t(), map()}]) ::
          {:ok, [Object.t()]} | {:error, String.t()}
  def update_objects(%Project{} = project, updates) when is_map(updates) do
    updates = Map.new(updates, fn {id, attrs} -> {id, stringify(attrs)} end)

    errors =
      for {id, attrs} <- updates,
          check <- [known_fields(attrs, "#{id}: "), same_id(attrs, id)],
          {:error, msg} <- [check],
          do: msg

    if errors == [] do
      change(project, fn scene ->
        case apply_batch_updates(scene, updates) do
          {:ok, next} -> {:ok, next, next}
          {:error, _} = err -> err
        end
      end)
    else
      {:error, Enum.join(errors, "; ")}
    end
  end

  def update_objects(%Project{} = project, updates) when is_list(updates) do
    updates = Enum.map(updates, fn {id, attrs} -> {id, stringify(attrs)} end)

    errors =
      for {id, attrs} <- updates,
          check <- [known_fields(attrs, "#{id}: "), same_id(attrs, id)],
          {:error, msg} <- [check],
          do: msg

    if errors == [] do
      change(project, fn scene ->
        Enum.reduce_while(updates, {:ok, scene, []}, fn {id, attrs}, {:ok, acc_scene, updated} ->
          case get(acc_scene, id) do
            nil ->
              {:halt, {:error, "no object #{inspect(id)}"}}

            old ->
              case same_role(old, attrs) do
                :ok ->
                  obj = merge(old, attrs)

                  {next_scene, obj} =
                    if old.derived && Map.has_key?(attrs, "source") &&
                         not Map.has_key?(attrs, "derived"),
                       do: {drop_sources(acc_scene, old), %{obj | derived: nil}},
                       else: {acc_scene, obj}

                  objects =
                    Enum.map(next_scene.objects, &if(&1.id == id, do: obj, else: &1))

                  {:cont, {:ok, %{next_scene | objects: objects}, updated ++ [obj]}}

                {:error, msg} ->
                  {:halt, {:error, msg}}
              end
          end
        end)
      end)
    else
      {:error, Enum.join(errors, "; ")}
    end
  end

  defp apply_batch_updates(scene, updates) do
    missing = Enum.reject(Map.keys(updates), &get(scene, &1))

    if missing != [] do
      {:error, "no object #{inspect(hd(missing))}"}
    else
      Enum.reduce_while(updates, {:ok, scene}, fn {id, attrs}, {:ok, acc} ->
        old = get(acc, id)

        case same_role(old, attrs) do
          :ok ->
            obj = merge(old, attrs)

            {acc, obj} =
              if old.derived && Map.has_key?(attrs, "source") &&
                   not Map.has_key?(attrs, "derived"),
                 do: {drop_sources(acc, old), %{obj | derived: nil}},
                 else: {acc, obj}

            next = %{acc | objects: Enum.map(acc.objects, &if(&1.id == id, do: obj, else: &1))}
            {:cont, {:ok, next}}

          {:error, _} = err ->
            {:halt, err}
        end
      end)
    end
  end

  @doc """
  The objects `id`'s geometry was made from, nearest first: its `derived.from`,
  then that object's, and so on (docs/PLUGINS.md 4.5.2). Empty for an object
  no plugin made.
  """
  @spec sources_of(t(), String.t()) :: [Object.t()]
  def sources_of(%__MODULE__{} = scene, id), do: sources_of(scene, id, MapSet.new([id]))

  defp sources_of(scene, id, seen) do
    with %Object{derived: %{"from" => from}} <- get(scene, id),
         false <- MapSet.member?(seen, from),
         %Object{} = src <- get(scene, from) do
      [src | sources_of(scene, from, MapSet.put(seen, from))]
    else
      _ -> []
    end
  end

  @doc "The object made from source object `id` (whose `derived.from` is `id`), or nil."
  @spec derived_from(t(), String.t()) :: Object.t() | nil
  def derived_from(%__MODULE__{objects: objects}, id),
    do: Enum.find(objects, &match?(%Object{derived: %{"from" => ^id}}, &1))

  @doc """
  What object `o` ends up as: `o` itself, or for a source object the object
  made from it, up a chain of sources. A source carves holes for that object
  and prints the way it does.
  """
  @spec owner(t(), Object.t()) :: Object.t()
  def owner(%__MODULE__{} = scene, %Object{} = o), do: owner(scene, o, MapSet.new([o.id]))

  defp owner(scene, o, seen) do
    with %Object{id: id} = made <- derived_from(scene, o.id),
         false <- MapSet.member?(seen, id) do
      owner(scene, made, MapSet.put(seen, id))
    else
      _ -> o
    end
  end

  # The sources only `id` is made from: a split's pieces share theirs, and it
  # stays while another piece uses it.
  defp own_sources(scene, id) do
    scene
    |> sources_of(id)
    |> Enum.reduce_while({MapSet.new([id]), []}, fn src, {gone, acc} ->
      users =
        for %Object{derived: %{"from" => from}} = o <- scene.objects, from == src.id, do: o.id

      if Enum.all?(users, &MapSet.member?(gone, &1)),
        do: {:cont, {MapSet.put(gone, src.id), acc ++ [src]}},
        else: {:halt, {gone, acc}}
    end)
    |> elem(1)
  end

  # The sources' children move to the object, as a revert moves them (Clay.Plugins.Place).
  defp drop_sources(scene, %Object{id: id}) do
    gone = MapSet.new(own_sources(scene, id), & &1.id)

    objects =
      for o <- scene.objects, not MapSet.member?(gone, o.id) do
        o = if MapSet.member?(gone, o.parent), do: %{o | parent: id}, else: o
        %{o | holes: o.holes && Map.reject(o.holes, fn {k, _} -> MapSet.member?(gone, k) end)}
      end

    %{scene | objects: objects}
  end

  @doc """
  Removes an object. Its children move to its parent (and anchor) and keep
  their world pose. That needs the removed object's own anchors, which default
  to the last render's (`cached_anchors/1`).

  An object a plugin made takes its source objects with it, and a part its
  volumes and those of the sources it takes (`Clay.Scene.Volume.on/2`), which
  would otherwise land in the world with nothing to change. A source object
  can't be removed on its own while something is made from it, and neither can
  a cut connector or one of its hosts: the cut comes out whole through its revert.

  Returns `{:ok, volume_ids}`, the volumes that went with it.
  """
  @spec remove_object(Project.t(), String.t(), anchors() | nil) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def remove_object(%Project{} = project, id, anchors \\ nil) do
    anchors = anchors || cached_anchors(project)

    result =
      change(project, fn scene ->
        without_object(scene, id, anchors)
      end)

    case result do
      {:error, msg} when is_binary(msg) ->
        if msg =~ "joint needs hardware",
          do:
            {:error,
             "#{id} is the last hardware of a joint, so it can't be removed yet (#{msg}). Give that joint other hardware, or remove it with the joint tool, first."},
          else: {:error, msg}

      other ->
        other
    end
  end

  @doc "Prepares an object removal without writing. Uses the same rules as remove_object/3."
  def without_object(%__MODULE__{} = scene, id, anchors) do
    case get(scene, id) do
      nil ->
        {:error, "no object #{inspect(id)}"}

      %Object{implicit?: true, role: "reference"} ->
        {:error,
         "#{id} comes from #{@reference_file}: hide it (visible: false) or delete that file"}

      %Object{role: "source"} = src ->
        case derived_from(scene, id) do
          nil ->
            {:ok, remove_one(scene, src, anchors), []}

          owner ->
            drop =
              if joined_by(scene, owner), do: "", else: "; to drop both, remove #{owner.id}"

            {:error,
             ~s(#{id} is the geometry #{owner.id} was made from. To take the plugin's change out, plugin_run {"revert": "#{owner.id}"}#{drop}.)}
        end

      removed ->
        case joined_by(scene, removed) do
          nil ->
            sources = own_sources(scene, id)
            volumes = Enum.flat_map([removed | sources], &Volume.on(scene, &1.id))
            scene = Enum.reduce(volumes ++ sources, scene, &remove_one(&2, &1, anchors))

            {:ok, remove_one(scene, removed, anchors), Enum.map(volumes, & &1.id)}

          key ->
            {:error,
             ~s(#{id} is part of the cut #{key} joins, which comes out whole: plugin_run {"revert": "#{key}"} takes it out, or says which later change to take out first.)}
        end
    end
  end

  # The cut connector that joins `o`, itself or one of its hosts: a connection loses no
  # member on its own.
  defp joined_by(_scene, %Object{id: id, cut_connection: %{}}), do: id

  defp joined_by(scene, %Object{id: id}) do
    Enum.find_value(scene.objects, fn
      %Object{cut_connection: %{"hosts" => hosts}} = key when is_list(hosts) ->
        if Enum.any?(hosts, &(is_map(&1) and &1["id"] == id)), do: key.id

      _ ->
        nil
    end)
  end

  defp remove_one(scene, %Object{id: id} = removed, anchors) do
    objects =
      for o <- scene.objects, o.id != id do
        o
        |> then(&if(&1.parent == id, do: reparent(&1, removed, anchors), else: &1))
        |> drop_hole(id)
      end

    %{scene | objects: objects, joints: drop_from_joints(scene.joints, id)}
  end

  defp drop_hole(%Object{holes: %{} = holes} = o, id), do: %{o | holes: Map.delete(holes, id)}
  defp drop_hole(o, _id), do: o

  # A joint that named a dropped joint in `retained_by` loses it, as removing
  # that joint with the `joint` tool does.
  defp drop_from_joints(joints, id) do
    {kept, dropped} = Enum.split_with(joints, &(&1["a"] != id and &1["b"] != id))
    gone = Enum.map(dropped, & &1["id"])

    for j <- kept do
      j =
        case j do
          %{"hardware" => hw} when is_list(hw) -> %{j | "hardware" => List.delete(hw, id)}
          _ -> j
        end

      if j["retained_by"] in gone, do: Map.delete(j, "retained_by"), else: j
    end
  end

  @doc """
  Changes the scene's joints under the same lock as object changes:
  `fun.(joints)` returns `{:ok, joints}` or `{:error, msg}`; the scene is
  validated (`Clay.Scene.Joint.errors/2` included) and saved.
  """
  @spec change_joints(Project.t(), ([map()] -> {:ok, [map()]} | {:error, String.t()})) ::
          {:ok, [map()]} | {:error, String.t()}
  def change_joints(%Project{} = project, fun) when is_function(fun, 1) do
    change(project, fn scene ->
      with {:ok, joints} <- fun.(scene.joints) do
        joints = stringify(joints)
        {:ok, %{scene | joints: joints}, joints}
      end
    end)
  end

  # world(child) = world(gp) · A(removed.anchor) · L(removed) · inverse(S(removed.at)) ·
  # A(child.anchor) · L(child), so the child takes the removed object's parent and anchor
  # and the product of the rest. It keeps its own mate.
  defp reparent(child, removed, anchors) do
    local =
      removed.transform
      |> Math.from_transform()
      |> Math.multiply(mate_matrix(anchors, removed))
      |> Math.multiply(anchor_matrix(anchors, removed.id, child.anchor))
      |> Math.multiply(Math.from_transform(child.transform))
      |> Math.decompose()

    %{child | parent: removed.parent, anchor: removed.anchor, transform: local}
  end

  defp merge(%Object{} = old, attrs) do
    base = Object.to_map(old)

    merged =
      Enum.reduce(attrs, base, fn
        {"transform", %{} = t}, acc -> Map.update(acc, "transform", t, &Map.merge(&1, t))
        {"source", %{} = s}, acc -> Map.put(acc, "source", merge_source(acc["source"], s))
        {"volume", %{} = v}, acc -> Map.put(acc, "volume", Volume.merge(acc["volume"], v))
        {k, v}, acc -> Map.put(acc, k, v)
      end)

    # A new role brings its own defaults, unless the old values were chosen.
    merged =
      if attrs["role"] && attrs["role"] != old.role do
        merged
        |> drop_default("color", attrs, Object.default_color?(old.role, old.color))
        |> drop_default("clearance", attrs, old.clearance == Object.default_clearance())
      else
        merged
      end

    # A hardware object named after its item follows a new item or length.
    merged =
      if old.role == "hardware" and old.name == Clay.Hardware.title(old.source),
        do: drop_default(merged, "name", attrs, true),
        else: merged

    merged |> Map.delete("implicit") |> Object.from_map()
  end

  defp drop_default(map, key, attrs, default?) do
    if default? and not Map.has_key?(attrs, key), do: Map.delete(map, key), else: map
  end

  defp merge_source(%{} = old, new) do
    replace? =
      (Map.has_key?(new, "type") and new["type"] != old["type"]) or
        (Map.has_key?(new, "shape") and new["shape"] != old["shape"])

    merged = if replace?, do: new, else: Map.merge(old, new)
    # A key set to null is dropped, which is how an optional field is cleared.
    Map.reject(merged, fn {_k, v} -> is_nil(v) end)
  end

  defp merge_source(_old, new), do: new

  @doc """
  Changes the scene under the per-project lock every change takes, so the
  agent, the phone and plugins can't lose each other's edits: `fun.(scene)`
  returns `{:ok, scene, value}` or `{:error, msg}`. The new scene is validated
  and saved, and the result is `{:ok, value}`.
  """
  @spec change(Project.t(), (t() -> {:ok, t(), term()} | {:error, String.t()})) ::
          {:ok, term()} | {:error, String.t()}
  def change(%Project{} = project, fun) when is_function(fun, 1) do
    Clay.CutPlan.Inspections.with_mutation({:project, project}, fn ->
      locked(project, fn ->
        with {:ok, scene} <- read(project),
             {:ok, scene, result} <- fun.(scene),
             :ok <- save(project, scene) do
          {:ok, result}
        end
      end)
    end)
  end

  # Two parts in one colour read as one blob, in the viewer and in looks alike.
  # A laser part is the colour of what it's cut from (docs/LASER.md 2).
  def part_color(%{"role" => "part", "laser" => %{"material" => m}} = attrs, objects)
      when is_binary(m) do
    case {attrs["color"], Clay.Laser.material(m)} do
      {c, %{"color" => color}} when c in [nil, ""] -> Map.put(attrs, "color", color)
      _ -> part_color(Map.delete(attrs, "laser"), objects) |> Map.put("laser", attrs["laser"])
    end
  end

  def part_color(%{"role" => "part"} = attrs, objects) do
    if attrs["color"] in [nil, ""] do
      used =
        for o <- objects,
            o.role == "part",
            o.id != attrs["id"],
            do: String.downcase(o.color || "")

      palette = Object.part_colors()
      Map.put(attrs, "color", Enum.find(palette, hd(palette), &(&1 not in used)))
    else
      attrs
    end
  end

  def part_color(attrs, _objects), do: attrs

  defp known_fields(attrs, prefix \\ "") do
    case Map.keys(attrs) -- Object.fields() do
      [] ->
        :ok

      unknown ->
        {:error,
         "#{prefix}unknown fields: #{Enum.join(unknown, ", ")} (known: #{Enum.join(Object.fields(), ", ")})"}
    end
  end

  defp require_fields(attrs, fields) do
    case Enum.reject(fields, &(attrs[&1] not in [nil, ""])) do
      [] -> :ok
      missing -> {:error, "missing #{Enum.join(missing, ", ")}"}
    end
  end

  defp same_id(%{"id" => new}, id) when new != id, do: {:error, "an object's id can't change"}
  defp same_id(_attrs, _id), do: :ok

  defp same_role(%Object{role: role}, %{"role" => new})
       when new != role and "volume" in [role, new],
       do: {:error, "a volume can't change role: make a new one instead"}

  defp same_role(_old, _attrs), do: :ok

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other

  ## Validation

  @doc """
  Checks ids, roles, parents (no cycles), sources, transforms, motion,
  hardware's `holes` and `tolerance`, a part's `print` (its `extras` through
  `Clay.Plugins.extras_errors/1`) or `laser`, `derived`, a cut connector's
  `cut_connection`, volumes
  (`Clay.Scene.Volume.errors/1`), and the joints, except a joint that loaded
  broken and is unchanged (`broken/1`). Reports every problem.
  """
  @spec validate(t()) :: :ok | {:error, String.t()}
  def validate(%__MODULE__{objects: objects} = scene) do
    ids = Enum.map(objects, & &1.id)

    dupes =
      for {id, n} <- Enum.frequencies(ids), n > 1, do: "duplicate id #{inspect(id)}"

    roles = Map.new(objects, &{&1.id, &1.role})
    by_id = Map.new(objects, &{&1.id, &1})

    errors =
      dupes ++
        Enum.flat_map(objects, &object_errors(&1, ids, roles)) ++
        Enum.flat_map(objects, &cut_connection_errors(&1, by_id)) ++
        cycle_errors(scene) ++
        Volume.errors(scene) ++
        Enum.reject(Joint.errors(scene.joints, objects), &still_broken?(&1, scene))

    case Enum.uniq(errors) do
      [] -> :ok
      errors -> {:error, Enum.join(errors, "; ")}
    end
  end

  # A joint that loaded broken and hasn't changed doesn't stop a save.
  defp still_broken?(error, %__MODULE__{joints: joints, broken: broken}) do
    Enum.any?(broken, fn {id, {j, _}} ->
      String.starts_with?(error, id <> ": ") and j in joints
    end)
  end

  defp object_errors(%Object{} = o, ids, roles) do
    label = if is_binary(o.id), do: o.id, else: inspect(o.id)

    [
      unless(is_binary(o.id) and o.id =~ @id, do: "id must match [a-z0-9_]+"),
      unless(is_binary(o.name), do: "name must be a string"),
      unless(o.role in Object.roles(),
        do: "role must be one of #{Enum.join(Object.roles(), ", ")}"
      ),
      parent_error(o, ids),
      unless(is_nil(o.anchor) or (is_binary(o.anchor) and o.anchor != ""),
        do: "anchor must be a name"
      ),
      if(o.anchor && is_nil(o.parent), do: "anchor #{inspect(o.anchor)} needs a parent"),
      unless(is_nil(o.at) or (is_binary(o.at) and o.at != ""),
        do: "at must be the name of one of its own anchors"
      ),
      source_error(o.source),
      transform_error(o.transform, "transform"),
      motion_error(o.motion),
      unless(is_nil(o.clearance) or (is_number(o.clearance) and o.clearance >= 0),
        do: "clearance must be a number >= 0"
      ),
      unless(is_nil(o.color) or (is_binary(o.color) and o.color =~ @color),
        do: "color must be #rrggbb"
      ),
      unless(is_boolean(o.visible), do: "visible must be true or false"),
      hardware_errors(o, roles),
      print_error(o),
      laser_error(o),
      derived_error(o, roles)
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&"#{label}: #{&1}")
  end

  defp hardware_errors(%Object{role: "hardware"} = o, roles) do
    item = Clay.Hardware.item(o.source["item"])

    [
      unless(o.source["type"] == "hardware",
        do: ~s(hardware needs a source {"type": "hardware", "item": ...})
      ),
      if(is_nil(o.parent), do: "hardware needs a parent: the part it is mounted in"),
      if(o.at, do: "hardware can't take at; place it with parent, anchor and transform"),
      holes_errors(o.holes, item, roles),
      unless(
        is_nil(o.tolerance) or
          (is_number(o.tolerance) and o.tolerance >= -0.3 and o.tolerance <= 0.5),
        do: "tolerance must be a number of mm between -0.3 and 0.5"
      )
    ]
  end

  defp hardware_errors(%Object{} = o, _roles) do
    [
      if(o.source["type"] == "hardware", do: "a hardware source needs role hardware"),
      unless(is_nil(o.holes), do: "only hardware takes holes"),
      unless(is_nil(o.tolerance), do: "only hardware takes tolerance")
    ]
  end

  defp holes_errors(nil, _item, _roles), do: nil

  defp holes_errors(%{} = holes, item, roles) do
    features = Map.keys((item || %{})["features"] || %{})

    for {part, feature} <- holes do
      cond do
        roles[part] not in ["part", "source"] ->
          "holes key #{inspect(part)} must be a part in the scene"

        item && feature not in features ->
          "holes.#{part}: #{inspect(feature)} isn't a feature of #{item["id"]} (#{Enum.join(Enum.sort(features), ", ")})"

        true ->
          nil
      end
    end
  end

  defp holes_errors(_, _item, _roles), do: ~s(holes must be {"part_id": "feature", ...})

  defp print_error(%Object{print: nil}), do: nil
  defp print_error(%Object{role: role}) when role != "part", do: "only parts take print"

  defp print_error(%Object{print: %{} = p}) do
    materials = Map.keys(Clay.Hardware.materials())

    [
      case Map.keys(p) -- ~w(rotate plate material test spares extras) do
        [] ->
          nil

        extra ->
          "print doesn't take #{Enum.join(extra, ", ")} (rotate, plate, material, test, spares, extras)"
      end,
      unless(is_nil(p["rotate"]) or vec3?(p["rotate"]), do: "print.rotate must be 3 numbers"),
      unless(is_nil(p["plate"]) or (is_binary(p["plate"]) and String.trim(p["plate"]) != ""),
        do: "print.plate must be a non-empty name"
      ),
      unless(is_nil(p["material"]) or p["material"] in materials,
        do: "print.material must be one of #{Enum.join(Enum.sort(materials), ", ")}"
      ),
      unless(is_nil(p["test"]) or is_boolean(p["test"]), do: "print.test must be true or false"),
      unless(is_nil(p["spares"]) or (is_integer(p["spares"]) and p["spares"] >= 0),
        do: "print.spares must be a whole number >= 0"
      ),
      Clay.Plugins.extras_errors(p["extras"])
    ]
  end

  defp print_error(_), do: "print must be an object"

  defp laser_error(%Object{laser: nil}), do: nil
  defp laser_error(%Object{role: role}) when role != "part", do: "only parts take laser"

  defp laser_error(%Object{print: %{}}),
    do: "a part is printed (print) or laser cut (laser), not both"

  defp laser_error(%Object{laser: %{} = l}) do
    [
      case Map.keys(l) -- ~w(material sheet test) do
        [] -> nil
        extra -> "laser doesn't take #{Enum.join(extra, ", ")} (material, sheet, test)"
      end,
      Clay.Laser.material_error(l["material"]),
      unless(is_nil(l["sheet"]) or (is_binary(l["sheet"]) and String.trim(l["sheet"]) != ""),
        do: "laser.sheet must be a non-empty name"
      ),
      unless(is_nil(l["test"]) or is_boolean(l["test"]), do: "laser.test must be true or false")
    ]
  end

  defp laser_error(_), do: ~s(laser must be {"material": id, "sheet": name, "test": false})

  defp derived_error(%Object{derived: nil}, _roles), do: nil

  defp derived_error(%Object{id: id, role: role, derived: %{} = d}, roles) do
    [
      case Map.keys(d) -- ~w(from plugin run output cut_role) do
        [] ->
          nil

        extra ->
          "derived doesn't take #{Enum.join(extra, ", ")} (from, plugin, run, output, cut_role)"
      end,
      unless(d["from"] != id and roles[d["from"]] == "source",
        do: "derived.from #{inspect(d["from"])} must be an object with role source"
      ),
      unless(is_binary(d["plugin"]) and is_binary(d["run"]),
        do: "derived.plugin and derived.run must be strings"
      ),
      unless(is_nil(d["output"]) or is_binary(d["output"]),
        do: "derived.output must be a string"
      ),
      unless(
        is_nil(d["cut_role"]) or (role == "part" and d["cut_role"] in ~w(model-piece connector)),
        do: "derived.cut_role must be model-piece or connector, on a part"
      )
    ]
  end

  defp derived_error(_o, _roles),
    do: ~s(derived must be {"from": source id, "plugin": id, "run": run id, "output": name})

  # A cut connector's one record of how it joins its hosts (docs/SCENES.md). Hashes
  # are checked against the retained candidate when it is staged, not here.
  defp cut_connection_errors(%Object{cut_connection: nil}, _objects), do: []

  defp cut_connection_errors(%Object{id: id, cut_connection: c} = o, objects) do
    errors =
      cond do
        not is_map(c) ->
          "cut_connection must be an object"

        not match?(%Object{role: "part", derived: %{"cut_role" => "connector"}}, o) ->
          "only a cut connector (a part with derived.cut_role connector) takes cut_connection"

        (extra = Map.keys(c) -- @cut_connection) != [] ->
          "cut_connection doesn't take #{Enum.join(extra, ", ")} (#{Enum.join(@cut_connection, ", ")})"

        (missing = @cut_connection -- Map.keys(c)) != [] ->
          "cut_connection needs #{Enum.join(missing, ", ")}"

        true ->
          connection_errors(c, objects)
      end

    for e <- List.flatten([errors]), e, do: "#{id}: #{e}"
  end

  defp connection_errors(c, objects) do
    run = c["run"]
    candidate = c["candidate"]
    profile = c["profile"]

    [
      unless(
        exact?(candidate, ~w(id manifest_sha256)) and text?(candidate["id"], @candidate) and
          text?(candidate["manifest_sha256"], @sha),
        do: ~s(cut_connection.candidate must be {"id": candidate key, "manifest_sha256": SHA256})
      ),
      unless(is_binary(run) and Regex.run(Clay.Plugins.Runs.id_pattern(), run) == [run],
        do: "cut_connection.run must be a run id"
      ),
      unless(is_integer(c["connection"]) and c["connection"] >= 0,
        do: "cut_connection.connection must be a whole number >= 0"
      ),
      host_errors(c["hosts"], objects),
      unless(text?(c["connector_sha256"], @sha),
        do: "cut_connection.connector_sha256 must be a SHA256"
      ),
      unless(c["pair_sha256"] == pair(c),
        do: "cut_connection.pair_sha256 must fingerprint the connector and host hashes in order"
      ),
      unless(
        exact?(profile, ~w(status family revision sha256)) and profile["status"] == "development" and
          name?(profile["family"]) and name?(profile["revision"]) and
          text?(profile["sha256"], @sha),
        do:
          ~s(cut_connection.profile must be {"status": "development", "family", "revision", "sha256"})
      ),
      for key <- ~w(process orientations), not unavailable?(c[key]) do
        ~s(cut_connection.#{key} must be {"status": "unavailable", "reason": text} until a qualified row exists)
      end,
      reference_errors(c["references"], run)
    ]
  end

  # A host stays a model piece through later transforms, whose runs differ from the
  # cut's; whether its bytes still match is checked where the pairing is used.
  defp host_errors([_ | _] = hosts, objects) do
    ids = for %{"id" => id} <- hosts, do: id

    [
      if(Enum.uniq(ids) != ids, do: "cut_connection.hosts must name each host once"),
      for host <- hosts do
        if exact?(host, ~w(id sha256)) and text?(host["sha256"], @sha) do
          case objects[host["id"]] do
            %Object{role: "part", derived: %{"cut_role" => "model-piece"}} -> nil
            _ -> "cut_connection host #{inspect(host["id"])} must be a cut model piece"
          end
        else
          ~s(cut_connection.hosts entries must be {"id": part id, "sha256": SHA256})
        end
      end
    ]
  end

  defp host_errors(_hosts, _objects),
    do: "cut_connection.hosts must list the parts the connector joins"

  defp pair(%{"connector_sha256" => connector, "hosts" => [_ | _] = hosts})
       when is_binary(connector) do
    shas = for %{"sha256" => sha} when is_binary(sha) <- hosts, do: sha
    if length(shas) == length(hosts), do: Object.pair_sha256(connector, shas), else: :invalid
  end

  defp pair(_c), do: :invalid

  defp reference_errors(%{"check" => check, "repair" => repair} = refs, run)
       when map_size(refs) == 2 do
    for {key, ref} <- [check: check, repair: repair],
        not (is_nil(ref) or owned?(ref, run)),
        do: "cut_connection.references.#{key} must be null or a path inside the run's folder"
  end

  defp reference_errors(_refs, _run),
    do: ~s(cut_connection.references must be {"check": path or null, "repair": path or null})

  defp owned?(ref, run) when is_binary(ref) and is_binary(run),
    do:
      String.starts_with?(ref, Clay.Plugins.Runs.rel(run) <> "/") and
        Path.safe_relative(ref) == {:ok, ref} and not String.contains?(ref, ["\\", <<0>>])

  defp owned?(_ref, _run), do: false

  defp exact?(%{} = map, keys), do: Enum.sort(Map.keys(map)) == Enum.sort(keys)
  defp exact?(_value, _keys), do: false

  defp unavailable?(value),
    do:
      exact?(value, ~w(status reason)) and value["status"] == "unavailable" and
        name?(value["reason"])

  defp text?(value, pattern), do: is_binary(value) and value =~ pattern
  defp name?(value), do: is_binary(value) and String.trim(value) != ""

  defp parent_error(%Object{parent: nil}, _ids), do: nil
  defp parent_error(%Object{id: id, parent: id}, _ids), do: "can't be its own parent"

  defp parent_error(%Object{parent: parent}, ids) do
    if parent in ids, do: nil, else: "parent #{inspect(parent)} doesn't exist"
  end

  defp cycle_errors(%__MODULE__{objects: objects}) do
    parents = Map.new(objects, &{&1.id, &1.parent})

    for o <- objects, o.parent != o.id, cyclic?(parents, o.parent, MapSet.new([o.id])) do
      "#{o.id}: parent chain loops back to itself"
    end
  end

  defp cyclic?(_parents, nil, _seen), do: false

  defp cyclic?(parents, id, seen) do
    cond do
      MapSet.member?(seen, id) -> true
      not Map.has_key?(parents, id) -> false
      true -> cyclic?(parents, parents[id], MapSet.put(seen, id))
    end
  end

  defp source_error(%{"type" => type} = source) when is_map_key(@source_keys, type) do
    case Map.keys(source) -- @source_keys[type] do
      [] -> source_fields_error(source)
      extra -> "source #{type} doesn't take #{Enum.join(extra, ", ")}"
    end
  end

  defp source_error(%{"type" => type}),
    do:
      "source type #{inspect(type)} must be one of #{@source_keys |> Map.keys() |> Enum.join(", ")}"

  defp source_error(_), do: ~s(source must be an object with a "type")

  defp source_fields_error(%{"type" => "scad"} = s) do
    [file_error(s["file"], ".scad"), values_error(Map.get(s, "defines", %{}), "source.defines")]
  end

  defp source_fields_error(%{"type" => "mesh"} = s), do: file_error(s["file"], ".stl")

  defp source_fields_error(%{"type" => "hardware"} = s), do: Clay.Hardware.source_errors(s)

  defp source_fields_error(%{"type" => "library"} = s) do
    [
      unless(is_binary(s["name"]) and s["name"] =~ @id, do: "source.name must match [a-z0-9_]+"),
      values_error(Map.get(s, "params", %{}), "source.params")
    ]
  end

  defp source_fields_error(%{"type" => "primitive"} = s) do
    case s["shape"] do
      "box" ->
        unless(positive_vec?(s["size"]), do: "box needs size [x, y, z] > 0")

      "cylinder" ->
        unless(positive?(s["d"]) and positive?(s["h"]), do: "cylinder needs d > 0 and h > 0")

      "sphere" ->
        unless(positive?(s["d"]), do: "sphere needs d > 0")

      other ->
        "primitive shape #{inspect(other)} must be box, cylinder or sphere"
    end
  end

  defp source_fields_error(%{"type" => "outline"} = s) do
    holes = Map.get(s, "holes") || []

    [
      unless(ring?(s["points"]), do: "outline needs points [[x, y], ...], at least 3 of them"),
      unless(is_list(holes) and Enum.all?(holes, &ring?/1),
        do: "outline holes must each be at least 3 [x, y] points"
      ),
      unless(is_nil(s["thickness"]) or positive?(s["thickness"]),
        do: "outline thickness must be a number > 0"
      ),
      unless(is_nil(s["camera"]) or camera?(s["camera"]),
        do: ~s(outline camera must be {"height": mm > 0, "nadir": [x, y]})
      ),
      unless(s["sides"] in [nil | @outline_sides],
        do: "outline sides must be straight, round or uneven"
      )
    ]
  end

  defp camera?(%{"height" => h, "nadir" => n} = c) when map_size(c) == 2,
    do: positive?(h) and vec2?(n)

  defp camera?(_), do: false

  defp file_error(file, ext) when is_binary(file) do
    cond do
      Path.type(file) != :relative or ".." in Path.split(file) ->
        "source.file must be inside the project"

      String.downcase(Path.extname(file)) != ext ->
        "source.file must be a #{ext} file"

      true ->
        nil
    end
  end

  defp file_error(_file, ext), do: "source.file must be a project-relative #{ext} path"

  defp values_error(%{} = values, label) do
    bad = for {k, v} <- values, not value?(v), do: k

    if bad == [],
      do: nil,
      else: "#{label} values must be numbers, booleans, strings or lists: #{Enum.join(bad, ", ")}"
  end

  defp values_error(_, label), do: "#{label} must be an object"

  defp value?(v) when is_number(v) or is_boolean(v) or is_binary(v), do: true
  defp value?(v) when is_list(v), do: Enum.all?(v, &value?/1)
  defp value?(_), do: false

  defp transform_error(%{} = t, label) do
    [
      case Map.keys(t) -- ~w(translate rotate) do
        [] -> nil
        extra -> "#{label} doesn't take #{Enum.join(extra, ", ")} (only translate, rotate)"
      end,
      for(
        k <- ~w(translate rotate),
        Map.has_key?(t, k),
        not vec3?(t[k]),
        do: "#{label}.#{k} must be 3 numbers"
      )
    ]
  end

  defp transform_error(_, label), do: "#{label} must be an object"

  defp motion_error(nil), do: nil

  defp motion_error(%{"path" => [_ | _] = path} = motion) do
    [
      if(Map.keys(motion) != ["path"], do: "motion only takes path"),
      path
      |> Enum.with_index(1)
      |> Enum.map(fn {k, i} -> transform_error(k, "motion.path[#{i}]") end)
    ]
  end

  defp motion_error(_),
    do: ~s(motion must be {"path": [keyframe, ...]} with at least one keyframe)

  defp vec3?([a, b, c]), do: is_number(a) and is_number(b) and is_number(c)
  defp vec3?(_), do: false

  defp ring?(points), do: is_list(points) and length(points) >= 3 and Enum.all?(points, &vec2?/1)

  defp vec2?([a, b]), do: is_number(a) and is_number(b)
  defp vec2?(_), do: false

  defp positive?(v), do: is_number(v) and v > 0
  defp positive_vec?(v), do: vec3?(v) and Enum.all?(v, &positive?/1)
end
