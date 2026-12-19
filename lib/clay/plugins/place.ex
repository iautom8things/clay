defmodule Clay.Plugins.Place do
  @moduledoc """
  Puts a run's outputs into the scene (docs/PLUGINS.md 4.5), in one
  `Clay.Scene.change/2`:

    * derive (a transform, piece 1 of a split): the object keeps its id and
      everything that names it, and gets the new mesh; its old geometry moves
      to a hidden `source` object `<id>_src`
    * new objects (generate, and a transform with `place: "new"`)
    * split additions: pieces 2 to n, and `place`'s hardware, joints and
      repointed joints, with `@` placeholders swapped for the final ids
    * export extras into `print.extras.<plugin id>`

  A rerun swaps the outputs of the run it replaces (a generate's new outputs
  keep the ids, names, colours and poses of the old); `revert/3` takes a
  plugin's change back out. Everything a run added is listed in what this
  returns, which `run.json` keeps as `placed`.
  """

  alias Clay.{Project, Projects, Scene}
  alias Clay.Plugins.Runs
  alias Clay.Scene.Object

  @identity %{"translate" => [0, 0, 0], "rotate" => [0, 0, 0]}
  @gap 20

  @type placed :: %{String.t() => term()}

  @doc """
  Places `result` of plugin `m`. `ctx`:

    * `run`: the run id
    * `input`: the request's first object input (nil for generate)
    * `mode`: "derive" or "new"
    * `previous`: the `placed` of the run a rerun replaces, or nil
    * `numbers`: the gate's numbers per output file

  Returns `{:ok, placed}` or `{:error, msg}`; the scene is unchanged on error.
  """
  @spec place(Project.t(), map(), map(), map()) :: {:ok, placed()} | {:error, String.t()}
  def place(project, m, result, ctx) do
    Clay.History.hold(project, "agent", fn _save -> place_inputs(project, m, result, ctx) end)
  end

  defp place_inputs(project, m, result, ctx) do
    meshes = for %{"type" => t} = o <- result["outputs"] || [], t in ~w(mesh scad), do: o
    scads = root_scads(project)

    Scene.change(project, fn scene ->
      ctx = Map.put(ctx, :project, project)

      with {:ok, scene, placed} <- outputs(scene, m, meshes, ctx),
           {:ok, scene, placed} <- additions(scene, result["place"], placed, ctx),
           {:ok, scene, placed} <- extras(scene, m, result["extras"], placed) do
        {:ok, sweep(scene), placed}
      end
    end)
    |> tap(fn
      # A generate copies its .scad files in before the scene takes them; a scene that
      # refuses the change leaves none of them behind.
      {:error, _} -> for f <- root_scads(project) -- scads, do: File.rm(Path.join(project.dir, f))
      _ -> :ok
    end)
  end

  defp root_scads(project),
    do: project.dir |> Path.join("*.scad") |> Path.wildcard() |> Enum.map(&Path.basename/1)

  ## Outputs

  defp outputs(scene, %{"kind" => kind} = m, [first | rest], %{mode: "derive"} = ctx)
       when kind in ~w(transform split) do
    with {:ok, scene, placed} <- derive(scene, m, first, ctx),
         {:ok, scene, placed} <- drop_previous(scene, placed, ctx[:previous]) do
      pieces(scene, m, rest, placed, ctx)
    end
  end

  defp outputs(scene, %{"kind" => "transform"} = m, [out], %{mode: "new"} = ctx) do
    o = Scene.get(scene, ctx.input["id"])
    size_x = get_in(ctx, [:numbers, out["file"], "bbox", "size"]) |> then(&((&1 && hd(&1)) || 0))

    obj =
      new_object(scene, m, out, ctx, %{
        "id" => unique(scene, out["id"] || "#{o.id}_#{m["id"]}"),
        "name" => out["label"] || "#{o.name} (#{m["title"]})",
        "role" => o.role,
        "source" => mesh_source(ctx.run, out["file"]),
        "parent" => o.id,
        "transform" => %{"translate" => [size_x + 10, 0, 0], "rotate" => [0, 0, 0]},
        "print" => o.print
      })

    {:ok, %{scene | objects: scene.objects ++ [obj]},
     placed("new", nil, %{"added" => [obj.id], "merged_extras" => merged(obj.id, out)})}
  end

  defp outputs(scene, %{"kind" => "generate"} = m, outs, ctx) do
    # A rerun takes the old outputs out first, so the new ones get their ids back and
    # stay where they were put (labels pinned onto a bin stay on its tabs).
    {scene, kept} = forget_previous(scene, ctx)
    scene = drop_placeholder(scene, ctx.project)

    # Outputs nothing pins move together, as laid out, beside the printed parts.
    roots = for out <- outs, is_nil(out["parent"]), do: out["file"]
    shift = if kept == %{}, do: shift(scene, outs, roots, ctx), else: [0, 0, 0]

    with {:ok, scene, added, files} <-
           Enum.reduce_while(outs, {:ok, scene, [], []}, fn out, {:ok, scene, added, files} ->
             id = unique(scene, out["id"] || default_id(m, out))

             with {:ok, source, file} <- generated_source(ctx.project, out, id, ctx.run) do
               transform =
                 cond do
                   out["file"] in roots -> shifted(out["transform"] || @identity, shift)
                   out["transform"] -> out["transform"]
                   true -> @identity
                 end

               obj =
                 scene
                 |> new_object(m, out, ctx, %{
                   "id" => id,
                   "name" => out["label"] || id,
                   "role" => out["role"] || "part",
                   "source" => source,
                   "transform" => transform
                 })
                 |> keep_pose(kept[id])

               {:cont,
                {:ok, %{scene | objects: scene.objects ++ [obj]}, added ++ [obj.id],
                 files ++ List.wrap(file)}}
             else
               error -> {:halt, error}
             end
           end) do
      # "@<output name>" is the first output of that name, "@<name>_<k>" the k-th.
      aliases =
        outs
        |> Enum.zip(added)
        |> Enum.group_by(fn {out, _id} -> out["name"] end, fn {_out, id} -> id end)
        |> Enum.flat_map(fn {name, ids} ->
          [
            {"@#{name}", hd(ids)}
            | for({id, k} <- Enum.with_index(ids, 1), do: {"@#{name}_#{k}", id})
          ]
        end)
        |> Map.new()

      merged_extras =
        outs
        |> Enum.zip(added)
        |> Enum.reduce(%{}, fn {out, id}, acc -> Map.merge(acc, merged(id, out)) end)

      {:ok, scene,
       placed("new", nil, %{
         "added" => added,
         "files" => files,
         "aliases" => aliases,
         "merged_extras" => merged_extras
       })}
    end
  end

  defp outputs(scene, _m, [], _ctx), do: {:ok, scene, placed("none", nil, %{})}

  defp outputs(_scene, m, _outs, _ctx),
    do: {:error, "#{m["id"]} (#{m["kind"]}) returned outputs Clay doesn't know how to place"}

  # The old run's .scad copies stay until the new outputs render (Run removes them
  # then), so a rerun that fails leaves the project as it was.
  defp forget_previous(scene, %{previous: %{} = previous}) do
    kept =
      for id <- previous["added"] || [], %Object{} = o <- [Scene.get(scene, id)], into: %{} do
        {id, Map.take(o, [:name, :color, :parent, :anchor, :transform])}
      end

    {unplace(scene, previous), kept}
  end

  defp forget_previous(scene, _ctx), do: {scene, %{}}

  # A new project's starter box would print beside a lithophane nobody asked to share
  # a plate with; when it is the only part and untouched, the first generated part
  # replaces it. Undo brings it back like any change.
  def drop_placeholder(scene, project) do
    with [%Object{source: %{"type" => "scad", "file" => file}} = o] <-
           for(o <- scene.objects, o.role == "part", do: o),
         false <- Enum.any?(scene.objects, &(&1.parent == o.id)),
         false <- Enum.any?(scene.joints, &(o.id in [&1["a"], &1["b"]])),
         true <- Clay.Projects.placeholder?(project, file) do
      %{scene | objects: Enum.reject(scene.objects, &(&1.id == o.id))}
    else
      _ -> scene
    end
  end

  defp keep_pose(obj, nil), do: obj
  defp keep_pose(obj, pose), do: Map.merge(obj, pose)

  @doc "What a run added, in the shape `run.json` keeps as `placed`."
  @spec placed(String.t(), String.t() | nil, map()) :: placed()
  def placed(mode, object, fields) do
    Map.merge(
      %{
        "mode" => mode,
        "object" => object,
        "source" => nil,
        "added" => [],
        "hardware" => [],
        "joints" => [],
        "repointed" => %{},
        "files" => [],
        "extras" => [],
        "merged_extras" => %{},
        "aliases" => %{}
      },
      fields
    )
  end

  # The object keeps its id; its old geometry becomes a hidden source pinned
  # to it, which also carves the holes of hardware already in it and the
  # object's volumes, so the source renders what the plugin was given. On a
  # rerun the source stays and only the mesh and the run change.
  defp derive(scene, m, out, ctx) do
    id = ctx.input["id"]
    o = Scene.get(scene, id)
    derived = %{"plugin" => m["id"], "run" => ctx.run, "output" => out["name"]}
    mesh = mesh_source(ctx.run, out["file"])

    if ctx[:previous] && o.derived do
      o = unmerge_extras(o, get_in(ctx.previous, ["merged_extras", id]))
      updated = %{change_object(o, out) | source: mesh, derived: Map.merge(o.derived, derived)}

      {:ok, replace(scene, updated),
       placed("derive", id, %{
         "source" => o.derived["from"],
         "rerun" => true,
         "merged_extras" => merged(o, out)
       })}
    else
      {scene, src_id} = aside(scene, o, m["title"])
      # A cut piece or connector stays one through a transform; its source is no part.
      kept = Map.take(o.derived || %{}, ["cut_role"])
      derived = derived |> Map.put("from", src_id) |> Map.merge(kept)
      updated = %{change_object(o, out) | source: mesh, derived: derived}

      {:ok, replace(scene, updated),
       placed("derive", id, %{"source" => src_id, "merged_extras" => merged(o, out)})}
    end
  end

  @doc """
  Moves `o`'s geometry to a hidden source `<id>_src` pinned to it, which also carves
  the holes of hardware already in it and takes `o`'s volumes, so it renders what the
  plugin was given. `title` names the plugin that changes it.
  Returns the scene and the source's id; `o` itself is unchanged.
  """
  @spec aside(Scene.t(), Object.t(), String.t()) :: {Scene.t(), String.t()}
  def aside(scene, %Object{id: id} = o, title) do
    src_id = unique(scene, "#{id}_src", "#{id}_src")

    src =
      Object.with_defaults(%Object{
        id: src_id,
        name: "#{o.name} (before #{title})",
        role: "source",
        source: o.source,
        derived: o.derived && Map.delete(o.derived, "cut_role"),
        parent: id,
        transform: @identity,
        visible: false
      })

    objects =
      Enum.map(scene.objects, fn
        %Object{role: "hardware", holes: %{^id => f} = holes} = hw ->
          %{hw | holes: Map.put(holes, src_id, f)}

        %Object{role: "volume", parent: ^id} = v ->
          if Clay.Scene.Volume.geometry?(v), do: %{v | parent: src_id}, else: v

        other ->
          other
      end)

    {%{scene | objects: objects ++ [src]}, src_id}
  end

  # Pieces 2 to n of a split: parts pinned to the input, made from the same source.
  defp pieces(scene, _m, [], placed, _ctx), do: {:ok, scene, placed}

  defp pieces(scene, m, outs, placed, ctx) do
    o = Scene.get(scene, ctx.input["id"])
    from = Scene.get(scene, o.id).derived["from"]

    {scene, added, aliases} =
      outs
      |> Enum.with_index(2)
      |> Enum.reduce({scene, [], %{"@piece_1" => o.id, "@input" => o.id}}, fn {out, k},
                                                                              {scene, added,
                                                                               aliases} ->
        id = unique(scene, out["id"] || "#{o.id}_#{k}")

        piece =
          Object.with_defaults(%Object{
            id: id,
            name: out["label"] || "#{o.name}, piece #{k}",
            role: "part",
            source: mesh_source(ctx.run, out["file"]),
            derived: %{
              "from" => from,
              "plugin" => m["id"],
              "run" => ctx.run,
              "output" => out["name"]
            },
            parent: o.id,
            transform: @identity,
            color: out["color"] || o.color,
            print:
              %{
                "material" => (o.print || %{})["material"],
                "rotate" => get_in(out, ["print", "rotate"])
              }
              |> merge_extras(out["extras"])
              |> compact()
          })

        {%{scene | objects: scene.objects ++ [piece]}, added ++ [id],
         Map.put(aliases, "@piece_#{k}", id)}
      end)

    {:ok, scene,
     %{
       placed
       | "added" => placed["added"] ++ added,
         "aliases" => Map.merge(placed["aliases"], aliases)
     }}
  end

  # A rerun first takes out what the run it replaces added, and puts its
  # repointed joints back on the input.
  defp drop_previous(scene, placed, nil), do: {:ok, scene, placed}

  defp drop_previous(scene, placed, previous) do
    previous = Map.update(previous, "merged_extras", %{}, &Map.delete(&1, placed["object"]))
    {:ok, unplace(scene, previous), placed}
  end

  @doc """
  The scene without what `placed` added: pieces, hardware and joints go, and
  repointed joints point back at the input. What is pinned to a piece stays:
  a rerun puts the piece back under its id, and `place/4` and `revert/3`
  drop the volumes whose part didn't come back.
  """
  @spec unplace(Scene.t(), placed()) :: Scene.t()
  def unplace(scene, placed) do
    gone = MapSet.new((placed["added"] || []) ++ (placed["hardware"] || []))
    joints_gone = MapSet.new(placed["joints"] || [])

    merged = placed["merged_extras"] || %{}

    objects =
      for o <- scene.objects, not MapSet.member?(gone, o.id) do
        o = unmerge_extras(o, merged[o.id])
        %{o | holes: o.holes && Map.reject(o.holes, fn {k, _} -> MapSet.member?(gone, k) end)}
      end

    joints =
      for j <- scene.joints, not MapSet.member?(joints_gone, j["id"]) do
        j = Map.merge(j, Map.get(placed["repointed"] || %{}, j["id"], %{}))

        case j do
          %{"hardware" => hw} when is_list(hw) ->
            %{j | "hardware" => Enum.reject(hw, &MapSet.member?(gone, &1))}

          _ ->
            j
        end
      end

    %{scene | objects: objects, joints: joints}
  end

  ## place: hardware, joints, repoint

  @doc """
  Adds a result's `place` (hardware, joints, repoint) to `scene`, swapping the `@`
  aliases of `placed` and `ctx.input` (`@input`, `@piece_k`, `@added_k`) for final ids.
  """
  @spec additions(Scene.t(), map() | nil, placed(), map()) ::
          {:ok, Scene.t(), placed()} | {:error, String.t()}
  def additions(scene, nil, placed, _ctx), do: {:ok, scene, placed}

  def additions(scene, %{} = add, placed, ctx) do
    case Map.keys(add) -- ~w(hardware joints repoint) do
      [] ->
        add(scene, add, placed, aliases(placed, ctx))

      extra ->
        {:error, "place doesn't take #{Enum.join(extra, ", ")} (hardware, joints, repoint)"}
    end
  end

  def additions(_scene, _add, _placed, _ctx),
    do: {:error, ~s(place must be {"hardware", "joints", "repoint"})}

  defp add(scene, add, placed, aliases) do
    {scene, hw_ids, aliases} =
      Enum.reduce(List.wrap(add["hardware"]), {scene, [], aliases}, fn h, {scene, ids, aliases} ->
        id = unique(scene, h["id"] || "#{placed["object"] || "hardware"}_hw")

        obj =
          Object.with_defaults(%Object{
            id: id,
            name: h["name"],
            role: "hardware",
            source:
              compact(%{
                "type" => "hardware",
                "item" => h["item"],
                "length" => h["length"],
                "params" => h["params"]
              }),
            parent: resolve(h["parent"], aliases),
            transform: h["transform"] || @identity,
            holes: h["holes"] && Map.new(h["holes"], fn {k, v} -> {resolve(k, aliases), v} end),
            tolerance: h["tolerance"]
          })

        {%{scene | objects: scene.objects ++ [obj]}, ids ++ [id],
         Map.put(aliases, "@#{h["id"]}", id)}
      end)

    # Hardware ids a joint names may be the wishes the plugin gave.
    hw_alias = Map.new(Enum.zip(Enum.map(List.wrap(add["hardware"]), & &1["id"]), hw_ids))

    {joints, joint_ids} =
      Enum.reduce(List.wrap(add["joints"]), {scene.joints, []}, fn j, {joints, ids} ->
        taken = MapSet.new(joints, & &1["id"])
        id = unique_in(taken, j["id"] || "#{placed["object"]}_joint")

        joint =
          j
          |> Map.put("id", id)
          |> Map.update("a", nil, &resolve(&1, aliases))
          |> Map.update("b", nil, &resolve(&1, aliases))
          |> Map.update("purpose", nil, &resolve_text(&1, aliases))
          |> then(fn j ->
            if is_list(j["hardware"]),
              do:
                Map.put(
                  j,
                  "hardware",
                  Enum.map(j["hardware"], &(hw_alias[&1] || resolve(&1, aliases)))
                ),
              else: j
          end)

        {joints ++ [joint], ids ++ [id]}
      end)

    {joints, repointed} =
      Enum.reduce(add["repoint"] || %{}, {joints, %{}}, fn {jid, change}, {joints, repointed} ->
        case Enum.find(joints, &(&1["id"] == jid)) do
          nil ->
            {joints, repointed}

          j ->
            change = Map.new(Map.take(change, ~w(a b)), fn {k, v} -> {k, resolve(v, aliases)} end)
            old = Map.take(j, Map.keys(change))

            {Enum.map(joints, &if(&1["id"] == jid, do: Map.merge(&1, change), else: &1)),
             Map.put(repointed, jid, old)}
        end
      end)

    {:ok, %{scene | joints: joints},
     %{
       placed
       | "hardware" => placed["hardware"] ++ hw_ids,
         "joints" => placed["joints"] ++ joint_ids,
         "repointed" => Map.merge(placed["repointed"], repointed),
         "aliases" => aliases
     }}
  end

  defp aliases(placed, ctx) do
    input = ctx[:input] && ctx.input["id"]

    base = if input, do: %{"@input" => input, "@piece_1" => placed["object"] || input}, else: %{}

    named =
      for {id, k} <- Enum.with_index(placed["added"] || [], 1), into: %{}, do: {"@added_#{k}", id}

    base |> Map.merge(named) |> Map.merge(placed["aliases"] || %{})
  end

  defp resolve("@" <> _ = name, aliases), do: Map.get(aliases, name, name)
  defp resolve(other, _aliases), do: other

  # "@piece_2" in a joint's purpose becomes the piece's final id.
  defp resolve_text(text, aliases) when is_binary(text),
    do: Regex.replace(~r/@[a-z0-9_]+/, text, &Map.get(aliases, &1, &1))

  defp resolve_text(other, _aliases), do: other

  ## Export extras

  defp extras(scene, _m, nil, placed), do: {:ok, scene, placed}

  defp extras(scene, m, %{} = extras, placed) do
    missing = for id <- Map.keys(extras), is_nil(Scene.get(scene, id)), do: id

    if missing != [] do
      {:error,
       "#{m["id"]} returned extras for #{Enum.join(missing, ", ")}, which isn't in the scene"}
    else
      objects =
        Enum.map(scene.objects, fn o ->
          case extras[o.id] do
            nil ->
              o

            entry ->
              print = o.print || %{}
              all = print["extras"] || %{}
              # An empty entry clears the plugin's extras.
              all =
                if entry == %{}, do: Map.delete(all, m["id"]), else: Map.put(all, m["id"], entry)

              %{o | print: put_extras(print, all)}
          end
        end)

      {:ok, %{scene | objects: objects}, %{placed | "extras" => Enum.sort(Map.keys(extras))}}
    end
  end

  defp extras(_scene, m, _extras, _placed),
    do: {:error, ~s(#{m["id"]}'s extras must be {"object id": entry})}

  ## Revert

  @doc """
  Takes the change of the run that made `id` back out (4.6): the object gets
  its source's `source` and `derived` back, the source goes, and so do the
  pieces, hardware and joints the run added and the source's keys in hardware
  `holes`. What was pinned to the source, such as the volumes it carved,
  moves back to the object; the volumes on the pieces go with them.
  `previous` is that run's `placed`.

  `id` may be anything the run added, which takes the whole run out (`target/3`).
  The object gets back each field `previous["restore"]` lists while it still has
  the value the run gave it, so a later edit stays, and keeps its cut role unless
  this run gave it one. A later run on the object or on anything this run added
  refuses the revert, and so does a joint the run didn't add that names something
  it added.
  """
  @spec revert(Project.t(), String.t(), placed() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def revert(project, id, previous) do
    Scene.change(project, fn scene ->
      with {:ok, id} <- target(scene, id, previous),
           %Object{derived: %{"from" => from}} = o <- Scene.get(scene, id),
           %Object{} = src <- Scene.get(scene, from),
           :ok <- unchanged_since(scene, o, previous),
           scene = if(previous, do: unplace(scene, previous), else: scene),
           :ok <- kept_joints(scene, previous) do
        o = Scene.get(scene, o.id)
        restored = %{o | source: src.source, derived: derived_back(src, o, previous)}
        restored = restore(restored, previous)

        objects =
          for x <- scene.objects, x.id != from do
            x = if x.id == id, do: restored, else: x
            # The source's children, such as the volumes it carved, move to the object.
            x = if x.parent == from, do: %{x | parent: id}, else: x
            %{x | holes: x.holes && Map.delete(x.holes, from)}
          end

        {:ok, sweep(%{scene | objects: objects}), from}
      else
        nil -> {:error, "there is no object #{id}"}
        %Object{} -> {:error, "#{id} wasn't made by a plugin, so there is nothing to revert"}
        {:error, _} = error -> error
      end
    end)
  end

  @doc """
  The object a revert of `id` acts on: `id` itself, or for something the run added,
  the object the run derived, while that still holds the run.
  """
  @spec target(Scene.t(), String.t(), placed() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def target(scene, id, previous) do
    object = previous && previous["object"]

    with true <- is_binary(object) and id in List.wrap(previous["added"]),
         %Object{derived: %{"run" => run}} <- Scene.get(scene, id) do
      case Scene.get(scene, object) do
        %Object{derived: %{"run" => ^run}} -> {:ok, object}
        %Object{} = o -> {:error, changed(o)}
        nil -> {:error, "there is no object #{object}"}
      end
    else
      _ -> {:ok, id}
    end
  end

  # A later run on something this run added would lose its change, or be left
  # hanging on what this takes out.
  defp unchanged_since(_scene, _o, nil), do: :ok

  defp unchanged_since(scene, %Object{derived: %{"run" => run}}, previous) do
    later =
      Enum.find_value(List.wrap(previous["added"]), fn id ->
        case Scene.get(scene, id) do
          %Object{derived: %{"run" => other}} = o when other != run -> o
          _ -> nil
        end
      end)

    if later, do: {:error, changed(later)}, else: :ok
  end

  defp unchanged_since(_scene, _o, _previous), do: :ok

  defp changed(%Object{id: id, derived: derived}) do
    by =
      if is_map(derived) and is_binary(derived["plugin"]),
        do: " by #{derived["plugin"]}",
        else: ""

    "#{id} was changed#{by} after this run; take that back out first"
  end

  # A cut piece stays one through a revert, except for the role the reverted run gave
  # it: a cut records the role its input had before.
  defp derived_back(src, o, previous) do
    role =
      if is_map(previous) and is_map_key(previous, "cut_role"),
        do: previous["cut_role"],
        else: (o.derived || %{})["cut_role"]

    if is_map(src.derived) and is_binary(role),
      do: Map.put(src.derived, "cut_role", role),
      else: src.derived
  end

  # What unplacing left that still names something it took out: a joint someone added
  # since, which its own joints and repoints don't cover.
  defp kept_joints(_scene, nil), do: :ok

  defp kept_joints(scene, previous) do
    gone = MapSet.new(List.wrap(previous["added"]) ++ List.wrap(previous["hardware"]))

    case for(
           j <- scene.joints,
           MapSet.member?(gone, j["a"]) or MapSet.member?(gone, j["b"]),
           do: j["id"]
         ) do
      [] ->
        :ok

      ids ->
        {:error,
         "#{Enum.join(ids, ", ")} joins something this would take out; remove " <>
           if(length(ids) == 1, do: "that joint first", else: "those joints first")}
    end
  end

  @restorable %{"name" => :name, "color" => :color, "print" => :print}

  defp restore(o, %{"restore" => %{} = fields}) do
    Enum.reduce(fields, o, fn {field, change}, o ->
      with {:ok, key} <- Map.fetch(@restorable, field),
           %{"from" => from, "to" => to} <- change,
           true <- Map.get(o, key) == from do
        Map.put(o, key, to)
      else
        _ -> o
      end
    end)
  end

  defp restore(o, _previous), do: o

  ## Helpers

  # A volume whose part a change took out goes with it. Only the end of the
  # change can tell: a rerun takes a piece out and puts it back under its id.
  defp sweep(%Scene{objects: objects} = scene) do
    ids = MapSet.new(objects, & &1.id)

    %{
      scene
      | objects: Enum.reject(objects, &(&1.role == "volume" and &1.parent not in ids))
    }
  end

  # Generated roots keep their layout and sit 20 mm to the +X side of every
  # printed part, on z = 0.
  defp shift(scene, outs, roots, ctx) do
    parts = for o <- scene.objects, o.role == "part", do: o.id
    boxes = world_boxes(ctx.project, scene, parts)

    case boxes do
      [] ->
        [0, 0, 0]

      _ ->
        max_x = boxes |> Enum.map(fn {_lo, [x, _, _]} -> x end) |> Enum.max()

        min_x =
          for(
            out <- outs,
            out["file"] in roots,
            [x | _] <- [get_in(ctx, [:numbers, out["file"], "bbox", "min"]) || [0]],
            do: x + hd(get_in(out, ["transform", "translate"]) || [0])
          )
          |> Enum.min(fn -> 0 end)

        [Float.round(max_x + @gap - min_x, 3), 0, 0]
    end
  end

  defp shifted(%{} = transform, shift) do
    at = transform["translate"] || [0, 0, 0]
    Map.put(transform, "translate", Enum.zip_with(at, shift, &round3(&1 + &2)))
  end

  defp round3(n) when is_float(n), do: Float.round(n, 3)
  defp round3(n), do: n

  defp world_boxes(project, scene, ids) do
    manifest = Clay.Assembly.manifest(project) || %{}

    for %{"id" => id, "matrix" => m, "bbox" => %{"min" => lo, "max" => hi}} <-
          manifest["objects"] || [],
        id in ids,
        Scene.get(scene, id) do
      corners =
        for x <- [Enum.at(lo, 0), Enum.at(hi, 0)],
            y <- [Enum.at(lo, 1), Enum.at(hi, 1)],
            z <- [Enum.at(lo, 2), Enum.at(hi, 2)],
            do: Clay.Scene.Math.transform_point(m, [x, y, z])

      {Enum.map(0..2, fn a -> corners |> Enum.map(&Enum.at(&1, a)) |> Enum.min() end),
       Enum.map(0..2, fn a -> corners |> Enum.map(&Enum.at(&1, a)) |> Enum.max() end)}
    end
  end

  defp new_object(scene, _m, out, _ctx, attrs) do
    role = attrs["role"]

    color =
      cond do
        out["color"] -> out["color"]
        role == "part" -> next_part_color(scene)
        true -> nil
      end

    print =
      if role == "part",
        do:
          (attrs["print"] || %{})
          |> Map.merge(Map.take(out["print"] || %{}, ~w(rotate plate material test)))
          |> merge_extras(out["extras"])
          |> compact(),
        else: nil

    Object.from_map(
      attrs
      |> Map.put("color", color)
      |> Map.put("print", print)
      |> Map.put("parent", out["parent"] || attrs["parent"])
      |> Map.put("anchor", out["anchor"])
      |> Map.put_new("source", nil)
    )
  end

  defp change_object(o, out) do
    o
    |> then(&if(out["label"], do: %{&1 | name: out["label"]}, else: &1))
    |> then(&if(out["color"], do: %{&1 | color: out["color"]}, else: &1))
    |> then(fn o ->
      case out["print"] do
        %{} = p when o.role == "part" ->
          %{
            o
            | print:
                compact(Map.merge(o.print || %{}, Map.take(p, ~w(rotate plate material test))))
          }

        _ ->
          o
      end
    end)
    |> then(fn o ->
      if o.role == "part" and is_map(out["extras"]),
        do: %{o | print: merge_extras(o.print || %{}, out["extras"])},
        else: o
    end)
  end

  ## Output extras (3.4)

  # A print_extras entry adds its paint and filaments to the part's own and
  # sets its settings over them, so emboss's colour doesn't wipe the part's
  # fuzzy skin; any other plugin's entry replaces that plugin's.
  @doc "`print` with an output's `extras` merged into `print.extras` (docs/PLUGINS.md 3.4)."
  @spec merge_extras(map(), map() | nil) :: map()
  def merge_extras(print, extras) when is_map(extras) and map_size(extras) > 0 do
    all =
      Enum.reduce(extras, print["extras"] || %{}, fn {plugin, entry}, all ->
        case merge_entry(plugin, all[plugin], entry) do
          nil -> Map.delete(all, plugin)
          merged -> Map.put(all, plugin, merged)
        end
      end)

    put_extras(print, all)
  end

  def merge_extras(print, _extras), do: print

  defp merge_entry("print_extras", old, %{"replace_paint" => true} = new) do
    old = if is_map(old), do: old, else: %{}
    clean_new = Map.delete(new, "replace_paint")

    base =
      old
      |> Map.drop(~w(paint filaments view mesh_sha256 triangles))
      |> Map.merge(Map.drop(clean_new, ~w(settings paint filaments view)))

    merged =
      base
      |> Map.merge(
        non_empty(%{
          "settings" => Map.merge(old["settings"] || %{}, clean_new["settings"] || %{}),
          "paint" => clean_new["paint"] || [],
          "filaments" => clean_new["filaments"] || [],
          "view" => clean_new["view"] || %{}
        })
      )

    if Map.drop(merged, ~w(mesh_sha256 triangles)) == %{}, do: nil, else: merged
  end

  defp merge_entry("print_extras", %{} = old, %{} = new) do
    old
    |> Map.merge(Map.drop(new, ~w(settings paint filaments)))
    |> Map.merge(
      non_empty(%{
        "settings" => Map.merge(old["settings"] || %{}, new["settings"] || %{}),
        "paint" => (old["paint"] || []) ++ (new["paint"] || []),
        "filaments" => Enum.uniq((old["filaments"] || []) ++ (new["filaments"] || []))
      })
    )
  end

  defp merge_entry(_plugin, _old, entry), do: entry

  # Takes back out what a run's outputs merged (a rerun or a revert).
  defp unmerge_extras(%Object{} = o, %{} = added) when map_size(added) > 0 do
    print = o.print || %{}
    all = print["extras"] || %{}

    all =
      Enum.reduce(added, all, fn {plugin, entry}, all ->
        case unmerge_entry(plugin, all[plugin], entry) do
          nil -> Map.delete(all, plugin)
          left -> Map.put(all, plugin, left)
        end
      end)

    %{o | print: compact(put_extras(print, all))}
  end

  defp unmerge_extras(o, _added), do: o

  defp unmerge_entry("print_extras", _now, %{"replace_paint" => true} = added) do
    Map.get(added, "_replaced_print_extras")
  end

  defp unmerge_entry("print_extras", %{} = now, %{} = added) do
    paint = (now["paint"] || []) -- (added["paint"] || [])
    used = MapSet.new(paint, &{&1["color"], &1["material"]})

    filaments =
      Enum.reject(now["filaments"] || [], fn f ->
        f in (added["filaments"] || []) and not MapSet.member?(used, {f["color"], f["material"]})
      end)

    settings =
      Map.reject(now["settings"] || %{}, fn {k, v} -> (added["settings"] || %{})[k] == v end)

    left =
      now
      |> Map.drop(~w(settings paint filaments))
      |> Map.merge(
        non_empty(%{"settings" => settings, "paint" => paint, "filaments" => filaments})
      )

    if Map.drop(left, ~w(mesh_sha256 triangles)) == %{}, do: nil, else: left
  end

  defp unmerge_entry(_plugin, now, added) when now == added, do: nil
  defp unmerge_entry(_plugin, now, _added), do: now

  defp merged(%Object{id: id} = o, %{"extras" => %{} = extras}) when map_size(extras) > 0 do
    recorded =
      case extras do
        %{"print_extras" => %{"replace_paint" => true} = pe} ->
          old_pe = get_in(o.print || %{}, ["extras", "print_extras"])
          Map.put(extras, "print_extras", Map.put(pe, "_replaced_print_extras", old_pe))

        _ ->
          extras
      end

    %{id => recorded}
  end

  defp merged(%Object{}, _out), do: %{}
  defp merged(id, %{"extras" => %{} = extras}) when map_size(extras) > 0, do: %{id => extras}
  defp merged(_id, _out), do: %{}

  defp put_extras(print, all) when map_size(all) == 0, do: Map.delete(print, "extras")
  defp put_extras(print, all), do: Map.put(print, "extras", all)

  defp non_empty(map), do: Map.reject(map, fn {_k, v} -> v in [[], %{}] end)

  defp generated_source(_project, %{"type" => "mesh", "file" => file}, _id, run),
    do: {:ok, mesh_source(run, file), nil}

  defp generated_source(project, %{"type" => "scad", "file" => file} = out, id, run) do
    name = free_file(project, id)

    with {:ok, from} <-
           Projects.safe_path(project, Path.join([Runs.dir(project, run), "out", file])),
         {:ok, to} <- Projects.safe_path(project, name),
         :ok <- File.cp(from, to) do
      {:ok, %{"type" => "scad", "file" => name, "defines" => out["defines"] || %{}}, name}
    else
      :error -> {:error, "#{name} must stay inside the project without symlinks"}
      {:error, reason} -> {:error, "couldn't copy #{file}: #{:file.format_error(reason)}"}
    end
  end

  defp free_file(project, id) do
    Stream.iterate(1, &(&1 + 1))
    |> Enum.find_value(fn
      1 -> if not File.exists?(Path.join(project.dir, "#{id}.scad")), do: "#{id}.scad"
      n -> if not File.exists?(Path.join(project.dir, "#{id}_#{n}.scad")), do: "#{id}_#{n}.scad"
    end)
  end

  defp default_id(m, out) do
    base =
      out["file"] |> Path.rootname() |> String.downcase() |> String.replace(~r/[^a-z0-9_]+/, "_")

    if base =~ ~r/\A[a-z0-9_]+\z/, do: base, else: m["id"]
  end

  @doc "The mesh source of output `file` of run `run`."
  @spec mesh_source(String.t(), String.t()) :: map()
  def mesh_source(run, file), do: %{"type" => "mesh", "file" => "#{Runs.rel(run)}/out/#{file}"}

  defp replace(scene, %Object{id: id} = obj),
    do: %{scene | objects: Enum.map(scene.objects, &if(&1.id == id, do: obj, else: &1))}

  @doc "The first part colour no part in `scene` has yet."
  @spec next_part_color(Scene.t()) :: String.t()
  def next_part_color(scene) do
    used = for o <- scene.objects, o.role == "part", do: String.downcase(o.color || "")
    palette = Object.part_colors()
    Enum.find(palette, hd(palette), &(&1 not in used))
  end

  @doc "`base`, or `base_2`, `base_3`, ... the first id the scene doesn't have."
  def unique(scene, base, src \\ nil) do
    taken = MapSet.new(scene.objects, & &1.id)

    if src do
      Stream.iterate(1, &(&1 + 1))
      |> Enum.find_value(fn
        1 -> if not MapSet.member?(taken, src), do: src
        n -> if not MapSet.member?(taken, "#{src}#{n}"), do: "#{src}#{n}"
      end)
    else
      unique_in(taken, base)
    end
  end

  @doc "`base`, sanitized, or `base_2`, `base_3`, ... the first id not in `taken`."
  @spec unique_in(MapSet.t(), String.t()) :: String.t()
  def unique_in(taken, base) do
    base = String.downcase(base) |> String.replace(~r/[^a-z0-9_]+/, "_")

    Stream.iterate(1, &(&1 + 1))
    |> Enum.find_value(fn
      1 -> if not MapSet.member?(taken, base), do: base
      n -> if not MapSet.member?(taken, "#{base}_#{n}"), do: "#{base}_#{n}"
    end)
  end

  defp compact(map) do
    case Map.reject(map, fn {_k, v} -> is_nil(v) end) do
      empty when map_size(empty) == 0 -> nil
      map -> map
    end
  end
end
