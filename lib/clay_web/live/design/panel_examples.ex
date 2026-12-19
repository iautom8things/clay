defmodule ClayWeb.Design.PanelExamples do
  @moduledoc """
  The panels' section of the `/design` catalog: how the Objects list, the
  inspector, a fit result, the Add sheet's tiles, Media's drop tile and the
  Guide step player are built from the library (DESIGN.md 7.4 to 7.10). The
  screens themselves live in `ClayWeb.SceneComponents`, `ClayWeb.Project.*`,
  `ClayWeb.TraceComponents` and `ClayWeb.GuideComponents`; these are static
  copies with no events, so nothing here talks to a project. The filament
  page is the real `ClayWeb.FilamentComponents.filament_page/1` with no-op
  events.
  """
  use ClayWeb, :html

  alias ClayWeb.FilamentComponents

  @doc "Renders the panel examples."
  def examples(assigns) do
    ~H"""
    <div class="k-on-surface grid gap-8 md:grid-cols-2 max-w-4xl min-w-0">
      <div class="space-y-6 min-w-0">
        <h3 class="text-headline">Objects</h3>
        <.group footer="Tap an object here or in the view to edit it.">
          <.list_row as="div" title="Stand" class="obj-row" style="--depth: 0">
            <:leading><.object_dot color="#c9ccd1" class="obj-dot" /></:leading>
            <:trailing><.icon_button icon="hero-eye" label="Hide Stand" size="sm" /></:trailing>
          </.list_row>
          <.list_row as="div" title="Plaque" subtitle="At plaque" class="obj-row" style="--depth: 1">
            <:leading><.object_dot color="#1d2b4f" class="obj-dot" /></:leading>
            <:trailing><.icon_button icon="hero-eye" label="Hide Plaque" size="sm" /></:trailing>
          </.list_row>
          <.list_row
            as="div"
            title="Tape measure"
            subtitle="Fixture · Hidden"
            class="obj-row"
            style="--depth: 0"
            data-hidden
          >
            <:leading><.object_dot color="#4aa3d2" class="obj-dot" /></:leading>
            <:trailing>
              <.badge tone="warn" icon="hero-arrow-path-mini">Stale</.badge>
              <.icon_button icon="hero-eye-slash" label="Show Tape measure" size="sm" />
            </:trailing>
          </.list_row>
        </.group>

        <.card title="1 collision">
          <div class="fit-pairs">
            <.list_row
              title="Tape measure in Holder"
              subtitle="Overlaps by about 3 cm³ where it sits"
            >
              <:leading><.status tone="fail" size="sm" /></:leading>
            </.list_row>
          </div>
          <:action>
            <.button size="sm" variant="tinted" icon="hero-sparkles-mini">
              Ask Claude to fix it
            </.button>
          </:action>
        </.card>

        <label class="drop-tile">
          <span class="drop-tile-glyph"><.glyph name="hero-camera" class="size-7" /></span>
          <span class="text-headline">Photos, video or a scan</span>
          <span class="text-footnote text-label-2">
            8 or more photos all around give a real 3D reference.
          </span>
        </label>
      </div>

      <div class="space-y-6">
        <h3 class="text-headline">Inspector</h3>
        <div class="flex items-center gap-3">
          <.object_dot size="lg" color="#c9ccd1" />
          <div class="min-w-0 flex-1">
            <p class="text-title-2 font-display">Stand</p>
            <p class="text-subhead text-label-2">Part</p>
          </div>
          <.button size="sm" trailing_icon="hero-chevron-right-mini">Tune</.button>
        </div>
        <.group>
          <.list_row title="Prints as it is" subtitle="No overhangs or thin walls">
            <:leading><.status tone="pass" /></:leading>
          </.list_row>
          <.list_row title="Fit not checked" subtitle="Changed since the last check">
            <:leading><.status tone="note" glyph="clock" /></:leading>
            <:trailing><.button size="sm" variant="tinted">Check</.button></:trailing>
          </.list_row>
        </.group>
        <.group header="Size">
          <div class="obj-dims">
            <div :for={{label, v} <- [{"Width", "47.1"}, {"Depth", "40.8"}, {"Height", "85.0"}]}>
              <span>{label}</span>
              <p class="obj-dim-value">{v}<small>mm</small></p>
            </div>
          </div>
        </.group>
        <.group header="Placement">
          <.list_row :for={{axis, words} <- [{"x", "Left, right"}, {"z", "Up, down"}]} title={words}>
            <:leading><span class="obj-axis" data-axis={axis}>{String.upcase(axis)}</span></:leading>
            <:trailing>
              <.number_field
                id={"design-t#{axis}"}
                value="0"
                step="1"
                unit="mm"
                label={words}
                stepper
              />
            </:trailing>
          </.list_row>
        </.group>

        <h3 class="text-headline pt-2">Add object</h3>
        <div class="add-grid">
          <div
            :for={{name, title} <- [{"tape_measure", "Tape measure"}, {"chisel", "Chisel"}]}
            class="add-tile"
          >
            <.thumbnail src={"/images/library/#{name}.png"} alt="" aspect="4:3" />
            <span class="add-tile-title">{title}</span>
            <span class="add-tile-sub">From the library</span>
          </div>
        </div>

        <h3 class="text-headline pt-2">Guide step player</h3>
        <div class="guide-player rounded-card">
          <.button icon="hero-chevron-left-mini" disabled>Previous</.button>
          <span class="guide-counter">1 of 4</span>
          <.icon_button icon="hero-arrow-path" label="Replay" variant="gray" />
          <.button variant="filled" trailing_icon="hero-chevron-right-mini">Next</.button>
        </div>
      </div>
    </div>

    <div class="space-y-3 mt-10 max-w-4xl">
      <h3 class="text-headline">Filament page</h3>
      <p class="text-footnote text-label-2 max-w-prose">
        Colors pushes it inside its sheet to pick a filament or a custom color; Back returns to the panel.
      </p>
      <div class="grid gap-5 md:grid-cols-2">
        <div
          :for={{id, current, tab, query} <- filament_demos()}
          class="h-[44rem] max-w-[24.375rem] w-full bg-surface rounded-card shadow-overlay overflow-hidden flex flex-col"
        >
          <FilamentComponents.filament_page
            id={id}
            current={current}
            material="pla"
            tab={tab}
            query={query}
            used={[
              %{"color" => "#f7e6de", "material" => "pla", "name" => "PLA Basic Beige"},
              %{"color" => "#ffffff", "material" => "pla", "name" => "PLA Basic Jade White"},
              %{"color" => "#2c3a5a", "material" => "pla", "name" => "Custom color"}
            ]}
            back={%JS{}}
            pick={%JS{}}
            tab_event={%JS{}}
            search={%JS{}}
            hex={%JS{}}
          />
        </div>
      </div>
    </div>
    """
  end

  defp filament_demos do
    [
      {"design-filament", %{"color" => "#f7e6de", "material" => "pla"}, "filament", ""},
      {"design-filament-custom", %{"color" => "#2c3a5a", "material" => "pla"}, "custom", ""}
    ]
  end
end
