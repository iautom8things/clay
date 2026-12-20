defmodule ClayWeb.Project.Commands do
  @moduledoc "The studio's command destinations. Commands reuse the routed page events and viewer actions."
  use ClayWeb, :html

  @viewer [
    {"point", "Point", :local},
    {"send", "Send view to Talk", :local},
    {"fit", "Fit model", :all},
    {"view", "Views and zoom", :all},
    {"section", "Section", :all},
    {"explode", "Explode", :all},
    {"measure", "Measure", :all},
    {"motion", "Motion", :all},
    {"bed", "Printer bed volume", :all},
    {"arrange", "Auto-arrange on bed", :main_edit},
    {"labels", "Labels", :all},
    {"dims", "3D dimensions", :all},
    {"wire", "Wireframe", :all},
    {"ref", "Reference visibility", :all},
    {"photo", "Reference photo", :all},
    {"full", "Full screen", :all},
    {"move", "Tools · Move", :edit},
    {"rotate", "Tools · Rotate", :edit},
    {"scale", "Tools · Scale / Morph", :edit},
    {"hide", "Tools · Hide", :edit},
    {"isolate", "Tools · Isolate", :selected},
    {"surface", "Tools · Select surface", :edit},
    {"colors", "Tools · Paint colors", :edit},
    {"split", "Tools · Curve split", :edit}
  ]

  def viewer_tools, do: Enum.map(@viewer, &elem(&1, 0))

  @doc "Resolve availability and real arguments for the current authorized page."
  def registry(context) do
    c =
      Map.merge(
        %{
          area: nil,
          selected: nil,
          objects: [],
          model_url: nil,
          guide: false,
          laser: false,
          hosted: false,
          allowance: false,
          rendering: false,
          fit_running: false
        },
        context
      )

    selected_obj = Enum.find(c.objects, &(&1.id == c.selected))
    selected? = not is_nil(selected_obj)
    main? = is_nil(c.area)
    local? = !c.hosted
    edit? = local? && main? && selected?

    part_edit? =
      edit? and Map.get(selected_obj, :role, "part") in ~w(part fixture context reference)

    mesh_edit? =
      part_edit? and
        get_in(Map.get(selected_obj, :source) || %{}, ["type"]) == "mesh"

    switch_main =
      if !main?,
        do: [
          command("switch-main", "Switch to Main to edit", {:event, "area_pick", %{area: "main"}})
        ],
        else: []

    switch_main ++
      [
        command("talk", "Talk", {:event, "tab", %{tab: "chat"}}),
        command(
          "parts",
          "Parts",
          {:event, "tab", %{tab: if(main?, do: "objects", else: "area")}}
        ),
        command("tune", "Parts · Tune", {:event, "tab", %{tab: "tune"}}),
        command(
          "media",
          "Parts · Media and references",
          {:event, "tab", %{tab: "media"}},
          main?,
          "Switch to Main to edit media"
        ),
        command("checks", "Checks", {:event, "tab", %{tab: "checks"}}),
        command(
          "print",
          "Print",
          {:event, "export_open", %{}},
          local?,
          "Print files are made on Clay Local"
        ),
        command(
          "guide",
          "Main · Assembly guide",
          from_main({:event, "tab", %{tab: "assemble"}}, main?),
          !!c.guide,
          "No assembly guide for this project"
        ),
        command(
          "history",
          "Main · History",
          from_main({:sheet, "history-sheet", "sheet", %{sheet: "history"}}, main?)
        ),
        command(
          "plugins",
          "Main · Plugins",
          from_main({:sheet, "plugins-sheet", "plugin_open", %{}}, main?),
          local? && main?,
          if(main?, do: "Plugins run on Clay Local", else: "Switch to Main to run plugins")
        ),
        command(
          "add",
          "Main · Add part, library or template",
          from_main({:sheet, "add-sheet", "sheet", %{sheet: "add"}}, main?),
          local? && main?,
          if(main?, do: "Add parts on Clay Local", else: "Switch to Main to add parts")
        ),
        command(
          "quick-add-box",
          "Add · Box (40 mm)",
          {:event, "quick_add", %{shape: "box"}},
          local? && main?,
          if(main?, do: "Available on Clay Local", else: "Switch to Main to add parts")
        ),
        command(
          "quick-add-cylinder",
          "Add · Cylinder (30 × 40 mm)",
          {:event, "quick_add", %{shape: "cylinder"}},
          local? && main?,
          if(main?, do: "Available on Clay Local", else: "Switch to Main to add parts")
        ),
        command(
          "quick-add-sphere",
          "Add · Sphere (30 mm)",
          {:event, "quick_add", %{shape: "sphere"}},
          local? && main?,
          if(main?, do: "Available on Clay Local", else: "Switch to Main to add parts")
        ),
        command(
          "undo",
          "Edit · Undo",
          {:event, "undo", %{}},
          local? && main?,
          if(main?, do: "Available on Clay Local", else: "Switch to Main to undo")
        ),
        command(
          "redo",
          "Edit · Redo",
          {:event, "redo", %{}},
          local? && main?,
          if(main?, do: "Available on Clay Local", else: "Switch to Main to redo")
        ),
        command(
          "drop-to-bed",
          "Part · Drop to bed (Z = 0)",
          {:event, "drop_to_bed", %{id: c.selected}},
          part_edit?,
          edit_reason(local?, main?, selected?)
        ),
        command(
          "center-on-bed",
          "Part · Center on bed",
          {:event, "center_on_bed", %{id: c.selected}},
          part_edit?,
          edit_reason(local?, main?, selected?)
        ),
        command(
          "fit-to-bed",
          "Part · Fit to bed",
          {:event, "fit_to_bed", %{id: c.selected}},
          part_edit?,
          edit_reason(local?, main?, selected?)
        ),
        command(
          "duplicate",
          "Part · Duplicate (⌘D)",
          {:event, "duplicate", %{id: c.selected}},
          edit?,
          edit_reason(local?, main?, selected?)
        ),
        command(
          "mirror-x",
          "Part · Mirror X",
          {:event, "mirror_object", %{id: c.selected, axis: "x"}},
          part_edit?,
          edit_reason(local?, main?, selected?)
        ),
        command(
          "mirror-y",
          "Part · Mirror Y",
          {:event, "mirror_object", %{id: c.selected, axis: "y"}},
          part_edit?,
          edit_reason(local?, main?, selected?)
        ),
        command(
          "mirror-z",
          "Part · Mirror Z",
          {:event, "mirror_object", %{id: c.selected, axis: "z"}},
          part_edit?,
          edit_reason(local?, main?, selected?)
        ),
        command(
          "flatten-bottom",
          "Part · Flatten bottom",
          {:event, "flatten_bottom", %{id: c.selected}},
          mesh_edit?,
          if(part_edit?,
            do: "Select a mesh part or scan",
            else: edit_reason(local?, main?, selected?)
          )
        ),
        command(
          "shortcuts",
          "Keyboard shortcuts (?)",
          {:popover, "shortcuts-modal"}
        ),
        command(
          "laser",
          "Laser files",
          {:sheet, "laser-sheet", "laser_open", %{}},
          local? && main? && c.laser,
          cond do
            !local? -> "Laser files export on Clay Local"
            !main? -> "Switch to Main to export laser files"
            true -> "No laser parts in this project"
          end
        ),
        command(
          "render",
          "Render again",
          {:event, "render", %{}},
          local? && main? && c.objects != [] && !c.rendering,
          cond do
            c.rendering -> "Already rendering"
            !main? -> "Switch to Main to render"
            c.objects == [] -> "No model to render yet"
            true -> "Render runs on Clay Local"
          end
        ),
        command(
          "fit-check",
          "Checks · Check fit",
          {:event, "check_fit", %{}},
          local? && main? && length(c.objects) > 1 && !c.fit_running,
          cond do
            c.fit_running -> "Fit check already running"
            !main? -> "Switch to Main to check fit"
            length(c.objects) <= 1 -> "Needs at least two parts"
            true -> "Fit check runs on Clay Local"
          end
        ),
        command(
          "texture",
          "Tools · Texture",
          {:event, "texture_open", %{id: c.selected}},
          edit?,
          edit_reason(local?, main?, selected?)
        ),
        command(
          "model",
          "Agent · Model and effort",
          {:open, "agent-settings-sheet"},
          local?
        ),
        command("new-chat", "New conversation", {:event, "reset_chat", %{}}),
        command("projects", "Projects", {:navigate, "/"}),
        command("comparisons", "Comparisons", {:navigate, "/comparisons"}, local?),
        command("calibration", "Fit calibration", {:navigate, "/fit"}, local?),
        command("usage", "Usage & plans", {:navigate, "/usage"}, c.allowance || local?),
        command("antigravity", "Antigravity setup", {:navigate, "/settings/antigravity"}, local?)
      ] ++
      Enum.map(@viewer, fn {id, label, availability} ->
        {allowed?, reason} =
          case availability do
            :local ->
              {local?, "Available on Clay Local"}

            :main_edit ->
              {local? && main?,
               if(main?, do: "Available on Clay Local", else: "Switch to Main to edit")}

            :edit ->
              {edit?, edit_reason(local?, main?, selected?)}

            :selected ->
              {main? && selected?,
               if(main?, do: "Select a part first", else: "Switch to Main to edit")}

            :all ->
              {true, nil}
          end

        command("view-#{id}", label, {:viewer, id}, allowed?, reason)
      end)
  end

  defp edit_reason(false, _main?, _selected?), do: "Available on Clay Local"
  defp edit_reason(true, false, _selected?), do: "Switch to Main to edit"
  defp edit_reason(true, true, false), do: "Select a part first"
  defp edit_reason(true, true, true), do: nil

  defp command(id, label, action, available \\ true, reason \\ "Unavailable in this view"),
    do: %{
      id: id,
      label: label,
      action: action,
      available?: available,
      reason: if(available, do: nil, else: reason)
    }

  def action({:event, event, args}), do: JS.push(event, value: args)
  def action({:from_main, action}), do: JS.concat(main(), action(action))
  def action({:sheet, id, event, args}), do: show_sheet(id) |> JS.push(event, value: args)
  def action({:open, id}), do: show_sheet(id)
  def action({:popover, id}), do: JS.dispatch("clay:popover", detail: %{id: id})
  def action({:viewer, id}), do: JS.dispatch("clay:tool", detail: %{tool: id})
  def action({:navigate, url}), do: JS.navigate(url)
  defp from_main(action, true), do: action
  defp from_main(action, false), do: {:from_main, action}
  defp main, do: JS.push("area_pick", value: %{area: "main"})

  attr :context, :map, required: true

  def palette(assigns) do
    commands = registry(assigns.context)

    commands =
      if assigns.context.hosted,
        do:
          Enum.reject(
            commands,
            &(&1.id in ~w(print plugins add quick-add-box quick-add-cylinder quick-add-sphere undo redo drop-to-bed center-on-bed fit-to-bed duplicate mirror-x mirror-y mirror-z flatten-bottom laser render fit-check texture model comparisons calibration antigravity view-point view-send view-move view-rotate view-scale view-arrange view-hide view-surface view-colors view-split))
          ),
        else: commands

    assigns = assign(assigns, commands: commands)

    ~H"""
    <div
      id="studio-commands"
      popover="auto"
      class="shell-commands glass-strong"
      phx-hook="StudioCommands"
      role="dialog"
      aria-label="Commands"
    >
      <label for="command-search" class="text-headline">Find a tool or destination</label>
      <.text_field
        id="command-search"
        label="Search commands"
        name="command-search"
        type="search"
        placeholder="Search commands"
        autocomplete="off"
      />
      <div id="command-results" class="shell-command-results">
        <.button
          :for={command <- @commands}
          id={"command-#{command.id}"}
          variant="plain"
          disabled={!command.available? || viewer_tool(command.action) != nil}
          title={command.reason}
          phx-click={action(command.action)}
          data-server-unavailable={to_string(!command.available?)}
          data-command-label={command.label}
          data-viewer-tool={viewer_tool(command.action)}
        >
          <span>{command.label}</span>
          <span :if={command.reason} class="ml-auto text-caption text-label-3 font-normal">
            {command.reason}
          </span>
        </.button>
      </div>
      <p id="command-empty" hidden>No matching commands</p>
      <p class="text-footnote text-label-2">⌘ K to open · Escape to close</p>
    </div>
    """
  end

  defp viewer_tool({:viewer, id}), do: id
  defp viewer_tool(_), do: nil
end
