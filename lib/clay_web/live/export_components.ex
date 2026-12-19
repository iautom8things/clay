defmodule ClayWeb.ExportComponents do
  @moduledoc """
  The print progress and delivery group in Print mode (`ClayWeb.PrintComponents`,
  docs/ASSEMBLY.md 4.5, DESIGN.md 7.7): the last print export's three facts
  (plates, time, filament), whether it is ready to print, the printer and
  filament, the download and Open in Bambu Studio (Mac browser and server only), and
  pages pushed in for the parts' STLs and the filament. While an export job
  runs it shows the real stages; when the design changes, it offers Slice
  and download. The plates themselves are the viewer's.

  A LiveComponent, so it reloads `export/report.json` itself when the job it
  watches finishes, and keeps which page is showing. Open in Bambu Studio and
  the Assembly guide row go to ClayWeb.ProjectLive (`slicer`, `tab`).
  """

  use ClayWeb, :live_component

  alias Clay.Export

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         client_mac: nil,
         page: nil,
         refused: false,
         armed: false,
         delivery: "download",
         action_error: nil
       )}

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    source = Map.get(assigns, :source, "main")
    job_id = socket.assigns[:requested_job] || Map.get(assigns, :job_id)

    job = Enum.find(assigns.jobs, &(&1.kind == "export" and &1.id == job_id))

    finished = job && job.status in [:done, :error] && job.id != socket.assigns[:loaded_after]

    # Its own reload when the export it watched finished; else the page's report once
    # that one moved on, as after a drag on the plates made the file stale.
    report =
      cond do
        finished -> ClayWeb.Project.Live.Printing.job_report(assigns.project, source, job.id)
        moved_on?(assigns.report, socket.assigns[:report]) -> assigns.report
        true -> socket.assigns[:report] || assigns.report
      end

    socket =
      socket
      |> then(fn socket ->
        arm_job = Map.get(assigns, :arm_job)

        if is_binary(arm_job) && arm_job == job_id &&
             socket.assigns[:armed_for_job] != arm_job do
          assign(socket, armed: true, delivery: "download", armed_for_job: arm_job)
        else
          socket
        end
      end)
      |> then(fn socket ->
        if report && report["stale"] && !(socket.assigns[:report] || %{})["stale"],
          do: push_event(socket, "print:reset", %{target: assigns.id}),
          else: socket
      end)
      |> then(fn socket ->
        if socket.assigns[:job] && job && socket.assigns.job.id != job.id,
          do: assign(socket, armed: false),
          else: socket
      end)
      |> assign(report: with_lists(report), job: job)
      |> then(fn socket ->
        cond do
          socket.assigns.armed && finished && downloadable?(report, Map.get(assigns, :controls)) ->
            deliver(assign(socket, armed: false))

          finished ->
            assign(socket, armed: false)

          true ->
            socket
        end
      end)

    {:ok,
     socket
     |> assign(
       id: assigns.id,
       source: source,
       package_id: Map.get(assigns, :package_id),
       current_scope: Map.get(assigns, :current_scope),
       project: assigns.project,
       job: job,
       laying_out: Map.get(assigns, :laying_out, false),
       layout_job: Map.get(assigns, :layout_job),
       controls: Map.get(assigns, :controls),
       layout_error: Map.get(assigns, :layout_error),
       report: with_lists(report),
       guide: Map.get(assigns, :guide, false),
       names: Map.get(assigns, :names, %{})
     )
     |> assign(loaded_after: if(finished, do: job.id, else: socket.assigns[:loaded_after]))}
  end

  defp moved_on?(report, held),
    do:
      Map.take(report || %{}, ~w(export_id input_hash stale)) !=
        Map.take(held || %{}, ~w(export_id input_hash stale))

  @impl Phoenix.LiveComponent
  def handle_event(event, params, socket) do
    if Clay.Authz.authorize(socket.assigns.current_scope, :write, socket.assigns.project) == :ok,
      do: handle_export_event(event, params, socket),
      else: {:noreply, redirect(socket, to: "/")}
  end

  defp handle_export_event("export_again", params, socket) do
    cond do
      socket.assigns.laying_out or
          Enum.any?(
            Clay.Jobs.list(socket.assigns.project.id),
            &(&1.kind == "plates" and &1.status == :running)
          ) ->
        {:noreply, socket}

      Clay.Hosted.enabled?() ->
        {:noreply, put_flash(socket, :info, ClayWeb.ChatOnly.hint())}

      Clay.Allowance.for_tenant(socket.assigns.project.tenant_id).read_only? ->
        {:noreply, assign(socket, refused: true)}

      true ->
        printer =
          if socket.assigns.report && socket.assigns.report["scope"] in ["draft", "replacement"],
            do: socket.assigns.report["printer_id"],
            else: Clay.Settings.default_printer(socket.assigns.project)

        without_extras =
          params["without_extras"] == "true" &&
            socket.assigns.report && socket.assigns.report["extras_failed"] == true

        opts = [source: socket.assigns.source, printer: printer, without_extras: !!without_extras]

        opts =
          if id =
               (socket.assigns.report && socket.assigns.report["export_id"]) ||
                 socket.assigns[:package_id],
             do: Keyword.put(opts, :predecessor, id),
             else: opts

        id = Export.start(socket.assigns.project, opts)

        send(self(), {:print_job_started, socket.assigns.source, id})

        job = Enum.find(Clay.Jobs.list(socket.assigns.project.id), &(&1.id == id))

        {:noreply,
         assign(socket,
           page: nil,
           refused: false,
           armed: !!without_extras,
           action_error: nil,
           job: job,
           requested_job: id
         )}
    end
  end

  defp handle_export_event("export_unsliced", _, socket) do
    cond do
      Clay.Hosted.enabled?() ->
        {:noreply, put_flash(socket, :info, ClayWeb.ChatOnly.hint())}

      Clay.Allowance.for_tenant(socket.assigns.project.tenant_id).read_only? ->
        {:noreply, assign(socket, refused: true)}

      true ->
        printer =
          if socket.assigns.report && socket.assigns.report["scope"] in ["draft", "replacement"],
            do: socket.assigns.report["printer_id"],
            else: Clay.Settings.default_printer(socket.assigns.project)

        opts = [source: socket.assigns.source, printer: printer, slice: false]

        id = Export.start(socket.assigns.project, opts)
        send(self(), {:print_job_started, socket.assigns.source, id})
        job = Enum.find(Clay.Jobs.list(socket.assigns.project.id), &(&1.id == id))

        {:noreply,
         assign(socket,
           page: nil,
           refused: false,
           armed: true,
           delivery: "download",
           action_error: nil,
           job: job,
           requested_job: id
         )}
    end
  end

  defp handle_export_event("print_download", params, socket),
    do: handle_export_event("print_deliver", params, assign(socket, delivery: "download"))

  defp handle_export_event("print_client", params, socket) do
    mac? =
      params["platform"] in ["macOS", "MacIntel", "MacPPC"] &&
        is_binary(params["user_agent"]) &&
        !Regex.match?(~r/iPad|iPhone|iPod/, params["user_agent"]) &&
        params["touch_points"] in [0, 1]

    {:noreply, assign(socket, client_mac: mac?)}
  end

  defp handle_export_event("print_open", params, socket) do
    if open_supported?(socket.assigns),
      do: handle_export_event("print_deliver", params, assign(socket, delivery: "open")),
      else: {:noreply, socket}
  end

  defp handle_export_event("print_deliver", _, socket) do
    cond do
      socket.assigns.job && socket.assigns.job.status == :running ->
        {:noreply, assign(socket, armed: true)}

      downloadable?(socket.assigns.report, socket.assigns.controls) ->
        {:noreply, deliver(socket)}

      socket.assigns[:layout_error] ->
        {:noreply, socket}

      report_error(socket.assigns.report) ->
        {:noreply, socket}

      socket.assigns.job && socket.assigns.job.status == :error ->
        {:noreply, socket}

      true ->
        {:noreply, assign(socket, armed: true)}
    end
  end

  defp handle_export_event("print_cancel", _, socket) do
    if socket.assigns.job && socket.assigns.job.status == :running,
      do: Export.PrintJob.cancel(socket.assigns.project, socket.assigns.job.id)

    {:noreply, assign(socket, armed: false)}
  end

  defp handle_export_event("print_delivery", %{"delivery" => mode}, socket)
       when mode in ["download", "open"] do
    {:noreply,
     assign(socket, delivery: if(open_supported?(socket.assigns), do: mode, else: "download"))}
  end

  defp handle_export_event("print_page", %{"page" => page}, socket)
       when page in ~w(parts filament),
       do: {:noreply, assign(socket, page: page)}

  defp handle_export_event("print_page", _, socket), do: {:noreply, assign(socket, page: nil)}

  defp deliver(socket) do
    report = socket.assigns.report
    project = socket.assigns.project

    resolved =
      case report && report["export_id"] do
        id when is_binary(id) ->
          case Export.get(project, id) do
            {:ok, verified} ->
              {:ok, verified}

            {:error, reason} ->
              if Clay.Hosted.owner_mode?() && file_rel(report),
                do: {:ok, report},
                else: {:error, Export.refusal(project, id, reason)}
          end

        _ ->
          if file_rel(report), do: {:ok, report}, else: {:error, "Print file unavailable."}
      end

    case resolved do
      {:ok, verified} ->
        if socket.assigns.delivery == "open" and open_supported?(socket.assigns) do
          result =
            if is_binary(verified["export_id"]),
              do: Export.open_report(project, verified["export_id"]),
              else: Export.open_path(Path.join(project.dir, verified["file"]))

          case result do
            {:ok, _} -> assign(socket, action_error: nil)
            {:error, message} -> assign(socket, action_error: message)
          end
        else
          push_event(socket, "print:deliver", %{
            target: socket.assigns.id,
            url: download(project, verified["file"]),
            package: verified["export_id"] || verified["file"]
          })
        end

      {:error, message} ->
        assign(socket, action_error: message)
    end
  end

  defp failure_message(%{"extras_failed" => true} = report, _message, _names),
    do:
      "Could not add the saved extras: #{report["extras_summary"] || "additional print settings"}."

  defp failure_message(_, message, names) do
    physical_failure(message, names) ||
      case message do
        "This print package is missing or changed. Retry keeps its original scope." -> message
        "Print inputs changed. Retry the latest plan; no package was published." -> message
        "Print job cancelled" <> _ -> "Print job cancelled. Try again when ready."
        _ -> failure_message()
      end
  end

  defp failure_message(),
    do: "Could not prepare the print file. Download the available STLs or try again."

  @doc false
  def physical_failure(message, names)

  def physical_failure("nothing to print: the scene has no parts", _names),
    do: "There are no parts to print."

  def physical_failure("nothing to print: every part is laser cut" <> _, _names),
    do: "There are no parts to print. Every part is laser cut."

  def physical_failure("the parts don't render", _names),
    do: "The parts don't render. Try again."

  def physical_failure(message, names) do
    physical = [
      ~r/\A[\w-]+ is \d+ x \d+ mm\. With \d+(?:\.\d+)? mm on each side for supports, it doesn't fit the [\w ]+'s usable \d+ x \d+ mm bed\. Check the supports or change the print orientation\.\z/,
      ~r/\A[\w-]+ is \d+ x \d+ mm: it doesn't fit the [\w ]+'s usable \d+ x \d+ mm bed( clear of its no-go corner)? at any turn\. Split it\.\z/,
      ~r/\A[\w-]+ is \d+ mm tall printed this way: the [\w ]+ prints \d+ mm\. Turn it or split it\.\z/
    ]

    if is_binary(message) && Enum.any?(physical, &Regex.match?(&1, message)),
      do: plain(message, names)
  end

  defp open_supported?(assigns), do: assigns[:client_mac] == true && Clay.Hosted.mac?()

  defp file_rel(%{"file" => file}) when is_binary(file) and file != "", do: file
  defp file_rel(_), do: nil

  defp report_error(nil), do: nil

  defp report_error(report) do
    if file_rel(report) do
      nil
    else
      Enum.find_value(report["issues"] || [], fn issue ->
        if issue["severity"] == "error", do: issue["message"] || failure_message()
      end)
    end
  end

  defp slice_failed?(%{"issues" => issues}) when is_list(issues),
    do: Enum.any?(issues, &(&1["code"] == "slice_failed"))

  defp slice_failed?(_), do: false

  defp ready?(report),
    do: file_rel(report) != nil && !report["stale"]

  defp downloadable?(report, _controls),
    do: file_rel(report) != nil

  defp read_only?(controls), do: is_map(controls) and controls[:read_only] == true

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:client_mac, fn -> nil end)
      |> assign_new(:armed, fn -> false end)
      |> assign_new(:delivery, fn -> "download" end)
      |> assign_new(:action_error, fn -> nil end)
      |> assign_new(:layout_error, fn -> nil end)
      |> assign_new(:layout_job, fn -> nil end)
      |> assign_new(:controls, fn -> nil end)
      |> assign_new(:source, fn -> nil end)

    assigns =
      assign(assigns,
        running: not is_nil(assigns.job) and assigns.job.status == :running,
        failed:
          (assigns.job && assigns.job.status == :error && assigns.job.message) ||
            if(assigns[:package_id] && is_nil(assigns.report),
              do: "This print package is missing or changed. Retry keeps its original scope."
            ) ||
            report_error(assigns.report),
        rendered_stls: rendered_stls(assigns.project, assigns.source, assigns.names)
      )

    ~H"""
    <div
      id="export-body"
      class="k-print-file pb-2"
      data-client-platform={
        cond do
          is_nil(@client_mac) -> "unknown"
          @client_mac -> "mac"
          true -> "other"
        end
      }
      data-state={
        cond do
          @laying_out or @running -> "busy"
          downloadable?(@report, @controls) -> "ready"
          @failed || @action_error || @layout_error -> "error"
          true -> "idle"
        end
      }
    >
      <script :type={Phoenix.LiveView.ColocatedHook} name=".PrintDelivery">
        import {PrintDelivery} from "@/js/studio/print"
        export default PrintDelivery
      </script>
      <.notice :if={@action_error} id="print-action-error" tone="fail" title="Print file unavailable">
        {@action_error}
      </.notice>
      <%!-- A page has Back only: Done is Print mode's own. --%>
      <.nav_bar :if={@page} title={page_title(@page)} class="-mx-4">
        <:leading>
          <.button
            id="print-back"
            variant="plain"
            icon="hero-chevron-left-mini"
            class="-ml-1 px-1"
            phx-click={page_js(@myself, "")}
          >
            Plates
          </.button>
        </:leading>
      </.nav_bar>
      <.notice
        :if={@refused}
        id="export-refused"
        tone="fail"
        icon="hero-lock-closed-mini"
        title="Your projects are read-only"
        class="mb-5"
      >
        Download an existing export or add an allowance.
        <:action>
          <.button size="sm" variant="plain" navigate={~p"/usage"}>
            Add an allowance
          </.button>
        </:action>
      </.notice>
      <div hidden={@page != nil}>
        <.overview
          laying_out={@laying_out}
          blocked={@layout_error != nil}
          running={@running}
          failed={@failed}
          job={@job}
          report={@report}
          project={@project}
          guide={@guide}
          names={@names}
          myself={@myself}
          client_mac={@client_mac}
          armed={@armed}
          delivery={@delivery}
          delivery_id={@id}
          layout_job={@layout_job}
          controls={@controls}
          source={@source}
          rendered_stls={@rendered_stls}
        />
      </div>
      <.parts_page :if={@page == "parts" and @report} report={@report} project={@project} />
      <.filament_page :if={@page == "filament" and @report} report={@report} />
    </div>
    """
  end

  # Pages are this component's own state, so moving between them never reaches ProjectLive.
  defp page_js(myself, page), do: JS.push("print_page", value: %{page: page}, target: myself)

  # Guide mode takes Print mode's place in the project sheet.
  defp guide_js, do: JS.push("tab", value: %{tab: "assemble"})

  defp page_title("parts"), do: "Parts"
  defp page_title("filament"), do: "Filament"
  defp page_title(_), do: "Print"

  attr :laying_out, :boolean, default: false
  attr :running, :boolean, required: true
  attr :failed, :any, required: true
  attr :job, :map, default: nil
  attr :report, :map, default: nil
  attr :project, :map, required: true
  attr :guide, :boolean, default: false
  attr :names, :map, default: %{}
  attr :myself, :any, required: true

  attr :blocked, :boolean, default: false
  attr :client_mac, :any, default: nil
  attr :armed, :boolean, required: true
  attr :delivery, :string, required: true
  attr :delivery_id, :string, required: true
  attr :layout_job, :map, default: nil

  attr :controls, :map, default: nil
  attr :source, :string, default: "main"
  attr :rendered_stls, :list, default: []

  defp overview(assigns) do
    assigns =
      assign(assigns,
        can_download: downloadable?(assigns.report, assigns.controls),
        has_slice_warning:
          downloadable?(assigns.report, assigns.controls) && slice_failed?(assigns.report),
        has_extras_warning:
          downloadable?(assigns.report, assigns.controls) &&
            assigns.report["extras_failed"] == true
      )

    ~H"""
    <div class="space-y-5">
      <section id="print-delivery-card" aria-label="Print progress and delivery" class="space-y-3">
        <ClayWeb.PrintComponents.problems :if={@controls} controls={@controls} />
        <.stages
          job={if @laying_out, do: @layout_job, else: @job}
          report={@report}
          failed={(@failed || @blocked) && !@can_download}
        />
        <p :if={@laying_out} id="print-files-next" class="text-footnote text-label-2">
          Print files come next
        </p>

        <.notice
          :if={@failed && !@can_download && !@running && !@laying_out}
          id="export-failed"
          tone="fail"
          title="Print could not finish"
        >
          <p id="print-failure-message">{failure_message(@report, @failed, @names)}</p>
          <:action>
            <.button size="sm" variant="plain" phx-click="export_again" phx-target={@myself}>
              Try again
            </.button>
          </:action>
        </.notice>
        <.notice
          :if={@has_slice_warning && !@running && !@laying_out}
          id="print-slice-warning"
          tone="warn"
          title="Slicing didn't finish"
        >
          The unsliced 3MF is still ready to download or open in Bambu Studio.
          <:action :if={!read_only?(@controls)}>
            <.button size="sm" variant="plain" phx-click="export_again" phx-target={@myself}>
              Try again
            </.button>
          </:action>
        </.notice>
        <.notice
          :if={@has_extras_warning && !@running && !@laying_out}
          id="print-extras-warning"
          tone="warn"
          title="Exported without some saved extras"
        >
          {failure_message(@report, nil, @names)} The 3MF is still ready to download.
          <:action :if={!read_only?(@controls)}>
            <.button size="sm" variant="plain" phx-click="export_again" phx-target={@myself}>
              Try again
            </.button>
          </:action>
        </.notice>
        <.notice
          :if={@can_download && @report["stale"] && !@running && !@laying_out}
          id="print-stale-notice"
          tone="warn"
          title="Design changed since this export"
        >
          You can still download the existing 3MF now, or slice the latest changes.
          <:action :if={!read_only?(@controls)}>
            <.button
              id="print-reslice"
              size="sm"
              variant="plain"
              phx-click="export_again"
              phx-target={@myself}
            >
              Slice latest
            </.button>
          </:action>
        </.notice>
        <p
          :if={@report && @report["omitted_extras"]}
          id="print-omitted-extras"
          class="text-footnote text-label-2"
        >
          Left out: {@report["omitted_extras"]}.
        </p>
        <.button
          :if={@failed && !@can_download && !@running && @report && @report["extras_failed"]}
          id="print-without-extras"
          variant="filled"
          size="lg"
          block
          phx-click="export_again"
          phx-value-without_extras="true"
          phx-target={@myself}
        >
          Print without the extras
        </.button>
        <.stat_group :if={@report && @report["file"]} class="k-print-stats">
          <.stat
            value={length(@report["plates"])}
            label={if length(@report["plates"]) == 1, do: "plate", else: "plates"}
          />
          <.stat value="" label="printing"><.duration seconds={@report["total_time_s"]} /></.stat>
          <.stat
            value={(@report["total_grams"] && round(@report["total_grams"])) || "–"}
            unit="g"
            label={materials(@report["filaments"])}
          />
        </.stat_group>
        <div class="k-print-action" role="group" aria-label="Print delivery">
          <div
            id={"#{@delivery_id}-delivery"}
            phx-hook=".PrintDelivery"
            phx-update="ignore"
            data-target={@delivery_id}
            phx-target={@myself}
          />
          <div :if={@can_download || !@failed || @running || @laying_out} class="k-print-primary">
            <.button
              id="print-download"
              variant="filled"
              size="lg"
              block
              icon="hero-arrow-down-tray"
              href={
                if @can_download && !@running && !@laying_out,
                  do: download(@project, @report["file"])
              }
              phx-click={
                if !@can_download || @running || @laying_out,
                  do: "print_download"
              }
              phx-target={@myself}
              disabled={!@can_download && (@blocked || (!!@failed && !@running && !@laying_out))}
              download
              data-print-download={!!@can_download}
            >
              {cond do
                @armed && @delivery == "download" ->
                  "Download when ready · armed"

                @running or @laying_out ->
                  "Download when ready"

                @report && @report["stale"] && @can_download ->
                  "Download existing print file"

                true ->
                  "Download print file"
              end}
            </.button>
            <.button
              :if={open_supported?(assigns)}
              id="print-open"
              variant="tinted"
              block
              phx-click="print_open"
              phx-target={@myself}
              disabled={!@can_download && (@blocked || (!!@failed && !@running && !@laying_out))}
            >
              {if @armed && @delivery == "open",
                do: "Open when ready · armed",
                else: "Open in Bambu Studio"}
            </.button>
            <.button
              :if={@running}
              id="print-cancel"
              variant="plain"
              phx-click="print_cancel"
              phx-target={@myself}
            >
              Cancel
            </.button>
          </div>
        </div>
        <.readiness :if={@report && @report["file"]} report={@report} names={@names} myself={@myself} />
      </section>

      <section
        :if={!Clay.Hosted.enabled?() && (@rendered_stls != [] || @can_download)}
        id="print-quick-download"
        aria-label="Quick download"
        class="space-y-2"
      >
        <.group header="Quick download">
          <.list_row
            :if={!read_only?(@controls) || @can_download}
            id="print-quick-3mf"
            title="Download unsliced 3MF now"
            subtitle={
              if @can_download && !@report["stale"] && !@running,
                do: "Ready immediately",
                else: "Skip Bambu CLI slicing"
            }
            icon="hero-bolt"
            href={
              if @can_download && !@report["stale"] && !@running,
                do: download(@project, @report["file"])
            }
            phx-click={
              if !@can_download || @report["stale"] || @running,
                do: "export_unsliced"
            }
            phx-target={@myself}
            download={@can_download && !@report["stale"] && !@running}
          >
            <:trailing><.glyph name="hero-arrow-down-tray-mini" class="size-4" /></:trailing>
          </.list_row>
          <.list_row
            :if={@rendered_stls != []}
            id="print-quick-stls-zip"
            title="Download all STLs (ZIP)"
            subtitle={"#{length(@rendered_stls)} rendered #{if length(@rendered_stls) == 1, do: "part", else: "parts"}"}
            icon="hero-archive-box-arrow-down"
            href={stls_zip_url(@project, @source)}
            download
          >
            <:trailing><.glyph name="hero-arrow-down-tray-mini" class="size-4" /></:trailing>
          </.list_row>
        </.group>
        <.disclosure
          :if={@rendered_stls != []}
          id="print-quick-stls"
          title={"Rendered STLs · #{length(@rendered_stls)}"}
          class="text-label-2"
        >
          <.list_row
            :for={stl <- @rendered_stls}
            id={"print-quick-stl-#{stl.id}"}
            title={stl.name}
            href={download(@project, stl.rel)}
            download
          >
            <:trailing>
              <span class="text-footnote">STL</span>
              <.glyph name="hero-arrow-down-tray-mini" class="size-4" />
            </:trailing>
          </.list_row>
        </.disclosure>
      </section>

      <.group
        :if={@report && @report["recovery"] && !@running}
        header="STL recovery, original orientation"
      >
        <.list_row
          :for={{id, rel} <- @report["recovery"]}
          title={id}
          href={download(@project, rel)}
          download
          icon="hero-arrow-down-tray"
        />
      </.group>
      <ClayWeb.PrintComponents.controls :if={@controls} {@controls} />
      <.disclosure
        :if={@report && @report["seams"] != [] && !@running && !@laying_out}
        id="print-seams"
        title="Seams"
        subtitle={
          if(length(@report["seams"]) == 1,
            do: "Expected placement on 1 part",
            else: "Expected placement on #{length(@report["seams"])} parts"
          )
        }
        icon="hero-pencil"
      >
        <.list_row
          :for={seam <- @report["seams"]}
          id={"print-seam-#{seam["object"]}"}
          title={seam["name"]}
          subtitle={"Expected #{seam["position"]} seams. #{seam["note"]}"}
        />
      </.disclosure>
      <%= if @report && @report["file"] && !@running && !@laying_out do %>
        <.group>
          <.list_row
            title={printer_title(@report)}
            subtitle={process_line(@report)}
            icon="hero-printer"
          >
            <:trailing>
              <span :if={nozzle(@report["printer"])}>{nozzle(@report["printer"])}</span>
            </:trailing>
          </.list_row>
          <.list_row
            id="print-filament"
            title="Filament"
            icon="hero-swatch"
            chevron
            phx-click={page_js(@myself, "filament")}
          >
            <:trailing>
              <span class="flex -space-x-1">
                <.object_dot :for={f <- @report["filaments"]} color={f["color"]} />
              </span>
              <span>{colours(length(@report["filaments"]))}</span>
            </:trailing>
          </.list_row>
        </.group>

        <.plate_notes report={@report} />

        <.group>
          <.list_row
            :if={@guide}
            id="print-guide"
            title="Assembly guide"
            icon="hero-list-bullet"
            chevron
            phx-click={guide_js()}
          />
          <.list_row
            id="print-parts"
            title="Parts"
            subtitle="Each part as an STL"
            icon="hero-cube"
            chevron
            phx-click={page_js(@myself, "parts")}
          />
          <.list_row
            :if={bom(@project, @report)}
            id="print-bom"
            title="Parts list"
            subtitle="Printed parts and hardware"
            icon="hero-wrench-screwdriver"
            href={download(@project, bom(@project, @report))}
            download
          >
            <:trailing><.glyph name="hero-arrow-down-tray-mini" class="size-4" /></:trailing>
          </.list_row>
          <.list_row
            :if={@report["makerworld"]}
            id="print-makerworld"
            title="MakerWorld page"
            subtitle="Text and pictures to upload"
            icon="hero-globe-alt"
            href={download(@project, @report["makerworld"])}
            download
          >
            <:trailing><.glyph name="hero-arrow-down-tray-mini" class="size-4" /></:trailing>
          </.list_row>
        </.group>

        <p class="text-footnote text-label-2 px-gutter">
          {footnote(@report)}
        </p>
      <% end %>
    </div>
    """
  end

  attr :job, :map, default: nil
  attr :report, :map, default: nil
  attr :failed, :any, default: nil

  defp stages(assigns) do
    current = stage_index(assigns.job && assigns.job.stage)
    running = assigns.job && assigns.job.status == :running
    ready = ready?(assigns.report)
    finishing = assigns.job && assigns.job.stage == "writing the report"

    steps =
      for {label, n} <- Enum.with_index(["Render", "Orient", "Lay out", "Slice"]) do
        state =
          cond do
            running && finishing && n == 3 -> "pending"
            running && n == current -> "running"
            running && n < current -> "complete"
            running -> "pending"
            ready && (n < 3 || assigns.report["sliced"]) -> "complete"
            ready && n == 3 -> "external"
            assigns.failed && n == current -> "error"
            true -> "pending"
          end

        {label, state}
      end

    assigns = assign(assigns, steps: steps)

    ~H"""
    <ol id="print-stages" class="k-print-stages" aria-label="Print stages" aria-live="polite">
      <li
        :for={{label, state} <- @steps}
        data-state={state}
        aria-current={if state == "running", do: "step"}
      >
        <.glyph :if={state == "complete"} name="hero-check-mini" class="size-3 shrink-0" />
        <.ring :if={state == "running"} size="sm" label={label} />
        <span>{label}</span>
        <span class="sr-only">{state}</span>
      </li>
    </ol>
    <p
      :if={@job && @job.status == :running}
      id="export-running"
      class="text-footnote text-label-2"
      role="status"
    >
      {stage(@job.stage)}
    </p>
    <p :if={@report && file_rel(@report) && !@report["sliced"]} class="text-footnote text-label-2">
      Bambu Studio slices this file when you open it.
    </p>
    """
  end

  defp stage_index(stage) do
    stage = String.downcase(stage || "")

    cond do
      String.contains?(stage, ["slicing", "writing the report"]) ->
        3

      String.contains?(stage, [
        "laying out",
        "drawing plates",
        "writing the 3mf",
        "print extras",
        "splitting parts",
        "writing the plates"
      ]) ->
        2

      String.contains?(stage, ["orienting", "oriented"]) ->
        1

      true ->
        0
    end
  end

  attr :report, :map, required: true
  attr :names, :map, default: %{}, doc: "object id => name, to read messages in names"
  attr :myself, :any, required: true

  defp readiness(assigns) do
    shown =
      (assigns.report["issues"] || [])
      |> Enum.reject(&(&1["severity"] == "info"))
      |> Enum.map(&Map.update(&1, "message", "", fn m -> plain(m, assigns.names) end))

    assigns = assign(assigns, shown: shown)

    ~H"""
    <.disclosure
      id="print-ready"
      title={"Advice never blocks a print · #{length(@shown)}"}
      class="text-label-2"
    >
      <.list_row
        :for={{i, n} <- Enum.with_index(@shown)}
        id={"print-advice-#{n}"}
        title={i["message"]}
        wrap_title
        as={if issue_object(i), do: "button", else: "div"}
        phx-click={if issue_object(i), do: JS.dispatch("print:frame", detail: %{id: issue_object(i)})}
      />
    </.disclosure>
    """
  end

  defp issue_object(issue), do: issue["object"] || List.first(issue["objects"] || [])

  # The exporter writes its messages for the agent too: "print_extras: main changed since
  # print_extras ran". On screen the plugin prefix goes, ids read as the objects' names and
  # snake_case reads as words.
  @doc false
  def plain(message, names) when is_binary(message) do
    message =
      message
      |> String.replace(~r/^[a-z0-9_]+: /, "")
      |> String.replace(~r/\bprint[_ ]extras\b/i, "saved extras")
      |> String.replace(~r/\bplugin[_ ]run\b/i, "the plugin")

    message
    |> then(
      &Regex.replace(~r/\b[a-z][a-z0-9_]*\b/, &1, fn word -> plain_word(word, names, message) end)
    )
    |> upcase_first()
  end

  def plain(message, _names), do: message

  # An id becomes its name, unless the name is already there: "tray" inside "Seed tray".
  defp plain_word(word, names, message) do
    case names do
      %{^word => name} when is_binary(name) ->
        if String.contains?(message, name), do: word, else: name

      _ ->
        if String.contains?(word, "_"), do: String.replace(word, "_", " "), else: word
    end
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(other), do: other

  attr :report, :map, required: true

  # What a plate asks of you while it prints: supports, pauses, many colour changes.
  defp plate_notes(assigns) do
    assigns =
      assign(assigns,
        notes:
          for(plate <- assigns.report["plates"], note <- plate_note(plate), do: {plate, note})
      )

    ~H"""
    <.group :if={@notes != []} header="While it prints">
      <.list_row
        :for={{plate, {icon, text}} <- @notes}
        title={text}
        subtitle={plate_name(plate)}
        icon={icon}
      />
    </.group>
    """
  end

  defp plate_note(plate) do
    pauses =
      for p <- plate["pauses"] || [],
          do: {"hero-pause", "Pauses at #{fmt(p["z"])} mm: #{p["message"]}"}

    support =
      cond do
        plate["support"] ->
          [{"hero-square-3-stack-3d", "Prints with supports"}]

        plate["support_required"] ->
          [{"hero-square-3-stack-3d", "Enable supports in your slicer"}]

        true ->
          []
      end

    pauses ++ support
  end

  attr :report, :map, required: true
  attr :project, :map, required: true

  # The STLs, plate by plate, for another slicer or a reprint of one piece.
  defp parts_page(assigns) do
    ~H"""
    <div id="print-parts-page" class="space-y-5">
      <.group
        :for={plate <- @report["plates"]}
        header={"Plate #{plate["n"]} · #{plate_name(plate)}"}
      >
        <.list_row
          :for={o <- plate["objects"]}
          title={o["name"]}
          subtitle={part_subtitle(o)}
          href={download(@project, o["stl"])}
          download
        >
          <:trailing>
            <span class="text-footnote">STL</span>
            <.glyph name="hero-arrow-down-tray-mini" class="size-4" />
          </:trailing>
        </.list_row>
      </.group>
      <p class="text-footnote text-label-2 px-gutter">
        Each part as it sits on its plate, turned to print well.
      </p>
    </div>
    """
  end

  attr :report, :map, required: true

  defp filament_page(assigns) do
    ~H"""
    <div id="print-filament-page" class="space-y-5">
      <.group footer="Load these in the AMS slots shown, or change them in Bambu Studio.">
        <.list_row
          :for={f <- @report["filaments"]}
          title={f["name"] || String.upcase(f["material"])}
          subtitle={"#{String.upcase(f["material"] || "")} · slot #{f["slot"]}"}
        >
          <:leading><.object_dot size="lg" color={f["color"]} /></:leading>
          <:trailing>{plural(length(f["objects"] || []), "part")}</:trailing>
        </.list_row>
      </.group>
    </div>
    """
  end

  attr :seconds, :any, default: nil

  defp duration(%{seconds: s} = assigns) when is_number(s) do
    m = round(s / 60)
    assigns = assign(assigns, h: div(m, 60), m: rem(m, 60))

    ~H"""
    <%= if @h > 0 do %>
      {@h}<small>h</small> {String.pad_leading(to_string(@m), 2, "0")}<small>m</small>
    <% else %>
      {@m}<small>min</small>
    <% end %>
    """
  end

  defp duration(assigns), do: ~H"–"

  defp plate_name(%{"name" => name}) when is_binary(name) and name != "",
    do: String.capitalize(String.first(name)) <> String.slice(name, 1..-1//1)

  defp plate_name(plate), do: "Plate #{plate["n"]}"

  defp printer_title(report),
    do:
      report["printer_title"] ||
        String.replace(report["printer"] || "Printer", ~r/ [\d.]+ nozzle$/, "")

  defp nozzle(printer) when is_binary(printer) do
    case Regex.run(~r/([\d.]+) nozzle/, printer) do
      [_, mm] -> "#{mm} mm"
      _ -> nil
    end
  end

  defp nozzle(_), do: nil

  # "0.20mm Standard @BBL X1C" -> "0.20 mm Standard layers"
  defp process_line(%{"process" => process}) when is_binary(process) do
    process
    |> String.replace(~r/\s*@.*$/, "")
    |> String.replace(~r/(\d)mm/, "\\1 mm")
    |> Kernel.<>(" layers")
  end

  defp process_line(_), do: nil

  defp materials(filaments) do
    case filaments |> Enum.map(&String.upcase(&1["material"] || "")) |> Enum.uniq() do
      [one] when one != "" -> one
      _ -> "filament"
    end
  end

  defp footnote(report) do
    [
      report["bed_type"] && "For a #{report["bed_type"]}.",
      if(report["sliced"],
        do: "Sliced in Bambu Studio #{report["bambu_version"]}.",
        else: "Not sliced yet."
      )
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  defp stage(nil), do: "Slicing"

  defp stage(stage) do
    if String.contains?(stage, "print extras"),
      do: "Adding print extras",
      else: String.capitalize(String.first(stage)) <> String.slice(stage, 1..-1//1)
  end

  defp colours(1), do: "1 colour"
  defp colours(n), do: "#{n} colours"

  defp plural(1, noun), do: "1 #{noun}"
  defp plural(n, noun), do: "#{n} #{noun}s"

  # The hardware list as a PDF when the export made one, else the Markdown. A package
  # names its own; only a report from before packages looks for one beside it.
  defp bom(_project, %{"export_id" => id} = report) when is_binary(id),
    do: report["bom_pdf"] || report["bom"]

  defp bom(project, report) do
    pdf = "export/#{project.slug}_bom.pdf"
    if File.regular?(Path.join(project.dir, pdf)), do: pdf, else: report["bom"] || "export/bom.md"
  end

  # A failed export's report (its print extras didn't write) has no plates or filaments.
  defp with_lists(nil), do: nil

  defp with_lists(report) do
    Enum.reduce(~w(plates filaments issues seams), report, fn key, acc ->
      Map.update(acc, key, [], &(&1 || []))
    end)
  end

  defp download(project, rel) do
    Clay.Downloads.file_url(project, rel)
  end

  defp stls_zip_url(project, source) when source in [nil, "main"],
    do: "/files/#{Clay.Project.key(project)}/stls.zip"

  defp stls_zip_url(project, source),
    do: "/files/#{Clay.Project.key(project)}/stls.zip?" <> URI.encode_query(%{"source" => source})

  defp rendered_stls(project, source, names) do
    if Clay.Hosted.enabled?() do
      []
    else
      case Export.source(project, source) do
        {:ok, target, _name} ->
          dir = Path.join(target.dir, ".clay/out/objects")

          from_objects =
            if File.dir?(dir) do
              dir
              |> Path.join("*.stl")
              |> Path.wildcard()
              |> Enum.sort()
              |> Enum.reject(&Regex.match?(~r/\.[0-9a-f]{64}\.stl$/i, &1))
              |> Enum.map(fn path ->
                id = Path.basename(path, ".stl")
                rel = Path.relative_to(path, project.dir)
                %{id: id, name: Map.get(names, id, id), rel: rel}
              end)
            else
              []
            end

          if from_objects != [] do
            from_objects
          else
            model = Path.join(target.dir, ".clay/out/model.stl")

            if File.regular?(model) do
              [
                %{
                  id: "model",
                  name: project.title || "Model",
                  rel: Path.relative_to(model, project.dir)
                }
              ]
            else
              []
            end
          end

        _ ->
          []
      end
    end
  end

  defp part_subtitle(o) do
    [size(o["size_mm"]), zones_subtitle(o["zones"])]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp zones_subtitle(zones) when is_list(zones) and zones != [] do
    counts = Enum.frequencies_by(zones, & &1["kind"])

    [
      counts["settings"] && "stronger in #{places(counts["settings"])}",
      counts["supports"] && "supports in #{places(counts["supports"])}",
      counts["no_supports"] && "no supports in #{places(counts["no_supports"])}"
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      items -> Enum.join(items, ", ")
    end
  end

  defp zones_subtitle(_), do: nil

  defp places(1), do: "1 place"
  defp places(n), do: "#{n} places"

  defp size([w, d, h]), do: "#{fmt(w)} × #{fmt(d)} × #{fmt(h)} mm"
  defp size(_), do: nil

  defp fmt(n) when is_number(n) and n >= 100, do: to_string(round(n))

  defp fmt(n) when is_number(n),
    do:
      n
      |> Kernel.*(1.0)
      |> Float.round(1)
      |> :erlang.float_to_binary(decimals: 1)
      |> String.trim_trailing(".0")

  defp fmt(n), do: to_string(n)
end
