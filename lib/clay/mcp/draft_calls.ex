defmodule Clay.MCP.DraftCalls do
  @moduledoc "Targets local design calls at a draft and bounds concurrent draft renders."

  require Logger
  alias Clay.MCP.LocalActor
  alias Clay.MCP.ToolGroup
  alias Clay.Workpad.Drafts

  @design ~w(add_object update_object remove_object pin set_motion set_params new_part add_traced add_hardware joint variants print_orientation)
  @reads ~w(show_user project_status scene look check_fit printability measure bom check_assembly laser_check get_reference compare_to_reference draw_sheet post_note)
  @ignored ~w(library templates mat hardware_catalog plugins_search plugin_describe list_projects trace list_comparisons)
  @admin ~w(open_draft list_drafts copy_objects discard_draft)
  @no_slot ~w(show_user scene project_status draw_sheet post_note open_draft list_drafts discard_draft)
  @refusals %{
    "render" =>
      "A draft has no chat picture of its own. Use `look` with `draft`: it renders first, and the person sees its picture.",
    "ask_user" =>
      "A question goes to the person's screen, so leave out `draft`. To show drafts, give each option an `image`: a `Kept:` path from that draft's result.",
    "show_image" =>
      "A draft's pictures reach the person by themselves. To show one again, leave out `draft` and pass its `Kept:` path.",
    "history" =>
      "History holds the main design only. To keep a draft's state, copy the object into another draft.",
    "restore" =>
      "History holds the main design only. To keep a draft's state, copy the object into another draft.",
    "diff" =>
      "History holds the main design only. To keep a draft's state, copy the object into another draft.",
    "plugin_run" =>
      "A plugin run saves to History and posts its card in the chat, so it only runs on the main design. Copy the object there first, then run it.",
    "build_reference" =>
      "The reference is shared by the main design and every draft. Leave out `draft`.",
    "rescale_reference" =>
      "The reference is shared by the main design and every draft. Leave out `draft`.",
    "laser_materials" =>
      "A measured sheet belongs to the account and re-renders the main design. Leave out `draft`.",
    "take_proposal" => "Taking a proposal updates the main design. Leave out `draft`."
  }
  @exports ~w(export_laser export_guide reprint_connector guide edit_guide)
  @slots 3

  def design_tools, do: @design
  def read_tools, do: @reads ++ ["export_print"]
  def ignored_tools, do: @ignored
  def main_tools, do: Map.keys(@refusals) ++ @exports
  def admin_tools, do: @admin
  def area_tool?(name), do: name in @design or name in @reads or name == "export_print"

  @doc "Adds the optional draft argument to local design and read tools."
  def with_draft_arg(definition) do
    if area_tool?(definition.name) do
      put_in(definition, [:inputSchema, :properties, :draft], %{
        type: "string",
        description:
          "Optional open draft id. Pass it to work in a draft; omit it to read or edit main directly."
      })
    else
      definition
    end
  end

  @doc "Resolves draft calls; Main edits are allowed directly in owner mode."
  def target(name, args, project, actor) do
    id = args["draft"]

    cond do
      name in @admin ->
        {:ok, project, args, nil}

      id in [nil, "", "null"] and match?(%LocalActor{}, actor) and
        not Clay.Hosted.enabled?() and not Clay.Hosted.owner_mode?() and
          changes_design?(name, args) ->
        {:error,
         if(name == "remove_object" or (name == "joint" and args["remove"] == true),
           do:
             "The main design is read-only to you. Use `copy_objects` with `remove: [ids]` to remove objects or joints from main.",
           else:
             "The main design is read-only to you. Build in a draft: `open_draft`, pass `draft`, then `copy_objects` into main when it's right. To change a part already in main, name it in `open_draft`'s `objects`."
         )}

      id in [nil, "", "null"] ->
        {:ok, project, Map.delete(args, "draft"), nil}

      Clay.Hosted.enabled?() ->
        {:error, Clay.Hosted.message()}

      not draft_actor?(actor) ->
        {:error, "`draft` only works inside a turn Clay runs."}

      name in @ignored ->
        {:ok, project, Map.delete(args, "draft"), nil}

      name == "export_print" ->
        with {:ok, _} <- Drafts.get(project, id),
             do: {:ok, project, args |> Map.delete("draft") |> Map.put("source", id), nil}

      not area_tool?(name) ->
        {:error, refusal(name)}

      true ->
        draft_target(name, args, project, id)
    end
  end

  defp draft_actor?(%LocalActor{}), do: true
  defp draft_actor?(%Clay.Accounts.Scope{}), do: Clay.Hosted.owner_mode?()
  defp draft_actor?(_), do: false

  defp changes_design?("print_orientation", args),
    do: Map.has_key?(args, "rotate") or Map.has_key?(args, "auto")

  defp changes_design?(name, args), do: name in @design and not main_scene_edit?(name, args)

  defp main_scene_edit?("update_object", args),
    do: Map.keys(Map.drop(args, ~w(id project draft render))) == ["visible"]

  defp main_scene_edit?(_name, _args), do: false

  @doc "Records successful draft edits or refreshes an allowed Main change's baseline."
  def completed(name, args, project, actor, %{isError: false}) do
    if draft_actor?(actor) and not Clay.Hosted.enabled?() do
      if name == "copy_objects" and args["to"] == "main", do: Clay.Proposals.copied(project)

      cond do
        args["draft"] not in [nil, "", "null"] and changes_draft?(name, args) ->
          with {:ok, meta} <- Drafts.get(project, args["draft"]),
               do: Drafts.touch(project, meta)

        name in ~w(plugin_run restore guide edit_guide build_reference rescale_reference laser_materials) or
            (args["draft"] in [nil, "", "null"] and
               (main_scene_edit?(name, args) or
                  (Clay.Hosted.owner_mode?() and changes_design?(name, args)))) ->
          Drafts.save_main(project)

        true ->
          :ok
      end
    end

    :ok
  end

  def completed(_name, _args, _project, _actor, _result), do: :ok

  defp changes_draft?("variants", _args), do: false
  defp changes_draft?("print_orientation", args), do: changes_design?("print_orientation", args)
  defp changes_draft?(name, _args), do: name in @design

  defp draft_target(name, args, project, id) do
    with {:ok, meta} <- Drafts.get(project, id) do
      draft = Map.put(meta, :project, project)

      if name == "post_note" do
        {:ok, project, args, draft}
      else
        args = strip_paths(Map.delete(args, "draft"), project, id)

        with :ok <- Drafts.refresh_links(project, meta),
             :ok <- Drafts.bring_named(project, meta, args) do
          {:ok, Drafts.project(project, meta), args, draft}
        end
      end
    else
      {:error, _} ->
        open = Enum.map_join(Drafts.list(project), ", ", & &1["id"])
        {:error, "No open draft #{inspect(id)}. Open: #{if open == "", do: "none", else: open}."}
    end
  end

  defp refusal(name) when name in @exports,
    do:
      "Print files and guides come from the main design. Copy the object there first with `copy_objects`."

  defp refusal(name),
    do: Map.get(@refusals, name, "`#{name}` cannot run in a draft. Leave out `draft`.")

  defp strip_paths(value, project, id) when is_map(value),
    do: Map.new(value, fn {key, v} -> {key, strip_paths(v, project, id)} end)

  defp strip_paths(value, project, id) when is_list(value),
    do: Enum.map(value, &strip_paths(&1, project, id))

  defp strip_paths(value, project, id) when is_binary(value) do
    rel = ".clay/drafts/#{id}/"

    value =
      value
      |> String.replace_prefix(Path.join(project.dir, rel) <> "/", "")
      |> String.replace_prefix(rel, "")

    if Path.type(value) == :absolute do
      case Clay.Projects.relative_path(project, value) do
        {:ok, relative} -> String.replace_prefix(relative, rel, "")
        _ -> value
      end
    else
      value
    end
  end

  defp strip_paths(value, _project, _id), do: value

  @doc "Three draft renders may run. Proposals use two slots, leaving one for ordinary projects."
  def running(_name, nil, fun), do: fun.()

  def running(name, draft, fun) do
    topic = Clay.Project.key(draft.project)
    Clay.Chat.broadcast(topic, {:area, :working, draft["id"]})

    try do
      if name in @no_slot do
        fun.()
      else
        scheduled(fun, draft.project, not is_nil(draft.project.parent_id))
      end
    after
      unless name == "copy_objects",
        do: Clay.Chat.broadcast(topic, {:area, :updated, draft["id"]})
    end
  end

  @doc "Runs a render in a shared draft slot without marking agent work."
  def with_slot(fun, slots \\ @slots) do
    scheduled(fun, nil, slots == 2)
  end

  defp scheduled(fun, project, contender?) do
    case Clay.Proposals.Queue.render(project, contender?) do
      {:ok, token} ->
        try do
          fun.()
        after
          Clay.Proposals.Queue.render_done(token)
        end

      {:error, :timeout} ->
        ToolGroup.error("Clay is busy rendering other drafts, so nothing ran. Try again.")
    end
  end

  @doc "Makes draft output paths readable from the agent's real project directory."
  def framed(result, nil), do: result

  def framed(result, %{"id" => id}) do
    content =
      Enum.map(result.content, fn
        %{type: "text", text: text} = block ->
          text =
            Regex.replace(
              ~r/(?<![\w\/.-])\.clay\/(?!workpad\/|drafts\/)[^\s\]"'`<>),;]+/,
              text,
              fn path ->
                ".clay/drafts/#{id}/" <> path
              end
            )

          %{block | text: text}

        block ->
          block
      end)

    frame = "[Draft #{id}. Bare file names here are under .clay/drafts/#{id}/.]"

    case content do
      [%{type: "text", text: text} = first | rest] ->
        %{result | content: [%{first | text: frame <> "\n" <> text} | rest]}

      _ ->
        %{result | content: [%{type: "text", text: frame} | content]}
    end
  end
end
