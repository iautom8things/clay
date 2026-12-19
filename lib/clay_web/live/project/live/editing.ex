defmodule ClayWeb.Project.Live.Editing do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: ClayWeb.Endpoint, router: ClayWeb.Router
  alias Clay.Agent
  alias Clay.Assembly
  alias Clay.BedArrange
  alias Clay.History
  alias Clay.Jobs
  alias Clay.MultiPart
  alias Clay.Project
  alias Clay.Projects
  alias Clay.Scene
  alias Clay.Settings
  alias Clay.Studio
  alias Clay.Scene.Object
  alias Clay.Scene.Volume
  alias ClayWeb.SceneActions
  alias ClayWeb.Project.Comparison
  alias ClayWeb.Project.TunePanel
  alias Clay.Storage.Mirror
  alias ClayWeb.Project.Live.Checks
  alias ClayWeb.Project.Live.Conversation
  alias ClayWeb.Project.Live.Feeds
  alias ClayWeb.Project.Live.Printing
  alias ClayWeb.Project.Live.Media
  alias ClayWeb.Project.Live.Plugins
  alias ClayWeb.Project.Live.ToolPanels
  alias ClayWeb.Project.Live.Shared

  require Logger

  def init(socket) do
    assign(socket,
      render_error: nil,
      rendering: false,
      render_again: false,
      selected: nil,
      selected_ids: [],
      outliner_multi: false,
      boolean_busy: false,
      tune_id: nil,
      add_mode: "shape",
      add_shape: "box",
      library_pick: nil,
      library_query: "",
      templates: [],
      template_pick: nil,
      pending_part: nil,
      history: Phoenix.LiveView.AsyncResult.ok([]),
      history_has_more: Phoenix.LiveView.AsyncResult.ok(false),
      history_limit: 25,
      history_pick: nil,
      history_confirm: false,
      restoring: nil,
      edits_saved_at: nil,
      last_edit_key: nil,
      undo_stack: [],
      redo_stack: [],
      stage_printer: nil,
      stage_printers: []
    )
  end

  @max_undo_stack 50

  @doc false
  def push_undo(socket, nil, _label), do: socket

  def push_undo(socket, n, label) when is_integer(n) do
    stack =
      case socket.assigns.undo_stack do
        [%{n: ^n} | _] = existing -> existing
        existing -> Enum.take([%{n: n, label: label} | existing], @max_undo_stack)
      end

    assign(socket, undo_stack: stack, redo_stack: [], last_edit_key: nil)
  end

  def load(socket) do
    jobs = if connected?(socket), do: Jobs.list(socket.assigns.project.id), else: []
    printer_scope = socket.assigns[:current_scope] || socket.assigns.project

    socket
    |> assign(
      library: SceneActions.library(),
      jobs: jobs,
      stage_printer: Settings.stage_printer(printer_scope),
      stage_printers: Settings.stage_printers(printer_scope)
    )
    |> refresh()
    |> drop_dead_render()
  end

  # A partial manifest on disk means a render was streaming. If no process holds
  # the render lock, that render died with its page, so the stage stops sweeping
  # and Render again works.
  defp drop_dead_render(%{assigns: %{rendering: true, project: project}} = socket),
    do: assign(socket, rendering: Assembly.busy?(project))

  defp drop_dead_render(socket), do: socket

  def refresh(socket), do: socket |> load_scene() |> load_manifest() |> load_params()

  # Renders when nothing was ever drawn, or when the last render died part way
  # (a partial manifest that drop_dead_render/1 found no render behind).
  def render_missing(socket) do
    a = socket.assigns
    unfinished? = is_nil(a.scene_url) or (partial?(a.manifest) and not a.rendering)

    if connected?(socket) and unfinished? and !a.allowance.read_only? and
         is_nil(a.scene_error) and a.objects != [] and not a.starter,
       do: start_render(socket),
       else: socket
  end

  def handle_project_event("param", %{"_target" => [name]} = form, socket) do
    %{params: params, project: project, tune_id: tune_id} = socket.assigns
    param = Enum.find(params, &(&1.name == name))

    with %{} <- param,
         {:ok, value} <- cast(param, form[name]),
         :ok <- Studio.set_params(project, %{name => value}, tune_id) do
      params = Enum.map(params, &if(&1.name == name, do: %{&1 | value: value}, else: &1))
      {:noreply, socket |> assign(params: params) |> start_render()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_project_event("tune_pick", %{"id" => id}, %{assigns: %{area: area}} = socket)
      when area != nil do
    with {:ok, project, scene} <- Feeds.read_area(socket.assigns.project, area) do
      id = ClayWeb.PluginComponents.tune_owner(scene.objects, id)

      tune =
        area.tune
        |> Map.merge(TunePanel.state(project, scene, id, area.tune.tune_id))
        |> Map.merge(%{project: project, objects: scene.objects})

      {:noreply, assign(socket, area: %{area | tune: tune})}
    else
      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_project_event("tune_pick", %{"id" => id}, socket) do
    # A plugin's source is picked as the object made from it, which tunes the source.
    id = ClayWeb.PluginComponents.tune_owner(socket.assigns.objects, id)
    {:noreply, socket |> select(id) |> push_selection()}
  end

  def handle_project_event("dismiss_job", %{"id" => id}, socket) do
    Jobs.dismiss(socket.assigns.project.id, id)
    {:noreply, socket}
  end

  def handle_project_event("render", _, %{assigns: %{rendering: true}} = socket),
    do: {:noreply, socket}

  def handle_project_event("render", _, socket), do: {:noreply, start_render(socket)}

  def handle_project_event("dismiss_render_error", _, socket),
    do: {:noreply, assign(socket, render_error: nil)}

  # ---- scene: selection and edits ------------------------------------------

  def handle_project_event("select", %{"clear" => _}, socket) do
    {:noreply, socket |> select_many([]) |> push_selection()}
  end

  def handle_project_event("select", %{"id" => id, "shift" => shift}, socket)
      when shift in [true, "true"] do
    {:noreply, socket |> toggle_select(id) |> push_selection()}
  end

  def handle_project_event("select", %{"ids" => ids}, socket) when is_list(ids) do
    {:noreply, socket |> select_many(ids) |> push_selection()}
  end

  def handle_project_event("select", %{"id" => id}, socket) do
    socket =
      if socket.assigns.selected_ids == [id],
        do: select_many(socket, []),
        else: select(socket, id)

    {:noreply, push_selection(socket)}
  end

  def handle_project_event("viewer:selected", params, socket) do
    # Keep Talk open when clicking a part on the 3D stage; show the compact Part Inspector bar
    # and light a dot on Parts instead of hijacking the conversation tab.
    socket =
      if is_list(params["ids"]),
        do: select_many(socket, params["ids"]),
        else: select(socket, params["id"])

    {:noreply, socket}
  end

  def handle_project_event("align_parts", params, socket) do
    %{project: project, scene: scene, bboxes: bboxes, anchor_frames: anchors} = socket.assigns
    ids = param_ids(params, socket.assigns.selected_ids)
    axis = params["axis"]
    mode = params["mode"]

    case MultiPart.align(scene, ids, axis, mode, bboxes, anchors) do
      {:ok, []} ->
        {:noreply, Shared.show_toast(socket, "Already aligned")}

      {:ok, updates} ->
        label = "Before aligning #{length(ids)} parts"
        undo = undo_point(project, label)

        case Scene.update_objects(project, updates) do
          {:ok, _} ->
            moved_ids = Enum.map(updates, &elem(&1, 0))

            {:noreply,
             socket
             |> push_undo(undo, label)
             |> load_scene()
             |> load_params()
             |> sync_or_render(moved_ids)
             |> Shared.show_toast("Aligned #{align_label(axis, mode)}", undo)}

          {:error, msg} ->
            {:noreply, put_flash(socket, :error, msg)}
        end

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_project_event("distribute_parts", params, socket) do
    %{project: project, scene: scene, bboxes: bboxes, anchor_frames: anchors} = socket.assigns
    ids = param_ids(params, socket.assigns.selected_ids)
    axis = params["axis"]

    case MultiPart.distribute(scene, ids, axis, bboxes, anchors) do
      {:ok, []} ->
        {:noreply, Shared.show_toast(socket, "Already evenly spaced")}

      {:ok, updates} ->
        label = "Before distributing #{length(ids)} parts"
        undo = undo_point(project, label)

        case Scene.update_objects(project, updates) do
          {:ok, _} ->
            moved_ids = Enum.map(updates, &elem(&1, 0))

            {:noreply,
             socket
             |> push_undo(undo, label)
             |> load_scene()
             |> load_params()
             |> sync_or_render(moved_ids)
             |> Shared.show_toast("Distributed along #{String.upcase(to_string(axis))}", undo)}

          {:error, msg} ->
            {:noreply, put_flash(socket, :error, msg)}
        end

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_project_event("viewer:snap_face", params, socket) do
    %{project: project, scene: scene, anchor_frames: anchors} = socket.assigns
    source_id = params["source_id"]
    target_id = params["target_id"]
    source_hit = %{"point" => params["source_point"], "normal" => params["source_normal"]}
    target_hit = %{"point" => params["target_point"], "normal" => params["target_normal"]}

    case MultiPart.snap_face(scene, source_id, source_hit, target_id, target_hit, anchors) do
      {:ok, {id, change}} ->
        src_name = object_name(scene, source_id)
        dst_name = object_name(scene, target_id)
        label = "Before snapping #{src_name} to #{dst_name}"
        undo = undo_point(project, label)

        case Scene.update_object(project, id, change) do
          {:ok, _} ->
            {:noreply,
             socket
             |> push_undo(undo, label)
             |> load_scene()
             |> load_params()
             |> sync_or_render([id])
             |> Shared.show_toast("Snapped #{src_name} to #{dst_name}", undo)}

          {:error, msg} ->
            {:noreply, socket |> put_flash(:error, msg) |> maybe_restore_manifest()}
        end

      {:error, msg} ->
        {:noreply, socket |> put_flash(:error, msg) |> maybe_restore_manifest()}
    end
  end

  def handle_project_event("boolean_parts", _params, %{assigns: %{boolean_busy: true}} = socket),
    do: {:noreply, socket}

  def handle_project_event("boolean_parts", %{"op" => op} = params, socket)
      when op in ~w(union subtract) do
    %{project: project, scene: scene} = socket.assigns

    case param_ids(params, socket.assigns.selected_ids) do
      [base_id, tool_id] when base_id != tool_id ->
        a = object_name(scene, base_id)
        b = object_name(scene, tool_id)
        verb = if op == "union", do: "Merging #{a} and #{b}…", else: "Cutting #{a} with #{b}…"

        {:noreply,
         socket
         |> assign(boolean_busy: true)
         |> Shared.show_toast(verb, nil, true)
         |> start_async({:boolean_op, op}, fn ->
           MultiPart.boolean(project, op, base_id, tool_id)
         end)}

      _ ->
        {:noreply, put_flash(socket, :error, "Select exactly two parts first.")}
    end
  end

  def handle_project_event("boolean_parts", _, socket), do: {:noreply, socket}

  def handle_project_event("toggle_visible", %{"id" => id}, socket) do
    case Scene.get(socket.assigns.scene, id) do
      nil -> {:noreply, socket}
      o -> {:noreply, apply_change(socket, id, %{"visible" => !o.visible})}
    end
  end

  def handle_project_event("quick_color", %{"id" => id, "color" => color}, socket)
      when is_binary(id) and is_binary(color) do
    with true <- color =~ ~r/^#[0-9a-fA-F]{6}$/,
         %Object{} <- Scene.get(socket.assigns.scene, id) do
      {:noreply, apply_change(socket, id, %{"color" => String.downcase(color)})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_project_event("quick_color", _, socket), do: {:noreply, socket}

  def handle_project_event("stage_printer", %{"printer" => id}, socket) when is_binary(id) do
    scope = socket.assigns[:current_scope] || socket.assigns.project

    if Map.has_key?(Settings.printers(scope), id) do
      :ok = Settings.put_preferences(scope, %{"printer" => id})
      printer = Settings.stage_printer(scope)
      printers = Settings.stage_printers(scope)
      dims = Enum.join(printer["bed"], " × ")

      {:noreply,
       socket
       |> assign(stage_printer: printer, stage_printers: printers, print_printer: id)
       |> Feeds.push_main("viewer:printer", %{printer: printer, printers: printers})
       |> Shared.show_toast("Switched printer to #{printer["short_name"]} (#{dims} mm)")}
    else
      {:noreply, socket}
    end
  end

  def handle_project_event("stage_printer", _, socket), do: {:noreply, socket}

  def handle_project_event("auto_arrange", _, socket) do
    %{project: project, scene: scene, bboxes: bboxes} = socket.assigns
    scope = socket.assigns[:current_scope] || project
    printer = Settings.stage_printer(scope)

    case BedArrange.arrange(scene, bboxes, printer["bed"]) do
      {:empty, []} ->
        {:noreply, Shared.show_toast(socket, "No printable parts to arrange")}

      {:ok, %{updates: updates, count: count, overflow: overflow}} ->
        label = "Before auto-arranging on bed"
        undo = undo_point(project, label)

        case Scene.update_objects(project, updates) do
          {:ok, next_scene} ->
            toast_text =
              cond do
                overflow > 0 ->
                  "Arranged #{count} parts (#{overflow} exceed #{printer["short_name"]} bed)"

                count == 1 ->
                  "Centered 1 part on #{printer["short_name"]} bed"

                true ->
                  "Arranged #{count} parts on #{printer["short_name"]} bed"
              end

            socket =
              socket
              |> push_undo(undo, label)
              |> apply_transform_batch(next_scene, Map.keys(updates))
              |> Shared.show_toast(toast_text, undo)

            {:noreply, socket}

          {:error, msg} ->
            {:noreply, put_flash(socket, :error, msg)}
        end
    end
  end

  def handle_project_event("fit_to_bed", params, socket) do
    %{project: project, scene: scene, bboxes: bboxes, anchor_frames: anchors} = socket.assigns
    scope = socket.assigns[:current_scope] || project
    printer = Settings.stage_printer(scope)
    part_id = params["id"]

    case BedArrange.fit_to_bed(scene, bboxes, anchors, printer["bed"], part_id) do
      {:noop, msg} ->
        {:noreply, Shared.show_toast(socket, msg)}

      {:updates, updates, names, needs_render?} ->
        subject = if length(names) == 1, do: hd(names), else: "#{length(names)} parts"
        label = "Before fitting #{subject} to bed"
        undo = undo_point(project, label)

        case Scene.update_objects(project, updates) do
          {:ok, next_scene} ->
            socket =
              socket
              |> push_undo(undo, label)
              |> then(fn s ->
                if needs_render? do
                  s |> load_scene() |> load_params() |> start_render()
                else
                  apply_transform_batch(s, next_scene, Map.keys(updates))
                end
              end)
              |> Shared.show_toast("Fit #{subject} to #{printer["short_name"]} bed", undo)

            {:noreply, socket}

          {:error, msg} ->
            {:noreply, put_flash(socket, :error, msg)}
        end

      {:scale_scad, obj, factor} ->
        {:noreply, resize_scad_part(socket, obj, %{"scale" => [factor, factor, factor]})}

      {:mesh_oversized, obj, updates} ->
        label = "Before centering #{obj.name}"
        undo = undo_point(project, label)

        case Scene.update_objects(project, updates) do
          {:ok, next_scene} ->
            {:noreply,
             socket
             |> push_undo(undo, label)
             |> apply_transform_batch(next_scene, Map.keys(updates))
             |> Shared.show_toast(
               "Centered #{obj.name}; switch printer or scale in Talk to fit #{printer["short_name"]}",
               undo
             )}

          {:error, msg} ->
            {:noreply, put_flash(socket, :error, msg)}
        end
    end
  end

  def handle_project_event("object_change", %{"object_id" => id} = params, socket) do
    case Scene.get(socket.assigns.scene, id) do
      nil ->
        {:noreply, socket}

      o ->
        change =
          case params["_target"] do
            ["parent"] -> repin(socket, o, SceneActions.blank_nil(params["parent"]), nil)
            ["anchor"] -> anchor_change(socket, o, SceneActions.blank_nil(params["anchor"]))
            _ -> SceneActions.change(o, params, frames(socket, id))
          end

        {:noreply, apply_change(socket, id, change)}
    end
  end

  def handle_project_event("motion_preset", %{"id" => id, "preset" => preset}, socket) do
    %{scene: scene, anchor_frames: anchors, bboxes: bboxes} = socket.assigns

    case Scene.get(scene, id) do
      nil ->
        {:noreply, socket}

      _ ->
        world = Scene.world_matrix(scene, id, anchors)

        {:noreply,
         apply_change(
           socket,
           id,
           SceneActions.motion_preset(preset, world, get_in(bboxes, [id, "size"]))
         )}
    end
  end

  def handle_project_event("motion_add", %{"id" => id}, socket) do
    case Scene.get(socket.assigns.scene, id) do
      nil -> {:noreply, socket}
      o -> {:noreply, apply_change(socket, id, SceneActions.add_step(o))}
    end
  end

  def handle_project_event("motion_remove", %{"id" => id, "index" => index}, socket) do
    with %Object{} = o <- Scene.get(socket.assigns.scene, id),
         {i, ""} <- Integer.parse(index) do
      {:noreply, apply_change(socket, id, SceneActions.remove_step(o, i))}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_project_event("duplicate", %{"id" => id}, socket) do
    %{scene: scene, bboxes: bboxes} = socket.assigns

    case Scene.get(scene, id) do
      nil ->
        {:noreply, socket}

      o ->
        # The copy comes with its volumes (Studio.copy_family/4).
        family =
          Studio.copy_family(
            scene,
            o,
            SceneActions.unique_id(scene.objects, o.id),
            get_in(bboxes, [id, "size"])
          )

        undo = undo_point(socket.assigns.project, "Before duplicating #{o.name}")

        case Scene.add_objects(socket.assigns.project, family) do
          {:ok, [copy | vols]} ->
            toast_text = duplicate_toast(o.name, vols)

            {:noreply,
             socket
             |> push_undo(undo, "Before duplicating #{o.name}")
             |> added(copy)
             |> Shared.show_toast(toast_text, undo)}

          {:error, msg} ->
            {:noreply, put_flash(socket, :error, msg)}
        end
    end
  end

  def handle_project_event("drop_to_bed", %{"id" => id}, socket) do
    %{project: project, scene: scene, anchor_frames: anchors, bboxes: bboxes} = socket.assigns

    case Scene.get(scene, id) do
      %Object{role: role} = o when role in ~w(part fixture context reference) ->
        case SceneActions.drop_to_bed(scene, id, anchors, bboxes[id]) do
          {:ok, change} ->
            label = "Before dropping #{o.name} to bed"
            undo = undo_point(project, label)

            {:noreply,
             socket
             |> push_undo(undo, label)
             |> apply_change(id, change)
             |> Shared.show_toast("Dropped #{o.name} to bed", undo)}

          :noop ->
            {:noreply, Shared.show_toast(socket, "#{o.name} is already on the bed")}

          nil ->
            {:noreply, Shared.show_toast(socket, "Render #{o.name} first to measure its base")}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_project_event("drop_to_bed", _, socket), do: {:noreply, socket}

  def handle_project_event("center_on_bed", %{"id" => id}, socket) do
    %{project: project, scene: scene, anchor_frames: anchors, bboxes: bboxes} = socket.assigns

    case Scene.get(scene, id) do
      %Object{role: role} = o when role in ~w(part fixture context reference) ->
        case SceneActions.center_on_bed(scene, id, anchors, bboxes[id]) do
          {:ok, change} ->
            label = "Before centering #{o.name} on bed"
            undo = undo_point(project, label)

            {:noreply,
             socket
             |> push_undo(undo, label)
             |> apply_change(id, change)
             |> Shared.show_toast("Centered #{o.name} on bed", undo)}

          :noop ->
            {:noreply, Shared.show_toast(socket, "#{o.name} is already centered on the bed")}

          nil ->
            {:noreply, Shared.show_toast(socket, "Render #{o.name} first to measure its bounds")}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_project_event("center_on_bed", _, socket), do: {:noreply, socket}

  def handle_project_event("mirror_object", %{"id" => id, "axis" => axis}, socket)
      when axis in ~w(x y z) do
    %{project: project, scene: scene} = socket.assigns

    case Scene.get(scene, id) do
      %Object{role: role} = o when role in ~w(part fixture context reference) ->
        axis_label = String.upcase(axis)

        args = %{
          "plugin" => "mirror",
          "inputs" => %{"object" => id},
          "params" => %{"axis" => axis}
        }

        {:noreply,
         socket
         |> Shared.show_toast("Mirroring #{o.name} along #{axis_label}…", nil, true)
         |> start_async(
           {:cad_plugin, "Mirrored #{o.name} (#{axis_label})"},
           fn -> Clay.Plugins.run(project, args, source: :user) end
         )}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_project_event("mirror_object", _, socket), do: {:noreply, socket}

  def handle_project_event("flatten_bottom", %{"id" => id} = params, socket) do
    %{project: project, scene: scene} = socket.assigns

    case Scene.get(scene, id) do
      %Object{} = o ->
        if SceneActions.can_flatten_bottom?(o) do
          cut_mm =
            case Float.parse(to_string(params["cut_mm"] || "0")) do
              {v, _} when v >= 0 and v <= 50 -> v
              _ -> 0.0
            end

          args = %{
            "plugin" => "flatten_bottom",
            "inputs" => %{"object" => id},
            "params" => %{"cut_mm" => cut_mm}
          }

          {:noreply,
           socket
           |> Shared.show_toast("Flattening bottom of #{o.name}…", nil, true)
           |> start_async(
             {:cad_plugin, "Flattened bottom of #{o.name}"},
             fn -> Clay.Plugins.run(project, args, source: :user) end
           )}
        else
          {:noreply, Shared.show_toast(socket, "Flatten bottom works on mesh parts and scans.")}
        end

      nil ->
        {:noreply, socket}
    end
  end

  def handle_project_event("flatten_bottom", _, socket), do: {:noreply, socket}

  # Delete acts at once and offers Undo (DESIGN.md 6.3): a version is saved first.
  def handle_project_event("delete", %{"id" => id}, socket) do
    %{project: project, scene: scene} = socket.assigns
    target = Scene.get(scene, id)
    name = (target || %{name: id}).name
    next_sel = if target && target.role == "volume", do: Volume.of(scene, target), else: nil
    undo = undo_point(project, "Before deleting #{name}")

    case Scene.remove_object(project, id, socket.assigns.anchor_frames) do
      {:ok, volumes} ->
        removed_names =
          for vid <- List.wrap(volumes),
              v = Scene.get(scene, vid),
              do: v.name

        toast_text = delete_toast(name, removed_names)

        {:noreply,
         socket
         |> push_undo(undo, "Before deleting #{name}")
         |> assign(selected: next_sel, selected_ids: if(next_sel, do: [next_sel], else: []))
         |> load_scene()
         |> load_params()
         |> push_selection()
         |> start_render()
         |> Shared.show_toast(toast_text, undo)}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_project_event("tune_object", %{"id" => id}, socket) do
    {:noreply, socket |> select(id) |> assign(tab: "tune") |> push_selection()}
  end

  def handle_project_event("add_mode", %{"mode" => mode}, socket),
    do: {:noreply, assign(socket, add_mode: mode)}

  def handle_project_event("add_shape", %{"shape" => shape}, socket),
    do: {:noreply, assign(socket, add_shape: shape)}

  def handle_project_event("library_filter", params, socket),
    do: {:noreply, assign(socket, library_query: params["q"] || "")}

  def handle_project_event("library_pick", %{"name" => name}, socket) do
    {:noreply,
     assign(socket, library_pick: if(socket.assigns.library_pick == name, do: nil, else: name))}
  end

  def handle_project_event("add_library", %{"library" => name} = form, socket) do
    case Enum.find(socket.assigns.library, &(&1["name"] == name)) do
      nil ->
        {:noreply, socket}

      entry ->
        attrs = SceneActions.library_object(socket.assigns.objects, entry, form)
        undo = undo_point(socket.assigns.project, "Before adding #{attrs["name"]}")
        {:noreply, add_object(socket, attrs, undo, "Added #{attrs["name"]}")}
    end
  end

  def handle_project_event("template_pick", %{"name" => name}, socket) do
    {:noreply,
     assign(socket, template_pick: if(socket.assigns.template_pick == name, do: nil, else: name))}
  end

  # Templates.create renders, twice when the part is settled in, so it runs as a job.
  def handle_project_event("add_template", %{"template" => name} = form, socket) do
    %{project: project, objects: objects, templates: templates} = socket.assigns

    case Enum.find(templates, &(&1["name"] == name)) do
      nil ->
        {:noreply, socket}

      t ->
        title = SceneActions.blank_nil(String.trim(form["name"] || "")) || t["title"] || name

        id =
          SceneActions.unique_id(
            objects,
            title,
            &File.exists?(Path.join(project.dir, "#{&1}.scad"))
          )

        hang =
          with [parent, anchor] <- String.split(form["hang"] || "", "|", parts: 2),
               do: {parent, anchor},
               else: (_ -> nil)

        # Hanging a part whose hook can be switched off (a shadow board's cleat) switches it on.
        params =
          if hang && Map.has_key?(t["params"] || %{}, "cleat"), do: %{"cleat" => 1}, else: %{}

        holds = Enum.reject(form["holds"] || [], &(&1 == ""))
        attrs = %{"name" => title, "holds" => holds, "params" => params}

        job =
          Jobs.start(project.id, "new #{t["title"] || name}", fn update ->
            with {:ok, part} <- SceneActions.from_template(project, name, id, attrs, hang, update),
                 do: {:ok, "made #{part.name}"}
          end)

        {:noreply,
         assign(socket,
           sheet: nil,
           template_pick: nil,
           tab: "objects",
           pending_part: {job, id},
           jobs: Jobs.list(project.id)
         )}
    end
  end

  def handle_project_event("add_primitive", form, socket) do
    attrs =
      SceneActions.primitive_object(socket.assigns.objects, form)
      |> place_clear_of_existing(socket.assigns.bboxes)

    undo = undo_point(socket.assigns.project, "Before adding #{attrs["name"]}")
    {:noreply, add_object(socket, attrs, undo, "Added #{attrs["name"]}")}
  end

  def handle_project_event("quick_add", %{"shape" => shape} = params, socket)
      when shape in ~w(box cylinder sphere) do
    %{objects: objects, bboxes: bboxes, project: project} = socket.assigns
    attrs = SceneActions.quick_primitive_attrs(objects, bboxes, shape, params["role"] || "part")
    undo = undo_point(project, "Before adding #{attrs["name"]}")
    {:noreply, add_object(socket, attrs, undo, "Added #{attrs["name"]}")}
  end

  def handle_project_event("quick_add", _, socket), do: {:noreply, socket}

  def handle_project_event(
        "volume_add",
        %{"parent" => parent_id, "kind" => kind} = params,
        socket
      ) do
    %{project: project, scene: scene, bboxes: bboxes} = socket.assigns

    with true <- kind in Volume.kinds(),
         %Object{role: "part"} = part <- Scene.get(scene, parent_id),
         false <- Clay.Laser.part?(part) do
      attrs =
        Studio.volume_attrs(scene, part, kind, bboxes[part.id], params["hit"],
          shape: params["shape"]
        )

      label = volume_checkpoint_label(kind, part.name)
      undo = undo_point(project, label)

      case Scene.put_object(project, attrs) do
        {:ok, vol} ->
          {:noreply,
           socket
           |> push_undo(undo, label)
           |> added(vol)
           |> Shared.show_toast(volume_toast(kind, part.name), undo)}

        {:error, msg} ->
          {:noreply, put_flash(socket, :error, msg)}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_project_event("volume_add", _, socket), do: {:noreply, socket}

  def handle_project_event("add_part", form, socket) do
    %{project: project, objects: objects} = socket.assigns
    undo = undo_point(project, "Before adding a new part")

    case SceneActions.new_part(project, objects, form) do
      {:ok, obj} ->
        {:noreply,
         socket
         |> push_undo(undo, "Before adding #{obj.name}")
         |> added(obj)
         |> Shared.show_toast("Added #{obj.name}", undo)}

      {:error, msg} ->
        {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_project_event("add_mesh", form, socket) do
    if Clay.Hosted.enabled?() do
      {:noreply,
       Media.consume_staged(socket, :object_mesh, %{"action" => "add_mesh", "params" => form})}
    else
      Media.add_mesh_local(form, socket)
    end
  end

  # ---- history ---------------------------------------------------------------

  def handle_project_event("history_pick", %{"n" => n}, socket) do
    n = with {n, ""} <- Integer.parse(to_string(n)), do: n, else: (_ -> nil)
    {:noreply, assign(socket, history_pick: n, history_confirm: false)}
  end

  def handle_project_event("history_confirm", params, socket),
    do: {:noreply, assign(socket, history_confirm: params["cancel"] != "true")}

  def handle_project_event("history_save", params, socket) do
    socket =
      case History.checkpoint(socket.assigns.project, params["label"], "user") do
        {:ok, meta} -> Shared.show_toast(socket, "Saved as version #{meta["n"]}")
        :unchanged -> Shared.show_toast(socket, "Nothing changed since the last version")
        {:error, msg} -> put_flash(socket, :error, msg)
      end

    {:noreply, load_history(socket)}
  end

  def handle_project_event("history_restore", %{"n" => n}, socket),
    do: {:noreply, restore(socket, n, :restore, "Restored version ")}

  def handle_project_event("undo", %{"n" => n, "redo" => "true"}, socket) do
    socket = pop_matching_redo(socket, n)
    {:noreply, restore(socket, n, :redo, "Redone, back to version ")}
  end

  def handle_project_event("undo", %{"n" => n}, socket) do
    socket = pop_matching_undo(socket, n)
    {:noreply, restore(socket, n, :undo, "Undone, back to version ")}
  end

  def handle_project_event("undo", _, %{assigns: %{undo_stack: [%{n: n} | rest]}} = socket) do
    socket = assign(socket, undo_stack: rest)
    {:noreply, restore(socket, n, :undo, "Undone, back to version ")}
  end

  def handle_project_event("undo", _, socket), do: {:noreply, socket}

  def handle_project_event("redo", _, %{assigns: %{redo_stack: [%{n: n} | rest]}} = socket) do
    socket = assign(socket, redo_stack: rest)
    {:noreply, restore(socket, n, :redo, "Redone, back to version ")}
  end

  def handle_project_event("redo", _, socket), do: {:noreply, socket}

  # ---- viewer ----------------------------------------------------------------

  def handle_project_event("viewer:moved", %{"id" => id, "matrix" => matrix}, socket)
      when is_list(matrix) and length(matrix) == 16 do
    %{project: project, scene: scene, anchor_frames: anchors} = socket.assigns

    case Scene.get(scene, id) do
      %Object{} = o ->
        if Enum.all?(matrix, &is_number/1) do
          local = Scene.local_from_world(scene, id, Enum.map(matrix, &(&1 * 1.0)), anchors)
          # Drags land on arbitrary floats; hundredths keep scene.json readable.
          local =
            Map.new(local, fn {k, v} ->
              {k, Enum.map(v, &SceneActions.tidy(Float.round(&1 * 1.0, 2)))}
            end)

          label = "Before moving #{o.name}"
          undo = undo_point(project, label)

          {:noreply,
           socket
           |> push_undo(undo, label)
           |> apply_change(id, %{"transform" => local})
           |> Shared.show_toast("Moved #{o.name}", undo)}
        else
          {:noreply, socket}
        end

      nil ->
        {:noreply, socket}
    end
  end

  def handle_project_event("viewer:moved", _, socket), do: {:noreply, socket}

  def handle_project_event("viewer:resized", %{"id" => id} = params, socket) do
    %{project: project, scene: scene} = socket.assigns

    case Scene.get(scene, id) do
      %Object{} = o ->
        case SceneActions.resize_change(o, params) do
          {:object, change} ->
            label = "Before resizing #{o.name}"
            undo = undo_point(project, label)

            {:noreply,
             socket
             |> push_undo(undo, label)
             |> apply_change(id, change)
             |> Shared.show_toast("Resized #{o.name}", undo)}

          :unsupported ->
            {:noreply, resize_scad_part(socket, o, params)}
        end

      nil ->
        {:noreply, socket}
    end
  end

  def handle_project_event("viewer:resized", _, socket), do: {:noreply, socket}

  # ---- a scene.json that doesn't load ----------------------------------------

  def handle_project_event("scene_fix", _, socket) do
    socket = load_scene(socket)

    case socket.assigns.scene_error do
      nil ->
        {:noreply,
         socket |> load_params() |> start_render() |> put_flash(:info, "The scene loads again.")}

      error ->
        Agent.send_message(socket.assigns.project.id, """
        Clay can't load .clay/scene.json, so the scene is stuck:
        #{error}

        Fix the file so it loads again, keeping every object and its settings, then render.
        """)

        {:noreply, assign(socket, tab: "chat")}
    end
  end

  def handle_project_event("scene_reset", _, socket) do
    socket = load_scene(socket)

    with error when is_binary(error) <- socket.assigns.scene_error,
         {:ok, name} <- SceneActions.set_aside_scene(socket.assigns.project) do
      {:noreply,
       socket
       |> put_flash(:info, "Moved the broken file to .clay/#{name}.")
       |> assign(selected: nil)
       |> load_scene()
       |> load_params()
       |> start_render()}
    else
      nil -> {:noreply, load_params(socket)}
      {:error, msg} -> {:noreply, put_flash(socket, :error, msg)}
    end
  end

  def handle_project_event(event, _params, socket) do
    Logger.warning("unhandled Editing event #{inspect(event)}")
    {:noreply, socket}
  end

  # Hosted, the mirror sends nil for a version without a render (its settle was
  # cut): the viewer empties, as a reload shows it.
  def info({:viewer, :scene, manifest}, socket) do
    previous = socket.assigns.manifest

    if partial?(manifest) do
      # Streaming partial renders land one part at a time. Skip full scene/params/printability
      # reloads and facet mask hashes until the settled manifest arrives.
      socket =
        socket
        |> put_manifest(manifest)
        |> assign(render_error: nil)

      socket = Feeds.push_main(socket, "viewer:scene", socket.assigns.manifest || %{objects: []})
      {:noreply, check_main(socket, previous)}
    else
      socket =
        socket
        |> put_manifest(manifest)
        |> load_scene()
        |> load_params()
        |> assign(
          render_error: nil,
          printability: Assembly.printability_results(socket.assigns.project)
        )

      socket = Feeds.push_main(socket, "viewer:scene", socket.assigns.manifest || %{objects: []})

      {:noreply,
       socket
       |> Printing.refresh_plates()
       |> ToolPanels.refresh_coloring()
       |> Checks.refresh_findings()
       |> check_main(previous)}
    end
  end

  def info({:rendering, :started}, socket),
    do: {:noreply, assign(socket, rendering: true)}

  # Legacy single-model renders; a scene manifest supersedes them in the viewer.
  def info({:viewer, :model, url}, socket) do
    socket = assign(socket, model_url: url)

    {:noreply,
     if(socket.assigns.manifest,
       do: socket,
       else: socket |> assign(render_error: nil) |> Feeds.push_main("viewer:model", %{url: url})
     )}
  end

  def info({:viewer, :ref, url}, socket) do
    socket = socket |> assign(ref_url: url) |> load_scene()

    {:noreply,
     if(socket.assigns.manifest,
       do: start_render(socket),
       else: Feeds.push_main(socket, "viewer:ref", %{url: url})
     )}
  end

  # A broken scene.json fails the render; reloading puts the Objects tab in the paused state.
  def info({:render_error, log}, socket),
    do: {:noreply, socket |> assign(render_error: log, rendering: false) |> load_scene()}

  def info({:job, job}, socket) do
    jobs =
      if Enum.any?(socket.assigns.jobs, &(&1.id == job.id)),
        do: Enum.map(socket.assigns.jobs, &if(&1.id == job.id, do: job, else: &1)),
        else: socket.assigns.jobs ++ [job]

    socket =
      socket |> assign(jobs: jobs) |> Plugins.refresh_plugins(job) |> Printing.refresh_print(job)

    socket = if job.status in [:done, :error], do: Checks.refresh_findings(socket), else: socket

    # A part made from a template gets selected once it's there.
    case socket.assigns.pending_part do
      {id, part} when id == job.id and job.status in [:done, :error] ->
        socket = socket |> assign(pending_part: nil) |> load_scene()

        {:noreply,
         if(Scene.get(socket.assigns.scene, part),
           do: socket |> select(part) |> push_selection(),
           else: socket
         )}

      _ ->
        {:noreply, socket}
    end
  end

  def info({:job_dismissed, id}, socket) do
    {:noreply, assign(socket, jobs: Enum.reject(socket.assigns.jobs, &(&1.id == id)))}
  end

  def info({:project, :changed}, socket) do
    case Projects.get(socket.assigns.current_scope, socket.assigns.project.id) do
      {:ok, project} ->
        {:noreply,
         socket
         |> Shared.put_project(project)
         |> assign(
           media: Media.photos(project),
           ref_bbox: Media.ref_bbox(project)
         )
         |> ClayWeb.Project.Live.Conversation.refresh_choice()
         |> load_scene()
         |> load_params()
         |> Comparison.main_changed()}

      {:error, _} ->
        {:noreply, redirect(socket, to: ~p"/")}
    end
  end

  # The namer (Agent.Namer) gave the project a name, or moved its folder to it.
  def info({:project, :renamed}, socket) do
    {:noreply, socket} = info({:project, :changed}, socket)
    {:noreply, assign(socket, page_title: socket.assigns.project.title)}
  end

  def info({:history, :changed}, socket) do
    socket = Comparison.history_changed(socket)
    socket = if socket.assigns.sheet == "history", do: load_history(socket), else: socket

    # Hosted, a turn's revision comes with the mirror, which can land after the turn ends.
    if Clay.Hosted.enabled?() and socket.assigns.agent not in [:running, :stopping],
      do: {:noreply, Conversation.show_revision(socket)},
      else: {:noreply, socket}
  end

  # ---- rendering -----------------------------------------------------------

  # Hosted control never renders: the worker does at each turn's end, and the
  # mirror brings the result.
  def start_render(socket) do
    cond do
      Clay.Hosted.enabled?() ->
        socket

      socket.assigns.rendering ->
        assign(socket, render_again: true)

      true ->
        project = socket.assigns.project

        socket
        |> assign(rendering: true, render_again: false)
        |> start_async(:render, fn -> Assembly.render(project, views: false) end)
    end
  end

  def async(:render, result, socket) do
    error =
      case result do
        {:ok, {:error, %{} = logs}} ->
          Enum.map_join(logs, "\n\n", fn {id, log} -> "#{id}: #{log}" end)

        {:ok, {:error, log}} ->
          to_string(log)

        {:exit, reason} ->
          Exception.format_exit(reason)

        _ ->
          nil
      end

    socket = assign(socket, rendering: false, render_error: error)

    cond do
      socket.assigns.render_again ->
        {:noreply, start_render(socket)}

      error == nil ->
        # views.png is the project thumbnail; refresh it once edits settle, off the hot path.
        # It draws under Clay.ThumbSup, so History.settle/1 waits for it.
        project = socket.assigns.project

        Task.Supervisor.start_child(Clay.ThumbSup, fn ->
          Assembly.look(project, out: Project.views_png(project))
        end)

        {:noreply, socket}

      true ->
        {:noreply, socket}
    end
  end

  def async({:restore, done}, result, socket),
    do: async({:restore, :restore, done}, result, socket)

  def async({:restore, kind, done}, result, socket) do
    n = socket.assigns.restoring
    socket = assign(socket, restoring: nil)

    case result do
      {:ok, {:ok, meta}} ->
        text =
          if meta["render_error"], do: "#{done}#{n}, but it doesn't render", else: "#{done}#{n}"

        before = meta["before"]

        socket =
          cond do
            kind == :undo and is_integer(before) ->
              assign(socket,
                redo_stack:
                  Enum.take(
                    [%{n: before, label: text} | socket.assigns.redo_stack],
                    @max_undo_stack
                  )
              )

            kind == :redo and is_integer(before) ->
              assign(socket,
                undo_stack:
                  Enum.take(
                    [%{n: before, label: text} | socket.assigns.undo_stack],
                    @max_undo_stack
                  )
              )

            true ->
              socket
          end

        {:noreply,
         socket
         |> assign(
           sheet: nil,
           history_pick: nil,
           history_confirm: false,
           selected: nil,
           selected_ids: [],
           edits_saved_at: nil,
           last_edit_key: nil
         )
         |> load_scene()
         |> load_params()
         |> push_selection()
         |> Shared.show_toast(
           text,
           before,
           false,
           if(done == "Undone, back to version ", do: "Redo", else: "Undo")
         )}

      {:ok, {:error, msg}} ->
        {:noreply, socket |> assign(toast: nil) |> put_flash(:error, msg)}

      {:exit, reason} ->
        {:noreply,
         socket
         |> assign(toast: nil)
         |> put_flash(:error, "The restore failed: #{Exception.format_exit(reason)}")}
    end
  end

  def async({:boolean_op, op}, result, socket) do
    socket = assign(socket, boolean_busy: false)

    case result do
      {:ok, {:ok, %{object: obj, undo: undo, base_name: a, tool_name: b}}} ->
        label =
          if op == "union",
            do: "Before merging #{a} and #{b}",
            else: "Before cutting #{a} with #{b}"

        toast =
          if op == "union",
            do: "Merged #{a} and #{b}",
            else: "Cut #{a} with #{b}"

        {:noreply,
         socket
         |> push_undo(undo, label)
         |> load_scene()
         |> load_manifest()
         |> select(obj.id)
         |> push_selection()
         |> Shared.show_toast(toast, undo)}

      {:ok, {:error, msg}} ->
        {:noreply, socket |> assign(toast: nil) |> put_flash(:error, msg)}

      {:exit, reason} ->
        {:noreply,
         socket
         |> assign(toast: nil)
         |> put_flash(:error, "Boolean operation failed: #{Exception.format_exit(reason)}")}
    end
  end

  def async({:cad_plugin, done_label}, result, socket) do
    socket =
      socket
      |> assign(toast: nil)
      |> load_scene()
      |> load_params()

    case result do
      {:ok, {:ok, run}} ->
        before = run["before"]
        selected = run["object"] || socket.assigns.selected

        {:noreply,
         socket
         |> push_undo(before, "Before #{done_label}")
         |> select(selected)
         |> push_selection()
         |> Shared.show_toast(done_label, before)}

      {:ok, {:error, msg}} ->
        {:noreply, put_flash(socket, :error, msg)}

      {:exit, reason} ->
        {:noreply, put_flash(socket, :error, "Action failed: #{Exception.format_exit(reason)}")}
    end
  end

  # ---- scene state ---------------------------------------------------------

  def object_name(scene, id) do
    case Scene.get(scene, id || "") do
      %Object{name: name} when is_binary(name) -> name
      _ -> id
    end
  end

  def load_scene(socket) do
    project = socket.assigns.project
    scene = Scene.load(project)
    selected = socket.assigns.selected

    selected_ids =
      socket.assigns
      |> Map.get(:selected_ids, [])
      |> Enum.filter(&Scene.get(scene, &1))

    selected =
      cond do
        selected_ids != [] -> List.first(selected_ids)
        selected && Scene.get(scene, selected) -> selected
        true -> nil
      end

    selected_ids =
      if selected_ids == [] and selected, do: [selected], else: selected_ids

    assign(socket,
      scene: scene,
      objects: scene.objects,
      # A fit carve's gap reads the settings, so it's resolved with the scene, not as the
      # inspector draws.
      gaps:
        for(o <- scene.objects, gap = Volume.gap(project, scene, o), into: %{}, do: {o.id, gap}),
      starter: starter?(socket.assigns.project, scene.objects),
      scene_error: scene.error,
      selected: selected,
      selected_ids: selected_ids
    )
  end

  # A new project's box: a placeholder to replace, so the chat offers ways to start.
  defp starter?(project, [%{implicit?: true, source: %{"file" => file}}]),
    do: Projects.placeholder?(project, file)

  defp starter?(_project, _objects), do: false

  defp place_clear_of_existing(%{"parent" => nil, "source" => source} = attrs, bboxes)
       when is_map(bboxes) and map_size(bboxes) > 0 do
    max_x =
      bboxes
      |> Map.values()
      |> Enum.reduce(nil, fn
        %{"max" => [x | _]}, nil when is_number(x) -> x
        %{"max" => [x | _]}, acc when is_number(x) -> max(acc, x)
        _, acc -> acc
      end)

    if is_number(max_x) do
      half_w =
        case source do
          %{"size" => [w | _]} when is_number(w) -> w / 2.0
          %{"d" => d} when is_number(d) -> d / 2.0
          _ -> 20.0
        end

      offset_x = Float.round(max_x + half_w + 12.0, 1)
      Map.put(attrs, "transform", %{"translate" => [offset_x, 0.0, 0.0]})
    else
      attrs
    end
  end

  defp place_clear_of_existing(attrs, _bboxes), do: attrs

  def load_history(socket, opts \\ []) do
    project = socket.assigns.project
    limit = Keyword.get(opts, :limit, socket.assigns[:history_limit] || 25)
    reset? = Keyword.get(opts, :reset, socket.assigns.history.result in [nil, []])

    socket
    |> assign(history_limit: limit)
    |> assign_async(
      [:history, :history_has_more],
      fn ->
        %{entries: entries, has_more?: has_more?} = History.list_page(project, limit)
        {:ok, %{history: entries, history_has_more: has_more?}}
      end,
      reset: reset?
    )
  end

  # Restores revision n, which renders, off the LiveView process. Undo restores the
  # revision the restore saved first.
  defp restore(%{assigns: %{restoring: n}} = socket, _n, _kind, _done) when n != nil, do: socket

  defp restore(socket, n, kind, done) do
    case Integer.parse(to_string(n)) do
      {n, ""} ->
        project = socket.assigns.project

        socket
        |> assign(restoring: n, history_confirm: false)
        |> Shared.show_toast("Restoring version #{n}", nil, true)
        |> start_async({:restore, kind, done}, fn -> History.restore(project, n) end)

      _ ->
        socket
    end
  end

  defp pop_matching_undo(socket, raw_n) do
    case Integer.parse(to_string(raw_n)) do
      {n, ""} ->
        case socket.assigns.undo_stack do
          [%{n: ^n} | rest] -> assign(socket, undo_stack: rest)
          _ -> socket
        end

      _ ->
        socket
    end
  end

  defp pop_matching_redo(socket, raw_n) do
    case Integer.parse(to_string(raw_n)) do
      {n, ""} ->
        case socket.assigns.redo_stack do
          [%{n: ^n} | rest] -> assign(socket, redo_stack: rest)
          _ -> socket
        end

      _ ->
        socket
    end
  end

  defp resize_scad_part(socket, %Object{source: %{"type" => "scad"}} = o, %{
         "scale" => [sx, sy, sz]
       })
       when is_number(sx) and is_number(sy) and is_number(sz) do
    project = socket.assigns.project
    params = Studio.params(project, o.id)

    updates =
      for p <- params,
          p.type == :number and is_number(p.value) and p.value > 0,
          factor = scad_scale_factor(String.downcase(p.name), sx, sy, sz),
          factor != nil and abs(factor - 1.0) > 1.0e-3,
          into: %{} do
        next = Float.round(p.value * factor, 1)
        next = if p.min, do: max(next, p.min), else: max(next, 0.5)
        next = if p.max, do: min(next, p.max), else: next
        {p.name, SceneActions.tidy(next)}
      end

    if map_size(updates) > 0 do
      label = "Before resizing #{o.name}"
      undo = undo_point(project, label)

      case Studio.set_params(project, updates, o.id) do
        :ok ->
          socket
          |> push_undo(undo, label)
          |> load_params()
          |> start_render()
          |> Shared.show_toast("Resized #{o.name}", undo)

        {:error, msg} ->
          socket
          |> put_flash(:error, msg)
          |> maybe_restore_manifest()
      end
    else
      socket
      |> Shared.show_toast("Resize #{o.name} in Tune or ask in Talk")
      |> maybe_restore_manifest()
    end
  end

  defp resize_scad_part(socket, o, _params) do
    socket
    |> Shared.show_toast("Resize #{o.name} in the inspector or ask in Talk")
    |> maybe_restore_manifest()
  end

  defp maybe_restore_manifest(socket) do
    if socket.assigns.manifest,
      do: Feeds.push_main(socket, "viewer:scene", socket.assigns.manifest),
      else: socket
  end

  defp scad_scale_factor(name, sx, _sy, _sz) when name in ~w(width w x_size box_width), do: sx

  defp scad_scale_factor(name, _sx, sy, _sz) when name in ~w(depth d y_size box_depth length l),
    do: sy

  defp scad_scale_factor(name, _sx, _sy, sz)
       when name in ~w(height h z_size box_height thickness), do: sz

  defp scad_scale_factor(name, sx, sy, _sz) when name in ~w(diameter dia radius r outer_d),
    do: (sx + sy) / 2

  defp scad_scale_factor(name, sx, sy, sz) when name in ~w(size scale), do: (sx + sy + sz) / 3
  defp scad_scale_factor(_name, _sx, _sy, _sz), do: nil

  defp volume_checkpoint_label("carve", name), do: "Before adding a hole to the #{name}"
  defp volume_checkpoint_label("add", name), do: "Before adding a block to the #{name}"

  defp volume_checkpoint_label("settings", name),
    do: "Before marking where the #{name} prints stronger"

  defp volume_checkpoint_label("supports", name),
    do: "Before marking where supports go on the #{name}"

  defp volume_checkpoint_label("no_supports", name),
    do: "Before marking where supports stay out on the #{name}"

  defp volume_checkpoint_label(_kind, name), do: "Before changing the #{name}"

  defp volume_toast("carve", name), do: "Added a hole to the #{name}"
  defp volume_toast("add", name), do: "Added a block to the #{name}"
  defp volume_toast("settings", name), do: "Marked where the #{name} prints stronger"
  defp volume_toast("supports", _name), do: "Marked where supports go"
  defp volume_toast("no_supports", _name), do: "Marked where supports stay out"
  defp volume_toast(_kind, name), do: "Changed the #{name}"

  defp duplicate_toast(name, []), do: "Duplicated #{name}"
  defp duplicate_toast(name, [a]), do: "Duplicated #{name} with #{a.name}"
  defp duplicate_toast(name, [a, b]), do: "Duplicated #{name} with #{a.name} and #{b.name}"

  defp duplicate_toast(name, [a | rest]),
    do: "Duplicated #{name} with #{a.name} and #{length(rest)} more"

  defp delete_toast(name, []), do: "Deleted #{name}"
  defp delete_toast(name, [a]), do: "Deleted #{name} and #{a}"
  defp delete_toast(name, [a, b]), do: "Deleted #{name}, #{a} and #{b}"
  defp delete_toast(name, [a | rest]), do: "Deleted #{name}, #{a} and #{length(rest)} more"

  # A version Undo goes back to: the one saved now, or the newest when nothing changed since.
  defp undo_point(project, label) do
    case History.checkpoint(project, label, "user") do
      {:ok, %{"n" => n}} -> n
      :unchanged -> with [%{"n" => n} | _] <- History.list(project), do: n, else: (_ -> nil)
      _ -> nil
    end
  end

  def load_manifest(socket), do: put_manifest(socket, Assembly.manifest(socket.assigns.project))

  # The person's own studio edits move Main and send only scene messages. A
  # streamed render sends a partial manifest per finished part, then a settled
  # one. It read Main's sources before its first part landed, so a partial after
  # a partial skips the Main check. The first partial keeps it for a render that
  # dies before it settles.
  defp check_main(socket, previous) do
    if partial?(previous) and partial?(socket.assigns.manifest),
      do: socket,
      else: Comparison.main_changed(socket)
  end

  defp partial?(manifest), do: match?(%{"rendering" => true}, manifest)

  # The URL comes from the manifest in hand, so neither a mount nor every open
  # tab, when a version lands, reads it again.
  defp put_manifest(socket, manifest) do
    manifest = manifest && Shared.string_keys(manifest)
    url = Assembly.manifest_url(socket.assigns.project, manifest)
    objects = (manifest && manifest["objects"]) || []
    frames = for %{"id" => id} = o <- objects, into: %{}, do: {id, o["anchors"] || %{}}
    # Laser parts download as SVG sheets (the Laser sheet), not as STL.
    part_files =
      for %{"role" => "part", "url" => url} = o <- objects,
          is_binary(url) and is_nil(o["laser"]),
          do: o

    assign(socket,
      manifest: manifest,
      rendering: partial?(manifest),
      scene_url: url,
      # Hosted, a mirrored version the worker didn't finish drawing.
      undrawn:
        Clay.Hosted.enabled?() and is_nil(url) and Mirror.mirrored?(socket.assigns.project),
      anchor_frames: frames,
      anchors: Map.new(frames, fn {id, a} -> {id, a |> Map.keys() |> Enum.sort()} end),
      bboxes: for(%{"id" => id} = o <- objects, into: %{}, do: {id, o["bbox"]}),
      issues:
        for(
          %{"id" => id} = o <- objects,
          into: %{},
          do: {id, Map.take(o, ~w(warnings error carve_failed))}
        ),
      part_files: part_files,
      laser?: Enum.any?(objects, &(&1["role"] == "part" and is_binary(&1["laser"]))),
      # Every render copies the first part to model.stl, which downloads and the slicer use.
      # With a manifest it counts while the scene has a rendered part; older projects only have the file.
      model_url: (is_nil(manifest) or part_files != []) && model_url(socket.assigns.project)
    )
  end

  defp model_url(project),
    do: Project.model?(project) && Project.url(project, Project.model_stl(project))

  # The Tune tab follows the selection when it's a scad object, else keeps its pick, else the first part.
  # A selected fixture or context object with a size of its own (library, shape, traced outline)
  # shows that size instead: a part's sliders are never where the held tool gets resized.
  # A selected volume tunes as its part; its own size is in its inspector.
  def load_params(socket) do
    a = socket.assigns
    assign(socket, TunePanel.state(a.project, a.scene, a.selected, a.tune_id))
  end

  def select(socket, id) do
    valid = id && Scene.get(socket.assigns.scene, id) && id

    socket
    |> assign(
      selected: valid,
      selected_ids: if(valid, do: [valid], else: []),
      outliner_multi: false
    )
    |> load_params()
  end

  def select_many(socket, ids) when is_list(ids) do
    scene = socket.assigns.scene

    valid =
      ids
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.filter(&Scene.get(scene, &1))

    socket
    |> assign(
      selected: List.first(valid),
      selected_ids: valid,
      outliner_multi: length(valid) >= 2
    )
    |> load_params()
  end

  def toggle_select(socket, id) when is_binary(id) do
    scene = socket.assigns.scene

    if Scene.get(scene, id) do
      current = socket.assigns.selected_ids

      next =
        if id in current,
          do: List.delete(current, id),
          else: current ++ [id]

      socket
      |> select_many(next)
      |> assign(outliner_multi: next != [])
    else
      socket
    end
  end

  def push_selection(socket),
    do:
      Feeds.push_main(socket, "viewer:select", %{
        id: socket.assigns.selected,
        ids: socket.assigns.selected_ids
      })

  defp sync_or_render(socket, moved_ids) do
    case Assembly.sync_transforms(socket.assigns.project, moved_ids) do
      {:ok, manifest} ->
        socket
        |> put_manifest(manifest)
        |> Feeds.push_main("viewer:scene", socket.assigns.manifest)

      :needs_render ->
        start_render(socket)
    end
  end

  defp param_ids(%{"ids" => ids}, _fallback) when is_list(ids), do: ids
  defp param_ids(_params, fallback), do: fallback

  defp align_label("x", "min"), do: "Left (X)"
  defp align_label("x", "center"), do: "Center (X)"
  defp align_label("x", "max"), do: "Right (X)"
  defp align_label("y", "min"), do: "Front (Y)"
  defp align_label("y", "center"), do: "Center (Y)"
  defp align_label("y", "max"), do: "Back (Y)"
  defp align_label("z", "min"), do: "Bottom (Z)"
  defp align_label("z", "center"), do: "Center (Z)"
  defp align_label("z", "max"), do: "Top (Z)"
  defp align_label(axis, mode), do: "#{axis} #{mode}"

  defp frames(socket, id),
    do: SceneActions.frames(socket.assigns.scene, id, socket.assigns.anchor_frames)

  @style_only_keys MapSet.new(["color", "visible", "name"])

  defp style_only_change?(attrs) when is_map(attrs) and map_size(attrs) > 0,
    do: Enum.all?(Map.keys(attrs), &MapSet.member?(@style_only_keys, &1))

  defp style_only_change?(_), do: false

  defp apply_change(socket, _id, nil), do: socket

  defp apply_change(socket, id, attrs) do
    case Scene.update_object(socket.assigns.project, id, attrs) do
      {:ok, updated} ->
        if style_only_change?(attrs) do
          case Assembly.patch_manifest_style(socket.assigns.project, id, updated) do
            {:ok, manifest} ->
              socket = socket |> put_manifest(manifest) |> load_scene()
              Feeds.push_main(socket, "viewer:scene", socket.assigns.manifest || manifest)

            :miss ->
              socket |> load_scene() |> load_params() |> start_render()
          end
        else
          socket |> load_scene() |> load_params() |> start_render()
        end

      {:error, msg} ->
        put_flash(socket, :error, msg)
    end
  end

  defp apply_transform_batch(socket, next_scene, ids) do
    case Assembly.patch_manifest_transforms(socket.assigns.project, next_scene, ids) do
      {:ok, manifest} ->
        socket = socket |> put_manifest(manifest) |> load_scene() |> load_params()
        Feeds.push_main(socket, "viewer:scene", socket.assigns.manifest || manifest)

      :miss ->
        socket |> load_scene() |> load_params() |> start_render()
    end
  end

  defp add_object(socket, attrs, undo, toast_text) do
    case Scene.put_object(socket.assigns.project, attrs) do
      {:ok, obj} ->
        socket =
          socket
          |> push_undo(undo, "Before adding #{obj.name}")
          |> added(obj)

        if toast_text, do: Shared.show_toast(socket, toast_text, undo), else: socket

      {:error, msg} ->
        put_flash(socket, :error, msg)
    end
  end

  defp added(socket, %Object{} = obj) do
    socket
    |> assign(sheet: nil, library_pick: nil, tab: "objects")
    |> load_scene()
    |> select(obj.id)
    |> push_selection()
    |> start_render()
  end

  # Pinning to another object, or unpinning, keeps the object where it is in the world.
  # A mate (`at`) belongs to the old pin, so it goes.
  defp repin(socket, %Object{} = o, parent, anchor) do
    %{scene: scene, anchor_frames: anchors} = socket.assigns

    moved = %{
      scene
      | objects:
          Enum.map(
            scene.objects,
            &if(&1.id == o.id, do: %{&1 | parent: parent, anchor: anchor, at: nil}, else: &1)
          )
    }

    transform =
      try do
        local =
          Scene.local_from_world(moved, o.id, Scene.world_matrix(scene, o.id, anchors), anchors)

        Map.new(local, fn {k, v} ->
          {k, Enum.map(v, &SceneActions.tidy(Float.round(&1 * 1.0, 3)))}
        end)
      rescue
        ArgumentError -> o.transform
      end

    %{"parent" => parent, "anchor" => anchor, "at" => nil, "transform" => transform}
  end

  # Choosing an anchor snaps onto it; going back to the parent's origin keeps the pose.
  defp anchor_change(_socket, _o, anchor) when is_binary(anchor),
    do: %{"anchor" => anchor, "transform" => %{"translate" => [0, 0, 0], "rotate" => [0, 0, 0]}}

  defp anchor_change(socket, o, nil), do: repin(socket, o, o.parent, nil)

  defp cast(%{type: :number, value: old}, raw) do
    case Float.parse(to_string(raw)) do
      {f, _} -> {:ok, if(is_integer(old) and f == trunc(f), do: trunc(f), else: f)}
      :error -> :error
    end
  end

  defp cast(%{type: :bool}, raw), do: {:ok, raw in ["true", "on", true]}

  defp cast(%{type: :string}, raw), do: {:ok, to_string(raw)}
end
