defmodule ClayWeb.Project.Live.Feeds do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: ClayWeb.Endpoint, router: ClayWeb.Router
  alias Clay.Assembly
  alias Clay.Chat
  alias Clay.Projects
  alias Clay.Scene
  alias Clay.Workpad.Drafts
  alias ClayWeb.Project.Compare
  alias ClayWeb.Project.TunePanel
  alias ClayWeb.Project.Live.Checks
  alias ClayWeb.Project.Live.Editing
  alias ClayWeb.Project.Live.ToolPanels
  require Logger

  def init(socket) do
    assign(socket,
      areas: [],
      landing_preview: nil,
      area: nil,
      area_agent: nil,
      area_resume_pending: connected?(socket),
      area_resume_hold: connected?(socket) && get_connect_params(socket)["area_hold"],
      area_turn: nil,
      area_by_hand: false,
      director_blocked: false,
      director_generations: %{},
      director_sheet_feed: nil,
      director_view: nil,
      director_moves: [],
      area_print_pick: nil,
      area_moved_at: nil,
      area_follow_due: false,
      area_follow_timer: nil,
      area_follow_token: nil,
      area_follow_target: nil
    )
  end

  def load(socket) do
    socket =
      assign(socket, area_turn: socket.assigns.activity && socket.assigns.activity["turn_id"])

    if connected?(socket), do: refresh(socket), else: socket
  end

  def refresh(socket), do: reload_areas(socket)

  # Feed/hold requests are page state, never permission to edit the selected feed.
  def handle_project_event("feed_pick", params, socket),
    do: director_event("feed_pick", params, socket)

  def handle_project_event("hold", params, socket), do: director_event("hold", params, socket)

  def handle_project_event("release", params, socket),
    do: director_event("release", params, socket)

  def handle_project_event("area_pick", %{"area" => id}, socket) do
    {:noreply,
     if(valid_area?(socket, id), do: socket |> pick_feed(id) |> publish(), else: socket)}
  end

  def handle_project_event("take_parts", %{"cancel" => "true"}, socket),
    do: {:noreply, set_landing_preview(socket, nil)}

  def handle_project_event("take_parts", %{"confirm" => token}, socket) do
    a = socket.assigns

    case a.landing_preview do
      %{token: ^token} = preview ->
        case Clay.Studio.Landing.take(a.current_scope, a.project, preview) do
          {:ok, report} ->
            socket =
              socket
              |> assign(landing_preview: nil)
              |> Editing.refresh()
              |> show_main()
              |> publish()
              |> ClayWeb.Project.Live.Shared.show_toast(
                "Took parts into Main",
                report.before_revision
              )

            {:noreply, socket}

          {:error, message} ->
            {:noreply, socket |> set_landing_preview(nil) |> put_flash(:error, message)}
        end

      _ ->
        {:noreply, put_flash(socket, :error, "Preview the draft parts again.")}
    end
  end

  def handle_project_event("take_parts", params, socket) do
    ids = if is_list(params["objects"]), do: params["objects"], else: [params["object"]]

    case Clay.Studio.Landing.preview(
           socket.assigns.current_scope,
           socket.assigns.project,
           params["feed_id"],
           ids
         ) do
      {:ok, preview} ->
        socket =
          if socket.assigns.area && socket.assigns.area.id == preview.from,
            do: socket,
            else: show_area(socket, preview.from)

        {:noreply, socket |> assign(tab: "area") |> set_landing_preview(preview)}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_project_event("draft_discard", params, socket) do
    a = socket.assigns
    id = params["feed_id"]

    case Clay.Studio.Landing.discard(a.current_scope, a.project, id) do
      :ok ->
        socket =
          case id do
            "draft:" <> draft -> cancel_async(socket, {:area_render, draft})
            _ -> socket
          end

        socket =
          socket
          |> assign(landing_preview: nil, area_follow_target: nil, director_view: nil)
          |> reload_areas()
          |> publish()

        {:noreply, socket}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_project_event("sandbox_keystroke", _, socket) do
    if Clay.Hosted.enabled?() do
      Clay.Sandbox.Launcher.speculative(socket.assigns.current_scope, socket.assigns.project)
    end

    {:noreply, socket}
  end

  def handle_project_event(event, _params, socket) do
    Logger.warning("unhandled Feeds event #{inspect(event)}")
    {:noreply, socket}
  end

  defp set_landing_preview(socket, preview) do
    socket = assign(socket, landing_preview: preview)

    if socket.assigns.area,
      do: assign(socket, area: Map.put(socket.assigns.area, :landing_preview, preview)),
      else: socket
  end

  defp director_event(event, params, socket) do
    if authorized_request?(socket, params) do
      socket =
        case event do
          "feed_pick" ->
            pick_feed(socket, feed_area(params["feed_id"]))

          "hold" ->
            if params["reason"] == "attention",
              do: assign(socket, director_blocked: true),
              else: area_by_hand(socket)

          "release" ->
            socket =
              if params["reason"] == "attention",
                do: assign(socket, director_blocked: false),
                else: assign(socket, area_by_hand: false, area_moved_at: nil)

            follow_latest(socket)
        end

      {:reply, %{ok: true, state: director_state(socket)}, publish(socket)}
    else
      {:reply, %{ok: false}, socket}
    end
  end

  defp authorized_request?(socket, params) do
    not Clay.Hosted.enabled?() and
      Clay.Authz.authorize(socket.assigns.current_scope, :read, socket.assigns.project) == :ok and
      params["project_id"] == socket.assigns.project.id and
      params["turn_id"] == socket.assigns.area_turn and
      valid_feed?(socket, params["feed_id"])
  end

  # Studio uses producer feed keys. Legacy area events keep their raw draft IDs.
  defp valid_feed?(socket, "draft:" <> id),
    do: match?({:ok, _}, Drafts.get(socket.assigns.project, id))

  defp valid_feed?(socket, id),
    do: id == "main" or comparison_proposal(socket, id) != nil

  defp feed_area("draft:" <> id), do: id
  defp feed_area(id), do: id

  defp area_feed(_socket, nil), do: nil
  defp area_feed(_socket, "main"), do: "main"

  defp area_feed(socket, id),
    do: if(comparison_proposal(socket, id), do: id, else: "draft:" <> id)

  defp valid_area?(socket, id),
    do:
      id == "main" or comparison_proposal(socket, id) != nil or
        (is_binary(id) and match?({:ok, _}, Drafts.get(socket.assigns.project, id)))

  defp pick_feed(socket, id) do
    if canvas_mode?(socket.assigns) do
      socket |> leave_mode() |> pick_feed(id)
    else
      socket = socket |> assign(area_print_pick: id) |> area_by_hand()

      cond do
        proposal = comparison_proposal(socket, id) -> comparison_view(socket, proposal)
        id == "main" -> show_main(socket)
        true -> show_area(socket, id)
      end
    end
  end

  def director_state(socket) do
    a = socket.assigns

    %{
      project_id: a.project.id,
      turn_id: a.area_turn,
      feed_id: area_feed(socket, if(a.area, do: a.area.id, else: "main")),
      held: a.area_by_hand,
      blocked: held?(a),
      running: a.agent in [:running, :stopping],
      asking: a[:open_question] != nil,
      target: area_feed(socket, a.area_follow_target),
      activity: a.activity,
      narration: List.last((a.turn && a.turn["lines"]) || []),
      names: director_part_names(a),
      started_at: turn_started_ms(a),
      view: a.director_view
    }
  end

  defp director_part_names(a) do
    main_names = Map.new(a.objects || [], &{&1.id, &1.name || &1.id})

    area_names =
      case a.area do
        %{objects: objects} when is_list(objects) ->
          Map.new(objects, fn obj -> {obj["id"], obj["name"] || obj["id"]} end)

        _ ->
          %{}
      end

    Map.merge(main_names, area_names)
  end

  defp turn_started_ms(a) do
    case a.turn && a.turn["since"] do
      since when is_integer(since) ->
        since

      since when is_binary(since) ->
        case DateTime.from_iso8601(since) do
          {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
          _ -> a[:agent_since]
        end

      _ ->
        a[:agent_since]
    end
  end

  def publish(socket), do: push_event(socket, "studio:state", director_state(socket))

  def turn(socket, turn) do
    socket =
      if socket.assigns.area_turn != turn and not is_nil(socket.assigns.area_turn),
        do:
          socket
          |> clear_area_follow()
          |> assign(
            director_generations: %{},
            director_sheet_feed: nil,
            director_view: nil,
            director_moves: [],
            area_follow_target: nil
          ),
        else: socket

    socket |> assign(area_turn: turn) |> publish()
  end

  # Only live, owner-authorized cue pages may influence this page's feed.
  def cue_page(socket, page) do
    if page.turn_id == socket.assigns.area_turn and
         socket.assigns.agent in [:running, :stopping] do
      Enum.reduce(page.cues, socket, fn cue, acc ->
        feed = cue.feed_id
        previous = Map.get(acc.assigns.director_generations, feed, -1)

        if valid_feed?(acc, feed) and cue.generation >= previous do
          acc =
            assign(acc,
              director_generations:
                Map.put(acc.assigns.director_generations, feed, cue.generation)
            )

          acc =
            if cue.kind == :sheet,
              do: assign(acc, director_sheet_feed: feed_area(feed)),
              else: acc

          follow_cue? =
            cue.kind in [
              :sheet,
              :part_completed,
              :render_completed,
              :check,
              :copy,
              :measure,
              :look,
              :note
            ] or
              (String.starts_with?(feed, "draft:") and
                 cue.kind in [:tool_started, :render_started])

          if follow_cue? do
            target = if cue.kind == :copy, do: "main", else: feed_area(feed)
            acc |> assign(area_follow_target: target, director_view: nil) |> follow_latest()
          else
            acc
          end
        else
          acc
        end
      end)
      |> publish()
    else
      socket
    end
  end

  defp follow_latest(%{assigns: %{area_follow_target: "main"}} = socket),
    do: return_after_copy(socket)

  defp follow_latest(socket), do: maybe_follow(socket, socket.assigns.area_follow_target)

  defp leave_mode(socket) do
    socket
    |> ToolPanels.close_texture()
    |> ToolPanels.close_coloring()
    |> ToolPanels.close_curve_split()
    |> ClayWeb.Project.Live.Shared.set_tab("chat")
  end

  def info({:area, :working, id}, socket) do
    socket =
      if valid_area?(socket, id),
        do: assign(socket, area_agent: id, area_follow_target: id),
        else: socket

    {:noreply, socket}
  end

  def info({:area, :rendering, id}, %{assigns: %{area: %{id: id} = area}} = socket),
    do: {:noreply, assign(socket, area: %{area | rendering?: true})}

  def info({:area, :rendering, _id}, socket), do: {:noreply, socket}

  def info({:area, :rendered, id}, %{assigns: %{area: %{id: id} = area}} = socket),
    do: {:noreply, socket |> assign(area: %{area | rendering?: false}) |> refresh_area()}

  def info({:area, :rendered, _id}, socket), do: {:noreply, socket}

  def info(
        {:area, :render_error, id, message},
        %{assigns: %{area: %{id: id} = area}} = socket
      ),
      do:
        {:noreply,
         socket |> assign(area: %{area | rendering?: false}) |> put_flash(:error, message)}

  def info({:area, :render_error, _id, _message}, socket), do: {:noreply, socket}

  def info({:area, :updated, id, :pull}, socket) do
    socket =
      if socket.assigns.area_agent == id, do: assign(socket, area_agent: nil), else: socket

    {:noreply,
     if(socket.assigns.area && socket.assigns.area.id == id,
       do: refresh_area(socket),
       else: socket
     )}
  end

  def info({:area, :updated, id}, socket) do
    socket =
      if valid_area?(socket, id),
        do: assign(socket, area_follow_target: id, director_view: nil),
        else: socket

    socket =
      if socket.assigns.area_agent == id, do: assign(socket, area_agent: nil), else: socket

    {:noreply,
     if(socket.assigns.area && socket.assigns.area.id == id,
       do: refresh_area(socket),
       else: maybe_follow(socket, id)
     )}
  end

  def info({:area, :copied, _id}, socket), do: {:noreply, return_after_copy(socket)}

  def info({:areas, :changed}, socket), do: {:noreply, reload_areas(socket)}

  def info({:area_follow_due, token}, socket) do
    if socket.assigns.area_follow_token == token do
      socket =
        assign(socket, area_follow_due: false, area_follow_timer: nil, area_follow_token: nil)

      {:noreply, maybe_follow(socket, socket.assigns.area_follow_target)}
    else
      {:noreply, socket}
    end
  end

  def info(:area_follow_due, %{assigns: %{area_follow_due: false}} = socket),
    do: {:noreply, socket}

  def info(:area_follow_due, socket) do
    if socket.assigns.area_follow_timer,
      do: Process.cancel_timer(socket.assigns.area_follow_timer)

    {:noreply,
     socket
     |> assign(
       area_follow_due: false,
       area_follow_timer: nil,
       area_follow_token: nil,
       area_moved_at: nil
     )
     |> maybe_follow(socket.assigns.area_follow_target)}
  end

  # The agent's show_user (Clay.MCP.Tools.View): the selection and the guide step are set
  # here; the camera, section, explode, t and tab go to the viewer hook, which switches the
  # tab only while the user isn't typing.
  def info({:show_user, payload, from, ref}, socket) do
    if panel_update?(socket, payload) do
      send(from, {:shown, ref})
      {:noreply, socket} = apply_show_user(socket, payload)
      {:noreply, publish(socket)}
    else
      show_view(socket, payload, from, ref)
    end
  end

  defp panel_update?(socket, payload) do
    is_nil(socket.assigns.area) and
      case Map.to_list(payload) do
        [{"texture", value}] -> same_panel?(socket.assigns.texture, value)
        [{"color", value}] -> same_panel?(socket.assigns.coloring, value)
        [{"curve_split", value}] -> same_panel?(socket.assigns.curve_split, value)
        _ -> false
      end
  end

  defp same_panel?(%{}, false), do: true
  defp same_panel?(%{object: id}, %{"object" => id}), do: true
  defp same_panel?(_, _), do: false

  defp show_view(socket, payload, from, ref) do
    target = payload["area"]
    current = socket.assigns.area && socket.assigns.area.id

    socket =
      if valid_area?(socket, target || "main"),
        do:
          assign(socket,
            area_follow_target: target || "main",
            director_view: %{
              feed: area_feed(socket, target || "main"),
              payload: Map.take(payload, ~w(camera section explode t select))
            }
          ),
        else: socket

    cond do
      held?(socket.assigns) or socket.assigns.area_by_hand ->
        send(from, {:stayed, ref})
        {:noreply, publish(socket)}

      not valid_area?(socket, target || "main") ->
        send(from, {:stayed, ref})
        {:noreply, socket}

      true ->
        socket =
          if target == current,
            do: socket,
            else: if(target, do: show_area(socket, target), else: show_main(socket))

        socket = socket |> assign(area_moved_at: area_now()) |> publish()
        send(from, {:shown, ref})
        apply_show_user(socket, payload)
    end
  end

  def async({:area_render, id}, result, socket) do
    case socket.assigns.area do
      %{id: ^id} = area ->
        socket = assign(socket, area: %{area | rendering?: false}) |> refresh_area()

        case result do
          {:ok, {:ok, _}} ->
            {:noreply, socket}

          _ ->
            {:noreply,
             put_flash(socket, :error, "This draft could not render. Ask the agent to check it.")}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def area_context(%{assigns: %{area: nil}}), do: nil

  def area_context(%{assigns: %{area: area}}),
    do:
      "[The person is looking at #{if Map.has_key?(area, :proposal), do: "proposal", else: "draft"} #{area.name} (id: #{area.id}) in the 3D view.]"

  defp apply_show_user(socket, payload) do
    socket =
      if is_nil(socket.assigns.area) and Map.has_key?(payload, "select"),
        do: socket |> Editing.select(payload["select"]) |> Editing.push_selection(),
        else: socket

    socket =
      case payload["step"] do
        nil -> socket
        n -> socket |> assign(guide_step: n) |> Checks.replay_step()
      end

    # The tab only when it changes: the Assemble tab again would restart the step.
    tab =
      case payload["tab"] do
        "print" -> if socket.assigns.tab != "print", do: "print"
        "laser" -> if socket.assigns.sheet != "laser", do: "laser"
        tab -> if tab != socket.assigns.tab, do: tab
      end

    socket =
      case payload["texture"] do
        false -> ToolPanels.close_texture(socket)
        %{"object" => id} = t -> ToolPanels.open_texture(socket, id, t["params"] || %{})
        _ -> socket
      end

    socket =
      case payload["color"] do
        false -> ToolPanels.close_coloring(socket)
        %{"object" => id} = c -> ToolPanels.open_coloring(socket, id, c["strokes"])
        _ -> socket
      end

    socket =
      case payload["curve_split"] do
        false -> ToolPanels.close_curve_split(socket)
        %{"object" => id} = c -> ToolPanels.open_curve_split(socket, id, c["params"] || %{})
        _ -> socket
      end

    view = payload |> Map.take(~w(camera section explode t select)) |> Map.put("tab", tab)

    if view == %{"tab" => nil},
      do: {:noreply, socket},
      else: {:noreply, push_event(socket, "viewer:show", view)}
  end

  # Main's scene stays in the page assigns. Only this bounded state belongs to a draft.
  def push_main(%{assigns: %{print_view: source}} = socket, _event, _payload)
      when source != nil,
      do: socket

  def push_main(%{assigns: %{area: area}} = socket, _event, _payload) when area != nil,
    do: socket

  def push_main(socket, event, payload), do: push_event(socket, event, payload)

  def canvas_mode?(a),
    do: !!(a.texture || a.coloring || a.curve_split || a.tab in ~w(assemble print))

  defp held?(a),
    do:
      a.director_blocked or a.tab not in ~w(chat area tune checks) or a.sheet != nil or
        a.trace_open or
        a.fit_claim != nil or
        canvas_mode?(a)

  def area_by_hand(socket),
    do: socket |> assign(area_by_hand: socket.assigns.agent in [:running, :stopping]) |> publish()

  defp area_now, do: System.monotonic_time(:millisecond)

  def reload_areas(socket) do
    project = socket.assigns.project

    areas =
      if Clay.Hosted.enabled?() do
        []
      else
        Drafts.list(project)
        |> Enum.sort_by(&{&1["at"], &1["id"]})
        |> Enum.map(&%{id: &1["id"], name: &1["name"]})
      end

    socket = assign(socket, areas: areas)

    if is_nil(socket.assigns.print_view) && socket.assigns.area &&
         !Map.has_key?(socket.assigns.area, :proposal) &&
         not Enum.any?(areas, &(&1.id == socket.assigns.area.id)),
       do: socket |> show_main() |> publish() |> put_flash(:info, "That draft is gone"),
       else: socket
  end

  def show_main(%{assigns: %{area: nil}} = socket), do: socket

  def show_main(socket) do
    a = socket.assigns
    tune_id = get_in(a.area, [:tune, :tune_id])
    keep_tune? = a.tab == "tune" and Scene.get(a.scene, tune_id) != nil
    back = if keep_tune?, do: "tune", else: a.area.back

    socket
    |> assign(area: nil, tab: back)
    |> then(fn socket ->
      if keep_tune?, do: Editing.load_params(assign(socket, tune_id: tune_id)), else: socket
    end)
    |> push_main("viewer:scene", a.manifest || %{"objects" => []})
    |> Editing.push_selection()
    |> push_event("viewer:camera", %{view: "fit", director: true})
  end

  defp comparison_proposal(socket, id) do
    round = socket.assigns.comparison

    if round,
      do:
        Enum.find(
          round.proposals,
          &(is_binary(id) && "proposal-#{&1.id}" == id && &1.project != nil)
        )
  end

  def area_manifest(_project, %{proposal: proposal}), do: Compare.manifest(proposal.project)

  def area_manifest(project, area),
    do: Drafts.viewer_manifest(project, area.id) || %{"objects" => []}

  def read_area(_parent, %{proposal: %{project: project}}) do
    with {:ok, scene} <- Scene.read(project), do: {:ok, project, scene}
  end

  def read_area(parent, area) do
    with {:ok, project} <- Drafts.project(parent, area.id),
         {:ok, scene} <- Drafts.read_scene(project),
         do: {:ok, project, scene}
  end

  @doc false
  def comparison_view(socket, nil), do: show_main(socket)

  def comparison_view(socket, proposal) do
    a = socket.assigns

    with {:ok, project} <- Projects.get(a.current_scope, proposal.project_id),
         true <- project.parent_id == a.project.id,
         {:ok, scene} <- Scene.read(project) do
      manifest = Compare.manifest(project)

      tune_id =
        if a.area && a.area.id == "proposal-#{proposal.id}", do: get_in(a.area, [:tune, :tune_id])

      tune = TunePanel.state(project, scene, nil, tune_id)

      tune =
        Map.merge(tune, %{
          project: project,
          objects: scene.objects,
          bboxes: Map.new(manifest["objects"] || [], &{&1["id"], &1["bbox"]})
        })

      area =
        %{
          id: "proposal-#{proposal.id}",
          name: Compare.label(proposal),
          proposal: %{proposal | project: project},
          version: manifest["version"],
          back: if(a.area, do: a.area.back, else: a.tab),
          objects: manifest["objects"] || [],
          options: [],
          tune: tune,
          rendering?: false
        }
        |> Map.put(:checks, check_reports(project))

      first? = is_nil(a.area) || a.area.id != area.id

      socket =
        socket
        |> assign(
          area: area,
          tab: if(a.tab in ~w(chat area tune checks), do: a.tab, else: "chat")
        )
        |> push_event("viewer:scene", manifest)

      if first?,
        do:
          socket
          |> push_event("viewer:select", %{id: nil})
          |> push_event("viewer:camera", %{view: "fit", director: true}),
        else: socket
    else
      _ -> put_flash(socket, :error, "This proposal is no longer available")
    end
  end

  def print_source_view(socket, id) do
    tab = socket.assigns.tab

    socket =
      case id do
        "proposal-" <> proposal_id ->
          case Clay.Repo.get(Clay.Proposals.Proposal, proposal_id) do
            nil -> push_event(socket, "viewer:scene", %{"objects" => []})
            proposal -> comparison_view(socket, proposal)
          end

        _ ->
          case Drafts.get(socket.assigns.project, id) do
            {:ok, _} -> show_area(socket, id, false)
            _ -> push_event(socket, "viewer:scene", %{"objects" => []})
          end
      end

    socket |> assign(tab: tab) |> push_event("viewer:plates", %{on: false})
  end

  defp show_area(socket, id, render? \\ true) do
    with {:ok, meta} <- Drafts.get(socket.assigns.project, id),
         project = Drafts.project(socket.assigns.project, meta),
         {:ok, scene} <- Drafts.read_scene(project) do
      a = socket.assigns
      back = if a.area, do: a.area.back, else: a.tab
      tab = if a.tab in ~w(chat area tune checks), do: a.tab, else: "area"

      area =
        %{
          id: id,
          name: meta["name"],
          version: nil,
          back: back,
          objects: [],
          options: [],
          tune: %{},
          rendering?: false
        }
        |> Map.put(:checks, check_reports(project))

      socket =
        socket
        |> assign(area: area, tab: tab, sheet: nil, trace_open: false, fit_claim: nil)
        |> refresh_area(true)

      socket =
        socket
        |> push_event("viewer:select", %{id: nil})
        |> push_event("viewer:camera", %{view: "fit", director: true})

      # A partial manifest that no render holds died with its page: draw it again.
      dead? =
        match?(%{"rendering" => true}, Drafts.viewer_manifest(a.project, id)) and
          not socket.assigns.area.rendering?

      if render? and (dead? or not Drafts.rendered?(a.project, id)) and scene.objects != [] do
        socket
        |> assign(area: %{socket.assigns.area | rendering?: true})
        |> start_async({:area_render, id}, fn ->
          Clay.MCP.DraftCalls.with_slot(fn ->
            Assembly.render(project, views: false)
          end)
        end)
      else
        socket
      end
    else
      {:error, message} -> put_flash(socket, :error, message)
      _ -> socket
    end
  end

  defp refresh_area(socket, force \\ false)

  defp refresh_area(%{assigns: %{area: nil}} = socket, _force), do: socket

  defp refresh_area(%{assigns: %{area: %{proposal: proposal}}} = socket, _force),
    do: comparison_view(socket, proposal)

  defp refresh_area(socket, force) do
    a = socket.assigns

    with {:ok, project} <- Drafts.project(a.project, a.area.id),
         {:ok, scene} <- Drafts.read_scene(project) do
      manifest = Drafts.viewer_manifest(a.project, a.area.id) || %{"objects" => []}
      tune_id = get_in(a.area, [:tune, :tune_id])
      tune = TunePanel.state(project, scene, nil, tune_id)

      tune =
        Map.merge(tune, %{
          project: project,
          objects: scene.objects,
          bboxes: Map.new(manifest["objects"] || [], &{&1["id"], &1["bbox"]})
        })

      options = area_options(a.project, a.area.id)

      area =
        %{
          a.area
          | version: manifest["version"],
            objects: manifest["objects"] || [],
            # A partial manifest is live only while a render holds the draft's lock.
            rendering?: manifest["rendering"] == true and Assembly.busy?(project),
            options: options,
            tune: tune
        }
        |> Map.put(:checks, check_reports(project))

      socket = assign(socket, area: area)

      if force or manifest["version"] != a.area.version,
        do: push_event(socket, "viewer:scene", with_main_ghosts(manifest, a.manifest)),
        else: socket
    else
      {:error, message} -> socket |> reload_areas() |> put_flash(:error, message)
      _ -> reload_areas(socket)
    end
  end

  defp check_reports(project),
    do: %{
      mechanics: Clay.Mechanics.report(project),
      printability: Assembly.printability_results(project),
      export: Clay.Export.last(project)
    }

  defp area_options(project, id) do
    project
    |> Chat.area_items(id, 200)
    |> Enum.reverse()
    |> Enum.find(&(&1["source"] == "variants"))
    |> option_rows()
  end

  def area_item_arrived(
        %{assigns: %{area: %{id: id} = area}} = socket,
        %{"source" => "variants", "area_id" => id} = item
      ),
      do: assign(socket, area: %{area | options: option_rows(item)})

  def area_item_arrived(socket, _entry), do: socket

  defp option_rows(nil), do: []

  defp option_rows(item) do
    for {option, index} <- Enum.with_index(item["options"] || []) do
      picture = Enum.at(item["pictures"] || [], option["picture"] || -1)

      values =
        Enum.map_join(option["values"] || %{}, ", ", fn {key, value} ->
          "#{key}: #{if is_binary(value), do: value, else: Jason.encode!(value)}"
        end)

      item
      |> Map.delete("options")
      |> Map.put("item_id", item["id"])
      |> Map.put("id", "#{item["id"]}-#{index}")
      |> Map.put(
        "pictures",
        if(is_integer(option["picture"]) and picture, do: [picture], else: [])
      )
      |> Map.put(
        "text",
        Enum.join(
          Enum.reject([option["label"], values, option["error"]], &(&1 in [nil, ""])),
          " · "
        )
      )
    end
  end

  defp with_main_ghosts(draft_manifest, main_manifest) do
    ghosts = main_replaced_objects(main_manifest, draft_manifest)
    if ghosts == [], do: draft_manifest, else: Map.put(draft_manifest, "main_ghosts", ghosts)
  end

  defp main_replaced_objects(%{"objects" => main_objects}, %{"objects" => draft_objects})
       when is_list(main_objects) and is_list(draft_objects) do
    draft_by_id = Map.new(draft_objects, &{&1["id"], &1})

    for obj <- main_objects,
        obj["role"] == "part",
        is_binary(obj["url"]),
        draft = Map.get(draft_by_id, obj["id"]),
        draft != nil,
        part_changed?(obj, draft),
        do: obj
  end

  defp main_replaced_objects(_main, _draft), do: []

  defp part_changed?(main_obj, draft_obj) do
    comparable = fn o ->
      {o["h"] || o["url"], o["matrix"], o["color"], o["bbox"], o["visible"]}
    end

    comparable.(main_obj) != comparable.(draft_obj)
  end

  defp maybe_follow(socket, nil), do: socket

  defp maybe_follow(socket, id) do
    a = socket.assigns

    cond do
      a.agent not in [:running, :stopping] or a.area_by_hand or held?(a) -> socket
      a.area && a.area.id == id -> socket
      not valid_area?(socket, id) -> socket
      dwell_left(a) > 0 -> wait_out_dwell(socket)
      true -> socket |> moved() |> show_area(id, false) |> publish()
    end
  end

  defp moved(socket) do
    now = area_now()
    moves = Enum.filter(socket.assigns.director_moves, &(now - &1 < 60_000))
    assign(socket, area_moved_at: now, director_moves: moves ++ [now])
  end

  defp dwell_left(a) do
    now = area_now()
    moves = Enum.filter(a.director_moves, &(now - &1 < 60_000))

    gap =
      if a.area_moved_at,
        do: Application.get_env(:clay, :area_follow_dwell_ms, 2_500) - (now - a.area_moved_at),
        else: 0

    cap = if length(moves) >= 8, do: hd(moves) + 60_000 - now, else: 0
    max(0, max(gap, cap))
  end

  defp wait_out_dwell(%{assigns: %{area_follow_due: true}} = socket), do: socket

  defp wait_out_dwell(socket) do
    token = make_ref()
    timer = Process.send_after(self(), {:area_follow_due, token}, dwell_left(socket.assigns))
    assign(socket, area_follow_due: true, area_follow_timer: timer, area_follow_token: token)
  end

  defp return_after_copy(socket) do
    a = socket.assigns

    if a.agent in [:running, :stopping] and not a.area_by_hand and not held?(a) do
      if a.area_follow_timer, do: Process.cancel_timer(a.area_follow_timer)

      tab = if a.tab in ~w(chat tune), do: a.tab, else: (a.area && a.area.back) || a.tab

      socket
      |> show_main()
      |> assign(
        tab: tab,
        area_moved_at: area_now(),
        area_agent: nil,
        area_follow_due: false,
        area_follow_timer: nil,
        area_follow_token: nil
      )
      |> publish()
    else
      socket
    end
  end

  def clear_area_follow(socket) do
    if socket.assigns.area_follow_timer,
      do: Process.cancel_timer(socket.assigns.area_follow_timer)

    assign(socket,
      director_moves: [],
      director_generations: %{},
      director_sheet_feed: nil,
      director_view: nil,
      area_agent: nil,
      area_by_hand: false,
      director_blocked: false,
      area_print_pick: nil,
      area_moved_at: nil,
      area_follow_due: false,
      area_follow_timer: nil,
      area_follow_token: nil
    )
  end

  def resume_area(socket) do
    socket = restore_area(socket)
    publish(socket)
  end

  defp restore_area(socket) do
    if connected?(socket) and socket.assigns.agent in [:running, :stopping] and
         not Clay.Hosted.enabled?() do
      recent = get_in(socket.assigns, [:turn, "pad", "recent"]) || []

      case held_area(socket) do
        {"main", held} ->
          assign(socket, area_by_hand: held)

        {id, held} when is_binary(id) ->
          socket
          |> assign(area_by_hand: held)
          |> show_area(id)

        _ ->
          case List.last(recent) do
            %{"area_id" => id} when is_binary(id) ->
              socket |> assign(area_agent: id) |> maybe_follow(id)

            _ ->
              socket
          end
      end
    else
      socket
    end
  end

  defp held_area(socket) do
    with hold when is_binary(hold) <- socket.assigns.area_resume_hold,
         {:ok, %{"project" => project, "turn" => turn, "area" => id}} <- Jason.decode(hold),
         true <-
           project == socket.assigns.project.id and turn == socket.assigns.area_turn and
             is_binary(turn),
         true <- valid_feed?(socket, id) do
      decoded = Jason.decode!(hold)
      {feed_area(id), Map.get(decoded, "held", true) == true}
    else
      _ -> nil
    end
  end
end
