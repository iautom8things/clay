defmodule ClayWeb.CurveSplitComponents do
  @moduledoc """
  The Curve split panel (DESIGN.md 7.7, split-DESIGN 5): cut a piece off a
  part along a seam on its surface, in three steps a `stepper` shows.

  1. **Mark the piece.** Tap it in the viewer (Take off, or Keep for what
     stays), or draw a curve round it. Smaller and Bigger walk the part
     tree; a notice says whether it comes off in one piece. Continue runs
     Generating (`Clay.CurveSplit.Preview`), with its stages and Cancel, and
     says so when it had to add seams.
  2. **Adjust cut surface.** Planar or Bulge fill, the plug's Height, Taper
     angle, Area (six stops, the ones with no room hatched) and Tolerance,
     the side the plug goes on, a summary line and the checks. The sliders
     move the viewer's preview as they drag (`clay:curve-split-live`).
  3. **Cut.** Start cut is a curve_split `plugin_run`
     (`Clay.CurveSplit.to_args/1`); it ends with the panel closing and an
     Undo toast.

  One column like Texture's (the `tx-*` layout): a pinned title bar and
  stepper, a scrolling body, a pinned footer with the one `filled` button.
  Hosted, the panel opens and Continue and Start cut show disabled with
  `ClayWeb.ChatOnly`'s hint: the agent cuts.
  """

  use ClayWeb, :html

  alias Clay.CurveSplit
  alias ClayWeb.ChatOnly

  # The height slider runs from the shortest plug to this, and Tolerance from the least gap
  # to this; the plugin takes up to 20 mm and 1 mm.
  @height_max 10
  @tolerance_max 0.6

  attr :split, :map, required: true, doc: "ProjectLive's curve split state"
  attr :object, :any, required: true, doc: "the scene object being cut"
  attr :job, :any, default: nil, doc: "the running Generating or plugin job"
  attr :material, :string, default: nil, doc: "the part's material, for the fit's footnote"

  def panel(assigns) do
    s = assigns.split

    assigns =
      assign(assigns,
        s: s,
        current: %{mark: 1, surface: 2, cut: 3}[s.step],
        e: CurveSplit.effective(s),
        ready: CurveSplit.ready?(s) and not ChatOnly.on?(),
        piece: CurveSplit.piece_words(s),
        points: points(s)
      )

    ~H"""
    <div
      id="curve-split-panel"
      phx-hook=".CurveSplitPanel"
      class="tx-panel"
      data-object={@s.object}
      data-step={@s.step}
    >
      <.nav_bar title="Curve split">
        <:leading>
          <.button
            :if={@s.step != :mark}
            id="curve-split-back"
            variant="plain"
            icon="hero-chevron-left-mini"
            class="-ml-1 px-1"
            disabled={@s.busy == :cutting}
            phx-click="curve_split_back"
          >
            Edit split line
          </.button>
        </:leading>
        <:trailing>
          <.icon_button
            id="curve-split-close"
            icon="hero-x-mark-mini"
            label="Close Curve split"
            variant="gray"
            size="sm"
            tooltip={false}
            phx-click="curve_split_close"
          />
        </:trailing>
      </.nav_bar>
      <div class="px-gutter pb-3">
        <.stepper id="curve-split-steps" steps={CurveSplit.steps()} current={@current} />
      </div>

      <.form
        for={%{}}
        id="curve-split-form"
        phx-change="curve_split_form"
        phx-submit="curve_split_form"
        class="tx-form"
      >
        <div class="tx-body">
          <.mark_step :if={@s.step == :mark} s={@s} piece={@piece} points={@points} />
          <.surface_step :if={@s.step != :mark} s={@s} e={@e} material={@material} />
        </div>

        <div class="tx-foot">
          <ChatOnly.hint_notice id="curve-split-chat-only" />
          <div :if={@s.busy} id="curve-split-busy" class="tx-busy" role="status">
            <.ring value={@job && @job.fraction} size="md" label={busy_label(@s)} />
            <span class="flex-1 min-w-0 k-trunc">{busy_label(@s)}: {job_stage(@job)}</span>
            <.button
              id="curve-split-cancel"
              variant="plain"
              size="sm"
              phx-click={if @s.busy == :cutting, do: "plugin_cancel", else: "curve_split_cancel"}
            >
              Cancel
            </.button>
          </div>
          <div class="flex min-w-0 items-center gap-3">
            <div class="min-w-0 flex-1">
              <div
                id="curve-split-summary"
                class="text-subhead font-semibold tabular-nums"
              >
                {if @s.step == :mark, do: mark_hint(@s), else: CurveSplit.summary(@s)}
              </div>
            </div>
            <.button
              :if={@s.step == :mark}
              id="curve-split-continue"
              loading={@s.busy != nil and @s.busy != false}
              data-job-progress={ClayWeb.Project.Jobs.progress(@job)}
              variant="filled"
              size="lg"
              disabled={!@ready}
              phx-click="curve_split_continue"
            >
              Continue
            </.button>
            <.button
              :if={@s.step != :mark}
              id="curve-split-apply"
              loading={@s.busy == :cutting}
              data-job-progress={ClayWeb.Project.Jobs.progress(@job)}
              variant="filled"
              size="lg"
              disabled={!@ready}
              phx-click="curve_split_apply"
            >
              {if @s.busy == :cutting, do: "Cutting", else: "Start cut"}
            </.button>
          </div>
        </div>
      </.form>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".CurveSplitPanel">
      // The plug sliders move the viewer's preview while they drag; the server follows on
      // change. Area sends its stop number (1 to 6).
      export default {
        mounted() {
          this.onInput = e => {
            const t = e.target
            if (t.type !== "range" || !t.name) return
            window.dispatchEvent(new CustomEvent("clay:curve-split-live", {detail: {name: t.name, value: Number(t.value)}}))
          }
          this.el.addEventListener("input", this.onInput)
        },
      }
    </script>
    """
  end

  # ---- step 1: Mark the piece -----------------------------------------------------

  attr :s, :map, required: true
  attr :piece, :string, default: nil
  attr :points, :integer, default: 0

  defp mark_step(assigns) do
    ~H"""
    <.segmented
      id="curve-split-method"
      name="method"
      label="How to mark the piece"
      value={@s.method}
      options={[{"tap", "Tap a piece"}, {"draw", "Draw a curve"}]}
    />

    <%= if @s.method == :tap do %>
      <.segmented
        id="curve-split-sign"
        name="sign"
        label="What a tap does"
        value={@s.sign}
        options={[
          %{value: "take", label: "Take off", icon: "hero-plus-circle-mini"},
          %{value: "keep", label: "Keep", icon: "hero-minus-circle-mini"}
        ]}
      />
      <.group id="curve-split-piece-group">
        <.list_row
          id="curve-split-piece"
          title="Piece"
          subtitle={@piece || "Nothing marked yet"}
        >
          <:trailing>
            <div class="flex items-center gap-1">
              <.icon_button
                id="curve-split-smaller"
                icon="hero-arrows-pointing-in-mini"
                label="Smaller"
                variant="gray"
                size="sm"
                disabled={CurveSplit.takes(@s) == 0}
                phx-click="curve_split_command"
                phx-value-name="smaller"
              />
              <.icon_button
                id="curve-split-bigger"
                icon="hero-arrows-pointing-out-mini"
                label="Bigger"
                variant="gray"
                size="sm"
                disabled={CurveSplit.takes(@s) == 0}
                phx-click="curve_split_command"
                phx-value-name="bigger"
              />
            </div>
          </:trailing>
        </.list_row>
      </.group>
      <.marks
        :if={@s.seeds != []}
        id="curve-split-taps"
        words={taps(@s.seeds)}
        undo="Undo tap"
      />
    <% else %>
      <.group id="curve-split-draw-group">
        <.list_row
          id="curve-split-curve"
          title="Draw curve"
          subtitle={curve_words(@s, @points)}
        >
          <:trailing>
            <.button
              :if={@points >= 3 and not closed?(@s)}
              id="curve-split-close-curve"
              variant="plain"
              size="sm"
              phx-click="curve_split_command"
              phx-value-name="close"
            >
              Close curve
            </.button>
          </:trailing>
        </.list_row>
        <.list_row as="label" title="Snap to creases" subtitle="Alt draws a plain path">
          <:trailing>
            <.switch id="curve-split-snap" name="snap" checked={@s.snap} label="Snap to creases" />
          </:trailing>
        </.list_row>
      </.group>
      <.marks
        :if={@points > 0}
        id="curve-split-points"
        words={"#{@points} #{if @points == 1, do: "point", else: "points"}"}
        undo="Undo point"
      />
    <% end %>

    <%!-- Once the preview has added the cuts, they say what the viewer could only guess. --%>
    <.separation :if={not @s.confirm} s={@s} />

    <.notice
      :if={@s.confirm}
      id="curve-split-added"
      tone="note"
      icon="hero-scissors"
      title={"Added #{added_words(CurveSplit.added(@s))}"}
    >
      Where the piece still touched the rest. Continue keeps them.
      <:action>
        <.button id="curve-split-redraw" variant="plain" size="sm" phx-click="curve_split_back">
          Draw them myself
        </.button>
      </:action>
    </.notice>

    <.refusal s={@s} />

    <p id="curve-split-tip" class="tx-help">
      {if @s.method == :tap,
        do:
          "Tap the piece you want off; tap what stays if the cut goes too far. Shift-click or press and hold to keep.",
        else: "Click along the surface to draw a closed curve; click the first point to close it."}
    </p>
    """
  end

  attr :id, :string, required: true
  attr :words, :string, required: true
  attr :undo, :string, required: true

  defp marks(assigns) do
    ~H"""
    <div id={@id} class="tx-line -mt-2">
      <span class="tx-help flex-1 tabular-nums">{@words}</span>
      <.button
        id={"#{@id}-undo"}
        variant="plain"
        size="sm"
        icon="hero-arrow-uturn-left-mini"
        phx-click="curve_split_command"
        phx-value-name="undo"
      >
        {@undo}
      </.button>
      <.icon_button
        id={"#{@id}-clear"}
        icon="hero-trash-mini"
        label="Clear"
        variant="gray"
        size="sm"
        phx-click="curve_split_command"
        phx-value-name="clear"
      />
    </div>
    """
  end

  attr :s, :map, required: true

  defp separation(assigns) do
    assigns =
      assign(assigns,
        attached: attached(assigns.s),
        flat?: CurveSplit.flat_piece?(assigns.s)
      )

    ~H"""
    <%= cond do %>
      <% @s.error -> %>
      <% @flat? -> %>
        <.notice id="curve-split-flat" tone="note">
          {CurveSplit.flat_piece_error()}
        </.notice>
      <% @attached > 0 -> %>
        <.notice id="curve-split-attached" tone="note" icon="hero-link">
          Still attached in {places(@attached)}: Continue adds the cuts it needs
          <:action>
            <.button
              id="curve-split-show-attached"
              variant="plain"
              size="sm"
              phx-click="curve_split_command"
              phx-value-name="show_attached"
            >
              Show
            </.button>
          </:action>
        </.notice>
      <% marked?(@s) -> %>
        <.notice id="curve-split-free" tone="pass">Comes off in one piece</.notice>
      <% true -> %>
    <% end %>
    """
  end

  attr :s, :map, required: true

  defp refusal(assigns) do
    assigns = assign(assigns, code: get_in(assigns.s, [:preview, :result, "refusal", "code"]))

    ~H"""
    <.notice :if={@s.error} id="curve-split-error" tone="fail">
      {@s.error}
      <:action :if={@code == "not_closed"}>
        <.button
          id="curve-split-repair"
          variant="plain"
          size="sm"
          phx-click={repair(@s.name)}
        >
          Repair
        </.button>
      </:action>
    </.notice>
    """
  end

  # ---- step 2: Adjust cut surface -------------------------------------------------

  attr :s, :map, required: true
  attr :e, :map, required: true
  attr :material, :string, default: nil

  defp surface_step(assigns) do
    s = assigns.s
    max_plug = CurveSplit.max_plug(s)
    checks = CurveSplit.checks(s)

    assigns =
      assign(assigns,
        bulge: assigns.e.fill == "bulge",
        magnet: assigns.e.fill == "magnet",
        pentagon: assigns.e.fill == "pentagon",
        cv: CurveSplit.connector_values(s),
        height_max: @height_max,
        tolerance_max: @tolerance_max,
        no_bulge: CurveSplit.no_bulge(s),
        stops: CurveSplit.stops(s),
        blocked_stops: CurveSplit.blocked_stops(s),
        height_blocked:
          if(max_plug && max_plug < @height_max,
            do: [%{from: max_plug, to: @height_max, reason: "No room behind the cut for more"}],
            else: []
          ),
        fits: CurveSplit.fits(s),
        sides: sides(s),
        pentagon_sides: [{"piece", "Piece"}, {"rest", "Rest"}],
        checks: checks,
        warnings: get_in(s, [:preview, :result, "warnings"]) || [],
        failing: Enum.count(checks, &(!&1.ok)),
        locked: s.busy == :cutting
      )

    ~H"""
    <.refusal s={@s} />

    <fieldset class="contents" disabled={@locked}>
      <div class="grid gap-2">
        <.segmented
          id="curve-split-fill"
          name="fill"
          label="Connector"
          value={@e.fill}
          options={[
            {"planar", "Flat"},
            %{value: "bulge", label: "Plug", disabled: @no_bulge != nil},
            {"magnet", "Magnet"},
            {"pentagon", "Peg"}
          ]}
        />
        <p
          :if={@no_bulge != nil and !@magnet and !@pentagon}
          id="curve-split-no-bulge"
          class="tx-help"
        >
          Bulge fill is not available for this region. {@no_bulge}
        </p>
        <p :if={@no_bulge == nil and @e.fill == "planar"} class="tx-help">
          The cut surfaces glue flat: no connector, so line the pieces up by eye.
        </p>
        <p :if={@magnet} class="tx-help">
          Mirrored cylindrical blind pockets on both halves so disc magnets snap the pieces together.
        </p>
        <p :if={@pentagon} class="tx-help">
          Self-aligning 5-sided keyed peg and matching socket: resists rotation and fits one way.
        </p>
      </div>

      <.group :if={@magnet} id="curve-split-magnet">
        <.list_row as="label" title="Magnet size" subtitle="Mirrored pocket in both halves">
          <:trailing>
            <.picker
              id="curve-split-magnet-preset"
              name="magnet"
              label="Magnet preset"
              value={@cv.magnet}
              options={CurveSplit.magnet_presets()}
            />
          </:trailing>
        </.list_row>
        <div class="tx-cell">
          <.slider
            id="curve-split-magnet-diameter"
            name="magnet_diameter"
            label="Diameter"
            value={num(@cv.magnet_diameter)}
            min={2}
            max={20}
            step={0.5}
            unit="mm"
            reset="curve_split_reset"
            debounce="150"
            editable
          />
        </div>
        <div class="tx-cell">
          <.slider
            id="curve-split-magnet-depth"
            name="magnet_depth"
            label="Depth"
            value={num(@cv.magnet_depth)}
            min={0.5}
            max={10}
            step={0.5}
            unit="mm"
            reset="curve_split_reset"
            debounce="150"
            editable
          />
        </div>
        <div class="tx-cell">
          <.slider
            id="curve-split-magnet-tolerance"
            name="tolerance"
            label="Clearance"
            value={num(@e.tolerance)}
            min={CurveSplit.min_tolerance()}
            max={@tolerance_max}
            step={0.01}
            unit="mm"
            display={"#{mm(@e.tolerance)} mm"}
            ticks={Enum.map(@fits, &elem(&1, 1))}
            help={fit_words(@fits, @s, @material)}
            reset="curve_split_reset"
            debounce="150"
          />
        </div>
      </.group>

      <.group :if={@pentagon} id="curve-split-pentagon">
        <div class="tx-cell">
          <.slider
            id="curve-split-peg-size"
            name="peg_size"
            label="Peg width"
            value={num(@cv.peg_size)}
            min={3}
            max={20}
            step={0.5}
            unit="mm"
            reset="curve_split_reset"
            debounce="150"
            editable
          />
        </div>
        <div class="tx-cell">
          <.slider
            id="curve-split-pentagon-height"
            name="height"
            label="Height"
            value={num(@e.height)}
            min={CurveSplit.min_height()}
            max={@height_max}
            step={0.1}
            unit="mm"
            reset="curve_split_reset"
            debounce="150"
            editable
          />
        </div>
        <div class="tx-cell">
          <.slider
            id="curve-split-pentagon-tolerance"
            name="tolerance"
            label="Clearance"
            value={num(@e.tolerance)}
            min={CurveSplit.min_tolerance()}
            max={@tolerance_max}
            step={0.01}
            unit="mm"
            display={"#{mm(@e.tolerance)} mm"}
            ticks={Enum.map(@fits, &elem(&1, 1))}
            help={fit_words(@fits, @s, @material)}
            reset="curve_split_reset"
            debounce="150"
          />
        </div>
        <div class="tx-cell">
          <.segmented
            id="curve-split-pentagon-on"
            name="plug_on"
            label="Peg on"
            value={@e.plug_on}
            options={@pentagon_sides}
          />
        </div>
      </.group>

      <.group :if={@bulge} id="curve-split-plug">
        <div class="tx-cell">
          <.slider
            id="curve-split-height"
            name="height"
            label="Height"
            value={num(@e.height)}
            min={CurveSplit.min_height()}
            max={@height_max}
            step={0.1}
            unit="mm"
            reset="curve_split_reset"
            blocked={@height_blocked}
            debounce="150"
            editable
          />
        </div>
        <div class="tx-cell">
          <.slider
            id="curve-split-taper"
            name="taper"
            label="Taper angle"
            value={num(@e.taper)}
            min={0}
            max={CurveSplit.max_taper()}
            step={1}
            unit="°"
            reset="curve_split_reset"
            debounce="150"
          />
        </div>
        <div :if={@stops != []} class="tx-cell">
          <.slider
            id="curve-split-area"
            name="area"
            label="Area"
            value={@e.stop}
            min={1}
            max={length(@stops)}
            step={1}
            ticks={Enum.map(@stops, & &1.stop)}
            display={area_words(@e.area)}
            reset="curve_split_reset"
            blocked={@blocked_stops}
            debounce="150"
          />
        </div>
        <div class="tx-cell">
          <.slider
            id="curve-split-tolerance"
            name="tolerance"
            label="Tolerance"
            value={num(@e.tolerance)}
            min={CurveSplit.min_tolerance()}
            max={@tolerance_max}
            step={0.01}
            unit="mm"
            display={"#{mm(@e.tolerance)} mm"}
            ticks={Enum.map(@fits, &elem(&1, 1))}
            help={fit_words(@fits, @s, @material)}
            reset="curve_split_reset"
            blocked={[
              %{
                from: CurveSplit.min_tolerance(),
                to: CurveSplit.xy_error(),
                reason: "A gap under 0.10 mm won't let the plug seat"
              }
            ]}
            debounce="150"
          />
        </div>
        <div class="tx-cell">
          <.segmented
            id="curve-split-plug-on"
            name="plug_on"
            label="Plug on"
            value={@e.plug_on}
            options={@sides}
          />
          <p class="tx-help">
            {side_help(@s, @e.plug_on)}
          </p>
        </div>
      </.group>
    </fieldset>

    <.group :if={@checks != []}>
      <.disclosure
        id="curve-split-checks"
        title="Checks"
        subtitle={
          if @failing == 0,
            do: "All #{length(@checks)} pass",
            else: "#{@failing} to look at"
        }
        open={@failing > 0}
      >
        <:leading>
          <.status
            tone={if @failing == 0, do: "pass", else: "warn"}
            label={if @failing == 0, do: "Passed", else: "Needs a look"}
          />
        </:leading>
        <ul class="grid gap-2 pb-2">
          <li :for={c <- @checks} id={"curve-split-check-#{c.code}"}>
            <.status_text
              tone={if c.ok, do: "pass", else: "warn"}
              glyph={if c.ok, do: "check", else: "triangle"}
            >
              {c.text}
            </.status_text>
          </li>
        </ul>
      </.disclosure>
    </.group>

    <div :if={@warnings != []} id="curve-split-warnings" class="grid gap-2">
      <.notice
        :for={{warning, index} <- Enum.with_index(@warnings)}
        id={"curve-split-warning-#{index}"}
        tone="warn"
      >
        {warning}
      </.notice>
    </div>
    """
  end

  defp sides(s) do
    for {side, label} <- [{"piece", "Piece"}, {"rest", "Rest"}] do
      %{value: side, label: label, disabled: CurveSplit.side_ok(s, side) != :ok}
    end
  end

  defp side_help(s, side) do
    other = if side == "piece", do: "rest", else: "piece"

    case CurveSplit.side_ok(s, other) do
      :ok ->
        "The plug stands on the #{CurveSplit.side_word(side)}; tap the arrow on the model to flip it."

      {:error, why} ->
        "#{why}."
    end
  end

  defp fit_words(fits, s, material) do
    detents = Enum.map_join(fits, " · ", fn {name, mm} -> "#{name} #{mm(mm)}" end)
    "#{detents} mm · #{CurveSplit.fit_source(s, material)}"
  end

  # Repair goes to the composer, where the agent runs the repair plugin. A helper: the
  # parity scan reads literal strings in phx-click as event names.
  defp repair(name),
    do: JS.push("plugin_example", value: %{say: "Repair #{name}", plugin: "Repair"})

  # ---- words ------------------------------------------------------------------

  defp busy_label(%{busy: :cutting}), do: "Cutting"
  defp busy_label(%{step: :mark}), do: "Generating curve"
  defp busy_label(_s), do: "Updating the cut"

  # The footer says what Continue needs, then what it does.
  defp mark_hint(%{confirm: true}), do: "Keep the added cuts?"

  defp mark_hint(s) do
    cond do
      CurveSplit.ready?(s) -> "Next: the cut surface"
      s.method == :tap -> "Tap the piece to cut off"
      true -> "Draw a closed curve round the piece"
    end
  end

  defp taps(seeds) do
    take = Enum.count(seeds, &(!&1["keep"]))
    keep = length(seeds) - take

    [
      take > 0 && "#{take} #{if take == 1, do: "tap", else: "taps"} to take off",
      keep > 0 && "#{keep} to keep"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp curve_words(s, points) do
    cond do
      points == 0 -> "Click on the model to start"
      closed?(s) and length(s.curve) > 1 -> "#{length(s.curve)} closed curves"
      closed?(s) -> "Closed"
      points < 3 -> "At least 3 points to close it"
      true -> "Click the first point to close it"
    end
  end

  # The loop being drawn, or else the last one closed.
  defp points(%{mark: %{drawing: n}}) when n > 0, do: n
  defp points(s), do: s.curve |> List.last() |> Kernel.||([]) |> length()

  defp closed?(%{mark: %{closed: closed}}), do: closed
  defp closed?(_s), do: false

  defp attached(%{method: :draw, mark: %{closed: true, attached: n}}), do: n
  defp attached(_s), do: 0

  defp marked?(%{method: :tap} = s), do: CurveSplit.takes(s) > 0 and s.mark != nil
  defp marked?(s), do: closed?(s)

  defp places(1), do: "1 place"
  defp places(n), do: "#{n} places"

  defp added_words(1), do: "1 cut"
  defp added_words(n), do: "#{n} cuts"

  defp area_words(nil), do: nil
  defp area_words(pct) when pct < 1, do: "Under 1%"
  defp area_words(pct), do: "#{round(pct)}%"

  defp mm(n), do: :erlang.float_to_binary(n * 1.0, decimals: 2)

  defp num(n) when is_float(n), do: Float.round(n, 2)
  defp num(n), do: n

  defp job_stage(%{stage: stage}) when is_binary(stage) do
    case String.split(stage, ": ", parts: 2) do
      [_, rest] -> String.downcase(rest)
      _ -> String.downcase(stage)
    end
  end

  defp job_stage(_), do: "starting"
end
