defmodule ClayWeb.DesignLive do
  @moduledoc """
  `/design`: Kiln's living catalog (docs/DESIGN.md). Foundations (color with
  contrast, type, shape, elevation, glass, motion), then every `ClayWeb.UI`
  component in its states, then the shell, chat and panel sections their
  owners fill in `ClayWeb.Design.*Examples`. Demos use client commands,
  popovers and hooks. The draft switcher changes only catalog state.
  """
  use ClayWeb, :live_view

  on_mount({ClayWeb.Plugs.HostedRoutes, :default})

  alias ClayWeb.Design.{ChatExamples, PanelExamples, ShellExamples}
  alias ClayWeb.Project.{Areas, TunePanel}

  @img "/images/kiln"
  @catalog %{static: "/images/kiln/"}
  @areas [
    %{id: "sliding-lid", name: "Sliding lid"},
    %{id: "hook-latch", name: "Hook latch"}
  ]

  # {token, use, light contrast on surface, dark contrast on surface}
  @colors [
    {"Neutrals",
     [
       {"canvas", "Page and bench", nil},
       {"canvas-top", "3D backdrop, top", nil},
       {"canvas-bottom", "3D backdrop, floor", nil},
       {"surface", "Sheets, cards, the panel", nil},
       {"surface-2", "Grouped cells in a surface", nil},
       {"surface-3", "Pressed cells, skeletons", nil}
     ]},
    {"Labels",
     [
       {"label", "Primary text and icons", "16.9 / 15.8"},
       {"label-2", "Secondary lines, units", "6.8 / 7.7"},
       {"label-3", "Placeholders, disabled only", "3.1 / 3.8"},
       {"separator", "Hairlines", nil}
     ]},
    {"Fills",
     [
       {"fill", "Slider track, switch off", nil},
       {"fill-2", "Gray buttons, chips, inputs", nil},
       {"fill-3", "Hover, quiet wells", nil},
       {"seg-thumb", "The selected segment", nil},
       {"white", "Slider thumbs, switch knobs", nil}
     ]},
    {"Tint",
     [
       {"tint", "Filled buttons, selection, focus", "white 4.7"},
       {"tint-text", "The tint as text", "5.3 / 7.3"},
       {"tint-soft", "Your messages, picked option", nil},
       {"on-tint-soft", "Text on tint-soft", nil}
     ]},
    {"Semantic",
     [
       {"pass", "Prints as is, fits, ready", nil},
       {"pass-soft", "Pass background", nil},
       {"warn", "Needs a look, stale", nil},
       {"warn-text", "Warn as text", nil},
       {"warn-soft", "Warn background", nil},
       {"fail", "Collision, failed, destructive", nil},
       {"fail-soft", "Fail background", nil},
       {"note", "Neutral information", nil},
       {"note-soft", "Note background", nil}
     ]},
    {"Scene roles",
     [
       {"role-part", "Raw clay, the default part", nil},
       {"role-fixture", "What a part holds", nil},
       {"role-context", "Wall, desk, rail", nil},
       {"role-hardware", "Screws, magnets", nil},
       {"role-reference", "Scan or photo mesh", nil},
       {"axis-x", "The X axis: gizmo, inspector", nil},
       {"axis-y", "The Y axis", nil},
       {"axis-z", "The Z axis", nil}
     ]}
  ]

  @type_scale [
    {"large-title", "34/41 · 30/36", "font-display text-large-title", "Projects"},
    {"title-1", "28/34 · 24/30", "font-display text-title-1", "Start with a photo"},
    {"title-2", "22/28 · 20/26", "font-display text-title-2", "Stand"},
    {"title-3", "20/25 · 17/22", "text-title-3", "Print settings"},
    {"headline", "17/22 · 15/20", "text-headline", "Football trophy"},
    {"body", "17/24 · 15/22", "text-body", "The ball sits on a 6 mm peg so it prints upright."},
    {"callout", "16/21 · 14/20", "text-callout", "Download print file"},
    {"subhead", "15/20 · 13/18", "text-subhead", "Part · Light gray PLA"},
    {"footnote", "13/18 · 12/16", "text-footnote", "9 parts · edited 12 min ago"},
    {"caption", "12/16 · 11/14", "text-caption", "Tool label"},
    {"caption-2", "11/13 · 11/13", "text-caption-2", "3 plates · 52 g"}
  ]

  @radii [
    {"tile", "10", "rounded-tile"},
    {"control", "14", "rounded-control"},
    {"card", "20", "rounded-card"},
    {"panel", "26", "rounded-panel"},
    {"sheet", "30", "rounded-sheet"}
  ]

  @eases [
    {"smooth", "0.35 s, 1.0", "Popovers, panels, toasts", "ease-smooth"},
    {"snappy", "0.30 s, 0.85", "Press release, toggles", "ease-snappy"},
    {"sheet", "0.40 s, 0.86", "Sheet detents", "ease-sheet"},
    {"bouncy", "0.45 s, 0.70", "The completion check", "ease-bouncy"},
    {"out", "cubic-bezier", "Exits and fades", "ease-out"}
  ]

  @sections [
    {"foundations", "Foundations"},
    {"actions", "Actions"},
    {"navigation", "Navigation"},
    {"content", "Content"},
    {"inputs", "Inputs"},
    {"feedback", "Feedback"},
    {"canvas", "Canvas chrome"},
    {"shell", "Shell"},
    {"chat", "Chat"},
    {"panels", "Panels"}
  ]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Kiln",
       img: @img,
       colors: @colors,
       type_scale: @type_scale,
       radii: @radii,
       eases: @eases,
       sections: @sections,
       design_areas: @areas,
       design_area: nil,
       since: System.system_time(:millisecond) - 12_000
     )}
  end

  @impl Phoenix.LiveView
  def handle_event("studio_resume", _params, socket), do: {:noreply, socket}

  def handle_event("area_pick", %{"area" => "main"}, socket),
    do: {:noreply, assign(socket, design_area: nil)}

  def handle_event("area_pick", %{"area" => id}, socket) do
    case Enum.find(@areas, &(&1.id == id)) do
      nil -> {:noreply, socket}
      area -> {:noreply, assign(socket, design_area: area)}
    end
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div class="min-h-dvh bg-canvas text-label font-text overflow-x-clip">
      <header class="sticky top-0 z-30 glass-strong rounded-none pt-[env(safe-area-inset-top)] overflow-x-clip">
        <div class="mx-auto max-w-6xl flex items-center gap-3 px-gutter h-14">
          <.glyph name="k-clay" class="size-7 text-tint shrink-0" />
          <div class="min-w-0 flex-1">
            <h1 class="font-display text-headline truncate">Kiln</h1>
            <p class="text-footnote text-label-2 hidden sm:block">
              Clay's design language and component library
            </p>
          </div>
          <div class="w-[12.5rem] sm:w-[13.5rem] shrink-0">
            <Layouts.theme_picker id="design-theme" />
          </div>
        </div>
        <nav
          class="mx-auto max-w-6xl flex gap-2 overflow-x-auto no-scrollbar px-gutter pb-2"
          aria-label="Sections"
        >
          <.chip :for={{id, name} <- @sections} href={"##{id}"} variant="suggestion">{name}</.chip>
        </nav>
      </header>

      <main class="mx-auto max-w-6xl px-gutter pb-32 space-y-14 pt-6 overflow-x-clip">
        <.foundations {assigns} />
        <.actions />
        <.navigation />
        <.content img={@img} />
        <.inputs />
        <.feedback since={@since} />
        <.canvas_chrome img={@img} />

        <.section id="shell" title="Shell" lead="The project frame, owned by the shell builder.">
          <ShellExamples.examples />
        </.section>
        <.section id="chat" title="Chat" lead="Chat components, owned by the chat builder.">
          <ChatExamples.examples />
        </.section>
        <.section id="panels" title="Panels" lead="Inspector, Tune, Media and the sheets.">
          <PanelExamples.examples />
          <.draft_examples design_areas={@design_areas} design_area={@design_area} />
        </.section>
      </main>

      <.demo_sheets img={@img} />
    </div>
    """
  end

  attr :design_areas, :list, required: true
  attr :design_area, :any, default: nil

  defp draft_examples(assigns) do
    part = %Clay.Scene.Object{
      id: "catalog-lid",
      name: "Sliding lid",
      role: "part",
      color: "var(--k-role-part)",
      source: %{"type" => "scad", "file" => "lid.scad"}
    }

    area =
      if assigns.design_area do
        Map.merge(assigns.design_area, %{
          rendering?: false,
          objects:
            if(assigns.design_area.id == "sliding-lid",
              do: [
                %{
                  "id" => part.id,
                  "name" => part.name,
                  "role" => "part",
                  "bbox" => %{"size" => [60, 40, 3]},
                  "warnings" => ["Thin wall"]
                },
                %{
                  "id" => "catalog-box",
                  "name" => "Box",
                  "role" => "context",
                  "bbox" => %{"size" => [64, 44, 32]}
                }
              ],
              else: []
            ),
          options:
            if(assigns.design_area.id == "sliding-lid",
              do: [
                %{
                  "id" => "design-lid-options",
                  "kind" => "pad_item",
                  "source" => "variants",
                  "summary" => "2 lid fits",
                  "text" => "Compare the fit before choosing a clearance.",
                  "pictures" => ["q_fused.png", "t_trophy.png"],
                  "labels" => ["Loose fit", "Close fit"],
                  "values" => [%{"clearance" => 0.4}, %{"clearance" => 0.2}],
                  "options" => [
                    %{"label" => "Loose fit", "values" => %{"clearance" => 0.4}, "picture" => 0},
                    %{"label" => "Close fit", "values" => %{"clearance" => 0.2}, "picture" => 1}
                  ],
                  "area_id" => "sliding-lid",
                  "area_name" => "Sliding lid"
                }
              ],
              else: []
            )
        })
      end

    assigns =
      assign(assigns,
        area: area,
        catalog: @catalog,
        part: part,
        params:
          Clay.Scad.params("""
          /* [Size] */
          // Width of the lid
          width = 60; // [20:1:120]
          // Sliding clearance
          clearance = 0.4; // [0.1:0.1:1]
          /* [Finish] */
          // Round the corners
          rounded = true;
          """)
      )

    ~H"""
    <div id="design-drafts" class="space-y-5 pt-10 max-w-4xl">
      <h3 class="text-title-2 font-display">Drafts in the 3D view</h3>
      <p class="text-footnote text-label-2 max-w-prose">
        The header needs a second row to choose what the canvas shows. Main starts selected;
        choose Sliding lid for parts, options and read-only Tune, or Hook latch for an empty draft.
        The dot stays on Sliding lid to show where the agent is working.
      </p>
      <div class="glass rounded-card overflow-hidden">
        <Areas.switcher
          id="design-area-switcher"
          areas={@design_areas}
          area={@design_area}
          area_agent="sliding-lid"
        />
      </div>
      <p :if={!@area} id="design-area-main" class="text-subhead text-label-2">
        Main is selected. With no open drafts, this switcher is absent.
      </p>
      <div :if={@area} class="grid gap-5 md:grid-cols-2">
        <.specimen title="Draft" note={@area.name} class="flex flex-col">
          <p class="text-footnote text-label-2 mb-3">
            A draft needs its own parts and options panel because Main's Objects tab edits the design.
            These pictures and controls are samples.
          </p>
          <div inert><Areas.panel area={@area} project={@catalog} /></div>
        </.specimen>
        <.specimen :if={@area.id == "sliding-lid"} title="Tune" note="Read-only" class="flex flex-col">
          <TunePanel.panel
            read_only
            tune_objects={[@part]}
            tune_id={@part.id}
            tune_size={nil}
            scad_objects={[@part]}
            params={@params}
            objects={[@part]}
            project={@catalog}
            library={[]}
            bboxes={%{@part.id => %{"size" => [60, 40, 3]}}}
          />
        </.specimen>
      </div>
    </div>
    """
  end

  # ---- Layout helpers -----------------------------------------------------

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :lead, :string, default: nil
  slot :inner_block, required: true

  defp section(assigns) do
    ~H"""
    <section id={@id} class="scroll-mt-32 space-y-5 min-w-0" aria-labelledby={"#{@id}-title"}>
      <div>
        <h2 id={"#{@id}-title"} class="font-display text-title-1">{@title}</h2>
        <p :if={@lead} class="text-subhead text-label-2 mt-1 max-w-prose">{@lead}</p>
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr :title, :string, required: true
  attr :note, :string, default: nil
  attr :class, :any, default: nil
  attr :surface, :boolean, default: true
  slot :inner_block, required: true

  defp specimen(assigns) do
    ~H"""
    <div class="space-y-2 min-w-0">
      <div class="flex items-baseline justify-between gap-3 px-1">
        <h3 class="text-headline">{@title}</h3>
        <span :if={@note} class="text-footnote text-label-2 text-right">{@note}</span>
      </div>
      <div class={[
        @surface && "bg-surface rounded-card p-4 k-on-surface",
        "min-w-0 overflow-x-auto",
        @class
      ]}>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp state(assigns) do
    ~H"""
    <div class="flex flex-col items-start gap-1.5 min-w-0">
      {render_slot(@inner_block)}
      <span class="text-caption-2 text-label-3">{@label}</span>
    </div>
    """
  end

  # ---- Foundations --------------------------------------------------------

  defp foundations(assigns) do
    ~H"""
    <.section
      id="foundations"
      title="Foundations"
      lead="Stone neutrals, one signal blue tint, glaze for meaning only, and glass for the tools over the canvas. Contrast is measured on surface, light / dark."
    >
      <div :for={{group, tokens} <- @colors} class="space-y-2">
        <h3 class="text-headline px-1">{group}</h3>
        <div class="grid grid-cols-2 sm:grid-cols-3 lg:grid-cols-6 gap-3">
          <div :for={{token, use, contrast} <- tokens} class="bg-surface rounded-card p-2 pb-3">
            <div
              class="h-16 rounded-control shadow-[inset_0_0_0_0.5px_var(--k-separator)]"
              style={"background: var(--k-#{token})"}
            >
            </div>
            <div class="px-1 pt-2">
              <div class="text-subhead font-semibold">{token}</div>
              <div class="text-footnote text-label-2">{use}</div>
              <div :if={contrast} class="text-caption text-label-2 tabular-nums">
                {contrast}:1
              </div>
            </div>
          </div>
        </div>
      </div>

      <.specimen title="Type" note="Phone · desktop, size/line">
        <div class="divide-y divide-separator">
          <div
            :for={{role, size, classes, sample} <- @type_scale}
            class="flex items-baseline gap-4 py-2.5 first:pt-0 last:pb-0"
          >
            <div class="w-28 shrink-0">
              <div class="text-footnote font-semibold">{role}</div>
              <div class="text-caption text-label-2 tabular-nums">{size}</div>
            </div>
            <div class={["min-w-0 truncate", classes]}>
              {sample}
            </div>
          </div>
        </div>
      </.specimen>

      <div class="grid gap-5 lg:grid-cols-2">
        <.specimen title="Shape" note="Concentric: inner = outer minus padding">
          <div class="flex flex-wrap gap-4">
            <div :for={{name, px, radius} <- @radii} class="text-center">
              <div class={["size-20 bg-tint-soft border border-tint/40", radius]}></div>
              <div class="text-footnote mt-1.5">{name}</div>
              <div class="text-caption text-label-2">{px} px</div>
            </div>
          </div>
        </.specimen>
        <.specimen title="Elevation" note="Two levels" class="bg-canvas!">
          <div class="flex gap-4">
            <div class="flex-1 h-24 rounded-card bg-surface shadow-float grid place-items-center text-subhead">
              float
            </div>
            <div class="flex-1 h-24 rounded-card bg-surface shadow-overlay grid place-items-center text-subhead">
              overlay
            </div>
          </div>
        </.specimen>
      </div>

      <.specimen title="Glass" note="Only for tools over the canvas" surface={false}>
        <div class="relative overflow-hidden rounded-card h-56 bg-[radial-gradient(120%_80%_at_50%_30%,var(--k-canvas-top),var(--k-canvas-bottom))]">
          <img
            src={"#{@img}/t_trophy.png"}
            alt=""
            class="absolute left-1/2 top-2 h-52 -translate-x-1/2 object-contain"
          />
          <div class="absolute inset-x-3 top-3 flex items-center justify-between">
            <.icon_button icon="hero-chevron-left" label="Back" variant="glass" />
            <div class="flex gap-2">
              <.button variant="glass" tint_text icon="hero-printer">Print</.button>
              <.icon_button icon="hero-ellipsis-horizontal" label="More" variant="glass" />
            </div>
          </div>
          <div class="absolute bottom-3 inset-x-0 flex justify-center gap-3">
            <span class="glass rounded-full h-11 px-4 inline-flex items-center text-subhead font-semibold">
              glass
            </span>
            <span class="glass-strong rounded-full h-11 px-4 inline-flex items-center text-subhead font-semibold">
              glass-strong
            </span>
          </div>
        </div>
      </.specimen>

      <.specimen title="Motion" note="Springs as CSS linear() curves">
        <div id="motion-demo" class="space-y-3">
          <div
            :for={{ease, spring, use, curve} <- @eases}
            class="grid grid-cols-[7rem_1fr] items-center gap-3"
          >
            <div>
              <div class="text-footnote font-semibold">ease-{ease}</div>
              <div class="text-caption text-label-2">{spring} · {use}</div>
            </div>
            <div class="@container relative h-8 rounded-full bg-fill-3">
              <span class={[
                "absolute left-0.5 top-0.5 size-7 rounded-full bg-tint shadow-float",
                "transition-transform duration-[600ms]",
                curve,
                "[.k-play_&]:translate-x-[calc(100cqw-2rem)]"
              ]}>
              </span>
            </div>
          </div>
          <.button icon="hero-play" phx-click={JS.toggle_class("k-play", to: "#motion-demo")}>
            Play
          </.button>
        </div>
      </.specimen>

      <.specimen title="Kiln glyphs" note="24 grid, 1.5 stroke, round caps">
        <div class="flex flex-wrap gap-4">
          <div :for={name <- ClayWeb.UI.Glyph.kiln_names()} class="w-16 text-center">
            <div class="mx-auto size-12 rounded-control bg-fill-2 grid place-items-center">
              <.glyph name={name} />
            </div>
            <div class="text-caption text-label-2 mt-1">{name}</div>
          </div>
        </div>
      </.specimen>
    </.section>
    """
  end

  # ---- Actions ------------------------------------------------------------

  defp actions(assigns) do
    ~H"""
    <.section
      id="actions"
      title="Actions"
      lead="Capsules you press. One filled button per region; verbs that say what happens."
    >
      <.specimen title="Button variants">
        <div class="flex flex-wrap gap-3 items-center">
          <.button variant="filled">Filled</.button>
          <.button variant="tinted">Tinted</.button>
          <.button>Gray</.button>
          <.button variant="plain">Plain</.button>
          <.button variant="destructive">Destructive</.button>
          <.button variant="filled" icon="hero-arrow-down-tray">With icon</.button>
          <.button trailing_icon="hero-chevron-right-mini">Trailing</.button>
        </div>
      </.specimen>

      <.specimen title="Button states">
        <div class="grid grid-cols-2 sm:grid-cols-5 gap-4">
          <.state label="rest"><.button variant="filled">Send</.button></.state>
          <.state label="pressed">
            <.button variant="filled" class="k-show-pressed">Send</.button>
          </.state>
          <.state label="focus"><.button variant="filled" class="k-show-focus">Send</.button></.state>
          <.state label="disabled"><.button variant="filled" disabled>Send</.button></.state>
          <.state label="loading">
            <.button variant="filled" icon="hero-arrow-up" loading>Send</.button>
          </.state>
        </div>
      </.specimen>

      <.specimen title="Button sizes">
        <div class="space-y-3">
          <.button variant="filled" size="lg" block icon="hero-arrow-down-tray">
            Download print file
          </.button>
          <.button size="lg" block icon="hero-arrow-up-right">Open in Bambu Studio</.button>
          <div class="flex flex-wrap gap-3 items-center">
            <.button size="lg">Large</.button>
            <.button>Medium</.button>
            <.button size="sm">Small</.button>
            <.button size="sm" variant="tinted" icon="hero-check-mini">Check</.button>
          </div>
        </div>
      </.specimen>

      <.specimen title="Icon buttons">
        <div class="flex flex-wrap gap-4 items-end">
          <.state label="plain"><.icon_button icon="hero-ellipsis-horizontal" label="More" /></.state>
          <.state label="gray"><.icon_button icon="hero-plus" label="Add" variant="gray" /></.state>
          <.state label="filled">
            <.icon_button icon="hero-arrow-up" label="Send" variant="filled" />
          </.state>
          <.state label="dark">
            <.icon_button icon="hero-stop-solid" label="Stop" variant="dark" />
          </.state>
          <.state label="pressed">
            <.icon_button icon="k-section" label="Section" pressed />
          </.state>
          <.state label="small">
            <.icon_button icon="hero-x-mark" label="Close" size="sm" variant="gray" />
          </.state>
          <.state label="disabled">
            <.icon_button icon="hero-arrow-up" label="Send" variant="filled" disabled />
          </.state>
          <.state label="focus">
            <.icon_button icon="hero-plus" label="Add" variant="gray" class="k-show-focus" />
          </.state>
        </div>
      </.specimen>

      <div class="grid gap-5 lg:grid-cols-2">
        <.specimen title="Menu" note="A popover; no server round trip">
          <div class="flex items-center gap-3">
            <.menu id="demo-menu" label="Project menu" variant="gray" placement="bottom-start">
              <:header>47.1 × 40.8 × 85.0 mm · 9 parts</:header>
              <:item section="Project" icon="hero-clock" label="History" detail="12" />
              <:item section="Project" icon="hero-puzzle-piece" label="Plugins" />
              <:item section="Export" icon="hero-printer" label="Print" />
              <:item section="Export" icon="hero-arrow-down-tray" label="Download STL" />
              <:item section="Appearance" icon="hero-sun" label="Light" checked={false} />
              <:item section="Appearance" icon="hero-moon" label="Dark" checked />
              <:item
                section="Agent"
                icon="hero-arrow-path"
                label="New agent session"
                destructive
                popovertarget="demo-confirm"
              />
            </.menu>
            <span class="text-subhead text-label-2">Tap the menu</span>
          </div>
        </.specimen>
        <.specimen title="Action sheet" note="Only for irreversible actions">
          <.button variant="destructive" popovertarget="demo-confirm" icon="hero-arrow-path">
            New agent session
          </.button>
          <.action_sheet
            id="demo-confirm"
            title="Start a new agent session?"
            message="The agent forgets this conversation. Your model and history stay."
            confirm_label="New session"
            on_confirm={JS.dispatch("k:demo")}
          />
        </.specimen>
      </div>
    </.section>
    """
  end

  # ---- Navigation ---------------------------------------------------------

  defp navigation(assigns) do
    ~H"""
    <.section
      id="navigation"
      title="Navigation and containers"
      lead="Sheets with detents, the segmented control, grouped lists and disclosures."
    >
      <.specimen title="Sheets" note="Opened in the browser with show_sheet/2">
        <div class="flex flex-wrap gap-3">
          <.button variant="filled" phx-click={show_sheet("demo-sheet")}>Modal sheet</.button>
          <.button phx-click={show_sheet("demo-sheet-center")}>Centred card</.button>
          <.button phx-click={show_sheet("demo-sheet-chat")}>Nonmodal, with detents</.button>
          <.button phx-click={show_sheet("demo-sheet-loading")}>Loading skeleton</.button>
        </div>
        <p class="text-footnote text-label-2 mt-3">
          Drag the grabber or the title bar; tap the grabber to cycle detents; flick down to close.
          Esc and the scrim close modal sheets.
        </p>
      </.specimen>

      <.specimen title="Segmented">
        <div class="space-y-4 max-w-md">
          <.segmented
            tabs
            label="Project sections"
            value="chat"
            options={[
              %{value: "chat", label: "Chat"},
              %{value: "objects", label: "Objects", count: 9},
              %{value: "tune", label: "Tune", dot: true},
              %{value: "media", label: "Media"}
            ]}
          />
          <.segmented
            label="Mode"
            value="rotate"
            options={[{"move", "Move"}, {"rotate", "Rotate"}]}
          />
          <.segmented
            name="demo-axis"
            label="Section axis"
            value="z"
            options={[{"x", "X"}, {"y", "Y"}, {"z", "Z"}]}
          />
          <.segmented
            label="With an error and a disabled option"
            value="a"
            options={[
              %{value: "a", label: "Plates"},
              %{value: "b", label: "Guide", error: true},
              %{value: "c", label: "Parts", disabled: true}
            ]}
          />
        </div>
      </.specimen>

      <.specimen title="Stepper" note="Shows where a tool is; back is the nav bar's">
        <div class="grid gap-6 lg:grid-cols-[minmax(0,1fr)_22.375rem]">
          <div class="space-y-4 min-w-0">
            <.stepper
              :for={n <- 1..3}
              id={"demo-steps-#{n}"}
              steps={["Mark the piece", "Adjust cut surface", "Cut"]}
              current={n}
            />
          </div>
          <div class="space-y-4 min-w-0">
            <p class="text-footnote text-label-2">
              In a panel header at 390 px only the current label shows
            </p>
            <.stepper
              id="demo-steps-narrow"
              steps={["Mark the piece", "Adjust cut surface", "Cut"]}
              current={2}
            />
          </div>
        </div>
      </.specimen>

      <div class="grid gap-5 lg:grid-cols-2">
        <.specimen title="Grouped list" surface={false} class="space-y-5">
          <.group header="Project" footer="Rows group with space and fills, not borders.">
            <.list_row
              icon="hero-clock"
              title="History"
              chevron
              phx-click={JS.dispatch("k:demo")}
            >
              <:trailing>12</:trailing>
            </.list_row>
            <.list_row icon="hero-printer" title="Bambu Lab A1 mini" chevron>
              <:trailing>0.4 mm</:trailing>
            </.list_row>
            <.list_row icon="hero-arrow-path" title="Start over" destructive />
          </.group>
          <.group header="Objects">
            <.list_row title="Stand" subtitle="Part · Light gray PLA" selected>
              <:leading><.object_dot color="#D3C1AC" /></:leading>
              <:trailing>
                <.badge tone="fail">Collision</.badge>
              </:trailing>
            </.list_row>
            <.list_row title="Ball" subtitle="Part · White PLA" chevron>
              <:leading><.object_dot color="#F2EFEA" /></:leading>
            </.list_row>
            <.list_row title="Wall rail" subtitle="Context">
              <:leading><.object_dot color="var(--k-role-context)" /></:leading>
            </.list_row>
          </.group>
        </.specimen>
        <.specimen title="Rows with status and controls" surface={false} class="space-y-5">
          <.group>
            <.list_row title="Prints as it is" subtitle="No overhangs or thin walls" chevron>
              <:leading><.status tone="pass" /></:leading>
            </.list_row>
            <.list_row title="Fit not checked" subtitle="Changed since the last check">
              <:leading><.status tone="note" glyph="clock" /></:leading>
              <:trailing><.button size="sm" variant="tinted">Check</.button></:trailing>
            </.list_row>
            <.list_row as="label" title="Supports">
              <:trailing><.switch name="demo-supports" label="Supports" checked /></:trailing>
            </.list_row>
            <.list_row title="Role">
              <:trailing>
                <.picker
                  name="demo-role"
                  label="Role"
                  value="part"
                  options={[{"Part", "part"}, {"Fixture", "fixture"}, {"Context", "context"}]}
                />
              </:trailing>
            </.list_row>
          </.group>
          <.group header="Disclosure">
            <.disclosure id="demo-rotation" title="Rotation" icon="k-rotate">
              <p class="text-subhead text-label-2">
                Rotation fields go here. The open state survives server patches.
              </p>
            </.disclosure>
            <.disclosure id="demo-report" title="Full report" subtitle="4 checks" open>
              <p class="text-subhead text-label-2">Open by default.</p>
            </.disclosure>
          </.group>
        </.specimen>
      </div>
    </.section>
    """
  end

  # ---- Content ------------------------------------------------------------

  attr :img, :string, required: true

  defp content(assigns) do
    ~H"""
    <.section
      id="content"
      title="Content"
      lead="Cards, stats, thumbnails, chips, badges and status. A badge only shows what varies."
    >
      <div class="grid gap-5 lg:grid-cols-3">
        <.specimen title="Card, inset" surface={false}>
          <.card title="Textured the stand" meta="Knurl · 0.6 mm deep">
            <:media class="aspect-[3/2]"><img src={"#{@img}/q_fused.png"} alt="" /></:media>
            Applied to the outer wall, 2 cm up from the base.
            <:action><.button size="sm" icon="hero-arrow-uturn-left-mini">Undo</.button></:action>
            <:action><.button size="sm" variant="plain">Details</.button></:action>
          </.card>
        </.specimen>
        <.specimen title="Card, on canvas" surface={false} class="bg-canvas">
          <.card variant="on_canvas" title="Football trophy" meta="9 parts · edited 12 min ago">
            <:media>
              <.thumbnail src={"#{@img}/t_trophy.png"} aspect="16:10" class="rounded-none" />
            </:media>
            <:trailing>
              <.badge tone="pass" icon="hero-check-mini">Ready</.badge>
            </:trailing>
          </.card>
        </.specimen>
        <.specimen title="Stats">
          <.stat_group>
            <.stat value="3" label="plates" />
            <.stat value="2" label="printing">2<small>h</small> 26<small>m</small></.stat>
            <.stat value="52" unit="g" label="PLA" />
          </.stat_group>
        </.specimen>
      </div>

      <.specimen title="Thumbnails">
        <div class="flex flex-wrap gap-4 items-end">
          <.state label="1:1 card">
            <.thumbnail src={"#{@img}/t_feeder.png"} alt="Bird feeder" class="w-32" />
          </.state>
          <.state label="badge">
            <.thumbnail src={"#{@img}/t_knob.png"} alt="Knob" class="w-32">
              <:badge>
                <.badge tone="fail">Collision</.badge>
              </:badge>
            </.thumbnail>
          </.state>
          <.state label="progress">
            <.thumbnail src={"#{@img}/t_trophy.png"} alt="Trophy" class="w-32" progress={0.4} />
          </.state>
          <.state label="tile, empty">
            <.thumbnail size="tile" class="size-14">
              <.glyph name="hero-cube" class="size-6" />
            </.thumbnail>
          </.state>
          <.state label="4:3 cover">
            <.thumbnail src={"#{@img}/plate_1.png"} aspect="4:3" fit="cover" class="w-40" />
          </.state>
        </div>
      </.specimen>

      <div class="grid gap-5 lg:grid-cols-2">
        <.specimen title="Chips">
          <div class="flex flex-wrap gap-2">
            <.chip>Default</.chip>
            <.chip variant="suggestion" phx-click={JS.dispatch("k:demo")}>Make it printable</.chip>
            <.chip variant="filter" phx-click={JS.dispatch("k:demo")}>All</.chip>
            <.chip variant="filter" selected phx-click={JS.dispatch("k:demo")}>Parts</.chip>
            <.chip variant="picker" dot="#1F3A68" phx-click={JS.dispatch("k:demo")}>Navy</.chip>
            <.chip icon="hero-wrench-screwdriver-mini">M3 × 8 screw</.chip>
            <.chip
              variant="attachment"
              image={"#{@img}/t_knob.png"}
              on_remove={JS.dispatch("k:demo")}
              remove_label="Remove photo"
            >
              IMG_2041
            </.chip>
            <.chip variant="attachment" on_remove={JS.dispatch("k:demo")}>caliper.pdf</.chip>
            <.chip variant="attachment" progress={0.55}>Uploading</.chip>
          </div>
        </.specimen>
        <.specimen title="Badges and object dots">
          <div class="flex flex-wrap gap-2 items-center">
            <.badge>Neutral</.badge>
            <.badge tone="tint">Yours</.badge>
            <.badge tone="pass" icon="hero-check-mini">Ready to print</.badge>
            <.badge tone="warn">Stale</.badge>
            <.badge tone="fail">Collision</.badge>
            <.badge tone="note">Not checked</.badge>
          </div>
          <div class="flex flex-wrap gap-3 items-center mt-4">
            <.object_dot />
            <.object_dot color="#1F3A68" />
            <.object_dot color="#F2EFEA" />
            <.object_dot color="#100E0C" />
            <.object_dot size="lg" color="#D3C1AC" label="Raw clay" />
            <.object_dot size="lg" color="#1F3A68" label="Navy" />
            <.object_dot size="lg" color="#F2EFEA" label="White" />
          </div>
        </.specimen>
      </div>

      <div class="grid gap-5 lg:grid-cols-2">
        <.specimen title="Status">
          <div class="flex flex-wrap gap-3 items-center">
            <.status tone="pass" label="Pass" />
            <.status tone="warn" label="Warn" />
            <.status tone="fail" label="Fail" />
            <.status tone="note" label="Note" />
            <.status tone="note" glyph="clock" label="Not checked" />
            <.status tone="neutral" label="Pending" />
            <.status tone="pass" size="sm" label="Pass" />
          </div>
          <div class="flex flex-wrap gap-x-4 gap-y-2 mt-4">
            <.status_text tone="pass">Checked 4 min ago</.status_text>
            <.status_text tone="warn">Tight fit</.status_text>
            <.status_text tone="fail">Overlaps by 3 cm³</.status_text>
            <.status_text tone="note" glyph="clock">Not checked yet</.status_text>
          </div>
        </.specimen>
        <.specimen title="Notices">
          <div class="space-y-3">
            <.notice tone="warn" title="Showing the last good version">
              The newest change didn't render.
              <:action><.button size="sm" variant="plain">Fix it</.button></:action>
            </.notice>
            <.notice tone="note">Offline, reconnecting</.notice>
            <.notice tone="fail" title="Slicing failed">The A1 mini profile is missing.</.notice>
            <.notice tone="pass">Prints as it is and fits together</.notice>
          </div>
        </.specimen>
      </div>

      <.specimen title="Empty state">
        <.empty_state icon="hero-chat-bubble-left-right" title="Start with a description or photos">
          Say what it's for and roughly how big. Eight photos all around give a 3D reference.
          <:actions>
            <.chip variant="suggestion" phx-click={JS.dispatch("k:demo")}>Describe it</.chip>
            <.chip variant="suggestion" phx-click={JS.dispatch("k:demo")}>Photograph it</.chip>
            <.chip variant="suggestion" phx-click={JS.dispatch("k:demo")}>
              Start from a template
            </.chip>
          </:actions>
        </.empty_state>
      </.specimen>
    </.section>
    """
  end

  # ---- Inputs -------------------------------------------------------------

  defp inputs(assigns) do
    ~H"""
    <.section
      id="inputs"
      title="Inputs"
      lead="Every text input is at least 16 px so iOS never zooms. Exact values are always typeable."
    >
      <div class="grid gap-5 lg:grid-cols-2">
        <.specimen title="Text fields">
          <div class="space-y-4">
            <.field label="Version label" for="demo-label" help="Shown in History">
              <.text_field
                id="demo-label"
                name="label"
                label="Version label"
                placeholder="Name it (optional)"
              />
            </.field>
            <.text_field
              id="demo-search"
              name="q"
              variant="search"
              label="Search projects"
              placeholder="Search"
              value="trophy"
            />
            <.text_field
              id="demo-focus"
              name="focus"
              label="Focused"
              value="Focused"
              icon="hero-pencil-mini"
              class="k-show-focus"
            />
            <.text_field id="demo-disabled" name="d" label="Disabled" value="Disabled" disabled />
            <.field label="Width" for="demo-error">
              <.text_field
                id="demo-error"
                name="w"
                label="Width"
                value="2"
                errors={["Must be at least 5 mm"]}
              />
            </.field>
          </div>
        </.specimen>
        <.specimen title="Numbers, pickers, color">
          <div class="space-y-4">
            <div class="flex flex-wrap gap-3 items-center">
              <.number_field name="w" value="47.1" unit="mm" label="Width" />
              <.number_field name="h" value="85" unit="mm" label="Height" class="k-show-focus" />
              <.number_field
                id="demo-copies"
                name="copies"
                value="2"
                label="Copies"
                stepper
                min="1"
                max="10"
                step="1"
              />
            </div>
            <div class="flex flex-wrap gap-3 items-center">
              <.picker
                name="demo-printer"
                label="Printer"
                variant="filled"
                value="a1m"
                options={[{"Bambu Lab A1 mini", "a1m"}, {"Prusa MK4", "mk4"}]}
              />
              <.color_well id="demo-color" name="color" value="#1F3A68" />
            </div>
            <.field label="Pinned to" layout="inline">
              <.picker
                name="demo-anchor"
                label="Pinned to"
                value=""
                prompt="Nothing"
                options={[{"Stand", "stand"}, {"Plaque", "plaque"}]}
              />
            </.field>
          </div>
        </.specimen>
      </div>

      <div class="grid gap-5 lg:grid-cols-2">
        <.specimen title="Sliders">
          <div class="space-y-4">
            <.slider
              id="demo-slider-1"
              name="size"
              label="Trophy size"
              value={60}
              min={20}
              max={120}
              unit="mm"
            />
            <.slider
              id="demo-slider-2"
              name="wall"
              label="Wall"
              value="1.6"
              min="0.8"
              max="4"
              step="0.4"
              unit="mm"
              start="1.2"
              ticks={["1.2", "2", "3.2"]}
              help="Snaps to nozzle multiples"
            />
            <.slider
              id="demo-slider-3"
              name="art_h"
              label="Art height"
              value={42}
              min={10}
              max={80}
              unit="mm"
              start={30}
              editable
            />
            <.slider id="demo-slider-4" name="off" label="Disabled" value={30} disabled />
          </div>
        </.specimen>
        <.specimen title="Sliders in a tool" note="Reset, a readout, blocked ranges">
          <div class="space-y-4">
            <.slider
              id="demo-slider-height"
              name="height"
              label="Height"
              value="2.9"
              min="2"
              max="10"
              step="0.1"
              unit="mm"
              editable
              reset={%JS{}}
              blocked={[%{from: 6.4, to: 10, reason: "Taller than this side allows"}]}
            />
            <.slider
              id="demo-slider-taper"
              name="taper"
              label="Taper angle"
              value={10}
              min={0}
              max={30}
              unit="°"
              reset={%JS{}}
            />
            <.slider
              id="demo-slider-area"
              name="area"
              label="Area"
              value={5}
              min={1}
              max={6}
              ticks={[1, 2, 3, 4, 5, 6]}
              display="9.6%"
              reset={%JS{}}
              blocked={[%{from: 4.5, to: 6, reason: "Walls under 1.2 mm"}]}
            />
          </div>
        </.specimen>
        <.specimen title="Switches">
          <div class="flex flex-wrap gap-5 items-end">
            <.state label="on"><.switch name="s1" label="On" checked /></.state>
            <.state label="off"><.switch name="s2" label="Off" /></.state>
            <.state label="disabled"><.switch name="s3" label="Disabled" disabled checked /></.state>
          </div>
          <.field
            label="Mirror the left half"
            layout="inline"
            class="mt-5"
            help="A field with an inline control"
          >
            <.switch name="mirror" value="1" unchecked_value="0" label="Mirror the left half" />
          </.field>
        </.specimen>
      </div>
    </.section>
    """
  end

  # ---- Feedback -----------------------------------------------------------

  attr :since, :integer, required: true

  defp feedback(assigns) do
    ~H"""
    <.section
      id="feedback"
      title="Feedback and progress"
      lead="Every wait is visible, honest and interruptible. Jobs show in one pill; each agent turn is one line."
    >
      <div class="grid gap-5 lg:grid-cols-2">
        <.specimen title="Rings, bars, skeletons">
          <div class="flex flex-wrap gap-5 items-center">
            <.ring size="sm" />
            <.ring />
            <.ring size="lg" />
            <.ring value={0.25} />
            <.ring value={0.62} size="lg" label="Rendering" />
            <.ring value={1} size="lg" label="Done" />
          </div>
          <div class="space-y-3 mt-5">
            <.bar value={0.4} label="Uploading" />
            <.bar label="Waiting" />
          </div>
          <div class="flex gap-3 mt-5">
            <.skeleton shape="circle" class="size-10" />
            <.skeleton lines={3} class="flex-1" />
          </div>
          <.skeleton shape="block" class="h-20 mt-3" />
        </.specimen>
        <.specimen
          title="Activity pill"
          class="bg-[radial-gradient(120%_80%_at_50%_30%,var(--k-canvas-top),var(--k-canvas-bottom))]!"
        >
          <div class="flex flex-col items-center gap-3">
            <.activity_pill label="Rendering the stand" value={0.62} meta="62%">
              <:action><.button size="sm" variant="plain">Cancel</.button></:action>
            </.activity_pill>
            <.activity_pill
              id="demo-pill-since"
              label="Slicing for the A1 mini"
              since={@since}
              more={2}
            />
            <.activity_pill label="Checked fit" state="done" />
            <.activity_pill label="Failed" state="failed">
              <:action><.button size="sm" variant="plain">Why?</.button></:action>
            </.activity_pill>
          </div>
        </.specimen>
      </div>

      <div class="grid gap-5 lg:grid-cols-2">
        <.specimen title="Activity line">
          <div class="space-y-1">
            <.activity_line id="demo-turn-1" label="Checking how the parts fit" meta="0:12" open>
              <:step label="Read the request" meta="1 s" />
              <:step label="Edited the model" meta="6 s" />
              <:step label="Rendered the stand" meta="3 s" />
              <:step state="now" label="Checking how the parts fit" />
              <:step state="pending" label="Checking it prints as it is" />
              <:tray>
                <.status_text tone="pass">Working pictures stay visible here</.status_text>
              </:tray>
            </.activity_line>
            <.activity_line
              id="demo-turn-2"
              state="done"
              label="Worked for 41 s · checked fit and printability"
            >
              <:step label="Rendered the stand" meta="3 s" />
              <:step label="Checked fit" meta="8 s" />
              <.button size="sm" variant="plain" class="-ml-2">Show log</.button>
            </.activity_line>
            <.activity_line id="demo-turn-3" state="failed" label="The model didn't render" />
            <.activity_line id="demo-turn-4" label="Thinking" />
          </div>
        </.specimen>
        <.specimen title="Toasts" class="bg-canvas! space-y-3">
          <.toast
            id="demo-toast-1"
            place="inline"
            icon="hero-arrow-uturn-left-mini"
            on_close={JS.dispatch("k:demo")}
          >
            Restored version 12
            <:action><.button size="sm" variant="plain">Undo</.button></:action>
          </.toast>
          <.toast id="demo-toast-2" place="inline" busy>Restoring version 12</.toast>
          <.toast id="demo-toast-3" place="inline" icon="hero-check-circle-mini">Saved</.toast>
        </.specimen>
      </div>
    </.section>
    """
  end

  # ---- Canvas chrome ------------------------------------------------------

  attr :img, :string, required: true

  defp canvas_chrome(assigns) do
    ~H"""
    <.section
      id="canvas"
      title="Canvas chrome"
      lead="Glass tools over the model. Desktop tooltips show the name and the shortcut."
    >
      <div class="relative overflow-hidden rounded-card h-[26rem] sm:h-80 bg-[radial-gradient(120%_80%_at_50%_30%,var(--k-canvas-top),var(--k-canvas-bottom))]">
        <img
          src={"#{@img}/t_trophy.png"}
          alt=""
          class="absolute left-1/2 top-6 h-64 -translate-x-1/2 object-contain"
        />
        <div class="absolute right-3 top-3">
          <.glass_bar label="View tools" axis="vertical">
            <.tool_button icon="k-fit" label="Fit" shortcut="F" />
            <.tool_button icon="hero-cube" label="Views" />
            <.tool_button icon="k-section" label="Section" shortcut="S" pressed />
            <.tool_button icon="k-explode" label="Explode" shortcut="X" />
            <.tool_separator />
            <.tool_button icon="hero-ellipsis-horizontal" label="More" />
          </.glass_bar>
        </div>
        <div class="absolute bottom-4 inset-x-0 flex justify-center">
          <.glass_bar label="Canvas toolbar">
            <.tool_button icon="k-fit" label="Fit" shortcut="F" />
            <.tool_button icon="hero-cube" label="Views" />
            <.tool_separator />
            <.tool_button icon="k-section" label="Section" shortcut="S" />
            <.tool_button icon="k-explode" label="Explode" shortcut="X" pressed={false} />
            <.tool_button icon="k-measure" label="Measure" shortcut="M" />
            <.tool_separator />
            <.tool_button icon="hero-bookmark" label="Labels" shortcut="L" />
            <.tool_button icon="hero-arrows-pointing-out" label="Full screen" />
          </.glass_bar>
        </div>
        <div class="absolute left-4 top-4 glass-strong rounded-panel p-2 grid grid-cols-3 gap-1">
          <.tool_button icon="k-measure" label="Measure" show_label />
          <.tool_button icon="k-motion" label="Motion" show_label />
          <.tool_button icon="hero-photo" label="Reference" show_label />
        </div>
      </div>
      <div class="flex flex-wrap items-center gap-2 text-subhead text-label-2">
        Shortcuts:
        <.kbd>F</.kbd>
        fit
        <.kbd>S</.kbd>
        section
        <.kbd>⌘K</.kbd>
        search
      </div>
    </.section>
    """
  end

  # ---- Sheets the demos open ---------------------------------------------

  attr :img, :string, required: true

  defp demo_sheets(assigns) do
    ~H"""
    <.sheet id="demo-sheet" title="Print" detents={[:medium, :large]}>
      <div class="space-y-5">
        <.stat_group>
          <.stat value="3" label="plates" />
          <.stat value="2" label="printing">2<small>h</small> 26<small>m</small></.stat>
          <.stat value="52" unit="g" label="PLA" />
        </.stat_group>
        <.group>
          <.list_row title="Ready to print" subtitle="Prints as it is and fits together" chevron>
            <:leading><.status tone="pass" /></:leading>
          </.list_row>
          <.list_row icon="hero-printer" title="Bambu Lab A1 mini" chevron>
            <:trailing>0.4 mm</:trailing>
          </.list_row>
        </.group>
        <.button variant="filled" size="lg" block icon="hero-arrow-down-tray">
          Download print file
        </.button>
        <.button size="lg" block icon="hero-arrow-up-right">Open in Bambu Studio</.button>
        <.group>
          <.list_row icon="hero-list-bullet" title="Assembly guide" chevron />
          <.list_row icon="hero-wrench-screwdriver" title="Parts list" chevron />
        </.group>
      </div>
    </.sheet>

    <.sheet id="demo-sheet-center" placement={:center} detents={[:fit]} title="Rename project">
      <div class="space-y-4">
        <.text_field id="demo-rename" name="title" label="Title" value="Football trophy" />
        <.button variant="filled" block phx-click={hide_sheet("demo-sheet-center")}>Save</.button>
      </div>
    </.sheet>

    <.sheet
      id="demo-sheet-chat"
      modal={false}
      detents={[:peek, :medium, :large]}
      detent={:medium}
      label="Chat"
    >
      <:header>
        <div class="px-gutter pb-2 flex items-center gap-2">
          <.segmented
            class="flex-1"
            tabs
            label="Sections"
            value="chat"
            options={[{"chat", "Chat"}, {"objects", "Objects"}, {"tune", "Tune"}]}
          />
          <.icon_button
            icon="hero-x-mark"
            label="Close"
            variant="gray"
            size="sm"
            phx-click={hide_sheet("demo-sheet-chat")}
          />
        </div>
      </:header>
      <div class="space-y-4 pt-2">
        <p class="text-body">
          This sheet is nonmodal: the page behind stays usable. Drag the grabber between peek,
          medium and large; tap it to cycle.
        </p>
        <.activity_line id="demo-sheet-turn" state="done" label="Worked for 41 s · checked fit" />
        <.card title="Rendered the stand" meta="2 objects changed">
          <:media class="aspect-[3/2]"><img src={"#{@img}/q_fused.png"} alt="" /></:media>
        </.card>
      </div>
      <:footer>
        <div class="flex items-center gap-2">
          <.icon_button icon="hero-plus" label="Add photos" variant="gray" />
          <.text_field
            id="demo-composer"
            name="m"
            label="Message"
            placeholder="Describe a change"
            class="flex-1 rounded-full! h-11!"
          />
          <.icon_button icon="hero-arrow-up" label="Send" variant="filled" disabled />
        </div>
      </:footer>
    </.sheet>

    <.sheet id="demo-sheet-loading" title="History" detents={[:large]}></.sheet>
    """
  end
end
