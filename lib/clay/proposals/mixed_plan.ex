defmodule Clay.Proposals.MixedPlan do
  @moduledoc """
  Read-only source closure for a partial or mixed Take.

  `build/4` takes a freshly loaded round and a map of object IDs to contender IDs.
  Naming an object absent from that contender selects its baseline deletion.
  `selected` and `required` are separate: callers must show and confirm required
  additions. `parts` includes retained Main objects and immutable provenance;
  `sources` holds the actual Copy plans and `files` holds portable input bytes.
  `replace` lists the parts Main also changed since the baseline that the plan
  takes anyway, because the person chose to replace Main's version.

  The caller must reload the round and call `revalidate/3` under its commit locks.
  This module neither claims a round nor writes, renders, or starts a turn.
  """

  alias Clay.{History, Project, Scene}
  alias Clay.Proposals.{Outcome, Proposal, Round}
  alias Clay.Workpad.Drafts.Copy

  @enforce_keys [
    :round_id,
    :choices,
    :selected,
    :required,
    :parts,
    :deletions,
    :sources,
    :files,
    :main,
    :replace,
    :generation,
    :token
  ]
  defstruct @enforce_keys

  @doc """
  Plans selected parts and explicit source/family additions without changing any files.

  A part Main also changed since the baseline is refused unless `:replace`
  names it. The person names those parts when they confirm Replace Main's version.
  """
  def build(%Project{} = main, %Round{} = round, choices, opts \\ []) do
    with {:ok, %{scene: main_scene, current: current, sources: sources} = chosen} <-
           chosen_closure(main, round, choices),
         {:ok, replace} <-
           replaced_collisions(chosen, choices, Keyword.get(opts, :replace, [])),
         {:ok, files} <- compose_files(sources),
         {:ok, parts} <-
           retain_main(main, main_scene, current, chosen.parts, chosen.deletions, files),
         :ok <- parents(parts),
         :ok <- main_connections(main_scene, parts) do
      plan = %__MODULE__{
        round_id: round.id,
        choices: choices,
        selected: Enum.sort(Map.keys(choices)),
        required:
          parts
          |> Map.keys()
          |> Enum.reject(&(Map.has_key?(choices, &1) or parts[&1].contender == :main))
          |> Enum.sort(),
        parts: parts,
        deletions: chosen.deletions,
        sources: sources,
        files: files,
        main: %{
          project: Project.key(main),
          directory: main.dir,
          fingerprint: History.fingerprint(main),
          objects: current
        },
        replace: replace,
        generation: generation(round),
        token: nil
      }

      {:ok, %{plan | token: digest(plan)}}
    end
  end

  @doc """
  The parts the plan for `choices` would land over a change Main made since
  the baseline, whether chosen or brought in with a chosen part, such as a
  family member the contender left alone, each as `{id, name}`. `build/4`
  refuses each one `:replace` does not name. Checks that `build/4` runs after
  this one do not apply.
  """
  def collisions(%Project{} = main, %Round{} = round, choices) do
    with {:ok, chosen} <- chosen_closure(main, round, choices),
         do: {:ok, Enum.map(colliding(chosen), &{&1, name(chosen, &1)})}
  end

  # The chosen parts with their source closure, read from Main and the contenders.
  defp chosen_closure(main, round, choices) do
    baseline = round.baseline["objects"] || %{}

    with :ok <- admissible(main, round, choices),
         {:ok, scene} <- Scene.read(main),
         {:ok, current} <- Copy.project_hashes(main),
         {:ok, main_inputs} <- object_inputs(main, scene.objects),
         {:ok, sources} <- source_plans(main, round, choices, main_inputs),
         {:ok, parts, deletions} <- chosen_parts(sources, choices, baseline) do
      {:ok,
       %{
         scene: scene,
         baseline: baseline,
         current: current,
         sources: sources,
         parts: parts,
         deletions: deletions
       }}
    end
  end

  @doc "Rebuilds against current Main, forks and round verdict; a stale plan always refuses."
  def revalidate(%Project{} = main, %Round{} = round, %__MODULE__{} = plan) do
    cond do
      generation(round) != plan.generation ->
        {:error, "The comparison verdict changed. Preview Take again."}

      Project.key(main) != plan.main.project or main.dir != plan.main.directory or
          History.fingerprint(main) != plan.main.fingerprint ->
        {:error, "Main changed. Preview Take again."}

      true ->
        with {:ok, fresh} <- build(main, round, plan.choices, replace: plan.replace) do
          if fresh == plan,
            do: :ok,
            else: {:error, "A contender snapshot or its inputs changed. Preview Take again."}
        end
    end
  end

  defp admissible(main, round, choices) do
    # A repick passes here: `MixedPick` decides whether a recorded pick may be replaced.
    closed = Outcome.closed(round, true)

    cond do
      not File.dir?(main.dir) ->
        {:error, "The parent Main project is missing. Restore it before taking parts."}

      round.project_id != main.id ->
        {:error, "This comparison belongs to another Main."}

      closed ->
        {:error, closed}

      not is_map(choices) or map_size(choices) == 0 ->
        {:error, "Choose at least one part and its contender."}

      not Enum.all?(choices, fn {id, contender} ->
        is_binary(id) and Regex.match?(~r/\A[a-z0-9_]+\z/, id) and is_binary(contender)
      end) ->
        {:error, "Choices must map object IDs to contender IDs."}

      true ->
        :ok
    end
  end

  defp source_plans(main, round, choices, main_inputs) do
    choices
    |> Enum.group_by(fn {_id, contender} -> contender end, fn {id, _} -> id end)
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn {id, ids}, {:ok, acc} ->
      with %Proposal{} = contender <- Enum.find(round.proposals, &(&1.id == id)),
           %Project{} = project <- contender.project,
           true <- contender.project_id == project.id and project.parent_id == main.id,
           true <- contender.state in [:done, :stopped, :failed],
           true <- File.dir?(project.dir),
           {:ok, scene} <- Scene.read(project),
           :ok <- Scene.validate(scene),
           {:ok, inputs} <- object_inputs(project, scene.objects),
           {:ok, hashes} <- Copy.project_hashes(project),
           present = Enum.filter(ids, &Scene.get(scene, &1)),
           {:ok, copy} <- closure(main_inputs, project, scene, present, inputs, choices, id) do
        snapshot = digest({scene, inputs})

        source = %{
          project: project,
          snapshot: snapshot,
          copy: copy,
          inputs: inputs,
          hashes: hashes
        }

        {:cont, {:ok, Map.put(acc, id, source)}}
      else
        {:error, reason} ->
          {:halt, {:error, reason}}

        _ ->
          {:halt,
           {:error, "Contender #{id} is missing, expired, busy or belongs to another Main."}}
      end
    end)
  end

  defp object_inputs(project, objects) do
    Enum.reduce_while(objects, {:ok, %{}}, fn object, {:ok, acc} ->
      case Copy.portable_inputs(project, [object]) do
        {:ok, files} -> {:cont, {:ok, Map.put(acc, object.id, files)}}
        error -> {:halt, error}
      end
    end)
  end

  defp closure(main_inputs, project, scene, ids, inputs, choices, contender, accumulated \\ [])

  defp closure(_main_inputs, project, scene, [], _inputs, _choices, _contender, _accumulated),
    do:
      {:ok,
       %{
         src: project,
         scene: scene,
         ids: [],
         objects: [],
         files: %{},
         used: [],
         joints: [],
         context: false
       }}

  defp closure(main_inputs, project, scene, ids, inputs, choices, contender, accumulated) do
    with {:ok, copy} <- Copy.plan(project, Enum.sort(ids), []),
         :ok <- family_choices(copy, choices, contender),
         {:ok, connected} <-
           connected_ids(
             scene,
             Enum.uniq(accumulated ++ Enum.map(copy.objects, & &1.id)),
             choices,
             contender
           ) do
      files = inputs |> Map.take(connected) |> Map.values() |> Enum.reduce(%{}, &Map.merge/2)

      primary =
        for object <- scene.objects,
            object.id in connected,
            file = primary(object, project),
            file,
            do: file

      more =
        for object <- scene.objects,
            not Map.has_key?(choices, object.id),
            primary(object, project) in primary or
              (is_map(object.derived) and object.derived["from"] in connected) or
              changed_input?(main_inputs[object.id] || %{}, files),
            do: object.id

      expanded = Enum.sort(Enum.uniq(connected ++ more))

      cond do
        expanded == Enum.sort(Enum.map(copy.objects, & &1.id)) ->
          {:ok, copy}

        expanded == accumulated ->
          unresolved = expanded -- Enum.map(copy.objects, & &1.id)

          {:error,
           "Source closure cannot advance for #{Enum.join(unresolved, ", ")} in contender #{contender}. Choose its output part too or Rename the shared file in one contender."}

        true ->
          seeds = Enum.reject(expanded, &(Scene.get(scene, &1).role == "source"))
          closure(main_inputs, project, scene, seeds, inputs, choices, contender, expanded)
      end
    end
  end

  defp family_choices(copy, choices, contender) do
    case Enum.find(copy.objects, &(Map.has_key?(choices, &1.id) and choices[&1.id] != contender)) do
      nil ->
        :ok

      object ->
        {:error,
         "#{object.id} is required by #{Enum.join(copy.ids, ", ")}'s family in contender #{contender}. Choose the family together."}
    end
  end

  defp connected_ids(scene, ids, choices, contender) do
    expanded =
      for object <- scene.objects,
          is_map(object.cut_connection),
          family = [object.id | Enum.map(object.cut_connection["hosts"], & &1["id"])],
          Enum.any?(family, &(&1 in ids)),
          reduce: ids do
        acc -> Enum.uniq(acc ++ family)
      end

    case Enum.find(expanded, &(Map.has_key?(choices, &1) and choices[&1] != contender)) do
      nil ->
        if Enum.sort(expanded) == Enum.sort(ids),
          do: {:ok, expanded},
          else: connected_ids(scene, expanded, choices, contender)

      id ->
        {:error,
         "Connected cut family #{Enum.join(expanded, ", ")} cannot separate #{id} from contender #{contender}. Choose the connected family together."}
    end
  end

  defp primary(object, project) do
    if object.source["type"] in ~w(scad mesh),
      do: Path.relative_to(Path.expand(object.source["file"], project.dir), project.dir)
  end

  defp changed_input?(main_inputs, files) do
    Enum.any?(main_inputs, fn {rel, bytes} ->
      Map.has_key?(files, rel) and files[rel] != bytes
    end)
  end

  defp chosen_parts(sources, choices, baseline) do
    Enum.reduce_while(Enum.sort(sources), {:ok, %{}, %{}}, fn {id, source},
                                                              {:ok, parts, deletions} ->
      objects = Map.new(source.copy.objects, &{&1.id, provenance(id, source, &1)})

      removed =
        for {object, ^id} <- choices, is_nil(Scene.get(source.copy.scene, object)), do: object

      conflict =
        Enum.find(Map.keys(objects), &(Map.has_key?(parts, &1) or Map.has_key?(deletions, &1)))

      missing = Enum.find(removed, &(not Map.has_key?(baseline, &1) or Map.has_key?(parts, &1)))

      cond do
        conflict ->
          {:halt,
           {:error,
            "#{conflict} is required from different contenders. Choose its family together or Rename in one contender."}}

        missing ->
          {:halt,
           {:error, "#{missing} is missing or its deletion conflicts with a required object."}}

        true ->
          removed = Map.new(removed, &{&1, %{contender: id, snapshot: source.snapshot}})
          {:cont, {:ok, Map.merge(parts, objects), Map.merge(deletions, removed)}}
      end
    end)
  end

  defp provenance(contender, source, object) do
    %{
      contender: contender,
      snapshot: source.snapshot,
      object: object,
      source: object.source,
      hash: source.hashes[object.id],
      inputs: Map.new(source.inputs[object.id], fn {rel, bytes} -> {rel, byte_hash(bytes)} end)
    }
  end

  # A part collides when Main changed it since the baseline and the plan would
  # land a different version, whether the person chose it or a chosen part
  # brings it in. Only the ones the person chose to replace pass.
  defp replaced_collisions(chosen, choices, replace) do
    collisions = colliding(chosen)

    case collisions -- replace do
      [] -> {:ok, collisions}
      [id | _] -> {:error, changed_in_main(name(chosen, id), Map.has_key?(choices, id))}
    end
  end

  defp colliding(%{baseline: baseline, current: current, sources: sources} = chosen) do
    Enum.filter(Enum.sort(Map.keys(chosen.parts) ++ Map.keys(chosen.deletions)), fn id ->
      incoming = if chosen.parts[id], do: sources[chosen.parts[id].contender].hashes[id]
      current[id] != baseline[id] and current[id] != incoming
    end)
  end

  # Main's name for the part, else its contender's.
  defp name(chosen, id),
    do:
      Outcome.part_name(id, [
        chosen.scene | Enum.map(Map.values(chosen.sources), & &1.copy.scene)
      ])

  defp changed_in_main(name, true),
    do:
      Outcome.collision([name]) <>
        ". Keep Main's version, or choose Replace Main's version to take it."

  defp changed_in_main(name, false),
    do:
      Outcome.collision([name]) <>
        ", and the parts you chose need their contender's version of it. Choose Replace Main's version to take it, or keep Main's version of those parts."

  defp compose_files(sources) do
    Enum.reduce_while(Enum.sort(sources), {:ok, %{}}, fn {contender, source}, {:ok, files} ->
      Enum.reduce_while(source.copy.objects, {:ok, files}, fn object, {:ok, files} ->
        Enum.reduce_while(Enum.sort(source.inputs[object.id]), {:ok, files}, fn {rel, bytes},
                                                                                {:ok, acc} ->
          provenance = %{contender: contender, snapshot: source.snapshot, object: object.id}

          case acc[rel] do
            nil ->
              {:cont,
               {:ok,
                Map.put(acc, rel, %{bytes: bytes, sha256: byte_hash(bytes), sources: [provenance]})}}

            %{bytes: ^bytes} = entry ->
              {:cont, {:ok, Map.put(acc, rel, %{entry | sources: entry.sources ++ [provenance]})}}

            entry ->
              names = Enum.map(entry.sources ++ [provenance], &"#{&1.object} (#{&1.contender})")

              {:halt,
               {:error,
                "#{rel} has conflicting versions for #{Enum.join(names, ", ")}. Rename in one contender, then preview Take again."}}
          end
        end)
        |> continue()
      end)
      |> continue()
    end)
  end

  defp continue({:ok, _} = result), do: {:cont, result}
  defp continue(error), do: {:halt, error}

  defp retain_main(main, scene, current, parts, deletions, files) do
    remaining =
      Enum.reject(scene.objects, &(Map.has_key?(parts, &1.id) or Map.has_key?(deletions, &1.id)))

    with {:ok, inputs} <- object_inputs(main, remaining) do
      Enum.reduce_while(remaining, {:ok, parts}, fn object, {:ok, acc} ->
        conflict =
          Enum.find(inputs[object.id], fn {rel, bytes} ->
            files[rel] && files[rel].bytes != bytes
          end)

        changed_source =
          Enum.find(Scene.sources_of(scene, object.id), fn source ->
            parts[source.id] && parts[source.id].hash != current[source.id]
          end)

        cond do
          changed_source ->
            {:halt,
             {:error,
              "Source #{changed_source.id} would change retained Main part #{object.id}. Choose that part too."}}

          is_nil(conflict) ->
            source = %{snapshot: History.fingerprint(main), inputs: inputs, hashes: current}
            {:cont, {:ok, Map.put(acc, object.id, provenance(:main, source, object))}}

          true ->
            {rel, _} = conflict

            {:halt,
             {:error,
              "#{rel} would change retained Main part #{object.id}. Choose that part too or Rename in one contender."}}
        end
      end)
    end
  end

  defp parents(parts) do
    case Enum.find(parts, fn {_id, part} ->
           part.object.parent && not Map.has_key?(parts, part.object.parent)
         end) do
      nil ->
        :ok

      {id, part} ->
        {:error, "#{id} needs missing parent #{part.object.parent}. Choose its parent too."}
    end
  end

  defp main_connections(scene, parts) do
    Enum.reduce_while(scene.objects, :ok, fn object, :ok ->
      if is_map(object.cut_connection) do
        family = [object.id | Enum.map(object.cut_connection["hosts"], & &1["id"])]

        origins =
          Enum.map(family, fn id -> if parts[id], do: parts[id].contender, else: :deleted end)

        if length(Enum.uniq(origins)) == 1 do
          {:cont, :ok}
        else
          {:halt,
           {:error,
            "Connected cut family #{Enum.join(family, ", ")} cannot be separated across Main, contenders or deletions. Choose the family together."}}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp byte_hash(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp generation(round) do
    digest(
      {round.id, round.project_id, round.baseline, round.picked_at, round.picked_proposal_id,
       round.pick_state, round.pick_data, round.cancelled_at, round.swept_at,
       Enum.sort(for p <- round.proposals, do: {p.id, p.project_id, p.state})}
    )
  end

  defp digest(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode16(case: :lower)
end
