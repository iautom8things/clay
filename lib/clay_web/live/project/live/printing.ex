defmodule ClayWeb.Project.Live.Printing do
  @moduledoc false
  require Logger
  import Phoenix.Component
  import Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: ClayWeb.Endpoint, router: ClayWeb.Router
  alias Clay.Jobs
  alias Clay.Plates
  alias Clay.Settings
  alias Clay.Studio
  alias ClayWeb.Project.Live.Shared

  @tabs ~w(chat objects tune media assemble print)

  def init(socket) do
    assign(socket,
      export: nil,
      print_source: "main",
      print_sources: [],
      print_job: nil,
      print_arm_job: nil,
      print_package: nil,
      print_view: nil,
      print_auto_slice: false,
      plates: nil,
      plate: 1,
      plates_undo: nil,
      plates_follow: nil,
      plates_dismissed: nil,
      print_back: "objects",
      print_printers: [],
      print_printer: nil,
      print_read_only: false,
      laser: nil
    )
  end

  # Print loads on entry, after the central guards permit it.
  def load(socket), do: enter_print_mode(socket)
  def refresh(socket), do: refresh_plates(socket)

  def handle_project_event("slicer", _, socket) do
    project = socket.assigns.project

    Jobs.start(project.id, "slicer", fn update ->
      update.(stage: "opening in Bambu Studio")

      case if(socket.assigns.export && socket.assigns.export["export_id"],
             do: Clay.Export.open_report(project, socket.assigns.export["export_id"]),
             else: Studio.open_in_slicer(project)
           ) do
        {:ok, :already_open} ->
          {:ok, "Bambu Studio on the Mac already has it open: reopen it there for the latest"}

        {:ok, path} ->
          {:ok, "opened #{Path.basename(path)} in Bambu Studio on the Mac"}

        error ->
          error
      end
    end)

    {:noreply, assign(socket, jobs: Jobs.list(project.id))}
  end

  # Print (the header's button, the menu, the URL's old Print sheet) opens Print mode.
  def handle_project_event("export_open", _, socket) do
    a = socket.assigns

    source =
      if a.area && a.area_print_pick == a.area.id && !Map.has_key?(a.area, :proposal),
        do: a.area.id,
        else: "main"

    socket =
      assign(socket,
        print_source: source,
        print_job: nil,
        print_arm_job: nil,
        print_package: nil
      )

    {:noreply,
     if(a.tab == "print", do: enter_print_mode(socket), else: Shared.set_tab(socket, "print"))}
  end

  def handle_project_event("export_unsliced", _, socket) do
    a = socket.assigns
    project = a.project

    cond do
      Clay.Hosted.enabled?() ->
        {:noreply, put_flash(socket, :info, ClayWeb.ChatOnly.hint())}

      Clay.Allowance.for_tenant(project.tenant_id).read_only? ->
        {:noreply, put_flash(socket, :error, "Your projects are read-only.")}

      true ->
        source =
          if a.tab == "print" do
            a.print_source
          else
            if a.area && a.area_print_pick == a.area.id && !Map.has_key?(a.area, :proposal),
              do: a.area.id,
              else: "main"
          end

        id = Clay.Export.start(project, source: source, slice: false)

        socket =
          socket
          |> assign(
            print_source: source,
            print_job: id,
            print_arm_job: id,
            print_package: nil,
            print_auto_slice: false,
            jobs: Jobs.list(project.id)
          )

        socket =
          if a.tab == "print" do
            socket
          else
            %{current_scope: scope, tab: was} = socket.assigns

            socket
            |> assign(
              tab: "print",
              print_back: if(was in @tabs, do: was, else: "objects"),
              print_printers: printer_options(scope),
              print_sources: source_options(socket),
              print_printer: Settings.default_printer(project),
              print_read_only: false,
              export: source_report(socket),
              sheet: nil
            )
            |> push_patch(to: ~p"/p/#{project.id}?tab=print")
          end

        {:noreply, socket}
    end
  end

  def handle_project_event("print_source", %{"source" => id}, socket) do
    case Clay.Export.source(socket.assigns.project, id) do
      {:ok, _, _} ->
        {:noreply,
         socket
         |> assign(print_source: id, print_job: nil, print_package: nil, export: nil, plates: nil)
         |> enter_print()}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_project_event(
        event,
        params,
        %{assigns: %{export: %{"scope" => "replacement"} = report}} = socket
      )
      when event in ["plates_arrange", "plates_printer", "plates_retry"] do
    opts = [predecessor: report["export_id"], printer: params["printer"] || report["printer_id"]]
    id = Clay.Export.start(socket.assigns.project, opts)
    {:noreply, assign(socket, print_job: id, jobs: Jobs.list(socket.assigns.project.id))}
  end

  def handle_project_event(
        "plates_place",
        _,
        %{assigns: %{export: %{"scope" => "replacement"}}} = socket
      ),
      do: {:noreply, push_source_package(socket)}

  # ---- Print mode: the plates (Clay.Plates, DESIGN.md 7.13) ---------------------

  # A plate tapped in the viewer is already showing there; a row tapped in the panel
  # turns the viewer to it.
  def handle_project_event("plates_pick", %{"n" => n} = params, socket) do
    case plate_number(n) do
      nil ->
        {:noreply, socket}

      n ->
        socket = socket |> assign(plate: n) |> clamp_plate()
        {:noreply, if(params["viewer"], do: socket, else: push_plates(socket))}
    end
  end

  # The viewer's drop: a part dragged to a spot on a plate. The whole arrangement
  # becomes the user's. The viewer shows it already, so only a refusal answers.
  def handle_project_event(
        "plates_place",
        %{"id" => id, "plate" => n, "at" => [x, y], "turn_z" => turn},
        socket
      )
      when is_binary(id) and is_integer(n) do
    %{plates: layout, project: project, jobs: jobs} = socket.assigns

    if is_nil(layout) or laying_out?(jobs) do
      {:noreply, push_plates(socket)}
    else
      case Plates.place(project, layout, id, n, [x, y], turn) do
        {:ok, layout} ->
          n = Plates.plate_of(layout, id)
          socket = assign(socket, plates: layout, plate: n, export: source_report(socket))

          # A second colour on a plate needs a prime tower, which the planner places.
          {:noreply, if(Plates.needs_tower?(layout, n), do: lay_out(socket), else: socket)}

        {:error, :stale} ->
          {:noreply,
           socket
           |> lay_out()
           |> Shared.show_toast("The parts changed, so Clay is laying the plates out again")}

        {:error, message} ->
          {:noreply, socket |> push_plates() |> Shared.show_toast(Shared.upcase_first(message))}
      end
    end
  end

  def handle_project_event("plates_place", _, socket), do: {:noreply, push_plates(socket)}

  # Arrange: the plates go back to Clay, packed afresh. Undo puts the user's back: on
  # the toast once the plates are in, or beside the failure.
  def handle_project_event("plates_arrange", _, socket) do
    %{project: project, print_printer: printer} = socket.assigns
    undo = Plates.reset(project, printer)

    {:noreply,
     socket
     |> assign(plates_undo: undo, toast: nil, export: source_report(socket))
     |> lay_out()}
  end

  def handle_project_event("plates_undo", _, socket) do
    %{project: project, toast: toast, plates_undo: undo} = socket.assigns

    body =
      case toast do
        %{undo: {:plates, body}} -> body
        _ -> undo
      end

    Plates.restore(project, body)

    {:noreply,
     socket
     |> assign(plates_undo: nil, toast: nil, export: source_report(socket))
     |> lay_out()}
  end

  def handle_project_event("plates_retry", _, %{assigns: %{print_source: "main"}} = socket),
    do: {:noreply, lay_out(socket)}

  def handle_project_event("plates_retry", _, socket),
    do: {:noreply, socket |> assign(print_job: nil, print_package: nil) |> enter_print()}

  # The printer is the account's default printer, as a saved fit sets it.
  def handle_project_event("plates_printer", %{"printer" => id}, socket) do
    scope = socket.assigns.current_scope

    if Map.has_key?(Settings.printers(scope), id) do
      :ok = Settings.put_preferences(scope, %{"printer" => id})

      {:noreply,
       socket
       |> assign(
         plate: 1,
         print_printer: id,
         stage_printer: Settings.stage_printer(scope),
         stage_printers: Settings.stage_printers(scope),
         plates_undo: nil
       )
       |> assign(export: source_report(socket))
       |> enter_print()}
    else
      {:noreply, socket}
    end
  end

  # The too-big notice stays hidden for this project until the parts it names, their
  # sizes or the printer change.
  def handle_project_event("plates_dismiss", _, socket) do
    case Plates.overflow(socket.assigns.plates) do
      [] ->
        {:noreply, socket}

      issues ->
        key = Plates.overflow_key(issues)
        :ok = Plates.dismiss(socket.assigns.project, key)
        {:noreply, assign(socket, plates_dismissed: key)}
    end
  end

  # The Laser sheet (ClayWeb.LaserComponents, docs/LASER.md 9), the Print sheet's
  # twin: opens on the last laser export, exporting first when there is none
  # or the design changed since.
  def handle_project_event("laser_open", _, socket) do
    project = socket.assigns.project
    report = Clay.Laser.Export.last(project)

    running? =
      Enum.any?(socket.assigns.jobs, &(&1.kind == "laser" and &1.status == :running))

    if (is_nil(report) or report["stale"]) and not running? and
         !Clay.Allowance.for_tenant(project.tenant_id).read_only?,
       do: Clay.Laser.Export.start(project)

    {:noreply, assign(socket, sheet: "laser", laser: report, jobs: Jobs.list(project.id))}
  end

  def handle_project_event(event, _params, socket) do
    Logger.warning("unhandled Printing event #{inspect(event)}")
    {:noreply, socket}
  end

  def info({:print_job_started, source, id}, %{assigns: %{print_source: source}} = socket) do
    jobs = Jobs.list(socket.assigns.project.id)
    socket = assign(socket, print_job: id, jobs: jobs)

    case Enum.find(jobs, &(&1.id == id)) do
      nil -> {:noreply, socket}
      job -> {:noreply, refresh_print(socket, job)}
    end
  end

  def info({:print_job_started, _source, _id}, socket), do: {:noreply, socket}

  def info({:plates, :changed}, socket), do: {:noreply, refresh(socket)}

  # Done goes back to the tab Print came from.
  def enter_print_mode(socket) do
    %{project: project, current_scope: scope, tab: was} = socket.assigns

    socket
    |> assign(
      tab: "print",
      print_back:
        if(was == "print",
          do: socket.assigns.print_back,
          else: if(was in @tabs, do: was, else: "objects")
        ),
      print_printers: printer_options(scope),
      print_sources: source_options(socket),
      print_printer: Settings.default_printer(project),
      print_read_only: Clay.Allowance.for_tenant(project.tenant_id).read_only?,
      print_auto_slice: true,
      plates_dismissed: Plates.dismissed(project),
      export: source_report(socket),
      sheet: nil
    )
    |> enter_print()
  end

  # The cached plates when they still hold, else a layout job; the viewer shows the
  # printer's bed meanwhile.
  @doc false
  def job_report(project, source, id) do
    case Clay.Export.PrintJob.await(id) do
      {:ok, report} ->
        report

      _ ->
        # Failed packages deliberately do not advance latest-full. Find only this
        # job's verified recovery report, never a concurrent export's package.
        roots = [Clay.Export.dir(project), Clay.Project.path(project, "out/drafts")]

        Enum.find_value(roots, fn root ->
          Enum.find_value(Path.wildcard(Path.join(root, "*/report.json")), fn file ->
            case Clay.Export.get(project, file |> Path.dirname() |> Path.basename()) do
              {:ok, %{"job_id" => ^id, "source" => ^source} = report} -> report
              _ -> nil
            end
          end)
        end)
    end
  end

  def restore_source(socket, %{"tab" => "print", "source" => source} = params) do
    package = params["export"]
    changed? = source != socket.assigns.print_source or package != socket.assigns.print_package
    socket = assign(socket, print_source: source, print_package: package)

    socket =
      if changed? && socket.assigns.tab == "print",
        do: assign(socket, export: source_report(socket)),
        else: socket

    socket =
      if changed? && socket.assigns.tab == "print",
        do: socket |> source_view(source) |> restore_view(),
        else: socket

    case {package, source_report(socket)} do
      {id, nil} when is_binary(id) ->
        put_flash(
          socket,
          :error,
          "This print package is missing or changed. Retry its source to make a new package."
        )

      _ ->
        socket
    end
  end

  def restore_source(socket, %{"tab" => "print", "export" => id} = params) when is_binary(id),
    do: restore_source(socket, Map.put(params, "source", "main"))

  def restore_source(%{assigns: %{tab: "print", print_source: source}} = socket, %{
        "tab" => "print"
      })
      when source != "main" do
    socket
    |> assign(print_source: "main", print_package: nil, print_job: nil)
    |> enter_print_mode()
  end

  def restore_source(socket, %{"tab" => "print"}),
    do: assign(socket, print_source: "main", print_package: nil)

  def restore_source(socket, _), do: socket

  def leave_source(%{assigns: %{print_view: nil}} = socket), do: socket

  def leave_source(socket) do
    socket
    |> assign(print_view: nil, area: nil)
    |> push_event("viewer:scene", socket.assigns.manifest || %{"objects" => []})
    |> ClayWeb.Project.Live.Editing.push_selection()
    |> push_event("viewer:camera", %{view: "fit"})
  end

  defp source_view(socket, "main"), do: leave_source(socket)

  defp source_view(socket, source) do
    socket = assign(socket, print_view: source)

    if socket.assigns.area && socket.assigns.area.id == source do
      socket
    else
      socket
      |> assign(area: nil)
      |> ClayWeb.Project.Live.Feeds.print_source_view(source)
    end
  end

  def restore_view(%{assigns: %{print_view: nil}} = socket), do: socket

  def restore_view(socket) do
    socket
    |> push_event("viewer:plates", %{on: false})
    |> push_event("viewer:scene", %{"objects" => []})
    |> push_source_package()
  end

  defp source_report(%{assigns: %{print_package: id, print_source: source, project: project}})
       when is_binary(id) do
    case Clay.Export.get(project, id) do
      {:ok, %{"source" => ^source} = report} ->
        for_printer(report, project)

      {:ok, %{"scope" => scope} = report}
      when source == "main" and scope in ["full", "replacement"] ->
        for_printer(report, project)

      _ ->
        nil
    end
  end

  defp source_report(socket),
    do:
      Clay.Export.last_source(socket.assigns.project, socket.assigns.print_source)
      |> for_printer(socket.assigns.project)

  defp for_printer(%{"scope" => "full", "printer_id" => id} = report, project) do
    if id != Settings.default_printer(project), do: Map.put(report, "stale", true), else: report
  end

  defp for_printer(report, _project), do: report

  defp push_source_package(
         %{assigns: %{export: %{"scope" => "full", "sliced" => true}, plates: nil}} = socket
       ),
       do: socket |> assign(print_view: "main") |> push_package_view()

  defp push_source_package(%{assigns: %{export: %{"scope" => scope}}} = socket)
       when scope in ["draft", "replacement"],
       do: push_package_view(socket)

  defp push_source_package(socket), do: socket

  defp push_package_view(%{assigns: %{export: report, project: project}} = socket) do
    objects =
      for plate <- report["plates"] || [], object <- plate["objects"] || [] do
        filament =
          Enum.find(report["filaments"] || [], &(object["id"] in (&1["objects"] || []))) || %{}

        %{
          "id" => object["id"],
          "name" => object["name"],
          "role" => "part",
          "visible" => true,
          "url" => Clay.Project.url(project, Path.join(project.dir, object["stl"])),
          "color" => filament["color"],
          "matrix" => [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
        }
      end

    socket
    |> push_event("viewer:plates", %{on: false})
    |> push_event("viewer:scene", %{"version" => report["export_id"], "objects" => objects})
    |> push_event("viewer:camera", %{view: "fit"})
  end

  defp source_options(socket) do
    a = socket.assigns
    drafts = Enum.map(a.areas, &{&1.name, &1.id})

    contenders =
      if a.comparison,
        do:
          Enum.map(
            a.comparison.proposals,
            &{"Contender #{&1.model || &1.backend}", "proposal-#{&1.id}"}
          ),
        else: []

    options = [{"Main", "main"} | drafts ++ contenders]

    if Enum.any?(options, &(elem(&1, 1) == a.print_source)),
      do: options,
      else:
        options ++
          [{(source_report(socket) || %{})["source_name"] || "Expired source", a.print_source}]
  end

  defp enter_print(socket) do
    socket
    |> source_view(socket.assigns.print_source)
    |> load_print()
  end

  defp load_print(%{assigns: %{print_package: id}} = socket) when is_binary(id) do
    report = source_report(socket)

    if report && report["scope"] == "full" && !report["recovery"] && !report["omitted_extras"] do
      cached = Plates.cached(socket.assigns.project)

      socket =
        socket
        |> assign(
          export: report,
          plates: cached || socket.assigns.plates,
          print_auto_slice: false
        )
        |> clamp_plate()

      if cached, do: push_plates(socket), else: lay_out(socket)
    else
      socket
      |> assign(export: report, plates: nil, print_auto_slice: false)
      |> push_source_package()
    end
  end

  defp load_print(%{assigns: %{print_source: source}} = socket) when source != "main" do
    a = socket.assigns
    report = source_report(socket)
    socket = socket |> assign(plates: nil, export: report) |> push_source_package()

    if connected?(socket) && !a.print_read_only && is_nil(a.print_job) && is_nil(a.print_package) do
      id = Clay.Export.start(a.project, source: source)
      assign(socket, print_job: id, jobs: Jobs.list(a.project.id))
    else
      socket
    end
  end

  defp load_print(socket) do
    case {Plates.cached(socket.assigns.project), socket.assigns.export} do
      {nil, %{"omitted_extras" => omitted, "stale" => false}} when is_binary(omitted) ->
        socket |> assign(plates: nil, print_auto_slice: false) |> push_source_package()

      {%{} = layout, _} ->
        socket |> assign(plates: layout) |> clamp_plate() |> push_plates() |> start_print_chain()

      {nil, _} ->
        lay_out(socket)
    end
  end

  # The agent's arrangement, an edit, another tab's drag: Print mode follows once what
  # its plates depend on changed.
  def refresh_plates(%{assigns: %{print_source: source}} = socket) when source != "main",
    do: socket

  def refresh_plates(%{assigns: %{tab: "print", plates: plates, project: project}} = socket) do
    a = socket.assigns
    job = Enum.find(a.jobs, &(&1.id == a.print_job))
    current = plates || a.export

    cond do
      is_nil(plates) && job && job.status == :running ->
        socket

      current && current["input_hash"] == Plates.input_hash(project, current["printer_id"]) ->
        socket

      true ->
        enter_print(socket)
    end
  end

  def refresh_plates(socket), do: socket

  # A read-only account sees the plates it has, as it sees the export it has. The dead
  # render starts nothing; the connected mount lays out. `:follow` marks the job that
  # follows up a stale one, so it isn't followed up in turn.
  defp lay_out(socket, follow \\ nil) do
    %{project: project, jobs: jobs} = socket.assigns
    read_only = Clay.Allowance.for_tenant(project.tenant_id).read_only?
    socket = assign(socket, print_read_only: read_only)

    socket =
      if connected?(socket) and not laying_out?(jobs) and not read_only do
        id = Plates.start(project)
        if follow, do: assign(socket, plates_follow: id), else: socket
      else
        socket
      end

    socket |> assign(jobs: Jobs.list(project.id)) |> push_plates()
  end

  def laying_out?(jobs), do: Enum.any?(jobs, &(&1.kind == "plates" and &1.status == :running))

  defp clamp_plate(%{assigns: %{plates: %{"plates" => plates}}} = socket),
    do: assign(socket, plate: socket.assigns.plate |> min(max(length(plates), 1)) |> max(1))

  defp clamp_plate(socket), do: socket

  defp plate_number(n) when is_integer(n), do: n

  defp plate_number(n) when is_binary(n) do
    case Integer.parse(n) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp plate_number(_), do: nil

  def plates_job(jobs), do: jobs |> Enum.reverse() |> Enum.find(&(&1.kind == "plates"))

  # docs/SCENES.md "Viewer events": what the viewer needs to lay the parts out.
  def push_plates(%{assigns: %{tab: "print"}} = socket) do
    %{plates: layout, plate: n, jobs: jobs, project: project} = socket.assigns

    state = %{
      "on" => true,
      "busy" => laying_out?(jobs),
      "read_only" => socket.assigns.print_read_only
    }

    payload =
      case layout do
        %{} ->
          layout
          |> Map.take(~w(bed spacing tower_gap plates parts))
          |> Map.merge(state)
          |> Map.put("plate", n)

        nil ->
          Map.merge(state, %{"plate" => 1, "bed" => Plates.bed(Settings.printer(project, nil))})
      end

    push_event(socket, "viewer:plates", payload)
  end

  def push_plates(socket), do: socket

  # A layout job that finished brings its plates, and after Arrange the toast with
  # Undo. One that finished stale, because something changed while it ran, is
  # followed up once; the follow-up's plates show even if they missed again.
  def refresh_print(%{assigns: %{print_source: source, print_job: id}} = socket, %{
        id: id,
        kind: "export",
        status: status
      })
      when source != "main" and status in [:done, :error] do
    report = job_report(socket.assigns.project, source, id)

    socket
    |> assign(
      export: report,
      print_package: (report && report["export_id"]) || socket.assigns.print_package
    )
    |> push_source_package()
  end

  def refresh_print(%{assigns: %{print_source: source}} = socket, _job) when source != "main",
    do: socket

  def refresh_print(
        %{assigns: %{tab: "print"}} = socket,
        %{kind: "plates", status: status} = job
      )
      when status in [:done, :error] do
    %{project: project, plates_follow: follow, plates_undo: undo} = socket.assigns

    case {status, Plates.last(project)} do
      {:done, %{"stale" => true} = layout} when follow != job.id ->
        socket |> assign(plates: layout) |> clamp_plate() |> lay_out(:follow)

      {:done, %{} = layout} when is_binary(undo) ->
        socket
        |> assign(plates: layout, plates_undo: nil)
        |> clamp_plate()
        |> push_plates()
        |> Shared.show_toast("Plates arranged", {:plates, undo})

      {:done, %{} = layout} ->
        socket |> assign(plates: layout) |> clamp_plate() |> push_plates() |> start_print_chain()

      {:error, %{"stale" => false} = layout} ->
        socket |> assign(plates: layout) |> clamp_plate() |> push_plates()

      {:error, nil} ->
        # The export owns structured preparation errors and scoped STL recovery.
        # A cold layout must not strand printable parts before that path runs.
        if ClayWeb.ExportComponents.physical_failure(job.message, %{}) do
          push_plates(socket)
        else
          socket |> start_print_chain() |> push_plates()
        end

      _ ->
        push_plates(socket)
    end
  end

  def refresh_print(%{assigns: %{tab: "print", print_job: id}} = socket, %{
        id: id,
        kind: "export",
        status: status
      })
      when status in [:done, :error] do
    report = job_report(socket.assigns.project, socket.assigns.print_source, id)

    socket
    |> assign(
      export: report,
      print_package: (report && report["export_id"]) || socket.assigns.print_package
    )
    |> push_source_package()
  end

  def refresh_print(socket, _job), do: socket

  defp start_print_chain(%{assigns: %{print_auto_slice: true, print_read_only: false}} = socket) do
    a = socket.assigns
    report = a.export

    if connected?(socket) and is_nil(a.print_package) and
         (is_nil(report) or report["stale"]) do
      id = Clay.Export.start(a.project, source: a.print_source)
      assign(socket, print_job: id, print_auto_slice: false, jobs: Jobs.list(a.project.id))
    else
      assign(socket, print_auto_slice: false)
    end
  end

  defp start_print_chain(socket), do: socket

  defp printer_options(scope) do
    scope
    |> Settings.printers()
    |> Enum.map(fn {id, printer} -> {printer["title"] || id, id} end)
    |> Enum.sort()
  end
end
