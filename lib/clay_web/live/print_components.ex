defmodule ClayWeb.PrintComponents do
  @moduledoc """
  Print mode's panel (DESIGN.md 7.13): it takes the project sheet's place,
  as the Assemble tab does, while the viewer lays the parts out on the
  printer's plates. It has the printer, the plates (tap one to look at it),
  Arrange, below the progress and delivery group. The Print sheet's content
  (`ClayWeb.ExportComponents`) embeds these controls.

  The layout is `Clay.Plates`'; `ClayWeb.ProjectLive` owns the events.
  """

  use ClayWeb, :html

  alias Clay.{Export, Plates}
  alias ClayWeb.ExportComponents

  attr :report, :map, default: nil
  attr :back, :string, default: "objects"
  slot :inner_block, required: true

  def print_tab(assigns) do
    ~H"""
    <div id="print" class="k-on-surface flex-1 min-h-0 flex flex-col">
      <.nav_bar
        title={if @report && @report["scope"] == "replacement", do: "Replacement", else: "Print"}
        class="shrink-0"
      >
        <:trailing>
          <.button id="print-done" variant="plain" phx-click={JS.push("tab", value: %{tab: @back})}>
            {if @report && @report["scope"] == "replacement", do: "Back", else: "Done"}
          </.button>
        </:trailing>
      </.nav_bar>

      <div id="print-body" class="flex-1 min-h-0 overflow-y-auto overscroll-contain">
        <div class="px-4 pt-1 pb-8 space-y-6">
          {render_slot(@inner_block)}
        </div>
      </div>
    </div>
    """
  end

  attr :source, :string, default: "main"
  attr :sources, :list, default: [{"Main", "main"}]
  attr :layout, :map, default: nil, doc: "Clay.Plates' layout, nil while it's laid out"
  attr :plate, :integer, default: 1
  attr :job, :map, default: nil, doc: "the running or last plates job"
  attr :printers, :list, required: true, doc: "[{title, id}] for the picker"
  attr :printer, :string, required: true
  attr :report, :map, default: nil, doc: "the last export's report, for each plate's time"
  attr :read_only, :boolean, default: false, doc: "the account can't lay plates out"
  attr :undo, :boolean, default: false, doc: "Arrange replaced the user's arrangement"
  attr :dismissed, :any, default: nil, doc: "the overflow key the user dismissed (Clay.Plates)"
  attr :names, :map, default: %{}, doc: "object id => name, for the job's words"

  def controls(assigns) do
    assigns =
      assign(assigns,
        running: running?(assigns.job),
        failed: failed(assigns.job),
        moved: moved(assigns.layout),
        overflow: overflow(assigns.layout, assigns.dismissed),
        towers: towers(assigns.layout),
        current: current(assigns.report, assigns.layout)
      )

    ~H"""
    <div id="print-controls" class="space-y-6">
      <.group>
        <.form for={%{}} id="print-source" phx-change="print_source">
          <.list_row title="Source" icon="hero-cube">
            <:trailing>
              <.picker
                id="print-source-picker"
                name="source"
                value={@source}
                options={@sources}
                label="Print source"
              />
            </:trailing>
          </.list_row>
        </.form>
      </.group>
      <.group :if={@source == "main"}>
        <.form for={%{}} id="print-printer" phx-change="plates_printer">
          <.list_row title="Printer" icon="hero-printer">
            <:trailing>
              <.picker
                id="print-printer-picker"
                name="printer"
                value={@printer}
                options={@printers}
                label="Printer"
                disabled={@running or @read_only}
              />
            </:trailing>
          </.list_row>
        </.form>
      </.group>

      <.group :if={@report && (is_nil(@layout) || @report["scope"] in ["draft", "replacement"])}>
        <.list_row
          :for={plate <- @report["plates"] || []}
          id={"print-plate-#{plate["n"]}"}
          title={"Plate #{plate["n"]}"}
          subtitle={plate["name"]}
        />
      </.group>
      <section
        :if={@source == "main" and !(@report && @report["scope"] == "replacement")}
        id="print-plates"
        aria-label="Plates"
        class="space-y-3"
      >
        <.group :if={@running or (is_nil(@layout) and !@read_only and !@failed and is_nil(@report))}>
          <.list_row
            id="plates-progress"
            title="Laying out the plates"
            subtitle={stage(@job, @names)}
          >
            <:leading>
              <.ring value={(@job && @job.fraction) || 0} size="md" label="Laying out" />
            </:leading>
          </.list_row>
        </.group>

        <.group :if={@layout && !@running}>
          <.list_row
            :for={plate <- @layout["plates"]}
            id={"print-plate-#{plate["n"]}"}
            title={"#{plate["n"]}. #{plate["name"]}"}
            subtitle={plate_line(plate, @current)}
            selected={plate["n"] == @plate}
            as="button"
            aria-pressed={to_string(plate["n"] == @plate)}
            phx-click={pick_plate()}
            phx-value-n={plate["n"]}
          >
            <:leading>
              <.ring
                value={plate["fill"] || 0}
                size="sm"
                label={"#{percent(plate["fill"])} full"}
              />
            </:leading>
          </.list_row>
        </.group>

        <.notice :if={@moved != []} id="plates-moved" tone="warn" title="Moved to fit">
          {moved_text(@moved, @layout)}
        </.notice>

        <.notice
          :if={@overflow != [] and !@running}
          id="plates-overflow"
          tone="warn"
          title="Too big for the bed"
        >
          {Enum.map_join(@overflow, " ", &ExportComponents.plain(&1["message"], @names))}
          <:action>
            <.button id="plates-overflow-dismiss" size="sm" variant="plain" phx-click="plates_dismiss">
              Dismiss
            </.button>
          </:action>
        </.notice>

        <.notice
          :if={@towers != [] and !@running}
          id="plates-tower"
          tone="warn"
          title="No room for the prime tower"
        >
          {Enum.map_join(@towers, " ", &ExportComponents.plain(&1["message"], @names))}
        </.notice>

        <div :if={@layout && !@running && !@read_only} class="flex items-center gap-3">
          <.button
            id="plates-arrange"
            variant="tinted"
            icon="hero-rectangle-group"
            phx-click="plates_arrange"
          >
            Arrange
          </.button>
          <p id="plates-who" class="text-footnote text-label-2 flex-1">
            {if @layout["custom"],
              do: "Arranged by you. Drag a part to move it, or let Clay pack them again.",
              else: "Arranged by Clay. Drag a part to put it somewhere else."}
          </p>
        </div>
      </section>
    </div>
    """
  end

  attr :controls, :map, required: true

  def problems(assigns) do
    assigns =
      assigns
      |> assign(assigns.controls)
      |> assign(running: running?(assigns.controls.job), failed: failed(assigns.controls.job))

    ~H"""
    <.notice :if={@failed && !@running} id="plates-failed" tone="fail" title="No plates">
      {layout_failure(@failed, @names)}
      <:action>
        <.button id="plates-retry" size="sm" variant="plain" phx-click="plates_retry">
          Try again
        </.button>
        <.button :if={@undo} id="plates-undo" size="sm" variant="plain" phx-click="plates_undo">
          Undo Arrange
        </.button>
      </:action>
    </.notice>

    <.notice
      :if={@read_only and is_nil(@layout) and !@running}
      id="plates-read-only"
      tone="fail"
      icon="hero-lock-closed-mini"
      title="Your projects are read-only"
    >
      Add an allowance to lay out the plates.
      <:action>
        <.button size="sm" variant="plain" navigate={~p"/usage"}>Add an allowance</.button>
      </:action>
    </.notice>
    """
  end

  defp pick_plate do
    JS.dispatch("k:select",
      detail: %{group: "#print-plates", attr: "aria-pressed", current: true, confirm: true}
    )
    |> JS.push("plates_pick")
  end

  defp running?(job), do: job != nil and job.status == :running
  defp failed(%{kind: "plates", status: :error, message: message}), do: message
  defp failed(_), do: nil

  defp layout_failure(message, names) do
    ExportComponents.physical_failure(message, names) ||
      "Could not lay out the plates. Try again."
  end

  defp stage(%{stage: stage}, names) when is_binary(stage) and stage != "",
    do: ExportComponents.plain(stage, names)

  defp stage(_, _names), do: "Laying out the plates"

  # A plate's time only when the export is the current one, for this printer and
  # numbered the same.
  defp current(%{"stale" => false, "plates" => plates, "printer_id" => printer}, %{
         "printer_id" => printer
       }),
       do: Map.new(plates, &{&1["n"], &1})

  defp current(_report, _layout), do: %{}

  defp plate_line(%{"objects" => objects, "n" => n} = plate, current) do
    time = get_in(current, [n, "time_s"])

    [
      if(length(objects) == 1, do: "1 part", else: "#{length(objects)} parts"),
      "#{percent(plate["fill"])} full",
      time && Export.duration(time)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp percent(fill) when is_number(fill), do: "#{round(fill * 100)}%"
  defp percent(_), do: "0%"

  defp moved(%{"plates" => plates}), do: Enum.flat_map(plates, &(&1["moved"] || []))
  defp moved(_), do: []

  # A part bigger than the bed, unless the user dismissed this very overflow.
  defp overflow(layout, dismissed) do
    issues = Plates.overflow(layout)
    if issues != [] and Plates.overflow_key(issues) == dismissed, do: [], else: issues
  end

  # The planner found no corner clear for a plate's prime tower (export3mf_plates.py).
  defp towers(%{"issues" => issues}) when is_list(issues),
    do: Enum.filter(issues, &(&1["code"] == "tower_blocked"))

  defp towers(_), do: []

  defp moved_text(moved, layout) do
    names = Map.new(layout["parts"] || %{}, fn {id, p} -> {id, p["name"] || id} end)

    said =
      Enum.map_join(moved, ". ", fn %{"id" => id} = m ->
        "#{names[id] || id} #{why(m["reason"])}"
      end)

    said <> if(length(moved) == 1, do: ", so Clay moved it.", else: ", so Clay moved them.")
  end

  defp why("outside"), do: "was off the plate"
  defp why("overlap"), do: "sat too close to another part"
  defp why("excluded"), do: "was in the printer's no-go corner"
  defp why(_), do: "didn't fit where it was"
end
