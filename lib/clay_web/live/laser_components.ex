defmodule ClayWeb.LaserComponents do
  @moduledoc """
  The Laser sheet (docs/LASER.md 9), the Print sheet's twin for laser parts:
  the last laser export's sheets as a carousel, three facts (sheets, laser
  time, material), whether it cuts cleanly, how to set the layers up in xTool
  Studio, and the downloads: each sheet's SVG, the settings card and, on a
  page pushed inside the sheet, each part's own SVG. While an export job
  runs it shows its stage; when the design changed since, it offers Export
  again.

  A LiveComponent, so it reloads `export/laser/report.json` itself when the
  job it watches finishes. `ClayWeb.ProjectLive` renders the sheet
  (`#laser-sheet`) and this inside it while it is open.
  """

  use ClayWeb, :live_component

  alias Clay.Laser.Export
  alias ClayWeb.Project.SheetBar

  @sheet "laser-sheet"
  @layers [
    {"cut", "Cut", "Through the sheet"},
    {"score", "Score", "A light line"},
    {"engrave", "Engrave", "Filled areas"}
  ]

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, page: nil, refused: false)}

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    job = Enum.find(Enum.reverse(assigns.jobs), &(&1.kind == "laser"))
    finished = job && job.status == :done && job.id != socket.assigns[:loaded_after]

    report =
      cond do
        finished -> Export.last(assigns.project)
        Map.has_key?(socket.assigns, :report) -> socket.assigns.report
        true -> assigns.report
      end

    {:ok,
     socket
     |> assign(
       id: assigns.id,
       current_scope: Map.get(assigns, :current_scope),
       project: assigns.project,
       job: job,
       report: report,
       names: Map.get(assigns, :names, %{})
     )
     |> assign(loaded_after: if(finished, do: job.id, else: socket.assigns[:loaded_after]))}
  end

  @impl Phoenix.LiveComponent
  def handle_event(event, params, socket) do
    if Clay.Authz.authorize(socket.assigns.current_scope, :write, socket.assigns.project) == :ok,
      do: handle_laser_event(event, params, socket),
      else: {:noreply, redirect(socket, to: "/")}
  end

  defp handle_laser_event("laser_again", _, socket) do
    if Clay.Allowance.for_tenant(socket.assigns.project.tenant_id).read_only? do
      {:noreply, assign(socket, refused: true)}
    else
      Export.start(socket.assigns.project)
      {:noreply, assign(socket, page: nil, refused: false)}
    end
  end

  defp handle_laser_event("laser_page", %{"page" => page}, socket)
       when page in ~w(parts settings),
       do: {:noreply, assign(socket, page: page)}

  defp handle_laser_event("laser_page", _, socket), do: {:noreply, assign(socket, page: nil)}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        running: assigns.job && assigns.job.status == :running,
        failed: assigns.job && assigns.job.status == :error && assigns.job.message,
        sheet: @sheet
      )

    ~H"""
    <div id="laser-body" class="pb-2">
      <div class="k-print-bar">
        <SheetBar.sheet_bar
          sheet={@sheet}
          title={page_title(@page)}
          back={@page && page_js(@myself, "")}
          back_label="Laser"
          back_id="laser-back"
        />
      </div>
      <.notice
        :if={@refused}
        id="laser-refused"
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
      <.overview
        :if={is_nil(@page)}
        running={@running}
        failed={@failed}
        job={@job}
        report={@report}
        project={@project}
        names={@names}
        myself={@myself}
      />
      <.parts_page
        :if={@page == "parts" and @report}
        report={@report}
        project={@project}
        names={@names}
      />
      <.settings_page :if={@page == "settings" and @report} report={@report} />
    </div>
    """
  end

  defp page_js(myself, page), do: JS.push("laser_page", value: %{page: page}, target: myself)

  defp page_title("parts"), do: "Parts"
  defp page_title("settings"), do: "xTool Studio"
  defp page_title(_), do: "Laser"

  attr :running, :boolean, required: true
  attr :failed, :any, required: true
  attr :job, :map, default: nil
  attr :report, :map, default: nil
  attr :project, :map, required: true
  attr :names, :map, default: %{}
  attr :myself, :any, required: true

  defp overview(assigns) do
    ~H"""
    <div class="space-y-5">
      <.cutting :if={@running} job={@job} />
      <.notice
        :if={@failed && !@running}
        id="laser-failed"
        tone="fail"
        title="The laser files didn't export"
      >
        {@failed}
        <:action>
          <.button size="sm" variant="plain" phx-click="laser_again" phx-target={@myself}>
            Try again
          </.button>
        </:action>
      </.notice>
      <.empty_state
        :if={!@running and is_nil(@report) and !@failed}
        icon="hero-scissors"
        title="No laser files yet"
      >
        Clay lays every laser part flat on sheets of its material, offsets the cuts for the kerf and writes SVG for xTool Studio.
        <:actions>
          <.button variant="filled" icon="hero-scissors" phx-click="laser_again" phx-target={@myself}>
            Make laser files
          </.button>
        </:actions>
      </.empty_state>

      <%= if @report && !@running do %>
        <ol class="k-print-plates" aria-label="Sheets">
          <li :for={s <- @report["sheets"]} id={"laser-sheet-#{s["n"]}"} class="k-print-plate">
            <a href={download(@project, s["file"])} download>
              <.thumbnail
                src={Clay.Project.url(@project, Path.join(@project.dir, s["image"]))}
                alt={"Sheet #{s["n"]}: #{s["name"]}"}
                aspect="4:3"
                fit="contain"
              />
            </a>
            <div class="flex items-baseline gap-2 mt-2">
              <span class="text-subhead font-semibold flex-1 k-trunc">{sheet_name(s)}</span>
              <span class="text-subhead text-label-2 k-tnum shrink-0">
                {Export.duration(s["time_s"])}
              </span>
            </div>
            <p class="text-footnote text-label-2 k-trunc">{sheet_line(s)}</p>
          </li>
        </ol>

        <.stat_group class="k-print-stats">
          <.stat
            value={length(@report["sheets"])}
            label={if length(@report["sheets"]) == 1, do: "sheet", else: "sheets"}
          />
          <.stat value={Export.duration(@report["total_time_s"] || 0)} label="laser time" />
          <.stat {material_stat(@report["materials"])} />
        </.stat_group>

        <.group>
          <.readiness report={@report} names={@names} myself={@myself} />
          <.list_row
            id="laser-studio"
            title="Set up xTool Studio"
            subtitle="Red cuts, blue scores, black engraves"
            icon="hero-adjustments-horizontal"
            chevron
            phx-click={page_js(@myself, "settings")}
          >
            <:trailing>
              <span class="flex -space-x-1">
                <.object_dot :for={{layer, _, _} <- layers()} color={@report["colors"][layer]} />
              </span>
            </:trailing>
          </.list_row>
        </.group>

        <div class="space-y-3">
          <.button
            :for={s <- @report["sheets"]}
            id={"laser-download-#{s["n"]}"}
            variant={if s["n"] == 1, do: "filled", else: "tinted"}
            size="lg"
            block
            icon="hero-arrow-down-tray"
            href={download(@project, s["file"])}
            download
          >
            {if length(@report["sheets"]) == 1, do: "Download the SVG", else: "Sheet #{s["n"]} SVG"}
          </.button>
        </div>

        <.group>
          <.list_row
            id="laser-parts"
            title="Parts"
            subtitle="Each part as its own SVG"
            icon="hero-square-3-stack-3d"
            chevron
            phx-click={page_js(@myself, "parts")}
          />
          <.list_row
            id="laser-settings"
            title="Settings card"
            subtitle="Layers, power and speed per material"
            icon="hero-document-text"
            href={download(@project, @report["settings"])}
            download
          >
            <:trailing><.glyph name="hero-arrow-down-tray-mini" class="size-4" /></:trailing>
          </.list_row>
        </.group>

        <p class="text-footnote text-label-2 px-gutter">
          For the xTool P3: every path closed, three flat colours, cuts already offset by half the kerf. Leave Studio's Kerf offset at 0.
        </p>
      <% end %>
    </div>
    """
  end

  attr :job, :map, required: true

  defp cutting(assigns) do
    ~H"""
    <div id="laser-running" class="space-y-5" aria-live="polite">
      <div class="k-print-plates" aria-hidden="true">
        <div class="k-print-plate">
          <.skeleton shape="block" class="aspect-[4/3] rounded-card" />
          <.skeleton class="w-2/3 mt-2" />
        </div>
      </div>
      <.group>
        <.list_row title={stage(@job.stage)} subtitle="A few seconds">
          <:leading><.ring value={@job.fraction} size="md" label="Exporting" /></:leading>
        </.list_row>
      </.group>
    </div>
    """
  end

  attr :report, :map, required: true
  attr :names, :map, default: %{}
  attr :myself, :any, required: true

  defp readiness(assigns) do
    issues = Enum.reject(assigns.report["issues"] || [], &(&1["severity"] == "info"))
    errors = Enum.filter(issues, &(&1["severity"] == "error"))

    assigns =
      assign(assigns,
        issues: issues,
        tone:
          cond do
            errors != [] -> "fail"
            issues != [] or assigns.report["stale"] -> "warn"
            true -> "pass"
          end,
        title:
          cond do
            assigns.report["stale"] ->
              "Out of date"

            errors != [] ->
              "Won't cut as it is"

            issues != [] ->
              "#{length(issues)} #{if length(issues) == 1, do: "thing", else: "things"} to look at"

            true ->
              "Ready to cut"
          end
      )

    ~H"""
    <.list_row
      id="laser-ready"
      title={@title}
      subtitle={
        cond do
          @report["stale"] -> "The design changed since this export"
          @issues != [] -> kinds(@issues)
          true -> "Cuts and engraves cleanly"
        end
      }
    >
      <:leading><.status tone={@tone} /></:leading>
      <:trailing :if={@report["stale"]}>
        <.button size="sm" variant="tinted" phx-click="laser_again" phx-target={@myself}>
          Export again
        </.button>
      </:trailing>
    </.list_row>
    <.list_row
      :for={{i, n} <- Enum.with_index(@issues, 1)}
      id={"laser-issue-#{n}"}
      title={elem(split_issue(i["message"], @names), 0)}
      subtitle={elem(split_issue(i["message"], @names), 1)}
      class="k-print-issue"
    >
      <:leading>
        <.status size="sm" tone={if i["severity"] == "error", do: "fail", else: "warn"} />
      </:leading>
    </.list_row>
    """
  end

  attr :report, :map, required: true
  attr :project, :map, required: true
  attr :names, :map, default: %{}

  defp parts_page(assigns) do
    ~H"""
    <.group>
      <.list_row
        :for={p <- @report["parts"]}
        id={"laser-part-#{p["id"]}"}
        title={@names[p["id"]] || p["id"]}
        subtitle="SVG, cuts to size"
        href={download(@project, p["file"])}
        download
      >
        <:trailing><.glyph name="hero-arrow-down-tray-mini" class="size-4" /></:trailing>
      </.list_row>
    </.group>
    """
  end

  attr :report, :map, required: true

  defp settings_page(assigns) do
    ~H"""
    <div class="space-y-5">
      <p class="text-subhead text-label-2 px-gutter">
        Import an SVG, then set each colour's layer. Studio makes the layers but doesn't know which is which.
      </p>
      <.group :for={m <- @report["materials"]} id={"laser-material-#{m["id"]}"}>
        <.list_row
          title={m["title"]}
          subtitle={material_line(m)}
          icon="hero-square-2-stack"
        />
        <.list_row
          :for={{layer, label, what} <- layers()}
          :if={get_in(m, ["settings", layer])}
          title={label}
          subtitle={what}
        >
          <:leading><.object_dot color={@report["colors"][layer]} /></:leading>
          <:trailing>
            <span class="k-tnum">{setting_line(layer, get_in(m, ["settings", layer]))}</span>
          </:trailing>
        </.list_row>
      </.group>
      <p class="text-footnote text-label-2 px-gutter">
        Leave Kerf offset at 0 and Resize slots off: the cuts are already offset, so parts come out the size they were drawn. Keep processing order on Auto. These are starting points from published P3 numbers; run Studio's material test on a new sheet.
      </p>
    </div>
    """
  end

  defp layers, do: @layers

  defp material_line(m) do
    thickness =
      if m["measured"],
        do: "#{fmt(m["thickness"])} mm measured",
        else: "#{fmt(m["thickness"])} mm nominal"

    preset = if m["preset"], do: ", Studio material #{m["preset"]}", else: ""
    "#{thickness}, kerf #{m["kerf"]} mm#{preset}"
  end

  defp setting_line("engrave", s),
    do: "#{s["power"]}% · #{s["speed"]} mm/s · #{s["lines_per_cm"] || 100}/cm"

  defp setting_line(_layer, s), do: "#{s["power"]}% · #{s["speed"]} mm/s · #{s["passes"] || 1}×"

  defp sheet_name(%{"name" => name, "material_title" => name, "n" => n}), do: "Sheet #{n}"
  defp sheet_name(%{"name" => name}), do: name

  defp sheet_line(s) do
    [w, h] = s["size_mm"]
    parts = length(s["parts"])

    "#{s["material_title"]}, #{fmt(w)} × #{fmt(h)} mm, #{parts} #{if parts == 1, do: "part", else: "parts"}"
  end

  # One material reads "3 mm / basswood plywood"; several, "2 / materials".
  defp material_stat([m]) do
    case Export.split_title(m["title"]) do
      {name, nil} -> %{value: "#{fmt(m["thickness"])} mm", label: name}
      {name, thickness} -> %{value: thickness, label: name}
    end
  end

  defp material_stat(materials), do: %{value: length(materials), label: "materials"}

  defp stage(nil), do: "Exporting"
  defp stage(stage), do: String.capitalize(String.first(stage)) <> String.slice(stage, 1..-1//1)

  # "Small hole, drop out".
  defp kinds(issues) do
    issues
    |> Enum.map(&String.replace(&1["code"] || "issue", "_", " "))
    |> Enum.uniq()
    |> Enum.join(", ")
    |> String.capitalize()
  end

  # Messages are written for the agent too: "box_lid: A hole ...". On screen that's the part's
  # name over what's wrong with it.
  defp split_issue(message, names) when is_binary(message) do
    case Regex.run(~r/^([a-z0-9_]+): (.*)$/s, message) do
      [_, id, rest] -> {names[id] || String.replace(id, "_", " "), rest}
      _ -> {"The export", message}
    end
  end

  defp split_issue(_message, _names), do: {"The export", ""}

  defp download(project, rel), do: Clay.Downloads.file_url(project, rel)

  defp fmt(n) when is_float(n) and n == trunc(n), do: trunc(n)
  defp fmt(n), do: n
end
