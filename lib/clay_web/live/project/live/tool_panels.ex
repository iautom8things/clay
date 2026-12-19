defmodule ClayWeb.Project.Live.ToolPanels do
  @moduledoc false
  require Logger
  import Phoenix.Component
  import Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: ClayWeb.Endpoint, router: ClayWeb.Router
  alias Clay.Assembly
  alias Clay.CurveSplit
  alias Clay.CutPlan
  alias Clay.Pipeline
  alias Clay.Scene
  alias Clay.Settings
  alias Clay.Scene.Object
  alias ClayWeb.Project.Live.Editing
  alias ClayWeb.Project.Live.Media
  alias ClayWeb.Project.Live.Shared

  # ---- the Texture panel (docs/PLUGINS.md 6.5) -----------------------------------------

  def init(socket) do
    assign(socket,
      cut_inspection: nil,
      cut_operation: nil,
      cut_check: nil,
      cut_owner_monitor: nil,
      cut_owner_result: nil,
      texture: nil,
      coloring: nil,
      colors_kept: %{},
      curve_split: nil
    )
  end

  def load(socket, session) do
    # Inspection tokens stay in the session store, outside socket assigns.
    cut_session =
      if connected?(socket) and not Clay.Hosted.enabled?(),
        do: CutPlan.Inspections.browser_session(session["user_token"])

    assign(socket, cut_session: cut_session)
  end

  def refresh(socket), do: socket |> refresh_coloring() |> refresh_curve_split()

  def handle_project_event("texture_open", params, socket),
    do: {:noreply, open_texture(socket, params["id"], %{})}

  def handle_project_event("texture_close", _, socket), do: {:noreply, close_texture(socket)}

  def handle_project_event(
        "texture_form",
        %{"_target" => [field]} = form,
        %{assigns: %{texture: %{}}} = socket
      ) do
    socket =
      case field do
        "brush" ->
          update_texture(socket, &%{&1 | brush: texture_num(form["brush"], &1.brush)})

        "fill_angle" ->
          update_texture(
            socket,
            &%{&1 | fill_angle: texture_num(form["fill_angle"], &1.fill_angle)}
          )

        "texture_image" ->
          socket

        _ ->
          update_texture(socket, &%{&1 | state: Clay.Texture.put(&1.state, field, form[field])})
      end

    {:noreply, push_texture(socket)}
  end

  def handle_project_event("texture_form", _, socket), do: {:noreply, socket}

  def handle_project_event(
        "texture_pick",
        %{"pattern" => pattern},
        %{assigns: %{texture: %{} = t}} = socket
      ) do
    if pattern == "image" or Enum.any?(t.catalog, &(&1.id == pattern)) do
      {:noreply,
       socket
       |> update_texture(&%{&1 | state: Clay.Texture.pick(&1.state, pattern)})
       |> push_texture()}
    else
      {:noreply, socket}
    end
  end

  def handle_project_event(
        "texture_pick_image",
        %{"image" => image},
        %{assigns: %{texture: %{} = t}} = socket
      )
      when is_binary(image) do
    if image in (t[:images] || []) or image == t.state.image do
      {:noreply,
       socket
       |> update_texture(fn tex ->
         %{
           tex
           | state: %{Clay.Texture.pick(tex.state, "image") | image: image},
             category: "image"
         }
       end)
       |> push_texture()}
    else
      {:noreply, socket}
    end
  end

  def handle_project_event("texture_pick_image", _, socket), do: {:noreply, socket}

  def handle_project_event(
        "texture_remove_image",
        %{"image" => image},
        %{assigns: %{texture: %{} = t}} = socket
      )
      when is_binary(image) do
    images = Enum.reject(t[:images] || [], &(&1 == image))

    next_image =
      if t.state.image == image, do: List.first(images), else: t.state.image

    {:noreply,
     socket
     |> update_texture(fn tex ->
       %{tex | images: images, state: %{tex.state | image: next_image}}
     end)
     |> push_texture()}
  end

  def handle_project_event("texture_remove_image", _, socket), do: {:noreply, socket}

  def handle_project_event(
        "texture_category",
        %{"category" => c},
        %{assigns: %{texture: %{}}} = socket
      ),
      do: {:noreply, update_texture(socket, &%{&1 | category: c})}

  def handle_project_event(
        "texture_tool",
        %{"tool" => tool},
        %{assigns: %{texture: %{} = t}} = socket
      ) do
    tool = if tool in ~w(brush fill face) and tool != t.tool, do: tool, else: nil
    {:noreply, socket |> update_texture(&%{&1 | tool: tool, painting: true}) |> push_texture()}
  end

  def handle_project_event("texture_erase", _, %{assigns: %{texture: %{}}} = socket) do
    {:noreply,
     socket
     |> update_texture(&%{&1 | erase: !&1.erase, tool: &1.tool || "brush"})
     |> push_texture()}
  end

  def handle_project_event(
        "texture_paint",
        %{"do" => what},
        %{assigns: %{texture: %{}}} = socket
      )
      when what in ~w(clear all undo) do
    command = %{name: what, n: System.unique_integer([:positive])}
    {:noreply, socket |> update_texture(&%{&1 | command: command}) |> push_texture()}
  end

  # The agent's own area rules ("the top only"), dropped so the panel's choices decide.
  def handle_project_event("texture_rules_clear", _, %{assigns: %{texture: %{}}} = socket) do
    {:noreply,
     socket
     |> update_texture(fn t ->
       %{t | state: %{t.state | extra: %{"include" => [], "exclude" => []}}}
     end)
     |> push_texture()}
  end

  # The painted faces, as a selection of the part's untextured faces (Clay.Selections,
  # `base: true`), which the run's region names.
  def handle_project_event(
        "viewer:texture_paint",
        %{"triangles" => faces} = params,
        %{assigns: %{texture: %{} = t}} = socket
      )
      when is_list(faces) do
    project = socket.assigns.project
    previous = t.state.selection

    result =
      if faces == [],
        do: {:ok, nil},
        else:
          Clay.Selections.save(project, t.object, faces, base: true, strokes: params["strokes"])

    case result do
      {:ok, sel} ->
        # Paint this panel made and has since replaced isn't named by any run.
        if previous && previous in t.made, do: File.rm(Clay.Selections.path(project, previous))
        id = sel && sel["id"]

        socket =
          update_texture(socket, fn t ->
            %{
              t
              | state: %{t.state | selection: id},
                made: if(id, do: [id | t.made], else: t.made),
                can_undo: params["can_undo"] == true
            }
          end)

        {:reply, %{id: id}, socket}

      {:error, msg} ->
        {:reply, %{error: msg},
         put_flash(socket, :error, "Couldn't keep the painted area: #{msg}.")}
    end
  end

  def handle_project_event("viewer:texture_paint", _, socket), do: {:noreply, socket}

  # Apply is a texture plugin_run, as the agent would make it: a rerun when the texture
  # plugin made the part, so a change redoes it rather than stacking a second texture.
  def handle_project_event(
        "texture_apply",
        _,
        %{assigns: %{texture: %{busy: false} = t}} = socket
      ) do
    project = socket.assigns.project
    args = Clay.Texture.to_args(t.state, t.object, t.rerun?, t.catalog)

    {:noreply,
     socket
     |> update_texture(&%{&1 | busy: true, tool: nil})
     |> push_texture()
     |> start_async(:texture, fn -> Clay.Plugins.run(project, args, source: :user) end)}
  end

  def handle_project_event("texture_apply", _, socket), do: {:noreply, socket}

  # ---- the Colors panel (docs/DESIGN.md 7.7) ---------------------------------------
  # The viewer paints; the panel picks the colour and applies. Apply is print_extras with
  # `repaint`, the plugin_run the agent would make (Clay.Coloring). Each head stays on one
  # line, which is how the parity and hosted tests find the event.

  # `strokes` come back from the viewer after a reconnect: it kept them unapplied.
  def handle_project_event("color_open", params, socket),
    do: {:noreply, open_coloring(socket, params["object"] || params["id"], params["strokes"])}

  def handle_project_event("color_close", _, socket), do: {:noreply, close_coloring(socket)}

  # A colour from the palette or the filament page: the colour to paint with next, which
  # also recolours the viewer's selected marker; while replacing a colour, its strokes.
  def handle_project_event("color_pick", params, socket) do
    with %{} = c <- socket.assigns.coloring,
         %{} = to <- Clay.Coloring.color(c, params) do
      command =
        case c.page do
          {:replace, from} ->
            c
            |> Clay.Coloring.swap(from, to)
            |> Map.merge(%{name: "recolor", n: System.unique_integer([:positive])})

          _ ->
            c.command
        end

      c = %{Clay.Coloring.pick(c, to) | command: command}
      {:noreply, socket |> assign(coloring: c) |> push_color()}
    else
      _ -> {:noreply, socket}
    end
  end

  # The filament page: "+" opens it to add a colour, its back button returns.
  def handle_project_event("color_page", params, socket) do
    page =
      if params["page"] == "filament",
        do: &%{&1 | page: :filament, draft: &1.current, query: ""},
        else: &%{&1 | page: :main, draft: nil}

    {:noreply, update_coloring(socket, page)}
  end

  # Change on a colour row: the filament page, and the pick recolours that colour's strokes.
  def handle_project_event("color_recolor", %{"key" => key}, socket) do
    replace = fn c ->
      case Enum.find(c.strokes, &(!&1["erase"] and Clay.Coloring.key(&1) == key)) do
        nil -> c
        s -> %{c | page: {:replace, key}, draft: Map.take(s, ~w(color material name)), query: ""}
      end
    end

    {:noreply, update_coloring(socket, replace)}
  end

  def handle_project_event("color_tab", %{"tab" => tab}, socket) when tab in ~w(filament custom),
    do: {:noreply, update_coloring(socket, &%{&1 | tab: tab})}

  def handle_project_event("color_search", %{"q" => q}, socket) when is_binary(q),
    do: {:noreply, update_coloring(socket, &%{&1 | query: String.slice(q, 0, 80)})}

  # A hex typed or chosen on the filament page shows there until it is picked; it prints in
  # the part's own material.
  def handle_project_event("color_hex", %{"hex" => raw}, socket) when is_binary(raw) do
    hex = raw |> String.trim() |> String.downcase() |> String.trim_leading("#")

    if String.match?(hex, ~r/\A[0-9a-f]{6}\z/) do
      draft = &%{"color" => "#" <> hex, "material" => &1.base["material"], "name" => nil}
      {:noreply, update_coloring(socket, &%{&1 | draft: draft.(&1)})}
    else
      {:noreply, socket}
    end
  end

  def handle_project_event("color_show", _, socket),
    do: {:noreply, socket |> update_coloring(&%{&1 | show: !&1.show}) |> push_color()}

  def handle_project_event("color_clear", _, socket) do
    command = %{name: "clear", n: System.unique_integer([:positive])}

    {:noreply,
     socket
     |> update_coloring(&%{Clay.Coloring.clear(&1) | command: command})
     |> push_color()}
  end

  def handle_project_event("color_simplify_form", %{} = form, socket) do
    {:noreply,
     update_coloring(socket, fn c ->
       Enum.reduce(~w(speck_mm2 target_filaments), c, fn field, acc ->
         if Map.has_key?(form, field),
           do: Clay.Coloring.put_simplify(acc, field, form[field]),
           else: acc
       end)
     end)}
  end

  def handle_project_event("color_simplify_form", _, socket), do: {:noreply, socket}

  def handle_project_event("color_clean_specks", _, socket) do
    case socket.assigns.coloring do
      %{busy: false} = c ->
        cleaned = Clay.Coloring.clean_specks(c)

        command = %{
          name: "replace_strokes",
          strokes: cleaned.strokes,
          min_island_mm2: cleaned.min_island_mm2,
          n: System.unique_integer([:positive])
        }

        {:noreply,
         socket
         |> assign(coloring: %{cleaned | command: command})
         |> push_color()}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_project_event("color_simplify", _, socket) do
    case socket.assigns.coloring do
      %{busy: false} = c ->
        simplified = Clay.Coloring.simplify(c)

        command = %{
          name: "replace_strokes",
          strokes: simplified.strokes,
          min_island_mm2: simplified.min_island_mm2,
          n: System.unique_integer([:positive])
        }

        {:noreply,
         socket
         |> assign(coloring: %{simplified | command: command})
         |> push_color()}

      _ ->
        {:noreply, socket}
    end
  end

  # The viewer's strokes after each change, debounced. The reply tells it the server has
  # them, or why not, which it shows.
  def handle_project_event("viewer:color_strokes", params, socket) do
    with %{object: id} = c <- socket.assigns.coloring,
         ^id <- params["object"],
         {:ok, c} <- Clay.Coloring.put_strokes(c, params["strokes"]) do
      min_mm2 =
        case params["min_island_mm2"] do
          n when is_number(n) and n >= 0 -> Float.round(n * 1.0, 1)
          _ -> c.min_island_mm2
        end

      c = %{c | areas: Clay.Coloring.areas(params["areas"]), min_island_mm2: min_mm2}
      {:reply, %{ok: true}, assign(socket, coloring: c)}
    else
      {:error, msg} -> {:reply, %{error: "Couldn't keep the strokes: #{msg}"}, socket}
      _ -> {:reply, %{error: "Colors isn't open on that part."}, socket}
    end
  end

  def handle_project_event("color_apply", _, socket) do
    case socket.assigns.coloring do
      %{busy: false} = c ->
        if Clay.Coloring.dirty?(c),
          do: {:noreply, apply_coloring(socket, c)},
          else: {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  # ---- the Curve split panel (docs/DESIGN.md 7.7) ---------------------------------
  # The viewer marks the piece; Continue runs Generating (CurveSplit.Preview), and
  # Start cut is the curve_split plugin_run the agent would make (Clay.CurveSplit). Each
  # head stays on one line, which is how the parity and hosted tests find the event.

  def handle_project_event("curve_split_open", params, socket),
    do: {:noreply, open_curve_split(socket, params["object"] || params["id"], nil)}

  def handle_project_event("curve_split_close", _, socket),
    do: {:noreply, close_curve_split(socket)}

  # The inspection's checked steps, for the viewer that loads its exact assets. Their
  # answers come back as {:cut_plan_checked, check, result}.
  def handle_project_event("curve_split_inspection", _, socket) do
    %{cut_inspection: handle, cut_owner_result: result} = socket.assigns

    state =
      case handle && CutPlan.Inspections.status(handle) do
        {:ok, state} -> state
        _ -> %{registered: false, loaded: false, accepted: false, exterior: false}
      end

    {:reply, %{state: state, refusal: cut_refusal(result)}, socket}
  end

  def handle_project_event("curve_split_inspection_loaded", params, socket),
    do: start_inspection_check(socket, :loaded, params)

  def handle_project_event("curve_split_inspection_accept", params, socket),
    do: start_inspection_check(socket, :accept, params)

  def handle_project_event("curve_split_exterior_off", _, socket),
    do: {:noreply, revoke_cut_inspection(socket)}

  # Edit split line: back to marking, the marks kept. After Generating added seams it is
  # "Draw them myself"; while Generating it stops it.
  def handle_project_event("curve_split_back", _, socket) do
    case socket.assigns.curve_split do
      %{busy: :cutting} ->
        {:noreply, socket}

      %{} = s ->
        {:noreply,
         socket
         |> stop_generating()
         |> assign(curve_split: %{s | step: :mark, confirm: false, busy: nil})
         |> push_curve_split()}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_project_event("curve_split_form", %{"_target" => [field | _]} = form, socket),
    do: {:noreply, curve_split_setting(socket, &CurveSplit.put(&1, field, form[field]))}

  def handle_project_event("curve_split_form", _, socket), do: {:noreply, socket}

  def handle_project_event("curve_split_reset", %{"name" => name}, socket),
    do: {:noreply, curve_split_setting(socket, &CurveSplit.reset(&1, name))}

  # Undo, Clear, Close curve, Smaller, Bigger and Show run once in the viewer, which owns
  # the marks; what changes comes back as viewer:curve_split_mark.
  def handle_project_event("curve_split_command", %{"name" => name}, socket)
      when name in ~w(undo clear close smaller bigger show_attached) do
    command = %{name: name, n: System.unique_integer([:positive])}

    {:noreply, socket |> update_curve_split(&%{&1 | command: command}) |> push_curve_split()}
  end

  def handle_project_event("curve_split_continue", _, socket) do
    case socket.assigns.curve_split do
      %{step: :mark, confirm: true, busy: nil} = s ->
        {:noreply,
         socket
         |> assign(curve_split: CurveSplit.accept(s))
         |> push_curve_split()
         |> refresh_curve_split()}

      %{step: :mark} = s ->
        cond do
          CurveSplit.flat_piece?(s) ->
            {:noreply,
             socket
             |> assign(curve_split: %{s | error: CurveSplit.flat_piece_error()})
             |> push_curve_split()}

          CurveSplit.ready?(s) ->
            {:noreply, generate_curve_split(socket)}

          true ->
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_project_event("curve_split_cancel", _, socket) do
    case socket.assigns.curve_split do
      %{busy: :generating} = s ->
        {:noreply,
         socket
         |> stop_generating()
         |> assign(curve_split: %{s | busy: nil})
         |> push_curve_split()}

      _ ->
        {:noreply, socket}
    end
  end

  # A part rendered again since Generating (the viewer re-sends the marks once it has the
  # new render, which a hidden tab puts off) is worked out again, not cut with the old plug.
  def handle_project_event("curve_split_apply", _, socket) do
    case socket.assigns.curve_split do
      %{step: :surface} = s ->
        cond do
          not CurveSplit.ready?(s) ->
            {:noreply, socket}

          CurveSplit.Preview.current?(socket.assigns.project, s.object, s.preview) ->
            {:noreply, apply_curve_split(socket, s)}

          true ->
            {:noreply, generate_curve_split(socket)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # The viewer's marks after each change, debounced. The reply tells it the server has them,
  # or why not, which it shows. On step 2 they change only when the part renders again and
  # the viewer re-snaps them: Generating runs again for the new render. Marks that stop
  # Generating tell the viewer, which otherwise keeps showing it and blocking taps.
  def handle_project_event("viewer:curve_split_mark", params, socket) do
    with %{object: id} = old <- socket.assigns.curve_split,
         ^id <- params["object"],
         {:ok, s} <- CurveSplit.put_mark(old, params) do
      {socket, s} = put_request(socket, s)
      socket = assign(socket, curve_split: s)
      socket = if old.busy != s.busy, do: push_curve_split(socket), else: socket
      {:reply, %{ok: true}, refresh_curve_split(socket)}
    else
      {:error, msg} -> {:reply, %{error: msg}, socket}
      _ -> {:reply, %{error: "Curve split isn't open on that part."}, socket}
    end
  end

  # The plug's arrow tapped on the model: the plug moves to the other side.
  def handle_project_event("viewer:curve_split_flip", %{"plug_on" => side}, socket),
    do: {:noreply, curve_split_setting(socket, &CurveSplit.put(&1, "plug_on", side))}

  def handle_project_event(event, _params, socket) do
    Logger.warning("unhandled ToolPanels event #{inspect(event)}")
    {:noreply, socket}
  end

  def info({:cut_plan_checked, check, result}, %{assigns: %{cut_check: check}} = socket)
      when check != nil,
      do: {:noreply, assign(socket, cut_check: nil, cut_owner_result: result)}

  # A covered scene, history or settings write revoked what was inspected. Generating and
  # Start cut go on as they always have; only the inspection's state goes.
  def info({:cut_plan_revoked, handle}, %{assigns: %{cut_inspection: handle}} = socket)
      when handle != nil,
      do: {:noreply, assign(socket, cut_check: nil, cut_owner_result: nil)}

  def info({:DOWN, ref, :process, _, _}, %{assigns: %{cut_owner_monitor: ref}} = socket)
      when ref != nil do
    {:noreply,
     assign(socket,
       cut_inspection: nil,
       cut_owner_monitor: nil,
       cut_check: nil,
       cut_owner_result: {:error, :owner_lost}
     )}
  end

  def async(:texture, result, socket) do
    socket = socket |> Editing.load_scene() |> Editing.load_params()

    case result do
      {:ok, {:ok, run}} ->
        name =
          case Scene.get(socket.assigns.scene, run["object"] || "") do
            %Object{name: name} -> name
            nil -> run["object"]
          end

        {:noreply,
         socket |> close_texture() |> Shared.show_toast("Textured #{name}", run["before"])}

      {:ok, {:error, msg}} ->
        {:noreply,
         socket
         |> update_texture(&%{&1 | busy: false})
         |> push_texture()
         |> put_flash(:error, msg)}

      {:exit, reason} ->
        {:noreply,
         socket
         |> update_texture(&%{&1 | busy: false})
         |> push_texture()
         |> put_flash(:error, "The texture stopped: #{Exception.format_exit(reason)}")}
    end
  end

  # Apply's run on part `id`: the toast or the error either way; the panel closes, or takes
  # the error, only while it is open on that part (the agent may have opened another).
  def async(:color, result, socket) do
    socket = socket |> Editing.load_scene() |> Editing.load_params()
    c = socket.assigns.coloring

    case result do
      {:ok, {id, {:ok, run}}} ->
        mine = match?(%{object: ^id}, c)

        name =
          case Scene.get(socket.assigns.scene, id) do
            %Object{name: name} -> name
            nil -> id
          end

        text =
          case mine && length(Clay.Coloring.rows(c)) do
            0 -> "Took the paint off #{name}"
            1 -> "Painted #{name} in 1 color"
            n when is_integer(n) -> "Painted #{name} in #{n} colors"
            false -> "Painted #{name}"
          end

        socket =
          socket
          |> assign(colors_kept: Map.delete(socket.assigns.colors_kept, id))
          |> Shared.show_toast(text, run["before"])

        {:noreply,
         if(mine,
           do: socket |> assign(coloring: nil) |> push_event("viewer:color", %{on: false}),
           else: socket
         )}

      {:ok, {id, {:error, msg}}} ->
        socket = if match?(%{object: ^id}, c), do: color_failed(socket), else: socket
        {:noreply, put_flash(socket, :error, msg)}

      {:exit, reason} ->
        socket = if match?(%{busy: true}, c), do: color_failed(socket), else: socket

        {:noreply,
         put_flash(socket, :error, "The paint stopped: #{Exception.format_exit(reason)}")}
    end
  end

  # Generating's answer for part `id`: the preview, a refusal in it, or why there is none,
  # which the panel keeps. Cancel, Back and Close already put the panel back.
  # Only the Generating that is still current answers: Back, Close, a new request or a
  # reopen replaced the others.
  def async({:curve_split_preview, ref}, result, socket) do
    with %{reference: ^ref} = operation <- socket.assigns.cut_operation do
      case {result, socket.assigns.curve_split} do
        {{:ok, {id, {:ok, preview}}}, %{object: id} = s} ->
          {:noreply,
           socket
           |> register_inspection(operation, preview)
           |> assign(curve_split: CurveSplit.put_preview(s, preview))
           |> push_curve_split()
           |> refresh_curve_split()}

        {{:ok, {id, {:error, msg}}}, %{object: id} = s} ->
          msg = CurveSplit.humanize_error(msg)

          {:noreply,
           socket
           |> assign(curve_split: %{s | busy: nil, error: msg})
           |> push_curve_split()
           |> put_flash(:error, msg)}

        {{:exit, {:shutdown, :cancel}}, _s} ->
          {:noreply, socket}

        {{:exit, reason}, %{} = s} ->
          {:noreply,
           socket
           |> assign(curve_split: %{s | busy: nil})
           |> push_curve_split()
           |> put_flash(:error, "Generating stopped: #{Exception.format_exit(reason)}")}

        _ ->
          {:noreply, socket}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  # Start cut's run on part `id`: the toast (with Undo, and what the plugin had to change)
  # or the error either way. While the panel is open on that part, it closes and the piece
  # cut off is selected, or a refusal goes back to step 2 with the settings kept.
  def async(:curve_split, result, socket) do
    socket = socket |> Editing.load_scene() |> Editing.load_params()
    s = socket.assigns.curve_split

    case result do
      {:ok, {id, {:ok, run}}} ->
        added = List.wrap(get_in(run, ["placed", "added"]))
        piece = Enum.find(added, &Scene.get(socket.assigns.scene, &1))

        text =
          case List.wrap(run["warnings"]) do
            [] -> "Split into #{length(added) + 1} pieces"
            warnings -> Enum.join(["Split into #{length(added) + 1} pieces." | warnings], " ")
          end

        socket = Shared.show_toast(socket, text, run["before"])

        cond do
          not match?(%{object: ^id}, s) ->
            {:noreply, socket}

          piece ->
            {:noreply,
             socket |> close_curve_split() |> Editing.select(piece) |> Editing.push_selection()}

          true ->
            {:noreply, close_curve_split(socket)}
        end

      {:ok, {id, {:error, msg}}} ->
        socket = if match?(%{object: ^id}, s), do: cut_failed(socket), else: socket
        {:noreply, put_flash(socket, :error, msg)}

      {:exit, reason} ->
        socket = if match?(%{busy: :cutting}, s), do: cut_failed(socket), else: socket
        {:noreply, put_flash(socket, :error, "The cut stopped: #{Exception.format_exit(reason)}")}
    end
  end

  # ---- the Texture panel ---------------------------------------------------------

  # Opens the panel on part `id` (else the selected part, else the first), on the params
  # its texture run was given when the texture plugin made it, with `params` over them
  # (the agent's show_user presets). On the part it's already open on, it keeps going.
  def open_texture(socket, id, params) do
    %{scene: scene, project: project, selected: selected} = socket.assigns
    parts = Enum.filter(scene.objects, &(&1.role == "part"))

    id =
      id || Enum.find_value(parts, &(&1.id == selected && &1.id)) ||
        Enum.find_value(parts, & &1.id)

    with true <- Clay.Texture.available?() || {:error, "The texture plugin isn't installed."},
         %Object{} = o <-
           (id && Scene.get(scene, id)) || {:error, "There's no part to texture yet."} do
      assign_texture(socket, project, o, params)
    else
      {:error, msg} -> put_flash(socket, :error, msg)
    end
  end

  defp assign_texture(socket, project, %Object{} = o, params) do
    rerun? = match?(%{"plugin" => "texture"}, o.derived)
    base = Clay.Selections.base(o)
    catalog = Clay.Texture.catalog()
    oid = o.id
    same = match?(%{object: ^oid}, socket.assigns.texture) && socket.assigns.texture

    {state, image} = if same, do: {same.state, nil}, else: run_state(project, o, rerun?)
    state = Clay.Texture.from_params(params, state, image)
    {state, restore} = restore_paint(project, state, o, base)

    category =
      cond do
        same && params == %{} -> same.category
        state.pattern == "image" -> "image"
        true -> pattern_category(catalog, state.pattern)
      end

    texture =
      (same ||
         %{
           tool: nil,
           erase: false,
           brush: 3,
           fill_angle: 20,
           painting: false,
           command: nil,
           busy: false,
           made: [],
           can_undo: false,
           images: []
         })
      |> Map.merge(%{
        object: o.id,
        base: base,
        rerun?: rerun?,
        catalog: catalog,
        category: category,
        state: state,
        restore: restore,
        images: if(state.image, do: [state.image], else: [])
      })

    socket
    |> close_coloring()
    |> close_curve_split()
    |> assign(texture: texture, sheet: nil)
    |> Editing.select(o.id)
    |> push_texture()
    |> update_texture(&%{&1 | restore: nil})
  end

  # A textured part's run: the params it was given, and its photo.
  defp run_state(project, o, true) do
    case Clay.Plugins.get_run(project, o.derived["run"]) do
      %{} = run ->
        {Clay.Texture.from_params(get_in(run, ["args", "params"]) || %{}),
         get_in(run, ["args", "inputs", "image"])}

      nil ->
        {Clay.Texture.defaults(), nil}
    end
  end

  defp run_state(_project, _o, false), do: {Clay.Texture.defaults(), nil}

  # The painted faces come back while their selection still fits the part's base mesh.
  defp restore_paint(_project, %{selection: nil} = state, _o, _base), do: {state, nil}

  defp restore_paint(project, state, o, base) do
    with {:ok, body} <- File.read(Clay.Selections.path(project, state.selection)),
         {:ok, %{"object" => obj, "stl_sha256" => sha, "triangles" => faces} = sel} <-
           Jason.decode(body),
         true <- obj == o.id,
         {:ok, stl} <- File.read(Assembly.stl_path(project, base)),
         true <- sha == Base.encode16(:crypto.hash(:sha256, stl), case: :lower) do
      {state, sel["strokes"] || [%{"add" => true, "faces" => faces}]}
    else
      _ -> {%{state | selection: nil}, nil}
    end
  end

  defp pattern_category(catalog, pattern),
    do: Enum.find_value(catalog, "all", &(&1.id == pattern && &1.category))

  def close_texture(%{assigns: %{texture: nil}} = socket), do: socket

  def close_texture(socket),
    do: socket |> assign(texture: nil) |> push_event("viewer:texture", %{on: false})

  defp update_texture(%{assigns: %{texture: %{} = t}} = socket, fun),
    do: assign(socket, texture: fun.(t))

  defp update_texture(socket, _fun), do: socket

  # What the viewer previews and paints with.
  defp push_texture(%{assigns: %{texture: nil}} = socket), do: socket

  defp push_texture(%{assigns: %{texture: t, project: project}} = socket) do
    s = t.state
    entry = Enum.find(t.catalog, &(&1.id == s.pattern))

    tile =
      cond do
        s.pattern == "image" and s.image ->
          %{url: Shared.file_url(project, s.image), photo: true, detail: 120}

        entry ->
          %{
            url: "/plugin-files/texture/textures/preview/#{s.pattern}.png",
            aspect: entry.aspect,
            detail: entry.detail,
            photo: false
          }

        true ->
          nil
      end

    params =
      s
      |> Map.take(
        ~w(pattern depth direction rotation offset invert smoothing edge_fade projection axis
           outside_only top bottom paint resolution max_triangles)a
      )
      |> Map.put(:scale, Clay.Texture.scale(s, t.catalog))
      |> Map.put(:extra, Clay.Texture.rules(s))

    push_event(socket, "viewer:texture", %{
      on: true,
      object: t.object,
      base: t.base,
      params: params,
      tile: tile,
      tool: t.tool,
      erase: t.erase,
      brush: t.brush,
      fill_angle: t.fill_angle,
      command: t.command,
      restore: t.restore,
      busy: t.busy
    })
  end

  # ---- the Curve split panel -------------------------------------------------------

  # Opens Curve split on part `id` (else the selected part, else the first). `preset` is
  # the agent's curve_split params (show_user): its seeds or curve are placed and the
  # viewer presses Continue. On the part it's already open on, it keeps going.
  def open_curve_split(socket, id, preset) do
    %{scene: scene, project: project, selected: selected} = socket.assigns
    parts = Enum.filter(scene.objects, &(&1.role == "part"))

    id =
      id || Enum.find_value(parts, &(&1.id == selected && &1.id)) ||
        Enum.find_value(parts, & &1.id)

    with true <-
           CurveSplit.available?() || {:error, "The curve split plugin isn't installed."},
         %Object{role: "part"} = o <-
           (id && Scene.get(scene, id)) || {:error, "There's no part to split yet."},
         true <-
           File.regular?(Assembly.stl_path(project, o.id)) ||
             {:error, "#{o.name} hasn't rendered yet: split it once it has."} do
      assign_curve_split(socket, o, preset)
    else
      %Object{} = o ->
        put_flash(socket, :error, "Only parts can be split, and #{o.name} isn't one.")

      {:error, msg} ->
        put_flash(socket, :error, msg)
    end
  end

  defp assign_curve_split(socket, %Object{} = o, preset) do
    oid = o.id

    s =
      case socket.assigns.curve_split do
        %{object: ^oid} = open -> open
        _ -> new_curve_split(socket.assigns.project, o)
      end

    {socket, s} =
      if preset, do: put_request(socket, CurveSplit.from_params(preset, s)), else: {socket, s}

    # The viewer continues once the marks are on its render, so Generating runs on the
    # marking it sends back. Hosted, the agent cuts.
    s =
      if preset && CurveSplit.ready?(s) && not Clay.Hosted.enabled?(),
        do: %{s | command: %{name: "continue", n: System.unique_integer([:positive])}},
        else: s

    socket
    |> close_texture()
    |> close_coloring()
    |> close_other_curve_split(oid)
    |> open_cut_inspection(o)
    |> assign(curve_split: s, sheet: nil)
    |> Editing.select(oid)
    |> push_curve_split()
    |> update_curve_split(&%{&1 | restore: false})
    |> then(&if(preset, do: refresh_curve_split(&1), else: &1))
  end

  # The fits come from the default printer and the part's material, as a plugin run's do.
  defp new_curve_split(project, %Object{} = o) do
    printer = Settings.printer(project, nil) || %{}
    material = (o.print || %{})["material"] || "pla"

    CurveSplit.new(o,
      fit: Settings.fit(project, printer["id"], material),
      printer: Map.take(printer, ~w(id title bed usable))
    )
  end

  # Generating for what is marked now. The async task is the job's waiter: cancelling it
  # (stop_generating/1) stops the job.
  defp generate_curve_split(socket) do
    socket = stop_generating(socket)
    %{curve_split: s, project: project, scene: scene} = socket.assigns
    params = CurveSplit.preview_params(s)
    id = s.object
    opts = [name: s.name, fit: s.fit, printer: s.printer]
    pose = with %Object{} = o <- Scene.get(scene, id), do: Object.to_map(o)

    operation =
      with handle when handle != nil <- socket.assigns.cut_inspection,
           {:ok, operation} <- CutPlan.Inspections.begin_request(handle, pose) do
        operation
      else
        _ -> %{reference: make_ref()}
      end

    socket
    |> assign(cut_operation: operation, cut_check: nil, cut_owner_result: nil)
    |> assign(curve_split: %{s | busy: :generating, error: nil, command: nil})
    |> push_curve_split()
    |> start_async({:curve_split_preview, operation.reference}, fn ->
      {id, CurveSplit.Preview.run(project, id, params, opts)}
    end)
  end

  # Step 2's taper and gap change the stops: Generating runs again, all of it (the CLI reuses
  # a folder only for a request it has made before).
  defp refresh_curve_split(%{assigns: %{curve_split: %{step: :surface, busy: nil} = s}} = socket) do
    if CurveSplit.stale?(s), do: generate_curve_split(socket), else: socket
  end

  defp refresh_curve_split(socket), do: socket

  # A setting from the form, the reset buttons or the viewer's arrow; none while it cuts.
  defp curve_split_setting(socket, fun) do
    case socket.assigns.curve_split do
      %{busy: :cutting} ->
        socket

      %{} = s ->
        {socket, s} = put_request(socket, fun.(s))
        socket |> assign(curve_split: s) |> push_curve_split() |> refresh_curve_split()

      nil ->
        socket
    end
  end

  # A changed request revokes what was inspected first, so the old Generating can't attach.
  defp stop_generating(socket) do
    socket = revoke_cut_inspection(socket)

    case {socket.assigns.curve_split, socket.assigns.cut_operation} do
      {%{busy: :generating}, %{reference: ref}} ->
        socket |> cancel_async({:curve_split_preview, ref}) |> assign(cut_operation: nil)

      _ ->
        assign(socket, cut_operation: nil)
    end
  end

  # A change to what Generating is for (CurveSplit.preview_params/1) stops it, after
  # revoking what was inspected. Any other change only revokes, and Generating goes on.
  defp put_request(socket, s) do
    old = socket.assigns.curve_split

    cond do
      old == s ->
        {socket, s}

      old != nil and CurveSplit.preview_params(old) != CurveSplit.preview_params(s) ->
        {stop_generating(socket), %{s | busy: idle(s.busy)}}

      true ->
        {revoke_cut_inspection(socket), s}
    end
  end

  # Generating's busy ends with the request it was for; a cut runs to its end.
  defp idle(:generating), do: nil

  defp idle(busy), do: busy

  defp apply_curve_split(socket, s) do
    project = socket.assigns.project
    args = CurveSplit.to_args(s)
    id = s.object

    socket
    |> assign(curve_split: %{s | step: :cut, busy: :cutting, command: nil})
    |> push_curve_split()
    |> start_async(:curve_split, fn -> {id, Clay.Plugins.run(project, args, source: :user)} end)
  end

  defp cut_failed(socket) do
    socket
    |> update_curve_split(&%{&1 | step: :surface, busy: nil})
    |> push_curve_split()
  end

  defp close_other_curve_split(%{assigns: %{curve_split: %{object: id}}} = socket, id),
    do: socket

  defp close_other_curve_split(socket, _id), do: close_curve_split(socket)

  def close_curve_split(%{assigns: %{curve_split: nil}} = socket), do: socket

  def close_curve_split(socket) do
    socket = stop_generating(socket)
    %{cut_inspection: handle, cut_owner_monitor: monitor} = socket.assigns
    if handle, do: CutPlan.Inspections.close(handle)
    if monitor, do: Process.demonitor(monitor, [:flush])

    socket
    |> assign(cut_inspection: nil, cut_owner_monitor: nil)
    |> assign(curve_split: nil)
    |> push_event("viewer:curve_split", %{on: false})
  end

  defp update_curve_split(%{assigns: %{curve_split: %{} = s}} = socket, fun),
    do: assign(socket, curve_split: fun.(s))

  defp update_curve_split(socket, _fun), do: socket

  # Each open panel gets one inspection, OFF, bound to this browser's session. Hosted, or
  # without a session row, there is none and Generating runs as it always has.
  defp open_cut_inspection(%{assigns: %{cut_inspection: nil, cut_session: session}} = socket, o)
       when session != nil do
    %{current_scope: scope, project: project} = socket.assigns

    case CutPlan.Inspections.open(scope, project, Object.to_map(o), session) do
      {:ok, handle, owner} ->
        assign(socket,
          cut_inspection: handle,
          cut_owner_monitor: Process.monitor(owner),
          cut_owner_result: nil
        )

      _ ->
        socket
    end
  end

  defp open_cut_inspection(socket, _object), do: socket

  defp revoke_cut_inspection(socket) do
    if handle = socket.assigns.cut_inspection, do: CutPlan.Inspections.revoke(handle)
    assign(socket, cut_check: nil, cut_owner_result: nil)
  end

  # The preview shows either way; only a still-current request registers its candidate.
  defp register_inspection(%{assigns: %{cut_inspection: nil}} = socket, _operation, _preview),
    do: socket

  defp register_inspection(socket, operation, preview) do
    handle = socket.assigns.cut_inspection

    with :ok <- CutPlan.Inspections.complete_request(handle, operation),
         {:ok, check} <-
           CutPlan.Inspections.check(handle, :register, preview.result["candidate"]) do
      assign(socket, cut_check: check)
    else
      error -> assign(socket, cut_owner_result: error)
    end
  end

  # Why the last check refused, without the bundle it may carry for display.
  defp cut_refusal({:error, %{code: code} = reason}) do
    fields =
      case reason do
        %{reasons: reasons} -> Enum.map(reasons, & &1.field)
        %{field: field} -> [field]
        _ -> []
      end

    %{code: code, stage: reason[:stage], fields: fields}
  end

  defp cut_refusal({:error, reason}) when is_atom(reason), do: %{code: Atom.to_string(reason)}

  defp cut_refusal(_result), do: nil

  defp start_inspection_check(%{assigns: %{cut_inspection: nil}} = socket, _action, _payload),
    do: {:reply, %{error: "Inspection authority is unavailable."}, socket}

  defp start_inspection_check(socket, action, payload) do
    case CutPlan.Inspections.check(socket.assigns.cut_inspection, action, payload) do
      {:ok, check} -> {:reply, %{pending: true}, assign(socket, cut_check: check)}
      _ -> {:reply, %{error: "Inspection authority is unavailable."}, socket}
    end
  end

  # What the viewer marks and previews (docs/SCENES.md "Viewer events"). The marks go only
  # when the server set them (on open, the agent's proposal); the viewer owns them after.
  defp push_curve_split(%{assigns: %{curve_split: nil}} = socket), do: socket

  defp push_curve_split(%{assigns: %{curve_split: s}} = socket) do
    e = CurveSplit.effective(s)

    push_event(socket, "viewer:curve_split", %{
      on: true,
      object: s.object,
      step: Atom.to_string(s.step),
      method: Atom.to_string(s.method),
      sign: Atom.to_string(s.sign),
      snap: s.snap,
      seeds: if(s.restore, do: s.seeds),
      curve: if(s.restore, do: s.curve),
      preview: s.preview && %{base: s.preview.base, result: s.preview.result},
      fresh: s.preview != nil and not CurveSplit.stale?(s),
      params: Map.take(e, ~w(fill height taper area stop tolerance plug_on)a),
      busy: s.busy != nil,
      command: s.command
    })
  end

  def material(%Object{print: print}), do: (print || %{})["material"] || "pla"

  def material(_o), do: nil

  def curve_split_job(jobs, %{busy: :cutting}), do: texture_job(jobs)

  def curve_split_job(jobs, _s),
    do: Enum.find(jobs, &(&1.kind == CurveSplit.Preview.kind() and &1.status == :running))

  # ---- the Colors panel ------------------------------------------------------------

  # Opens Colors on part `id` (else the selected part, else the first) with its stored
  # strokes, or the ones the person closed without applying. `proposal` is the agent's
  # strokes (show_user), which replace them unapplied. On the part it's already open on,
  # it keeps going.
  def open_coloring(socket, id, proposal) do
    %{scene: scene, project: project, selected: selected} = socket.assigns
    parts = Enum.filter(scene.objects, &(&1.role == "part"))

    id =
      id || Enum.find_value(parts, &(&1.id == selected && &1.id)) ||
        Enum.find_value(parts, & &1.id)

    with true <-
           Clay.Coloring.available?() || {:error, "The print extras plugin isn't installed."},
         %Object{role: "part"} = o <-
           (id && Scene.get(scene, id)) || {:error, "There's no part to paint yet."},
         true <-
           File.regular?(Assembly.stl_path(project, o.id)) ||
             {:error, "#{o.name} hasn't rendered yet: paint it once it has."} do
      assign_coloring(socket, o, proposal)
    else
      %Object{} = o ->
        put_flash(socket, :error, "Only parts take paint, and #{o.name} isn't one.")

      {:error, msg} ->
        put_flash(socket, :error, msg)
    end
  end

  defp assign_coloring(socket, %Object{} = o, proposal) do
    oid = o.id

    c =
      case socket.assigns.coloring do
        %{object: ^oid} = open -> %{open | restore: nil}
        _ -> Clay.Coloring.session(socket.assigns.scene, o, socket.assigns.colors_kept[oid])
      end

    c =
      case proposal && Clay.Coloring.put_strokes(c, proposal) do
        {:ok, c} -> %{c | restore: c.strokes, areas: nil}
        _ -> c
      end

    socket
    |> close_texture()
    |> close_curve_split()
    |> close_other_coloring(oid)
    |> assign(coloring: c, sheet: nil)
    |> Editing.select(oid)
    |> push_color()
    |> update_coloring(&%{&1 | restore: nil})
  end

  defp apply_coloring(socket, c) do
    project = socket.assigns.project
    args = Clay.Coloring.to_args(c)
    id = c.object

    socket
    |> assign(coloring: %{c | busy: true})
    |> push_color()
    |> start_async(:color, fn -> {id, Clay.Plugins.run(project, args, source: :user)} end)
  end

  defp color_failed(socket),
    do: socket |> update_coloring(&%{&1 | busy: false}) |> push_color()

  # The agent painted the open part, or History restored it: the session follows its stored
  # paint (Clay.Coloring.rebase/2), as Print mode follows its plates. Apply's own run closes
  # the panel, so a busy session waits for that.
  def refresh_coloring(%{assigns: %{coloring: %{busy: false} = c, scene: scene}} = socket) do
    with %Object{role: "part"} = o <- Scene.get(scene, c.object),
         rebased when rebased != c <- Clay.Coloring.rebase(c, o) do
      socket
      |> assign(coloring: rebased)
      |> push_color()
      |> update_coloring(&%{&1 | restore: nil})
    else
      _ -> socket
    end
  end

  def refresh_coloring(socket), do: socket

  defp close_other_coloring(%{assigns: %{coloring: %{object: id}}} = socket, id), do: socket

  defp close_other_coloring(socket, _id), do: close_coloring(socket)

  # Closing keeps the strokes for the session: reopening the part brings them back.
  def close_coloring(%{assigns: %{coloring: nil}} = socket), do: socket

  def close_coloring(%{assigns: %{coloring: c}} = socket) do
    kept =
      if Clay.Coloring.dirty?(c),
        do: Map.put(socket.assigns.colors_kept, c.object, c),
        else: Map.delete(socket.assigns.colors_kept, c.object)

    socket
    |> assign(coloring: nil, colors_kept: kept)
    |> push_event("viewer:color", %{on: false})
  end

  defp update_coloring(%{assigns: %{coloring: %{} = c}} = socket, fun),
    do: assign(socket, coloring: fun.(c))

  defp update_coloring(socket, _fun), do: socket

  # What the viewer paints with (DESIGN 7.8; the strokes only on open).
  defp push_color(%{assigns: %{coloring: nil}} = socket), do: socket

  defp push_color(%{assigns: %{coloring: c}} = socket) do
    push_event(socket, "viewer:color", %{
      on: true,
      object: c.object,
      base: c.base,
      current: c.current,
      strokes: c.restore,
      locked: c.locked,
      show: c.show,
      busy: c.busy,
      min_island_mm2: c.min_island_mm2,
      command: c.command
    })
  end

  defp texture_num(raw, old) do
    case Float.parse(to_string(raw)) do
      {f, _} -> f
      :error -> old
    end
  end

  def texture_uploaded(:texture_image, entry, socket) do
    if Clay.Hosted.enabled?() do
      socket =
        if entry.done?,
          do: Media.consume_staged(socket, :texture_image, %{"action" => "texture"}),
          else: socket

      {:noreply, socket}
    else
      texture_uploaded_local(entry, socket)
    end
  end

  defp texture_uploaded_local(entry, socket) do
    if entry.done? do
      project = socket.assigns.project

      path =
        consume_uploaded_entry(socket, entry, fn %{path: tmp} ->
          {:ok, Pipeline.store_upload(project, tmp, entry.client_name)}
        end)

      rel = Path.relative_to(path, project.dir)

      {:noreply,
       socket
       |> update_texture(fn t ->
         images = Enum.uniq((t[:images] || []) ++ [rel])
         active = t.state.image || rel

         %{
           t
           | images: images,
             state: %{Clay.Texture.pick(t.state, "image") | image: active},
             category: "image"
         }
       end)
       |> push_texture()}
    else
      {:noreply, socket}
    end
  end

  def texture_job(jobs), do: Enum.find(jobs, &(&1.kind == "plugin" and &1.status == :running))
end
