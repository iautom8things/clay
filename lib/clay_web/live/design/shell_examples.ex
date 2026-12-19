defmodule ClayWeb.Design.ShellExamples do
  @moduledoc """
  The shell's section of the `/design` catalog (owner: the shell builder):
  the project header over the canvas, the activity pills in each state, the
  projects page's Continue card, a grid tile and the make bar. The catalog
  handles no events, so these are drawn without bindings.
  """
  use ClayWeb, :html

  @img "/images/kiln"

  @doc "Renders the shell examples."
  def examples(assigns) do
    assigns = assign(assigns, img: @img)

    ~H"""
    <div class="grid gap-6 min-w-0">
      <div class="min-w-0">
        <p class="text-footnote text-label-2 mb-2">
          Header: glass back and ⋯, a plain title, a status line only when something is happening, and Print in tint.
        </p>
        <div
          class="relative h-36 rounded-card overflow-hidden"
          style="background: radial-gradient(90% 90% at 50% 20%, var(--k-canvas-top), var(--k-canvas-bottom))"
        >
          <div class="absolute inset-x-3 top-3 flex items-center gap-2">
            <.icon_button icon="hero-chevron-left" label="Projects" variant="glass" />
            <div class="flex-1 min-w-0 text-center">
              <div class="text-headline truncate">Football trophy</div>
              <div class="text-footnote text-label-2 inline-flex items-center gap-1.5 whitespace-nowrap">
                <span class="size-1.5 rounded-full bg-tint"></span> Needs your answer
              </div>
            </div>
            <.button variant="glass" tint_text icon="hero-printer">Print</.button>
            <.icon_button icon="hero-ellipsis-horizontal" label="Menu" variant="glass" />
          </div>
          <div class="absolute inset-x-3 top-[4.5rem] flex justify-center">
            <.activity_pill label="Rendering the stand" meta="3 s" />
          </div>
        </div>
      </div>

      <div class="min-w-0">
        <p class="text-footnote text-label-2 mb-2">
          Activity pills: one per job, at the top center of the canvas.
        </p>
        <div class="flex flex-col items-center gap-2 rounded-card bg-canvas p-4">
          <.activity_pill label="Making the print files" value={0.62} meta="62%" />
          <.activity_pill label="Surface texture" value={0.4} meta="40%">
            <:action><.button size="sm" variant="plain">Cancel</.button></:action>
          </.activity_pill>
          <.activity_pill state="warn" label="Showing the last good version">
            <:action><.button size="sm" variant="plain">Why?</.button></:action>
          </.activity_pill>
          <.activity_pill state="failed" label="Making the print files failed">
            <:action><.icon_button icon="hero-x-mark-mini" label="Dismiss" size="sm" /></:action>
          </.activity_pill>
        </div>
      </div>

      <div class="min-w-0">
        <p class="text-footnote text-label-2 mb-2">
          Projects page: the Continue card, a Recent tile, and the make bar.
        </p>
        <div class="grid gap-4 sm:grid-cols-[2fr_1fr] items-start rounded-card bg-canvas p-4 min-w-0 overflow-x-auto">
          <.card
            variant="on_canvas"
            title="Football trophy"
            meta="9 parts · edited 12 min ago"
          >
            <:media>
              <.thumbnail src={"#{@img}/t_trophy.png"} aspect="16:10" class="projects-thumb" />
            </:media>
          </.card>
          <div class="projects-tile">
            <.thumbnail src={"#{@img}/t_feeder.png"} class="projects-thumb">
              <:badge>
                <.badge tone="fail" icon="hero-exclamation-triangle-mini">Collision</.badge>
              </:badge>
            </.thumbnail>
            <span class="projects-tile-name">Window bird feeder</span>
            <span class="projects-tile-meta">4 parts · Tuesday</span>
          </div>
          <div
            class="projects-make sm:col-span-2"
            style="position: relative; inset: auto; translate: none; width: auto"
          >
            <div class="projects-make-tray">
              <.chip
                variant="attachment"
                image={"#{@img}/t_knob.png"}
                on_remove={JS.dispatch("k:demo")}
                remove_label="Remove knob.jpg"
              >
                Photo
              </.chip>
            </div>
            <div class="projects-make-row">
              <span class="projects-make-attach" aria-hidden="true">
                <.glyph name="hero-plus" class="size-6" />
              </span>
              <input
                class="projects-make-input"
                placeholder="What do you want to make?"
                aria-label="What do you want to make?"
              />
              <.icon_button
                icon="hero-arrow-up-mini"
                label="Start"
                variant="filled"
                size="sm"
                class="projects-make-send"
              />
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
