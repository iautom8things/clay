defmodule Clay.Proposals.MixedPick do
  @moduledoc false
  alias Clay.{Assembly, History, Project, Projects, Scene}
  alias Clay.Proposals.{MixedPlan, Outcome}
  alias Clay.Scene.{Joint, Object}
  alias Clay.Workpad.Drafts.Copy

  def preview(main, round, choices, opts \\ []) do
    with {:ok, effective} <- effective_round(main, round),
         do: MixedPlan.build(main, effective, choices, opts)
  end

  @doc """
  Per contender id, the changed parts Main also changed since the baseline
  `preview/4` plans against. The plan refuses them unless the person chose to
  replace Main's version.
  """
  def collisions(main, round) do
    with {:ok, effective} <- effective_round(main, round),
         {:ok, current} <- Copy.project_hashes(main) do
      Outcome.collisions(round.proposals, effective.baseline["objects"] || %{}, current)
    else
      _ -> %{}
    end
  end

  @doc """
  The parts the plan for `choices` lands over a change Main made since the
  baseline `preview/4` plans against, as `{id, name}`. See
  `MixedPlan.collisions/3`. Empty when the plan cannot be read.
  """
  def plan_collisions(main, round, choices) do
    with {:ok, effective} <- effective_round(main, round),
         {:ok, parts} <- MixedPlan.collisions(main, effective, choices) do
      parts
    else
      _ -> []
    end
  end

  def revalidate(main, round, plan) do
    with {:ok, effective} <- effective_round(main, round),
         do: MixedPlan.revalidate(main, effective, plan)
  end

  # Only an unchanged accepted result or an explicit Undo permits replacement.
  # I1 still checks collisions against the original fork baseline after Undo.
  defp effective_round(main, round) do
    cond do
      is_nil(round.picked_at) ->
        {:ok, round}

      Clay.Proposals.pick_undone?(main, round) ->
        {:ok, round}

      true ->
        with {:ok, current} <- Copy.project_hashes(main) do
          if current == round.pick_data["after_objects"] do
            {:ok, %{round | baseline: Map.put(round.baseline, "objects", current)}}
          else
            {:error, Copy.repick_error("Main")}
          end
        end
    end
  end

  def locked(projects, fun) do
    projects = Enum.uniq_by(projects, & &1.dir) |> Enum.sort_by(& &1.dir)
    idle(projects, fn -> scenes(projects, fun) end)
  end

  defp idle([], fun), do: fun.()
  defp idle([p | rest], fun), do: Assembly.while_idle(p, fn -> idle(rest, fun) end)
  defp scenes([], fun), do: fun.()

  defp scenes([p | rest], fun),
    do: :global.trans({{Scene, p.dir}, self()}, fn -> scenes(rest, fun) end)

  def prepare(main, round, plan) do
    scratch = %{
      main
      | id: nil,
        dir: Project.path(main, "proposals/compose-" <> Ecto.UUID.generate())
    }

    File.mkdir_p!(Project.clay_dir(scratch))

    try do
      with {:ok, parts, restored_files, restored_joints} <-
             restore_omitted(main, round, plan, scratch),
           {:ok, files} <- files(main, plan, parts, restored_files),
           objects =
             for(
               {_id, part} <- Enum.sort(parts),
               do: relocate(part.object, part.directory, main.dir)
             ),
           {joints, dropped} <- joints(Scene.load(main), plan, objects, restored_joints),
           scene = %Scene{objects: objects, joints: joints},
           :ok <- Scene.validate(scene),
           :ok <- materialize(scratch, main.dir, scene, files),
           {:ok, _} <- Assembly.render(scratch, views: false, broadcast: false) do
        # Score the actual composition. Failed/unknown advice never blocks Take.
        advice =
          Clay.Proposals.Metrics.score(scratch, fn project, name, args ->
            actor = %Clay.MCP.ScratchActor{project: project}

            Clay.MCP.Tools.call(name, args, Project.key(project), actor)
            |> Jason.encode!()
            |> Jason.decode!()
            |> Clay.Eval.MCP.result()
          end)

        {:ok, composed_hashes} = Copy.project_hashes(scratch)
        advice = Map.put(advice, "objects", composed_hashes)

        {:ok,
         %{
           scene: scene,
           report: %{files: files, notices: dropped},
           provenance: provenance(plan, parts),
           advice: advice
         }}
      else
        {:error, errors} when is_map(errors) ->
          {:error, "Composed parts do not render: #{inspect(errors)}"}

        error ->
          error
      end
    after
      File.rm_rf!(scratch.dir)
    end
  end

  defp restore_omitted(main, round, plan, scratch) do
    parts =
      Map.new(plan.parts, fn {id, part} ->
        directory =
          if part.contender == :main, do: main.dir, else: plan.sources[part.contender].project.dir

        {id, Map.put(part, :directory, directory)}
      end)

    old =
      round.pick_data["parts"] ||
        Map.new(
          for {id, hash} <- round.pick_data["after_objects"] || %{},
              hash != (round.pick_data["before_objects"] || %{})[id],
              do: {id, %{"contender" => "whole"}}
        )

    omitted =
      for {id, source} <- old,
          source["contender"] != "main",
          not Map.has_key?(plan.choices, id),
          is_nil(plan.parts[id]) or plan.parts[id].contender == :main,
          do: id

    if omitted == [] or Clay.Proposals.pick_undone?(main, round) do
      {:ok, parts, %{}, []}
    else
      revision = round.pick_data["base_revision"] || round.before_revision

      with {:ok, saved} <- History.revision_files(main, revision) do
        base = %{scratch | dir: Path.join(scratch.dir, "baseline")}
        File.mkdir_p!(Project.clay_dir(base))

        for {rel, bytes} <- saved do
          {:ok, file} = Projects.safe_path(base, rel)
          File.mkdir_p!(Path.dirname(file))

          bytes =
            if Path.extname(rel) in [".scad", ".json"],
              do: String.replace(bytes, main.dir <> "/", base.dir <> "/"),
              else: bytes

          File.write!(file, bytes)
        end

        scene = Scene.load(base)
        restored = for id <- omitted, object = Scene.get(scene, id), object, do: object

        with {:ok, inputs} <- Copy.portable_inputs(base, restored),
             {:ok, hashes} <- Copy.project_hashes(base) do
          parts = Map.drop(parts, omitted)

          parts =
            Enum.reduce(restored, parts, fn object, acc ->
              {:ok, object_inputs} = Copy.portable_inputs(base, [object])

              Map.put(acc, object.id, %{
                restored: true,
                object: relocate(object, base.dir, main.dir),
                contender: :main,
                snapshot: "revision:#{revision}",
                source: relocate(object, base.dir, main.dir).source,
                hash: hashes[object.id],
                inputs:
                  Map.new(object_inputs, fn {rel, bytes} ->
                    {rel, :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)}
                  end),
                directory: main.dir
              })
            end)

          joints = Enum.filter(scene.joints, &(&1["a"] in omitted or &1["b"] in omitted))
          {:ok, parts, inputs, joints}
        end
      end
    end
  end

  defp files(main, plan, parts, restored) do
    retained =
      for {_id, p} <- parts, p.contender == :main, not Map.get(p, :restored, false), do: p.object

    with {:ok, current} <- Copy.portable_inputs(main, retained) do
      incoming = Map.new(plan.files, fn {rel, data} -> {rel, data.bytes} end)

      conflict =
        Enum.find(restored, fn {rel, bytes} ->
          (Map.has_key?(incoming, rel) and incoming[rel] != bytes) or
            (Map.has_key?(current, rel) and current[rel] != bytes)
        end)

      if conflict do
        {:error,
         "#{elem(conflict, 0)} conflicts with a restored Main part. Choose its family together."}
      else
        {:ok, Map.merge(current, restored) |> Map.merge(incoming)}
      end
    end
  end

  defp joints(main_scene, plan, objects, restored) do
    incoming =
      for {_id, source} <- Enum.sort(plan.sources),
          joint <- source.copy.joints,
          # A contender's joint belongs to the composition only when it touches one of its parts.
          Enum.any?([joint["a"], joint["b"]], fn id ->
            plan.parts[id] && plan.parts[id].contender != :main
          end),
          do: joint

    candidates = Enum.uniq(incoming ++ restored ++ main_scene.joints)
    prune_joints(candidates, objects, [])
  end

  defp prune_joints(joints, objects, notices) do
    selected = Enum.uniq_by(joints, & &1["id"])
    errors = Joint.errors(selected, objects)

    {bad, good} =
      Enum.split_with(selected, fn j ->
        Enum.any?(errors, &String.starts_with?(&1, j["id"] <> ": "))
      end)

    if bad == [] do
      {good, Enum.reverse(notices)}
    else
      # Try same-ID alternatives before dropping joints that may depend on them.
      retry = Enum.filter(bad, fn j -> Enum.any?(joints -- selected, &(&1["id"] == j["id"])) end)
      rejected = if retry == [], do: bad, else: retry

      notices =
        Enum.reduce(rejected, notices, fn j, acc ->
          label = if j in retry, do: "joint variant", else: "joint"

          [
            "Dropped #{label} #{j["id"]}: " <>
              (errors
               |> Enum.filter(&String.starts_with?(&1, j["id"] <> ": "))
               |> Enum.join("; "))
            | acc
          ]
        end)

      prune_joints(joints -- rejected, objects, notices)
    end
  end

  defp provenance(plan, parts) do
    kept =
      Map.new(parts, fn {id, part} ->
        {id,
         %{
           "contender" => to_string(part.contender),
           "snapshot" => part.snapshot,
           "source" => part.source,
           "hash" => part.hash,
           "inputs" => part.inputs
         }}
      end)

    Enum.reduce(plan.deletions, kept, fn {id, part}, acc ->
      Map.put(acc, id, %{
        "contender" => part.contender,
        "snapshot" => part.snapshot,
        "deleted" => true
      })
    end)
  end

  defp relocate(object, from, to),
    do:
      object |> Object.to_map() |> paths(from, to) |> Object.from_map() |> Object.with_defaults()

  defp paths(value, from, to) when is_binary(value) do
    if String.starts_with?(value, from <> "/"),
      do: Path.join(to, Path.relative_to(value, from)),
      else: value
  end

  defp paths(value, from, to) when is_list(value), do: Enum.map(value, &paths(&1, from, to))

  defp paths(value, from, to) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, paths(v, from, to)} end)

  defp paths(value, _from, _to), do: value

  defp materialize(scratch, origin, scene, files) do
    for {rel, bytes} <- files do
      {:ok, destination} = Projects.safe_path(scratch, rel)
      File.mkdir_p!(Path.dirname(destination))
      File.write!(destination, bytes)
    end

    Scene.save(scratch, %{
      scene
      | objects: Enum.map(scene.objects, &relocate(&1, origin, scratch.dir))
    })
  end

  def verdict(plan) do
    if plan.choices |> Map.values() |> Enum.uniq() |> length() > 1, do: "mixed", else: "partial"
  end

  def saved_verdict(%{pick_data: %{"kind" => kind} = data}) when kind in ~w(mixed partial),
    do: Map.take(data, ~w(kind choices parts plan_token notices advice))

  def saved_verdict(_round), do: nil
end
