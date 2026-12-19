defmodule Clay.Eval.RoundScenario do
  @moduledoc false

  alias Clay.{History, Projects}
  alias Clay.Eval.Scenario
  alias Clay.Plugins.Runs

  def save(round, name) when is_map(round) and is_binary(name) do
    round =
      case round do
        %Clay.Proposals.Round{} -> Clay.Proposals.round(Projects.get!(round.project_id), round.id)
        legacy -> legacy
      end

    cond do
      not Regex.match?(~r/\A[a-z0-9_]{1,80}\z/, name) ->
        {:error, "Use 1 to 80 lowercase letters, numbers or underscores for the eval name."}

      Clay.Hosted.enabled?() ->
        {:error, "Saving a comparison as an eval is available on Clay Local."}

      not is_binary(Map.get(round, :request)) or String.trim(round.request) == "" ->
        {:error, "The comparison has no request to replay."}

      not is_list(Map.get(round, :proposals)) ->
        {:error, "Load the comparison's proposals before saving it as an eval."}

      true ->
        export(round, name)
    end
  rescue
    e ->
      {:error, "Could not save the eval: #{Exception.message(e)}"}
  end

  def save(_round, _name), do: {:error, "Choose a comparison and a valid eval name."}

  defp export(round, name) do
    root = Application.get_env(:clay, :eval_scenarios_dir, Path.expand("~/.clay/evals"))
    directory = Path.join(root, name)
    json_path = Path.join(root, "#{name}.json")

    with {:ok, id} <- Ecto.UUID.cast(Map.get(round, :project_id)),
         {:ok, project} <- Projects.get(id),
         {:ok, files} <- starting_files(project, round),
         :ok <- File.mkdir_p(root),
         :ok <- File.mkdir(directory) do
      try do
        scene =
          if files[".clay/scene.json"],
            do: files[".clay/scene.json"] |> File.read!() |> Jason.decode!()

        setup_files = project |> plugin_files(scene) |> Map.merge(files) |> copy_files(directory)
        attachments = copy_images(project, Map.get(round, :images, []), directory)

        document = %{
          "name" => name,
          "title" => "Compare: #{String.slice(round.request, 0, 80)}",
          "turns" => [round.request],
          "setup" => %{"files" => setup_files, "scene" => scene, "attach" => attachments},
          "answers" => [%{"when" => "*", "reply" => "first"}],
          "expect" => %{
            "parts" => %{"min" => 1},
            "watertight" => true,
            "thin_walls" => true,
            "printable" => %{"max_islands" => 0, "try_rotations" => true},
            "fit" => "ok",
            "tweak_through_draft" => true
          },
          "metadata" => metadata(round)
        }

        File.write!(json_path, Jason.encode!(document, pretty: true), [:exclusive])

        case Scenario.load(json_path, root) do
          {:ok, scenario} ->
            {:ok, scenario}

          {:error, why} ->
            File.rm(json_path)
            File.rm_rf(directory)
            {:error, why}
        end
      rescue
        e ->
          File.rm_rf(directory)
          {:error, "Could not save the eval: #{Exception.message(e)}"}
      end
    else
      :error ->
        {:error, "The comparison has no valid parent project."}

      {:error, :eexist} ->
        {:error, "An eval named #{name} already exists. Choose another name."}

      {:error, reason} when is_atom(reason) ->
        {:error, "Could not save the eval: #{:file.format_error(reason)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp starting_files(project, round) do
    case Map.get(round, :baseline) do
      %{"revision" => n} when is_integer(n) and n > 0 -> History.files(project, n)
      %{"revision" => nil, "files" => files} when map_size(files) == 0 -> {:ok, %{}}
      _ -> {:error, "The comparison has no saved starting revision."}
    end
  end

  defp plugin_files(_project, nil), do: %{}

  defp plugin_files(project, %{"objects" => objects}) do
    objects
    |> Enum.flat_map(fn object ->
      mesh_run =
        case object do
          %{"source" => %{"type" => "mesh", "file" => ".clay/plugins/runs/" <> rest}} ->
            rest |> String.split("/", parts: 2) |> hd()

          _ ->
            nil
        end

      [get_in(object, ["derived", "run"]), mesh_run]
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.flat_map(fn id ->
      unless is_binary(id) and Regex.run(Runs.id_pattern(), id) == [id],
        do: raise(ArgumentError, "The saved scene names an invalid plugin run.")

      plugin_tree(project, Runs.rel(id))
    end)
    |> Map.new()
  end

  defp plugin_tree(project, relative) do
    with {:ok, file} <- Projects.safe_path(project, relative),
         {:ok, stat} <- File.lstat(file) do
      case stat.type do
        :regular ->
          [{relative, file}]

        :directory ->
          file |> File.ls!() |> Enum.flat_map(&plugin_tree(project, Path.join(relative, &1)))
      end
    else
      _ -> raise ArgumentError, "Plugin run input #{relative} is missing or unsafe to copy."
    end
  end

  defp copy_files(files, directory) do
    for {relative, source} <- files, relative != ".clay/scene.json", into: %{} do
      target = Path.join([directory, "files", relative])
      File.mkdir_p!(Path.dirname(target))
      File.cp!(source, target)
      {relative, target}
    end
  end

  defp copy_images(project, images, directory) do
    for {image, i} <- Enum.with_index(images, 1) do
      {:ok, source} = Projects.safe_path(project, image)
      target = Path.join([directory, "images", "#{i}_#{Path.basename(source)}"])
      File.mkdir_p!(Path.dirname(target))
      File.cp!(source, target)
      target
    end
  end

  defp metadata(round) do
    lineup = Enum.map(round.proposals, &choice/1)

    picked =
      Enum.find(round.proposals, &(Map.get(&1, :id) == Map.get(round, :picked_proposal_id)))

    %{
      "round_id" => Map.get(round, :id),
      "lineup" => lineup,
      "picked" => if(picked, do: choice(picked)),
      "verdict" => Clay.Proposals.MixedPick.saved_verdict(round)
    }
  end

  defp choice(proposal) do
    fields = Map.new(~w(backend model effort)a, &{Atom.to_string(&1), Map.get(proposal, &1)})

    entry =
      ~w(backend model effort)
      |> Enum.map(&fields[&1])
      |> Enum.reject(&is_nil/1)
      |> Enum.join(":")

    Map.put(fields, "entry", entry)
  end
end
