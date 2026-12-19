defmodule ClayWeb.ColorComponents do
  @moduledoc """
  The Colors panel (DESIGN.md 7.7): pick a filament and paint parts of the
  model with it in the viewer's Colors mode, then Apply, which is a
  print_extras `plugin_run` (`Clay.Coloring.to_args/1`).

  One column like Texture's: a pinned title bar, a scrolling body (the tip,
  the palette, the colours on this part, paint the panel can't change, Clear
  all) and a pinned footer with the filament count and Apply. "+" and Change
  push the filament page (`ClayWeb.FilamentComponents.filament_page/1`)
  inside the same sheet. At the phone's peek detent only the title bar, with
  Apply, and the palette show, so the canvas keeps the model.

  Hosted, the panel opens, and Apply shows disabled with
  `ClayWeb.ChatOnly`'s hint: the agent paints.
  """

  use ClayWeb, :html

  import ClayWeb.FilamentComponents, only: [filament_page: 1]

  alias Clay.Coloring
  alias ClayWeb.ChatOnly

  attr :coloring, :map, required: true, doc: "ProjectLive's coloring state"
  attr :object, :any, required: true, doc: "the scene object being painted"
  attr :scene, :any, required: true
  attr :job, :any, default: nil, doc: "the running plugin job, while it applies"

  def panel(assigns) do
    c = assigns.coloring
    filaments = Coloring.filament_count(assigns.scene, c)

    assigns =
      assign(assigns,
        c: c,
        palette: Coloring.palette(assigns.scene, c),
        rows: Coloring.rows(c),
        locked: length(c.held),
        filaments: filaments,
        over: filaments > Coloring.ams(),
        apply?: Coloring.dirty?(c) and not c.busy and not ChatOnly.on?()
      )

    ~H"""
    <div
      id="colors-panel"
      phx-hook=".ColorsPanel"
      class="co-panel"
      data-object={@object.id}
      data-page={page_name(@c.page)}
    >
      <.filament_page
        :if={@c.page != :main}
        id="colors-filament"
        current={@c.draft || @c.current}
        material={@c.base["material"]}
        tab={@c.tab}
        query={@c.query}
        used={Coloring.in_project(@scene, @c)}
        back="color_page"
        pick="color_pick"
        tab_event="color_tab"
        search="color_search"
        hex="color_hex"
      />

      <div :if={@c.page == :main} class="co-bar">
        <.object_dot size="lg" color={Map.get(@object, :color)} role={Map.get(@object, :role)} />
        <div class="min-w-0 flex-1">
          <h2 class="text-headline">Colors</h2>
          <p class="text-footnote text-label-2 k-trunc">{@object.name}</p>
        </div>
        <.button
          id="colors-apply-peek"
          variant="filled"
          size="sm"
          class="co-peek"
          disabled={!@apply?}
          loading={@c.busy}
          data-job-progress={ClayWeb.Project.Jobs.progress(@job)}
          phx-click="color_apply"
        >
          {if @c.busy, do: "Applying", else: "Apply"}
        </.button>
        <.menu id="colors-menu" label="More for Colors" variant="gray" size="sm" class="co-peek">
          <:item
            id="colors-menu-show"
            icon={if @c.show, do: "hero-eye-slash", else: "hero-eye"}
            label={if @c.show, do: "Hide paint", else: "Show paint"}
            phx-click="color_show"
          />
          <:item id="colors-menu-close" icon="hero-x-mark" label="Close" phx-click="color_close" />
        </.menu>
        <.icon_button
          id="colors-show"
          icon={if @c.show, do: "hero-eye", else: "hero-eye-slash"}
          label="Show paint"
          variant="gray"
          size="sm"
          class="co-unpeek"
          pressed={@c.show}
          phx-click="color_show"
        />
        <.icon_button
          id="colors-close"
          icon="hero-x-mark-mini"
          label="Close Colors"
          variant="gray"
          size="sm"
          class="co-unpeek"
          tooltip={false}
          phx-click="color_close"
        />
      </div>

      <div :if={@c.page == :main} class="co-body">
        <.notice :if={@c.strokes == []} id="colors-tip" tone="note" icon="k-bucket" class="co-more">
          Click a part to paint it. Colors follow the model's creases.
        </.notice>

        <.notice
          :if={@c.changed}
          id="colors-changed"
          tone="warn"
          icon="hero-exclamation-triangle"
          class="co-more"
        >
          The paint on {@object.name} changed while you painted. Apply replaces it.
        </.notice>

        <section id="colors-palette" class="co-palette" aria-labelledby="colors-palette-title">
          <h3 id="colors-palette-title" class="k-group-head co-head">Paint with</h3>
          <div class="co-chips no-scrollbar">
            <button
              :for={p <- @palette}
              type="button"
              id={"colors-chip-#{Coloring.key(p)}"}
              class="co-chip"
              aria-pressed={to_string(current?(p, @c.current))}
              aria-label={chip_name(p)}
              phx-click="color_pick"
              phx-value-color={p["color"]}
              phx-value-material={p["material"]}
              phx-value-name={p["name"]}
            >
              <.object_dot size="lg" color={p["color"]} role={p["own"] && "part"} class="co-chip-dot" />
              <span class="co-chip-label" aria-hidden="true">
                <%= if p["own"] do %>
                  <span>Part's own</span><span>No paint</span>
                <% else %>
                  <.label_lines color={p} />
                <% end %>
              </span>
            </button>
            <button
              type="button"
              id="colors-add"
              class="co-chip"
              aria-label="More colors"
              phx-click="color_page"
              phx-value-page="filament"
            >
              <span class="co-chip-dot co-chip-add">
                <.glyph name="hero-plus-mini" class="size-5" />
              </span>
              <span class="co-chip-label" aria-hidden="true">
                <span>More</span><span>colors</span>
              </span>
            </button>
          </div>
        </section>

        <.group :if={@rows != []} id="colors-rows" header="On this part" class="co-more">
          <.list_row
            :for={r <- @rows}
            id={"colors-row-#{r["key"]}"}
            title={r["name"] || label_text(r)}
            subtitle={row_subtitle(r)}
          >
            <:leading><.object_dot color={r["color"]} /></:leading>
            <:trailing>
              <.button
                id={"colors-change-#{r["key"]}"}
                variant="plain"
                size="sm"
                phx-click="color_recolor"
                phx-value-key={r["key"]}
              >
                Change
              </.button>
            </:trailing>
          </.list_row>
        </.group>

        <.notice
          :if={@locked > 0}
          id="colors-locked"
          tone="note"
          icon="hero-lock-closed"
          class="co-more"
        >
          {locked_words(@locked)}
        </.notice>

        <.group
          :if={@c.strokes != [] or @locked > 0}
          id="colors-simplify-group"
          class="co-more"
        >
          <.disclosure
            id="colors-simplify-disclosure"
            title="Simplify colors"
            subtitle={simplify_subtitle(@c, @rows)}
            open={@over or @c.min_island_mm2 > 0}
          >
            <.form
              for={%{}}
              id="colors-simplify-form"
              phx-change="color_simplify_form"
              class="grid gap-3 pb-2"
            >
              <div class="grid gap-2">
                <.slider
                  id="colors-speck-threshold"
                  name="speck_mm2"
                  label="Stray speck size"
                  value={@c.speck_mm2}
                  min={1}
                  max={25}
                  step={1}
                  unit="mm²"
                  debounce="100"
                />
                <div class="flex items-center justify-between gap-2">
                  <span class="text-footnote text-label-2">
                    <%= if @c.min_island_mm2 > 0 do %>
                      Cleaning specks under {@c.min_island_mm2} mm²
                    <% else %>
                      Merge tiny isolated triangles into neighbors
                    <% end %>
                  </span>
                  <.button
                    id="colors-clean-specks"
                    type="button"
                    variant="tinted"
                    size="sm"
                    disabled={@c.busy}
                    phx-click="color_clean_specks"
                  >
                    Clean stray specks
                  </.button>
                </div>
              </div>

              <div :if={@rows != []} class="grid gap-2 pt-2 border-t border-separator">
                <.slider
                  id="colors-max-filaments"
                  name="target_filaments"
                  label="Max filaments"
                  value={@c.target_filaments}
                  min={2}
                  max={8}
                  step={1}
                  ticks={[2, 4, 6, 8]}
                  help={"Includes the part's own color · one AMS holds #{Coloring.ams()}"}
                  debounce="100"
                />
                <div class="flex items-center justify-between gap-2">
                  <span class="text-footnote text-label-2">
                    Cmd-Z undoes in one step
                  </span>
                  <.button
                    id="colors-simplify"
                    type="button"
                    variant="tinted"
                    size="sm"
                    disabled={@c.busy or length(@rows) + 1 <= @c.target_filaments}
                    phx-click="color_simplify"
                  >
                    Simplify to {@c.target_filaments}
                  </.button>
                </div>
              </div>
            </.form>
          </.disclosure>
        </.group>

        <div :if={@c.strokes != []} class="co-more">
          <.button
            id="colors-clear"
            variant="plain"
            size="sm"
            icon="hero-trash-mini"
            class="-ml-2"
            disabled={@c.busy}
            phx-click="color_clear"
          >
            Clear all
          </.button>
        </div>
      </div>

      <div :if={@c.page == :main} class="co-foot">
        <ChatOnly.hint_notice id="colors-chat-only" />
        <div :if={@c.busy} id="colors-busy" class="tx-busy" role="status">
          <.ring value={@job && @job.fraction} size="md" label="Applying" />
          <span class="flex-1 min-w-0 k-trunc">{job_stage(@job)}</span>
          <.button variant="plain" size="sm" phx-click="plugin_cancel">Cancel</.button>
        </div>
        <div class="flex items-center gap-3">
          <div id="colors-filaments" class="min-w-0 flex-1">
            <div class="text-subhead font-semibold k-trunc tabular-nums">
              {@filaments} {if @filaments == 1, do: "filament", else: "filaments"} in this print
            </div>
            <.status_text :if={@over} tone="warn" glyph="triangle" id="colors-ams">
              One AMS holds {Coloring.ams()}
            </.status_text>
          </div>
          <.button
            id="colors-apply"
            variant="filled"
            size="lg"
            disabled={!@apply?}
            loading={@c.busy}
            data-job-progress={ClayWeb.Project.Jobs.progress(@job)}
            phx-click="color_apply"
          >
            {if @c.busy, do: "Applying", else: "Apply"}
          </.button>
        </div>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ColorsPanel">
      // The current colour stays in view in its sideways row of chips, scrolled to when it
      // changes. A page switch replaces the focused button: the focus goes to the current
      // colour, or to the filament page's back button.
      export default {
        mounted() {
          this.page = this.el.dataset.page
          this.pressed = this.chip()?.id
          this.reveal(false)
        },
        updated() {
          const page = this.el.dataset.page, chip = this.chip()
          if (page !== this.page) {
            this.page = page
            const target = page === "main" ? chip : this.el.querySelector("#colors-filament-back")
            if (!document.activeElement || document.activeElement === document.body) target?.focus({preventScroll: true})
            this.reveal(false)
          } else if (chip?.id !== this.pressed) this.reveal(true)
          this.pressed = chip?.id
        },
        chip() { return this.el.querySelector(".co-chips [aria-pressed=true]") },
        reveal(smooth) {
          const row = this.el.querySelector(".co-chips")
          const chip = row?.querySelector("[aria-pressed=true]")
          if (!chip) return
          const left = chip.offsetLeft - row.offsetLeft, right = left + chip.offsetWidth
          const behavior = smooth ? "smooth" : "instant"
          if (left < row.scrollLeft) row.scrollTo({left: left - 16, behavior})
          else if (right > row.scrollLeft + row.clientWidth) row.scrollTo({left: right - row.clientWidth + 16, behavior})
        },
      }
    </script>
    """
  end

  defp page_name(:main), do: "main"
  defp page_name(:filament), do: "filament"
  defp page_name({:replace, _}), do: "replace"

  defp current?(p, current), do: Coloring.key(p) == Coloring.key(current)

  defp chip_name(%{"own" => true}), do: "The part's own color: no paint"
  defp chip_name(p), do: p["name"] || label_text(p)

  # A colour's name in the two lines a chip shows.
  attr :color, :map, required: true

  defp label_lines(assigns) do
    {line, name} = Coloring.label(assigns.color)
    assigns = assign(assigns, line: line, name: name)

    ~H"""
    <span>{@line}</span><span>{@name}</span>
    """
  end

  defp label_text(c) do
    {line, name} = Coloring.label(c)
    "#{line} #{name}"
  end

  defp locked_words(1), do: "1 area #{ChatOnly.agent_name()} painted stays under your strokes"
  defp locked_words(n), do: "#{n} areas #{ChatOnly.agent_name()} painted stay under your strokes"

  defp row_subtitle(%{"share" => share, "strokes" => n}) do
    strokes = if n == 1, do: "1 stroke", else: "#{n} strokes"

    case share do
      s when is_number(s) -> "#{percent(s)} · #{strokes}"
      _ -> strokes
    end
  end

  defp percent(s) when s > 0 and s < 0.01, do: "Under 1%"
  defp percent(s), do: "#{round(s * 100)}%"

  defp simplify_subtitle(c, rows) do
    cond do
      c.min_island_mm2 > 0 -> "Cleaning specks < #{c.min_island_mm2} mm²"
      length(rows) + 1 > Coloring.ams() -> "Reduce #{length(rows) + 1} colors for AMS"
      true -> "Clean stray specks or merge colors"
    end
  end

  defp job_stage(%{stage: stage}) when is_binary(stage) do
    case String.split(stage, ": ", parts: 2) do
      [_, rest] -> String.capitalize(rest)
      _ -> stage
    end
  end

  defp job_stage(_), do: "Starting"
end
