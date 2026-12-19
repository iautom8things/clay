defmodule ClayWeb.Project.Live.Checks do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: ClayWeb.Endpoint, router: ClayWeb.Router
  alias Clay.Agent
  alias Clay.Assembly
  alias Clay.FitClaims
  alias Clay.Jobs
  alias Clay.Pipeline
  alias ClayWeb.SceneActions
  alias ClayWeb.Project.Live.Feeds
  alias ClayWeb.Project.Live.Editing
  alias ClayWeb.Project.Live.Media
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
      fit_claim: nil,
      checks_loading: false
    )
  end

  def load(socket) do
    if connected?(socket),
      do: refresh(socket),
      else: assign(socket, printability: %{}, fit_claims: nil)
  end

  def refresh(socket) do
    socket
    |> assign(printability: Assembly.printability_results(socket.assigns.project))
    |> reload_fit_claims()
  end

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

  # ---- fit or it's free ---------------------------------------------------------

  def handle_project_event("fit_claim_open", _, %{assigns: %{fit_claims: nil}} = socket),
    do: {:noreply, socket}

  def handle_project_event("fit_claim_open", %{"id" => id}, socket) do
    project = socket.assigns.project

    {:noreply,
     assign(socket,
       fit_claim: %{
         part: id,
         name: FitClaims.part_name(project, id),
         checking: false,
         error: nil,
         photos: [],
         active_photo: nil
       }
     )}
  end

  def handle_project_event(
        "fit_claim_pick_photo",
        %{"path" => photo},
        %{assigns: %{fit_claim: %{part: part, photos: photos} = claim}} = socket
      )
      when is_binary(photo) do
    if photo in photos do
      %{current_scope: scope, project: project} = socket.assigns

      {:noreply,
       socket
       |> assign(fit_claim: %{claim | active_photo: photo, checking: true, error: nil})
       |> start_async(:fit_claim, fn -> FitClaims.open(scope, project, part, photo) end)}
    else
      {:noreply, socket}
    end
  end

  def handle_project_event("fit_claim_pick_photo", _, socket), do: {:noreply, socket}

  def handle_project_event(
        "fit_claim_remove_photo",
        %{"path" => photo},
        %{assigns: %{fit_claim: %{} = claim}} = socket
      )
      when is_binary(photo) do
    photos = Enum.reject(claim.photos, &(&1 == photo))
    active = if claim.active_photo == photo, do: List.first(photos), else: claim.active_photo
    {:noreply, assign(socket, fit_claim: %{claim | photos: photos, active_photo: active})}
  end

  def handle_project_event("fit_claim_remove_photo", _, socket), do: {:noreply, socket}

  def handle_project_event("fit_claim_describe", %{"id" => id}, socket),
    do: {:noreply, describe_fix(socket, id)}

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

  def async(:fit_claim, result, %{assigns: %{fit_claim: claim}} = socket) do
    case {result, claim} do
      {{:ok, {:ok, opened}}, _} ->
        name = FitClaims.part_name(socket.assigns.project, opened.part_id)

        {:noreply,
         socket
         |> assign(fit_claim: nil)
         |> reload_fit_claims()
         |> describe_fix(opened.part_id)
         |> Shared.show_toast("Fit claim open for #{name}")}

      {_, nil} ->
        {:noreply, reload_fit_claims(socket)}

      {{:ok, {:error, message}}, claim} ->
        {:noreply, assign(socket, fit_claim: %{claim | checking: false, error: message})}

      {{:exit, reason}, claim} ->
        {:noreply,
         assign(socket,
           fit_claim: %{
             claim
             | checking: false,
               error: "The photo check stopped: #{Exception.format_exit(reason)}"
           }
         )}
    end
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

  # Hosted, the photo is staged and the worker checks it; the claim opens (or
  # not) with a fit_claim chat entry from FitClaims.Hosted.
  def fit_photo_uploaded(entry, %{assigns: %{fit_claim: %{part: part} = claim}} = socket)
      when entry.done? do
    if Clay.Hosted.enabled?(),
      do: {:noreply, stage_fit_photo(socket, part, claim)},
      else: open_fit_claim(entry, socket, part, claim)
  end

  def fit_photo_uploaded(entry, %{assigns: %{fit_claim: nil}} = socket) do
    {:noreply, if(entry.done?, do: cancel_upload(socket, :fit_photo, entry.ref), else: socket)}
  end

  def fit_photo_uploaded(_entry, socket), do: {:noreply, socket}

  defp open_fit_claim(entry, socket, part, claim) do
    %{current_scope: scope, project: project} = socket.assigns

    stored =
      consume_uploaded_entry(socket, entry, fn %{path: tmp} ->
        {:ok, Pipeline.store_upload(project, tmp, entry.client_name)}
      end)

    case stored do
      path when is_binary(path) ->
        photo = Path.relative_to(path, project.dir)
        photos = Enum.uniq((claim[:photos] || []) ++ [photo])

        if claim.checking do
          {:noreply,
           assign(socket,
             fit_claim: %{claim | photos: photos},
             media: Media.photos(project)
           )}
        else
          {:noreply,
           socket
           |> assign(
             fit_claim: %{
               claim
               | photos: photos,
                 active_photo: photo,
                 checking: true,
                 error: nil
             },
             media: Media.photos(project)
           )
           |> start_async(:fit_claim, fn -> FitClaims.open(scope, project, part, photo) end)}
        end

      {:error, message} ->
        {:noreply, assign(socket, fit_claim: %{claim | error: message})}
    end
  end

  # The job hands the photo to the design session, and outlives this page.
  defp stage_fit_photo(socket, part, claim) do
    project = socket.assigns.project

    case consume_uploaded_entries(socket, :fit_photo, fn metadata, entry ->
           {:ok, FitClaims.PhotoJob.stage(project, metadata, entry, part)}
         end) do
      [:ok] -> assign(socket, fit_claim: %{claim | checking: true, error: nil})
      _ -> assign(socket, fit_claim: %{claim | error: "The photo didn't upload. Try again."})
    end
  end

  # A hosted claim's answer arrives in the chat; the sheet waiting on it closes
  # on an open claim and shows why on a refusal.
  def fit_claim_notice(
        %{assigns: %{fit_claim: %{part: part, checking: true} = claim}} = socket,
        %{"kind" => "fit_claim", "part" => part, "opened" => opened} = entry
      ) do
    if opened do
      socket
      |> assign(fit_claim: nil)
      |> reload_fit_claims()
      |> describe_fix(part)
      |> Shared.show_toast(entry["title"])
    else
      assign(socket, fit_claim: %{claim | checking: false, error: entry["text"]})
    end
  end

  def fit_claim_notice(socket, %{"kind" => "fit_claim"}), do: reload_fit_claims(socket)

  def fit_claim_notice(socket, _entry), do: socket

  def fit_claims(project, allowance),
    do: if(allowance.managed? and FitClaims.offered?(), do: FitClaims.by_part(project))

  def reload_fit_claims(socket),
    do: assign(socket, fit_claims: fit_claims(socket.assigns.project, socket.assigns.allowance))

  # The claim is the user's word that the part didn't fit; the composer asks them how.
  defp describe_fix(socket, id) do
    name = FitClaims.part_name(socket.assigns.project, id)

    socket
    |> assign(
      composer: to_form(%{"text" => "The printed #{name} didn't fit: "}),
      tab: "chat",
      sheet: nil
    )
    |> push_event("composer:focus", %{})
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
