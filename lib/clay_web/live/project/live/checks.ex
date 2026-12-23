defmodule ClayWeb.Project.Live.Checks do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: ClayWeb.Endpoint, router: ClayWeb.Router
  alias Clay.Agent
  alias Clay.Assembly
  alias Clay.Jobs
  alias ClayWeb.SceneActions
  alias ClayWeb.Project.Live.Feeds
  alias ClayWeb.Project.Live.Editing
  alias ClayWeb.Project.Live.Shared
  alias ClayWeb.ProjectLive
  require Logger

  # ---- assemble: the guide (docs/ASSEMBLY.md 5.2) ------------------------------

  def init(socket) do
    assign(socket,
      fit: nil,
      fit_basis: nil,
      guide: nil,
      guide_step: 0,
      fit_focus: 0,
      fit_pick: nil,
      checks_loading: false
    )
  end

  def load(socket) do
    if connected?(socket),
      do: refresh(socket),
      else: assign(socket, printability: %{})
  end

  def refresh(socket),
    do: assign(socket, printability: Assembly.printability_results(socket.assigns.project))

  def refresh_findings(%{assigns: %{tab: "checks", area: nil}} = socket) do
    socket
    |> load_guide()
    |> assign(
      export: Clay.Export.last(socket.assigns.project),
      printability: Assembly.printability_results(socket.assigns.project)
    )
  end

  def refresh_findings(socket), do: socket

  def handle_project_event("guide_step", %{"n" => n}, socket) do
    case Integer.parse(to_string(n)) do
      {n, _} -> {:noreply, socket |> assign(guide_step: n) |> clamp_step() |> push_guide()}
      :error -> {:noreply, socket}
    end
  end

  def handle_project_event("guide_replay", _, socket),
    do: {:noreply, push_guide(socket, replay: true)}

  def handle_project_event("viewer:guide_tap", %{"dir" => dir}, socket) do
    step = socket.assigns.guide_step + if(dir == "next", do: 1, else: -1)
    {:noreply, socket |> assign(guide_step: step) |> clamp_step() |> push_guide()}
  end

  def handle_project_event("guide_check", _, socket) do
    project = socket.assigns.project
    Jobs.start(project.id, "assembly check", fn _update -> Clay.Guide.check(project) end)
    {:noreply, assign(socket, jobs: Jobs.list(project.id))}
  end

  def handle_project_event("guide_make", _, socket) do
    project = socket.assigns.project
    Jobs.start(project.id, "guide", &Clay.Guide.make(project, &1))
    {:noreply, assign(socket, jobs: Jobs.list(project.id))}
  end

  def handle_project_event("guide_ask", _, socket) do
    case socket.assigns.guide do
      %{issues: [_ | _] = issues} ->
        lines =
          Enum.map(
            issues,
            &"- #{&1["message"]} [#{&1["code"]}#{if &1["state"], do: ", #{&1["state"]}"}]"
          )

        Agent.send_message(socket.assigns.project.id, """
        The assembly check found problems:
        #{Enum.join(lines, "\n")}

        Fix each one, or ask me with ask_user where it's my call. Then run check_assembly again and update the assembly guide.
        """)

        {:noreply, socket |> assign(tab: "chat") |> push_event("viewer:guide", %{on: false})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_project_event("printability", %{"id" => id}, socket) do
    project = socket.assigns.project

    {:noreply,
     socket
     |> update(:printability, &Map.put(&1, id, :running))
     |> start_async({:printability, id}, fn -> Assembly.printability(project, id) end)}
  end

  # ---- scene: fit check ------------------------------------------------------

  def handle_project_event("check_fit", _, %{assigns: %{fit: :running}} = socket),
    do: {:noreply, socket}

  def handle_project_event("check_fit", _, socket) do
    project = socket.assigns.project

    socket =
      assign(socket,
        fit: :running,
        fit_pick: nil,
        fit_basis: {scene_basis(socket.assigns.objects), nil}
      )

    {:noreply, start_async(socket, :fit, fn -> Assembly.check_fit(project) end)}
  end

  def handle_project_event("fit_close", _, socket), do: {:noreply, assign(socket, fit: nil)}

  # The viewer's collision warning: show the fit check behind it, running one when this
  # page has none (after a reload only the manifest's labels are left).
  def handle_project_event("viewer:alerts", _, socket) do
    socket =
      socket |> Shared.set_tab("objects") |> assign(fit_focus: socket.assigns.fit_focus + 1)

    if socket.assigns.fit,
      do: {:noreply, socket},
      else: ProjectLive.handle_event("check_fit", %{}, socket)
  end

  def handle_project_event("fit_pair", params, socket) do
    a = socket.assigns

    if is_nil(a.area) and is_map(a.fit) and
         not fit_stale?(a.fit, a.fit_basis, a.objects, a.manifest) and
         Enum.any?(
           a.fit["pairs"] || [],
           &(&1["other"] == params["id"] and &1["part"] == params["part"])
         ) do
      show_fit_pair(params, socket)
    else
      {:noreply, socket}
    end
  end

  def handle_project_event("fit_ask", _, socket) do
    case socket.assigns.fit do
      %{"pairs" => pairs} = report ->
        problems =
          for p <- pairs, p["status"] != "ok" do
            "- #{p["other"]} against #{p["part"]}: #{p["status"]}, #{fit_numbers(p)}"
          end

        Agent.send_message(socket.assigns.project.id, """
        The fit check found problems:
        #{Enum.join(problems, "\n")}

        #{report["verdict"]}

        Fix the parts so every fixture seats with its clearance and comes out along its path, then check the fit again.
        """)

        {:noreply, assign(socket, tab: "chat")}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_project_event(event, _params, socket) do
    Logger.warning("unhandled Checks event #{inspect(event)}")
    {:noreply, socket}
  end

  defp show_fit_pair(%{"id" => id} = params, socket) do
    t =
      case SceneActions.num(params["t"] || "") do
        {:ok, t} -> t
        :error -> 0
      end

    # The view shows the pair at its worst moment; the mover's inspector opens in Objects.
    socket = socket |> Editing.select(id) |> assign(fit_pick: "#{id}__#{params["part"]}")
    {:noreply, socket |> Editing.push_selection() |> push_event("viewer:t", %{t: t})}
  end

  def info({:printability, :updated}, socket),
    do:
      {:noreply,
       assign(socket, printability: Assembly.printability_results(socket.assigns.project))}

  def info({:mechanics, _report}, socket), do: {:noreply, refresh_guide(socket)}

  def info({:guide, _guide}, socket), do: {:noreply, refresh_guide(socket)}

  defp refresh_guide(%{assigns: %{tab: "checks"}} = socket), do: load_guide(socket)

  defp refresh_guide(%{assigns: %{tab: "assemble"}} = socket),
    do: socket |> load_guide() |> push_guide()

  defp refresh_guide(socket), do: socket

  def replay_step(%{assigns: %{tab: "assemble"}} = socket),
    do: socket |> load_guide() |> push_guide(replay: true)

  def replay_step(socket), do: socket

  def load_guide(socket) do
    socket |> assign(guide: Clay.Guide.status(socket.assigns.project)) |> clamp_step()
  end

  def load_checks_async(socket) do
    if connected?(socket) and is_nil(socket.assigns.area) do
      project = socket.assigns.project

      socket
      |> assign(checks_loading: true)
      |> start_async(:checks_load, fn ->
        {Clay.Guide.status(project), Clay.Export.last(project)}
      end)
    else
      socket
      |> load_guide()
      |> assign(export: Clay.Export.last(socket.assigns.project), checks_loading: false)
    end
  end

  defp clamp_step(socket) do
    total = length(get_in(socket.assigns, [:guide, :guide, "steps"]) || [])
    assign(socket, guide_step: socket.assigns.guide_step |> min(total) |> max(1))
  end

  def push_guide(socket, opts \\ []) do
    case socket.assigns do
      %{tab: "assemble", guide: %{guide: %{"steps" => [_ | _]} = guide}, guide_step: n} ->
        payload = Clay.Guide.viewer_payload(guide, n)

        payload =
          if opts[:replay], do: Map.put(payload, "replay", System.unique_integer()), else: payload

        push_event(socket, "viewer:guide", payload)

      _ ->
        push_event(socket, "viewer:guide", %{on: false})
    end
  end

  def async(:checks_load, result, socket) do
    case result do
      {:ok, {guide, export}} ->
        {:noreply,
         socket
         |> assign(guide: guide, export: export, checks_loading: false)
         |> clamp_step()}

      {:exit, _reason} ->
        {:noreply, assign(socket, checks_loading: false)}
    end
  end

  def async(:fit, result, socket) do
    fit =
      case result do
        {:ok, {:ok, report}} -> Shared.string_keys(report)
        {:ok, {:error, message}} -> {:error, to_string(message)}
        {:exit, reason} -> {:error, Exception.format_exit(reason)}
      end

    # check_fit renders first and broadcasts that manifest before it returns, so the
    # manifest here is the geometry the check saw.
    basis =
      with {scene, nil} <- socket.assigns.fit_basis,
           do: {scene, manifest_basis(socket.assigns.manifest)}

    {:noreply,
     socket
     |> assign(fit: fit, fit_basis: basis)
     |> Feeds.push_main("viewer:notice", fit_notice(fit))}
  end

  def async({:printability, id}, result, socket) do
    value =
      case result do
        {:ok, {:ok, report}} -> {:ok, Shared.string_keys(report)}
        {:ok, {:error, message}} -> {:error, to_string(message)}
        {:exit, reason} -> {:error, Exception.format_exit(reason)}
      end

    {:noreply, update(socket, :printability, &Map.put(&1, id, value))}
  end

  # What a fit check reads: each object's role, source, pin, pose, path and clearance (not
  # its name, colour or visibility), then each rendered object's geometry and world pose. A
  # manifest url changes whenever its STL does, so a slider that rewrote a .scad counts.
  defp scene_basis(objects),
    do:
      Enum.map(
        objects,
        &{&1.id, &1.role, &1.source, &1.parent, &1.anchor, &1.transform, &1.motion, &1.clearance}
      )

  defp manifest_basis(manifest),
    do:
      for(
        o <- (manifest && manifest["objects"]) || [],
        do: {o["id"], o["url"], o["matrix"], o["frames"]}
      )

  def fit_stale?(fit, {scene, rendered}, objects, manifest) when is_map(fit),
    do: scene != scene_basis(objects) or rendered != manifest_basis(manifest)

  def fit_stale?(fit, _basis, _objects, _manifest) when is_map(fit), do: true
  def fit_stale?(_fit, _basis, _objects, _manifest), do: false

  @doc "Bind an advisory action to this feed's checked mesh, never just its object ID."
  def target(project, feed, rows, report, id) do
    with %{} <- report,
         false <- report["stale"] == true,
         hash when is_binary(hash) <- report["input_hash"] || report["render_key"],
         %{"h" => h, "url" => url} = row when is_binary(h) and is_binary(url) <-
           Enum.find(rows, &(&1["id"] == id)),
         false <- row["ghost"] == true do
      Map.merge(Map.take(row, ~w(id h url matrix frames)), %{
        "project" => project.id,
        "feed" => feed,
        "checked_hash" => hash,
        "stale" => false
      })
    else
      _ -> nil
    end
  end

  defp fit_notice({:error, _}), do: %{text: "The fit check failed", kind: "error"}

  defp fit_notice(%{"pairs" => pairs}) do
    case Enum.frequencies_by(pairs, & &1["status"]) do
      %{"interferes" => n} ->
        %{text: "#{n} #{if n == 1, do: "collision", else: "collisions"} found", kind: "error"}

      %{"tight" => n} ->
        %{
          text: "Fits, but #{n} #{if n == 1, do: "pair is", else: "pairs are"} tight",
          kind: "info"
        }

      _ ->
        %{text: "Everything fits", kind: "ok"}
    end
  end

  defp fit_notice(_fit), do: %{text: "Fit check done", kind: "info"}

  defp fit_numbers(pair) do
    [
      is_number(pair["max_interference_mm3"]) && pair["max_interference_mm3"] > 0 &&
        "#{Shared.fmt(pair["max_interference_mm3"])} mm³ overlap at t = #{pair["worst_t"]}",
      is_number(pair["min_clearance_mm"]) && "min clearance #{pair["min_clearance_mm"]} mm"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end
end
