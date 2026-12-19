defmodule Clay.Plugins.Inputs do
  @moduledoc """
  A run's inputs (docs/PLUGINS.md 2.5, 2.7): checks `plugin_run`'s `inputs`
  against the manifest's slots, then, after the render, copies each input
  into the run's `in/` (a plugin never sees a file that later changes) and
  builds what the request carries: an object's STL, box, world matrix,
  material, the hardware in its holes, the volumes its STL holds, the
  joints naming it and, for a slot that asks, the parts around it. Region
  params get their references resolved: `inside` and `near` objects become
  STLs placed in the input's frame, a selection becomes its file.
  """

  alias Clay.{Assembly, Project, Projects, Scene}
  alias Clay.Assembly.Stl
  alias Clay.Plugins.{Manifest, Runs, Schema}
  alias Clay.Scene.{Math, Object, Volume}

  @allowed_roles ~w(part fixture context reference)
  @neighbour_roles ~w(part fixture context hardware)
  @neighbour_samples 96

  @doc """
  Every problem with `inputs` (slot name => object id, ids or a path) for
  manifest `m` in `scene`, all at once.
  """
  @spec errors(map(), term(), Scene.t(), Project.t()) :: [String.t()]
  def errors(m, inputs, scene, project)

  def errors(m, nil, scene, project), do: errors(m, %{}, scene, project)

  def errors(m, %{} = inputs, scene, project) do
    slots = m["inputs"]
    names = Enum.map(slots, & &1["name"])

    unknown =
      for k <- Enum.sort(Map.keys(inputs) -- names),
          do: "inputs.#{k} isn't an input of #{m["id"]} (#{Enum.join(names, ", ")})"

    unknown ++
      Enum.flat_map(slots, fn slot ->
        value = inputs[slot["name"]]
        label = "inputs.#{slot["name"]}"

        cond do
          is_nil(value) and slot["required"] ->
            ["#{label} is required: #{slot["description"]}"]

          is_nil(value) ->
            []

          not Manifest.input_shape?(slot["type"], value) ->
            ["#{label} must be #{Manifest.input_shape(slot["type"])}"]

          true ->
            slot_errors(slot, value, label, scene, project)
        end
      end)
  end

  def errors(_m, _inputs, _scene, _project), do: [~s(inputs must be {"slot": value, ...})]

  defp slot_errors(%{"type" => "object"}, id, label, scene, _project),
    do: object_errors(id, label, scene)

  defp slot_errors(%{"type" => "objects"}, ids, label, scene, _project),
    do: Enum.flat_map(ids, &object_errors(&1, label, scene))

  defp slot_errors(slot, rel, label, _scene, project) do
    accept = slot["accept"]

    case Projects.safe_path(project, rel) do
      {:ok, abs} ->
        cond do
          not File.regular?(abs) ->
            ["#{label}: #{rel} isn't a file in this project"]

          accept && String.downcase(Path.extname(rel)) not in accept ->
            ["#{label}: #{rel} must be one of #{Enum.join(accept, ", ")}"]

          slot["type"] == "image" and is_nil(accept) and
              String.downcase(Path.extname(rel)) not in ~w(.png .jpg .jpeg) ->
            ["#{label}: #{rel} must be a PNG or JPEG image"]

          true ->
            []
        end

      :error ->
        ["#{label}: #{rel} is outside the project"]
    end
  end

  defp object_errors(id, label, scene) do
    case Scene.get(scene, id) do
      nil ->
        ["#{label}: there is no object #{id} (#{Enum.map_join(scene.objects, ", ", & &1.id)})"]

      %Object{role: "source"} ->
        owner = Scene.owner(scene, Scene.get(scene, id))
        ["#{label}: #{id} is the source of #{owner.id}: run it on #{owner.id}"]

      %Object{role: role} when role not in @allowed_roles ->
        ["#{label}: #{id} is #{role}; a plugin takes parts, fixtures, context or references"]

      _ ->
        []
    end
  end

  @doc """
  Builds the request's `inputs` after a render, copying files into the run's
  `in/`. `stl_from` maps an object id to the object whose render stands in
  for it (a rerun reads the source's render). Returns
  `{:ok, request_inputs, record}` (`record` is what `run.json` keeps) or
  `{:error, msg}`.
  """
  @spec build(Project.t(), map(), map(), Scene.t(), Scene.anchors(), String.t(), map()) ::
          {:ok, map(), map()} | {:error, String.t()}
  def build(project, m, inputs, scene, anchors, run_id, stl_from \\ %{}, opts \\ []) do
    with {:ok, in_dir} <- input_directory(project, run_id, opts) do
      m["inputs"]
      |> Enum.filter(&Map.has_key?(inputs || %{}, &1["name"]))
      |> Enum.reduce_while({:ok, %{}, %{}}, fn slot, {:ok, req, rec} ->
        case build_slot(
               project,
               slot,
               inputs[slot["name"]],
               scene,
               anchors,
               in_dir,
               stl_from,
               opts
             ) do
          {:ok, r, c} ->
            {:cont, {:ok, Map.put(req, slot["name"], r), Map.put(rec, slot["name"], c)}}

          {:error, _} = e ->
            {:halt, e}
        end
      end)
    end
  end

  defp build_slot(
         project,
         %{"type" => "object"} = slot,
         id,
         scene,
         anchors,
         in_dir,
         stl_from,
         opts
       ) do
    with {:ok, req, rec} <- object(project, id, scene, anchors, in_dir, stl_from, opts[:deadline]),
         {:ok, req} <- with_neighbours(project, slot, req, scene, anchors, in_dir, opts) do
      {:ok, req, rec}
    end
  end

  defp build_slot(
         project,
         %{"type" => "objects"},
         ids,
         scene,
         anchors,
         in_dir,
         stl_from,
         opts
       ) do
    Enum.reduce_while(ids, {:ok, [], []}, fn id, {:ok, req, rec} ->
      case object(project, id, scene, anchors, in_dir, stl_from, opts[:deadline]) do
        {:ok, r, c} -> {:cont, {:ok, req ++ [r], rec ++ [c]}}
        e -> {:halt, e}
      end
    end)
  end

  defp build_slot(project, slot, rel, _scene, _anchors, in_dir, _stl_from, opts) do
    copy = Path.join(in_dir, Path.basename(rel))

    with :ok <- copy(project, rel, copy, opts[:deadline]),
         {:ok, sha} <- input_hash(copy, opts[:deadline]) do
      req = %{"path" => copy, "sha256" => sha}

      req =
        if slot["type"] == "image" do
          {w, h} = image_size(copy)
          Map.merge(req, %{"width" => w, "height" => h})
        else
          req
        end

      {:ok, req, %{"path" => rel, "sha256" => sha, "file" => "in/#{Path.basename(rel)}"}}
    end
  end

  defp object(project, id, scene, anchors, in_dir, stl_from, deadline) do
    o = Scene.get(scene, id)
    rendered = Assembly.stl_path(project, stl_from[id] || id)
    copy = Path.join(in_dir, "#{id}.stl")

    with true <-
           File.regular?(rendered) ||
             {:error, "#{id} didn't render, so the plugin can't run on it"},
         :ok <- copy(project, rendered, copy, deadline),
         %{} = stats <- Stl.stats(copy) || {:error, "#{id} rendered to an empty mesh"},
         {:ok, sha} <- input_hash(copy, deadline) do
      world = Scene.world_matrix(scene, id, anchors, 0.0)

      req = %{
        "id" => id,
        "name" => o.name,
        "role" => o.role,
        "stl" => copy,
        "sha256" => sha,
        "triangles" => stats.triangles,
        "bbox" => %{"min" => stats.bbox.min, "max" => stats.bbox.max, "size" => stats.bbox.size},
        "matrix" => round_matrix(world),
        "source" => o.source,
        "print" => o.print || %{},
        "color" => o.color,
        "material" => (o.print || %{})["material"] || "pla",
        "hardware" => hardware(scene, anchors, o, world),
        "volumes" => volumes(scene, id, stl_from[id] || id),
        "joints" => for(j <- scene.joints, j["a"] == id or j["b"] == id, do: j)
      }

      {:ok, req, %{"id" => id, "sha256" => sha, "file" => "in/#{id}.stl", "source" => o.source}}
    end
  end

  defp with_neighbours(
         project,
         %{"neighbours" => true},
         %{"id" => id} = req,
         scene,
         anchors,
         in_dir,
         opts
       ) do
    {shown, hidden} =
      scene.objects
      |> Enum.filter(&neighbour?(scene, &1, id))
      |> Enum.split_with(&(&1.visible != false))

    hidden = Enum.map(hidden, &left_out(&1, "hidden"))

    shown
    |> Enum.reduce_while({:ok, [], []}, fn o, {:ok, entries, left} ->
      case neighbour(project, o, id, scene, anchors, in_dir, opts) do
        {:ok, entry, nil} -> {:cont, {:ok, [entry | entries], left}}
        {:ok, entry, why} -> {:cont, {:ok, [entry | entries], [left_out(o, why) | left]}}
        {:left_out, why} -> {:cont, {:ok, entries, [left_out(o, why) | left]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, entries, left} ->
        {:ok,
         Map.merge(req, %{
           "neighbours" => Enum.reverse(entries),
           "neighbours_left_out" => Enum.reverse(left) ++ hidden
         })}

      error ->
        error
    end
  end

  defp with_neighbours(_project, _slot, req, _scene, _anchors, _in_dir, _opts), do: {:ok, req}

  # One part around the object, and why it can't be fully trusted if it can't: a part whose
  # render failed keeps its last good STL, and old geometry beats none.
  defp neighbour(project, %Object{id: other}, id, scene, anchors, in_dir, opts) do
    rendered = Assembly.stl_path(project, other)
    copy = Path.join(in_dir, "neighbour-#{other}.stl")
    failed? = Map.has_key?(opts[:failed] || %{}, other)

    with true <- File.regular?(rendered) || :missing,
         :ok <- copy(project, rendered, copy, opts[:deadline]),
         %{} <- Stl.stats(copy) || :empty do
      entry = %{"id" => other, "stl" => copy, "poses" => poses_around(scene, anchors, other, id)}
      {:ok, entry, if(failed?, do: "failed")}
    else
      :missing ->
        {:left_out, if(failed?, do: "failed", else: "not rendered")}

      :empty ->
        File.rm(copy)
        {:left_out, "failed"}

      {:error, _} = error ->
        error
    end
  end

  defp left_out(%Object{id: id}, why), do: %{"id" => id, "why" => why}

  # Everything that sits beside the object in the assembly, minus what shares its geometry:
  # its sources and anything made from it. Hidden ones are told apart by the caller.
  defp neighbour?(scene, %Object{} = o, id) do
    o.id != id and o.role in @neighbour_roles and
      not Enum.any?(Scene.sources_of(scene, o.id), &(&1.id == id)) and
      not Enum.any?(Scene.sources_of(scene, id), &(&1.id == o.id))
  end

  # The poses `other` takes along the motion, sampled, in `id`'s frame.
  defp poses_around(scene, anchors, other, id) do
    for t <- Scene.sample_times(scene, [other, id], @neighbour_samples),
        to_object = Math.invert(Scene.world_matrix(scene, id, anchors, t)),
        world <- Scene.instance_matrices(scene, other, anchors, t),
        uniq: true do
      round_matrix(Math.multiply(to_object, world))
    end
  end

  # The hardware that carves holes in the object (or in one of its sources)
  # or is pinned to it, each copy's frame in the object's frame.
  defp hardware(scene, anchors, %Object{id: id}, world) do
    keys = MapSet.new([id | Enum.map(Scene.sources_of(scene, id), & &1.id)])
    to_object = Math.invert(world)

    for %Object{role: "hardware"} = hw <- scene.objects,
        feature =
          Enum.find_value(hw.holes || %{}, fn {k, f} -> if MapSet.member?(keys, k), do: f end),
        feature || hw.parent == id do
      %{
        "id" => hw.id,
        "item" => hw.source["item"],
        "length" => hw.source["length"],
        "feature" => feature,
        "copies" =>
          for(
            w <- Scene.instance_matrices(scene, hw.id, anchors, 0.0),
            do: round_matrix(Math.multiply(to_object, w))
          )
      }
    end
  end

  # The volumes cut into the STL the plugin gets (those on `stl_from` and its
  # sources) plus any zone volumes on `id` itself: geometry volumes live on the
  # source when derived, while zone volumes stay on the part.
  defp volumes(scene, id, stl_from) do
    zones_on_part =
      if stl_from == id,
        do: [],
        else: Enum.filter(Volume.on(scene, id), &Volume.zone?/1)

    vols =
      (Volume.on(scene, stl_from) ++
         Volume.on_sources(scene, stl_from) ++
         zones_on_part)
      |> Enum.uniq_by(& &1.id)

    for v <- vols,
        do: %{"id" => v.id, "name" => v.name, "kind" => v.volume["kind"]}
  end

  @doc """
  Resolves the region params of `params` (properties with `x-clay: region`)
  for the run: `inside` and `near` name scene objects, written to `in/` placed
  in the first object input's frame; `selection` names a viewer selection,
  which must have been made on that input's STL.
  """
  @spec resolve_regions(Project.t(), map(), map(), map(), Scene.t(), Scene.anchors(), String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def resolve_regions(project, m, params, req_inputs, scene, anchors, run_id, opts \\ []) do
    with {:ok, in_dir} <- input_directory(project, run_id, opts) do
      run_id = if opts[:in_dir], do: {run_id, in_dir, opts[:deadline]}, else: run_id

      target =
        Enum.find_value(m["inputs"], fn
          %{"type" => "object", "name" => n} -> req_inputs[n]
          %{"type" => "objects", "name" => n} -> List.first(req_inputs[n] || [])
          _ -> nil
        end)

      resolve = &region(project, &1, target, scene, anchors, run_id)
      walk_regions(m["params"] || %{}, params, resolve)
    end
  end

  @doc "Resolves saved regions against fresh inputs when an export-extra's mesh has changed."
  def resolve_saved_regions(project, m, params, inputs, scene, anchors, run_id, opts \\ []) do
    with {:ok, in_dir} <- input_directory(project, run_id, opts) do
      run_id = if opts[:in_dir], do: {run_id, in_dir, opts[:deadline]}, else: run_id
      schema = get_in(m, ["extras", "schema"]) || %{}

      Enum.reduce_while(m["inputs"], {:ok, inputs}, fn slot, {:ok, acc} ->
        value = acc[slot["name"]]

        result =
          case {slot["type"], value} do
            {"object", %{} = object} ->
              saved_regions(project, m, schema, params, object, scene, anchors, run_id)

            {"objects", objects} when is_list(objects) ->
              map_regions(
                objects,
                &saved_regions(project, m, schema, params, &1, scene, anchors, run_id)
              )

            _ ->
              {:ok, value}
          end

        case result do
          {:ok, resolved} -> {:cont, {:ok, Map.put(acc, slot["name"], resolved)}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp saved_regions(project, m, schema, params, object, scene, anchors, run_id) do
    entry = get_in(object, ["print", "extras", m["id"]]) || %{}

    if params["clear"] != true and entry["mesh_sha256"] not in [nil, object["sha256"]] do
      props =
        (schema["properties"] || %{})
        |> Map.filter(fn {name, _} -> params[name] in [nil, %{}, []] end)

      resolve = &region(project, &1, object, scene, anchors, run_id)

      with {:ok, entry} <- walk_regions(%{"properties" => props}, entry, resolve) do
        {:ok, put_in(object, ["print", "extras", m["id"]], entry)}
      end
    else
      {:ok, object}
    end
  end

  defp walk_regions(%{"x-clay" => "region"}, value, resolve), do: resolve.(value)

  defp walk_regions(%{"properties" => props}, %{} = value, resolve) do
    Enum.reduce_while(props, {:ok, value}, fn {name, schema}, {:ok, acc} ->
      if Map.has_key?(acc, name) do
        case walk_regions(schema, acc[name], resolve) do
          {:ok, region} -> {:cont, {:ok, Map.put(acc, name, region)}}
          {:error, _} = error -> {:halt, error}
        end
      else
        {:cont, {:ok, acc}}
      end
    end)
  end

  defp walk_regions(%{"items" => schema}, value, resolve) when is_list(value),
    do: map_regions(value, &walk_regions(schema, &1, resolve))

  defp walk_regions(_schema, value, _resolve), do: {:ok, value}

  defp map_regions(values, resolve) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case resolve.(value) do
        {:ok, resolved} -> {:cont, {:ok, [resolved | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp region(project, region, target, scene, anchors, run_id) do
    case Schema.region_errors(region, "region") do
      [] -> resolve_region(project, region, target, scene, anchors, run_id)
      errors -> {:error, Enum.join(errors, "; ")}
    end
  end

  defp resolve_region(project, region, target, scene, anchors, run_id) do
    Enum.reduce_while(~w(include exclude), {:ok, region}, fn key, {:ok, acc} ->
      if is_list(acc[key]) do
        case map_regions(acc[key], &rule(project, &1, target, scene, anchors, run_id)) do
          {:ok, rules} -> {:cont, {:ok, Map.put(acc, key, rules)}}
          error -> {:halt, error}
        end
      else
        {:cont, {:ok, acc}}
      end
    end)
  end

  defp rule(project, %{"inside" => id} = rule, target, scene, anchors, run_id)
       when is_binary(id) do
    with {:ok, stl} <- placed(project, id, target, scene, anchors, run_id),
         do: {:ok, %{rule | "inside" => %{"id" => id, "stl" => stl}}}
  end

  defp rule(project, %{"near" => id} = rule, target, scene, anchors, run_id) when is_binary(id) do
    with {:ok, stl} <- placed(project, id, target, scene, anchors, run_id),
         do: {:ok, %{rule | "near" => %{"id" => id, "stl" => stl}} |> Map.put_new("mm", 2)}
  end

  defp rule(project, %{"selection" => id} = rule, target, _scene, _anchors, run_id)
       when is_binary(id) do
    path = Project.path(project, "selections/#{id}.json")

    with {:ok, path} <- Projects.safe_path(project, path),
         {:ok, body} <- input_read(path, region_deadline(run_id)),
         {:ok, %{} = sel} <- Jason.decode(body) do
      cond do
        not is_binary(sel["stl_sha256"]) or sel["stl_sha256"] == "" ->
          {:error, "The selection #{id} has no STL hash: select it again."}

        is_nil(target) ->
          {:error, "The selection #{id} needs an object input."}

        target && sel["object"] != target["id"] ->
          {:error, "The selection #{id} was made on #{sel["object"]}, not #{target["id"]}."}

        target && sel["stl_sha256"] != target["sha256"] ->
          {:error, "The selection was made on an older #{target["id"]}: select it again."}

        true ->
          with {:ok, captured} <- selection_copy(project, run_id, id, body, path),
               do: {:ok, %{rule | "selection" => %{"id" => id, "file" => captured}}}
      end
    else
      _ -> {:error, "There is no selection #{id}: select the surface in the viewer and send it."}
    end
  end

  defp rule(_project, rule, _target, _scene, _anchors, _run_id), do: {:ok, rule}

  # Object `id`'s STL placed in the target input's frame, in `in/`.
  defp placed(_project, id, nil, _scene, _anchors, _run_id),
    do: {:error, "the region names #{id}, but the plugin has no object input to place it on"}

  defp placed(project, id, target, scene, anchors, run_id) do
    stl = Assembly.stl_path(project, id)

    cond do
      is_nil(Scene.get(scene, id)) ->
        {:error, "the region names #{id}, which isn't in the scene"}

      not File.regular?(stl) ->
        {:error, "the region names #{id}, which didn't render"}

      true ->
        in_dir = input_directory_path(project, run_id)
        copy = Path.join(in_dir, "#{id}.region.stl")
        out = Path.join(in_dir, "#{id}__in_#{target["id"]}.stl")

        m =
          Math.multiply(
            Math.invert(Scene.world_matrix(scene, target["id"], anchors, 0.0)),
            Scene.world_matrix(scene, id, anchors, 0.0)
          )

        with :ok <- copy(project, stl, copy, region_deadline(run_id)),
             {:ok, out} <- input_path(project, out),
             {:ok, merged} <- Clay.Hardware.Copies.merged(copy, [m]),
             {:ok, merged} <- input_path(project, merged),
             :ok <- File.rename(merged, out),
             {:ok, out} <- input_path(project, out),
             :ok <- retain_region(run_id, id, target["id"], out, m) do
          File.rm(copy)
          {:ok, out}
        else
          {:error, msg} when is_binary(msg) ->
            {:error, "couldn't place #{id} for the region: #{msg}"}

          {:error, reason} ->
            {:error, "couldn't place #{id} for the region: #{inspect(reason)}"}
        end
    end
  end

  defp input_directory(project, run_id, opts) do
    destination = opts[:in_dir] || input_directory_path(project, run_id)

    with {:ok, directory} <- input_path(project, destination),
         :ok <- File.mkdir_p(directory) do
      {:ok, directory}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, "couldn't create input directory: #{inspect(reason)}"}

      error ->
        error
    end
  end

  defp input_directory_path(_project, {_run_id, directory, _deadline}), do: directory
  defp input_directory_path(project, run_id), do: Path.join(Runs.dir(project, run_id), "in")

  defp selection_copy(project, {_run_id, directory, deadline}, id, body, _original) do
    with {:ok, path} <- input_path(project, Path.join(directory, "selection-#{id}.json")),
         :ok <- input_write(path, body, deadline),
         do: {:ok, path}
  end

  defp selection_copy(_project, _run_id, _id, _body, original), do: {:ok, original}

  defp region_deadline({_run_id, _directory, deadline}), do: deadline
  defp region_deadline(_run_id), do: nil

  defp retain_region({_run_id, directory, deadline}, id, target, out, matrix) do
    with {:ok, hash} <- input_hash(out, deadline),
         do:
           input_write(
             Path.join(directory, "region-#{id}__in_#{target}.json"),
             Jason.encode!(%{
               "id" => id,
               "target" => target,
               "file" => Path.basename(out),
               "matrix" => matrix,
               "sha256" => hash
             }),
             deadline
           )
  end

  defp retain_region(_run_id, _id, _target, _out, _matrix), do: :ok

  defp copy(project, from, to, deadline) do
    with {:ok, from} <- input_path(project, from),
         {:ok, to} <- input_path(project, to) do
      if deadline do
        case bounded_input(from, to, deadline, false) do
          {:ok, _hash} -> :ok
          error -> error
        end
      else
        copy(from, to)
      end
    end
  end

  defp input_budget(nil), do: :ok

  defp input_budget(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, "input capture exhausted its request deadline"}
  end

  defp input_hash(file, nil), do: {:ok, Runs.sha256(file)}
  defp input_hash(file, deadline), do: bounded_input(file, nil, deadline, false)
  defp input_read(file, nil), do: File.read(file)
  defp input_read(file, deadline), do: bounded_input(file, nil, deadline, true)

  defp bounded_input(from, to, deadline, collect) do
    with :ok <- input_budget(deadline),
         {:ok, %{type: :regular, size: size}} when size <= 1_073_741_824 <- File.stat(from),
         {:ok, input} <- :file.open(String.to_charlist(from), [:read, :binary, :raw]) do
      try do
        if to do
          with {:ok, output} <- :file.open(String.to_charlist(to), [:write, :binary, :raw]) do
            result =
              try do
                input_chunks(input, output, :crypto.hash_init(:sha256), [], 0, deadline, collect)
              after
                :file.close(output)
              end

            if match?({:error, _}, result), do: File.rm(to)
            result
          end
        else
          input_chunks(input, nil, :crypto.hash_init(:sha256), [], 0, deadline, collect)
        end
      after
        :file.close(input)
      end
    else
      {:ok, _} -> {:error, "input capture exceeds byte bounds or is not regular"}
      error -> error
    end
  end

  defp input_chunks(input, output, hash, chunks, size, deadline, collect) do
    with :ok <- input_budget(deadline) do
      case :file.read(input, 1_048_576) do
        :eof ->
          {:ok,
           if(collect,
             do: chunks |> Enum.reverse() |> IO.iodata_to_binary(),
             else: :crypto.hash_final(hash) |> Base.encode16(case: :lower)
           )}

        {:ok, bytes} when size + byte_size(bytes) <= 1_073_741_824 ->
          with :ok <- if(output, do: :file.write(output, bytes), else: :ok),
               do:
                 input_chunks(
                   input,
                   output,
                   :crypto.hash_update(hash, bytes),
                   if(collect, do: [bytes | chunks], else: chunks),
                   size + byte_size(bytes),
                   deadline,
                   collect
                 )

        {:ok, _} ->
          {:error, "input capture exceeds byte bounds"}

        error ->
          error
      end
    end
  end

  defp input_write(file, bytes, deadline) do
    with :ok <- input_budget(deadline),
         {:ok, output} <- :file.open(String.to_charlist(file), [:write, :binary, :raw]) do
      try do
        write_input_chunks(output, bytes, deadline)
      after
        :file.close(output)
      end
    end
  end

  defp write_input_chunks(_output, <<>>, deadline), do: input_budget(deadline)

  defp write_input_chunks(output, bytes, deadline) do
    count = min(byte_size(bytes), 1_048_576)
    <<chunk::binary-size(count), rest::binary>> = bytes

    with :ok <- input_budget(deadline),
         :ok <- :file.write(output, chunk),
         do: write_input_chunks(output, rest, deadline)
  end

  defp input_path(project, path) do
    case Projects.safe_path(project, path) do
      {:ok, path} ->
        {:ok, path}

      :error ->
        {:error,
         "#{Path.relative_to(path, project.dir)} must stay inside the project without symlinks"}
    end
  end

  defp copy(from, to) do
    case File.cp(from, to) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "couldn't copy #{Path.basename(from)}: #{:file.format_error(reason)}"}
    end
  end

  @doc "Width and height of a PNG or JPEG, or `{nil, nil}`."
  @spec image_size(Path.t()) :: {pos_integer() | nil, pos_integer() | nil}
  def image_size(path) do
    with :ok <- Clay.Uploads.Validation.validate_image(path) do
      read_image_size(path)
    else
      _ -> {nil, nil}
    end
  end

  defp read_image_size(path) do
    case File.read(path) do
      {:ok, <<0x89, "PNG", _::binary-12, w::32, h::32, _::binary>>} -> {w, h}
      {:ok, <<0xFF, 0xD8, rest::binary>>} -> jpeg_size(rest)
      _ -> {nil, nil}
    end
  end

  defp jpeg_size(<<0xFF, marker, _len::16, _p, h::16, w::16, _::binary>>)
       when marker in 0xC0..0xCF and marker not in [0xC4, 0xC8, 0xCC],
       do: {w, h}

  defp jpeg_size(<<0xFF, _marker, len::16, rest::binary>>) when byte_size(rest) >= len - 2 do
    <<_::binary-size(len - 2), next::binary>> = rest
    jpeg_size(next)
  end

  defp jpeg_size(<<0xFF, rest::binary>>), do: jpeg_size(rest)
  defp jpeg_size(_), do: {nil, nil}

  defp round_matrix(m), do: Enum.map(m, &(Float.round(&1 * 1.0, 6) + 0.0))
end
