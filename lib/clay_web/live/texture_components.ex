defmodule ClayWeb.TextureComponents do
  @moduledoc """
  The Texture panel (docs/PLUGINS.md 6.5, DESIGN.md 7.7): pick a texture and
  see it on the part at once, then size it, choose where it goes (paint it on
  the model), and Apply, which is a texture `plugin_run`.

  It is one column with a pinned title bar and a pinned Apply footer, so it
  sits in the project's sheet on a phone (the canvas keeps the preview above
  it) and in the panel on a desktop. What most people need is up front (the
  gallery, size, depth, raised or cut in, where it goes, painting);
  projection, masks by angle, softness, smoothing and mesh detail fold away
  under More.

  Hosted, the panel previews a texture, and Apply and Erase show disabled
  with `ClayWeb.ChatOnly`'s hint: the agent applies textures.
  """

  use ClayWeb, :html

  alias Clay.Texture
  alias ClayWeb.ChatOnly

  attr :texture, :map, required: true, doc: "ProjectLive's texture state"
  attr :object, :any, required: true, doc: "the scene object being textured"
  attr :upload, :any, required: true, doc: "the :texture_image upload"
  attr :job, :any, default: nil, doc: "the running plugin job, while it applies"
  attr :project, :any, required: true

  def panel(assigns) do
    t = assigns.texture
    s = t.state

    queued_images =
      case t[:images] do
        [_ | _] = list -> list
        _ -> if(s.image, do: [s.image], else: [])
      end

    assigns =
      assign(assigns,
        s: s,
        queued_images: queued_images,
        swatches: swatches(t.catalog, t.category),
        scale: Texture.scale(s, t.catalog),
        scale_range: scale_range(s, t.catalog),
        current: Enum.find(t.catalog, &(&1.id == s.pattern)),
        skip_ends: s.top > 0 or s.bottom > 0,
        painting: t.painting or s.selection != nil or t.tool != nil,
        busy: t.busy,
        rules: Texture.rules(s)
      )

    ~H"""
    <div id="texture-panel" phx-hook=".TexturePanel" class="tx-panel" data-object={@object.id}>
      <div class="tx-bar">
        <div class="min-w-0 flex-1">
          <h2 class="text-headline">Texture</h2>
          <p class="text-footnote text-label-2 k-trunc">
            {@object.name}{if @texture.rerun?, do: " · already textured: changes redo it"}
          </p>
        </div>
        <.icon_button
          id="texture-close"
          icon="hero-x-mark-mini"
          label="Close the Texture panel"
          variant="gray"
          size="sm"
          tooltip={false}
          phx-click="texture_close"
        />
      </div>

      <.form
        for={%{}}
        id="texture-form"
        phx-change="texture_form"
        phx-submit="texture_apply"
        class="tx-form"
      >
        <div class="tx-body">
          <%!-- What it looks like: the gallery. --%>
          <div id="texture-categories" class="tx-chips no-scrollbar" aria-label="Kinds of texture">
            <.chip
              :for={{id, label} <- categories()}
              variant="filter"
              selected={@texture.category == id}
              phx-click="texture_category"
              phx-value-category={id}
            >
              {label}
            </.chip>
          </div>

          <div id="texture-gallery" class="tx-gallery no-scrollbar">
            <button
              :for={{img, idx} <- Enum.with_index(@queued_images)}
              :if={@texture.category in ["all", "image"]}
              type="button"
              id={if idx == 0, do: "swatch-image", else: "swatch-image-#{idx}"}
              phx-click="texture_pick_image"
              phx-value-image={img}
              class="tx-swatch"
              aria-pressed={to_string(@s.pattern == "image" and @s.image == img)}
              title={Path.basename(img)}
            >
              <img src={file_url(@project, img)} class="tx-swatch-img grayscale" alt="" />
              <span class="tx-swatch-label">
                {if length(@queued_images) == 1, do: "Your image", else: Path.basename(img)}
              </span>
            </button>
            <label
              :if={@texture.category in ["all", "image"]}
              id="texture-photo"
              for={@upload.ref}
              class="tx-swatch"
              title="Use a photo or a picture as the texture: light parts stand out"
              phx-drop-target={@upload.ref}
            >
              <span class="tx-swatch-img tx-swatch-add">
                <.glyph :if={@upload.entries == []} name="hero-photo" class="size-6" />
                <.ring
                  :if={@upload.entries != []}
                  value={upload_progress(@upload)}
                  size="lg"
                  label="Uploading"
                />
              </span>
              <span class="tx-swatch-label">
                {cond do
                  @upload.entries != [] -> "Uploading"
                  @s.image -> if(Clay.Hosted.enabled?(), do: "Replace image", else: "Add images")
                  true -> "From a photo"
                end}
              </span>
            </label>
            <button
              :for={t <- @swatches}
              type="button"
              id={"swatch-#{t.id}"}
              phx-click="texture_pick"
              phx-value-pattern={t.id}
              class="tx-swatch"
              aria-pressed={to_string(@s.pattern == t.id)}
              title={t.title}
            >
              <img
                src={"/plugin-files/texture/textures/thumbs/#{t.id}.png"}
                class="tx-swatch-img"
                alt=""
                loading="lazy"
              />
              <span class="tx-swatch-label">{t.title}</span>
            </button>
          </div>
          <p :if={@texture.category == "image"} class="tx-note">
            A photo or picture becomes a relief: light parts stand out. On a computer you can paste one too.
          </p>

          <%!-- Outside the gallery, so a pasted picture uploads from any category. --%>
          <.live_file_input upload={@upload} class="hidden" />

          <.group :if={@upload.entries != []} id="texture-upload-entries">
            <.list_row
              :for={entry <- @upload.entries}
              title={entry.client_name}
              subtitle={
                case upload_errors(@upload, entry) do
                  [err | _] -> texture_upload_error(err)
                  [] -> "Uploading, #{entry.progress}%"
                end
              }
            >
              <:leading>
                <.ring
                  :if={upload_errors(@upload, entry) == []}
                  value={entry.progress / 100}
                  size="md"
                  label={"Uploading #{entry.client_name}"}
                />
                <.glyph
                  :if={upload_errors(@upload, entry) != []}
                  name="hero-exclamation-circle"
                  class="size-5 text-fail-text"
                />
              </:leading>
              <:trailing>
                <.icon_button
                  icon="hero-x-mark-mini"
                  label={"Cancel #{entry.client_name}"}
                  size="sm"
                  tooltip={false}
                  phx-click="cancel_upload"
                  phx-value-ref={entry.ref}
                  phx-value-name="texture_image"
                />
              </:trailing>
            </.list_row>
          </.group>
          <.notice
            :for={
              err <-
                upload_errors(@upload) ++
                  Enum.flat_map(@upload.entries, &upload_errors(@upload, &1))
            }
            tone="fail"
          >
            {texture_upload_error(err)}
          </.notice>
          <.group :if={length(@queued_images) > 1} id="texture-image-queue" header="Uploaded images">
            <.list_row
              :for={img <- @queued_images}
              title={Path.basename(img)}
              subtitle={if @s.image == img, do: "Active texture image", else: "Queued"}
            >
              <:leading>
                <img
                  src={file_url(@project, img)}
                  alt=""
                  class="size-10 rounded object-cover grayscale"
                />
              </:leading>
              <:trailing>
                <.button
                  :if={@s.image != img}
                  size="sm"
                  variant="tinted"
                  phx-click="texture_pick_image"
                  phx-value-image={img}
                >
                  Use
                </.button>
                <.badge :if={@s.image == img} tone="pass">Active</.badge>
                <.icon_button
                  icon="hero-x-mark-mini"
                  label={"Remove #{Path.basename(img)}"}
                  size="sm"
                  tooltip={false}
                  phx-click="texture_remove_image"
                  phx-value-image={img}
                />
              </:trailing>
            </.list_row>
          </.group>

          <.group>
            <div class="tx-cell">
              <.slider
                id="texture-s-scale"
                name="scale"
                label={if @s.pattern == "image", do: "Image width", else: "Size"}
                value={num(@scale)}
                min={elem(@scale_range, 0)}
                max={elem(@scale_range, 1)}
                step={elem(@scale_range, 2)}
                unit="mm"
                help={size_hint(@s, @current)}
                debounce="120"
                editable
              />
            </div>
            <div class="tx-cell">
              <.slider
                id="texture-s-depth"
                name="depth"
                label="Depth"
                value={num(@s.depth)}
                min={0.2}
                max={3}
                step={0.05}
                unit="mm"
                help={depth_hint(@s.depth)}
                debounce="120"
                editable
              />
            </div>
            <div class="tx-cell">
              <.segmented
                name="direction"
                label="Raised or cut in"
                value={@s.direction}
                options={Enum.map(directions(), fn {v, l, _} -> {v, l} end)}
              />
              <p class="tx-help">{direction_hint(@s.direction)}</p>
            </div>
          </.group>

          <%!-- Where it goes. --%>
          <.group header="Where it goes">
            <.list_row as="label" title="Skip the top and bottom" subtitle="The bed face stays flat">
              <:trailing>
                <.switch name="skip_ends" checked={@skip_ends} label="Skip the top and bottom" />
              </:trailing>
            </.list_row>
            <.list_row
              as="label"
              title="Leave holes plain"
              subtitle="Bores, slots, pockets and inner walls"
            >
              <:trailing>
                <.switch name="outside_only" checked={@s.outside_only} label="Leave holes plain" />
              </:trailing>
            </.list_row>
            <.list_row
              as="label"
              title="Keep off other parts"
              subtitle="Hinges, pins and whatever touches or swings past it. Not drawn in the preview. Hidden parts don't count."
            >
              <:trailing>
                <.switch name="keep_clear" checked={@s.keep_clear} label="Keep off other parts" />
              </:trailing>
            </.list_row>
            <.list_row
              :if={!@painting}
              id="texture-paint-start"
              icon="hero-paint-brush"
              icon_tone="tint"
              title="Paint where it goes"
              subtitle="Optional: brush it onto the model"
              chevron
              phx-click="texture_tool"
              phx-value-tool="brush"
            />
            <div :if={@painting} id="texture-paint" class="tx-cell tx-paint">
              <div class="flex items-center gap-2">
                <.segmented
                  id="texture-tools"
                  class="flex-1"
                  label="Paint tool"
                  value={@texture.tool}
                  event="texture_tool"
                  param="tool"
                  options={
                    for {tool, label, icon} <- tools(),
                        do: %{value: tool, label: label, icon: icon, id: "texture-tool-#{tool}"}
                  }
                />
                <.icon_button
                  id="texture-tool-erase"
                  icon="hero-backspace"
                  label="Erase"
                  variant="gray"
                  pressed={@texture.erase}
                  disabled={ChatOnly.on?()}
                  phx-click="texture_erase"
                />
              </div>
              <.slider
                :if={@texture.tool == "brush"}
                id="texture-s-brush"
                name="brush"
                label="Brush"
                value={num(@texture.brush)}
                min={0.5}
                max={30}
                step={0.5}
                unit="mm"
                debounce="120"
              />
              <.slider
                :if={@texture.tool == "fill"}
                id="texture-s-fill_angle"
                name="fill_angle"
                label="Fill up to"
                value={@texture.fill_angle}
                min={1}
                max={90}
                step={1}
                unit="°"
                help="A fill stops where the surface turns more than this"
                debounce="120"
              />
              <div class="flex items-center gap-1">
                <span id="texture-painted" phx-update="ignore" class="tx-help flex-1">
                  Nothing painted yet
                </span>
                <.button
                  variant="plain"
                  size="sm"
                  disabled={!@texture.can_undo}
                  phx-click="texture_paint"
                  phx-value-do="undo"
                >
                  Undo
                </.button>
                <.button variant="plain" size="sm" phx-click="texture_paint" phx-value-do="all">
                  All
                </.button>
                <.button variant="plain" size="sm" phx-click="texture_paint" phx-value-do="clear">
                  Clear
                </.button>
              </div>
              <.segmented
                name="paint"
                label="Where the texture goes"
                value={@s.paint}
                options={[{"include", "Only there"}, {"exclude", "Everywhere else"}]}
              />
              <.button
                :if={@texture.tool}
                variant="gray"
                block
                phx-click="texture_tool"
                phx-value-tool=""
              >
                Done painting
              </.button>
            </div>
          </.group>
          <.notice
            :if={@rules["include"] ++ @rules["exclude"] != []}
            id="texture-rules"
            tone="note"
            icon="hero-sparkles"
          >
            {ChatOnly.agent_name()} set where it goes: {rules_words(@rules)}
            <:action>
              <.button variant="plain" size="sm" phx-click="texture_rules_clear">Clear</.button>
            </:action>
          </.notice>

          <.group>
            <.disclosure
              id="texture-more"
              title="More"
              subtitle="Rotation, wrap, edges, detail"
              icon="hero-adjustments-horizontal"
            >
              <div class="tx-more">
                <.slider
                  id="texture-s-rotation"
                  name="rotation"
                  label="Rotation"
                  value={num(@s.rotation)}
                  min={-180}
                  max={180}
                  step={5}
                  unit="°"
                  debounce="120"
                  editable
                />
                <div class="tx-pair">
                  <.slider
                    id="texture-s-offset_u"
                    name="offset_u"
                    label="Slide across"
                    value={num(Enum.at(@s.offset, 0))}
                    min={-num_half(@scale)}
                    max={num_half(@scale)}
                    step={0.1}
                    unit="mm"
                    debounce="120"
                  />
                  <.slider
                    id="texture-s-offset_v"
                    name="offset_v"
                    label="Slide along"
                    value={num(Enum.at(@s.offset, 1))}
                    min={-num_half(@scale)}
                    max={num_half(@scale)}
                    step={0.1}
                    unit="mm"
                    debounce="120"
                  />
                </div>
                <label class="tx-line">
                  <span class="min-w-0 flex-1">
                    <span class="block text-body">Swap raised and sunk</span>
                    <span class="tx-help block">Dark parts stand out instead of light ones</span>
                  </span>
                  <.switch name="invert" checked={@s.invert} label="Swap raised and sunk" />
                </label>
                <.slider
                  id="texture-s-edge_fade"
                  name="edge_fade"
                  label="Soft edges"
                  value={num(@s.edge_fade)}
                  min={0}
                  max={10}
                  step={0.5}
                  unit="mm"
                  help="Eases the texture out at the edge of where it goes and at sharp corners"
                  debounce="120"
                />
                <.slider
                  id="texture-s-smoothing"
                  name="smoothing"
                  label="Smoothing"
                  value={num(@s.smoothing)}
                  min={0}
                  max={5}
                  step={0.1}
                  unit="mm"
                  help="Rounds off a sharp pattern"
                  debounce="120"
                />
                <div class="tx-pair">
                  <.slider
                    id="texture-s-top"
                    name="top"
                    label="Skip top"
                    value={num(@s.top)}
                    min={0}
                    max={90}
                    step={1}
                    unit="°"
                    debounce="120"
                  />
                  <.slider
                    id="texture-s-bottom"
                    name="bottom"
                    label="Skip bottom"
                    value={num(@s.bottom)}
                    min={0}
                    max={90}
                    step={1}
                    unit="°"
                    debounce="120"
                  />
                </div>
                <div>
                  <div class="tx-line">
                    <span class="text-body flex-1">Wrap</span>
                    <.picker
                      name="projection"
                      label="Wrap"
                      value={@s.projection}
                      options={Enum.map(projections(), fn {v, l} -> {l, v} end)}
                    />
                  </div>
                  <div :if={@s.projection not in ["triplanar", "box"]} class="tx-line">
                    <span class="text-body flex-1">Axis</span>
                    <.picker
                      name="axis"
                      label="Axis"
                      value={@s.axis}
                      options={[{"Auto", "auto"}, {"X", "x"}, {"Y", "y"}, {"Z", "z"}]}
                    />
                  </div>
                  <p id="texture-auto" phx-update="ignore" class="tx-help"></p>
                </div>
                <.slider
                  id="texture-s-resolution"
                  name="resolution"
                  label="Detail"
                  value={num(@s.resolution)}
                  min={0}
                  max={2}
                  step={0.05}
                  unit="mm"
                  help="Edge length of the textured mesh; 0 picks one fine enough for the pattern"
                  debounce="120"
                />
                <div class="tx-line">
                  <span class="text-body flex-1">Triangle budget</span>
                  <.picker
                    name="max_triangles"
                    label="Triangle budget"
                    value={@s.max_triangles}
                    options={for n <- [250_000, 500_000, 1_000_000, 1_500_000], do: {delimit(n), n}}
                  />
                </div>
              </div>
            </.disclosure>
          </.group>
        </div>

        <div class="tx-foot">
          <ChatOnly.hint_notice id="texture-chat-only" />
          <div :if={@busy} class="tx-busy" role="status">
            <.ring value={@job && @job.fraction} size="md" label="Applying" />
            <span class="flex-1 min-w-0 k-trunc">{job_stage(@job)}</span>
            <.button variant="plain" size="sm" phx-click="plugin_cancel">Cancel</.button>
          </div>
          <div class="flex items-center gap-3">
            <div class="min-w-0 flex-1">
              <div class="text-subhead font-semibold k-trunc">
                {if @s.pattern == "image",
                  do: "Your image",
                  else: (@current && @current.title) || @s.pattern} · {num(@s.depth)} mm {direction_word(
                  @s.direction
                )}
              </div>
              <div id="texture-estimate" phx-update="ignore" class="tx-help k-trunc">
                Working out the triangle count
              </div>
            </div>
            <.button
              id="texture-apply"
              loading={@busy}
              data-job-progress={ClayWeb.Project.Jobs.progress(@job)}
              type="submit"
              variant="filled"
              size="lg"
              disabled={@busy or (@s.pattern == "image" and !@s.image) or ChatOnly.on?()}
            >
              {if @busy, do: "Applying", else: "Apply"}
            </.button>
          </div>
        </div>
      </.form>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".TexturePanel">
      // The viewer reports the triangle estimate and what auto picked; sliders move the
      // preview as they are dragged (the server follows on change); an image pasted on a
      // computer becomes the texture.
      const AXIS = a => (a ? a.toUpperCase() : "")
      export default {
        mounted() {
          this.onStats = e => this.stats(e.detail)
          window.addEventListener("clay:texture-stats", this.onStats)
          this.onInput = e => {
            const t = e.target
            if (t.type !== "range" || !t.name) return
            window.dispatchEvent(new CustomEvent("clay:texture-live", {detail: {name: t.name, value: t.value}}))
          }
          this.el.addEventListener("input", this.onInput)
          this.onPaste = e => {
            const files = [...(e.clipboardData?.files || [])].filter(f => f.type.startsWith("image/"))
            if (files.length === 0) return
            e.preventDefault()
            this.upload("texture_image", files)
          }
          window.addEventListener("paste", this.onPaste)
          if (this.last) this.stats(this.last)
        },
        updated() {
          if (this.last) this.stats(this.last)
          this.showCategory()
        },
        // The picked kind stays in view in its sideways row of chips.
        showCategory() {
          const row = this.el.querySelector("#texture-categories")
          const chip = row?.querySelector("[aria-pressed=true]")
          if (!chip) return
          const left = chip.getBoundingClientRect().left - row.getBoundingClientRect().left + row.scrollLeft, right = left + chip.offsetWidth
          if (left < row.scrollLeft) row.scrollTo({left: left - 16, behavior: "smooth"})
          else if (right > row.scrollLeft + row.clientWidth) row.scrollTo({left: right - row.clientWidth + 16, behavior: "smooth"})
        },
        destroyed() {
          window.removeEventListener("clay:texture-stats", this.onStats)
          window.removeEventListener("paste", this.onPaste)
        },
        stats(s) {
          this.last = s
          const k = n => (n >= 1e6 ? `${(n / 1e6).toFixed(n >= 1e7 ? 0 : 1)}M` : `${Math.max(1, Math.round(n / 1000))}k`)
          const est = this.el.querySelector("#texture-estimate")
          if (est) est.textContent = s.capped
            ? `Capped at ${k(s.triangles)} triangles · ${s.resolution} mm detail`
            : `About ${k(s.triangles)} triangles · ${s.resolution} mm detail`
          const painted = this.el.querySelector("#texture-painted")
          if (painted) painted.textContent = s.painted > 0
            ? `${s.painted < 10 ? s.painted.toFixed(1) : Math.round(s.painted).toLocaleString()} mm² painted`
            : "Nothing painted yet"
          const auto = this.el.querySelector("#texture-auto")
          if (auto) {
            const how = {
              cylinder: `wraps around ${AXIS(s.axis)}${s.around ? `, ${s.around} tiles round` : ""}`,
              wrap: `wraps around the walls about ${AXIS(s.axis)}`,
              sphere: `wraps as a ball about ${AXIS(s.axis)}`,
              planar: `projects flat along ${AXIS(s.axis)}`,
              triplanar: "blends from three sides",
              box: "projects from six box sides",
            }[s.projection] || s.projection
            auto.textContent = `Now it ${how}.`
          }
        },
      }
    </script>
    """
  end

  defp upload_progress(%{entries: entries}),
    do: Enum.sum_by(entries, & &1.progress) / max(length(entries), 1) / 100

  defp texture_upload_error(:too_large), do: "That image is too large."
  defp texture_upload_error(:not_accepted), do: "Use a JPEG, PNG, WebP or HEIC image."
  defp texture_upload_error(:too_many_files), do: "Too many images at once."
  defp texture_upload_error(err), do: "The upload failed (#{inspect(err)})."

  @doc "The categories as the gallery's chips: all, each category, then your images."
  def categories do
    [{"all", "All"}] ++
      Enum.map(Texture.categories(), &{&1, String.capitalize(&1)}) ++ [{"image", "Your image"}]
  end

  defp swatches(catalog, "all"), do: catalog
  defp swatches(_catalog, "image"), do: []
  defp swatches(catalog, category), do: Enum.filter(catalog, &(&1.category == category))

  defp directions,
    do: [
      {"out", "Raised", "Stands out of the surface: the part grows by the depth"},
      {"in", "Cut in", "Cut into the surface: the part keeps its size"},
      {"both", "Both", "Half out, half in: the volume stays about the same"}
    ]

  defp direction_hint("out"), do: "Stands out of the surface: the part grows by the depth."
  defp direction_hint("in"), do: "Cut into the surface: the part keeps its size."

  defp direction_hint(_),
    do: "Mid-grey stays put, light rises, dark sinks: the size barely changes."

  defp direction_word("out"), do: "raised"
  defp direction_word("in"), do: "cut in"
  defp direction_word(_), do: "both ways"

  defp tools,
    do: [
      {"brush", "Brush", "hero-paint-brush"},
      {"fill", "Fill", "hero-cursor-arrow-ripple"},
      {"face", "Face", "hero-cursor-arrow-rays"}
    ]

  defp projections,
    do: [
      {"auto", "Auto"},
      {"triplanar", "Blend from three sides"},
      {"box", "Box sides"},
      {"cylinder", "Around (cylinder)"},
      {"wrap", "Around the walls"},
      {"sphere", "Around (ball)"},
      {"planar", "Flat, one way"}
    ]

  # The size slider spans a quarter to four times the pattern's own size.
  defp scale_range(s, catalog) do
    natural = Texture.natural_scale(s.pattern, catalog)
    now = Texture.scale(s, catalog)
    hi = max(natural * 4, now) |> min(200)
    step = if hi > 40, do: 1, else: if(hi > 10, do: 0.5, else: 0.1)
    # a whole number of steps from the bottom, so the natural size sits on one
    lo = min(natural / 4, now) |> Kernel./(step) |> Float.floor() |> Kernel.*(step) |> max(step)
    {num(lo * 1.0), hi, step}
  end

  defp size_hint(%{pattern: "image"}, _), do: "How wide one copy of the image is on the part"

  defp size_hint(_s, %{tile_mm: mm}) when is_number(mm),
    do: "One repeat of the pattern; its own size is #{num(mm)} mm"

  defp size_hint(_s, _), do: nil

  defp depth_hint(d) when d < 0.3, do: "Under 0.3 mm hardly shows in an FDM print"
  defp depth_hint(d) when d <= 1.2, do: "0.4 to 1 mm suits a grip"
  defp depth_hint(_d), do: "Deep: mind thin walls"

  defp rules_words(%{"include" => inc, "exclude" => exc}) do
    [
      inc != [] && "only " <> Enum.map_join(inc, " or ", &rule_words/1),
      exc != [] && "not " <> Enum.map_join(exc, " or ", &rule_words/1)
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  defp rule_words(%{"side" => "sides"}), do: "the sides"
  defp rule_words(%{"side" => side}), do: "the #{side}"
  defp rule_words(%{"inside" => id}) when is_binary(id), do: "inside #{id}"
  defp rule_words(%{"near" => id}) when is_binary(id), do: "near #{id}"
  defp rule_words(%{"box" => _}), do: "a box"
  defp rule_words(%{"z" => _}), do: "a height band"
  defp rule_words(%{"normal" => _}), do: "facing a way"
  defp rule_words(%{"component" => _}), do: "one piece"
  defp rule_words(%{"selection" => _}), do: "a selected surface"
  defp rule_words(_), do: "a rule"

  defp job_stage(%{stage: stage}) when is_binary(stage) do
    case String.split(stage, ": ", parts: 2) do
      [_, rest] -> String.capitalize(rest)
      _ -> stage
    end
  end

  defp job_stage(_), do: "Starting"

  defp num_half(scale), do: Float.round(scale / 2 * 1.0, 1)

  defp num(n) when is_float(n) do
    r = Float.round(n, 2)
    if r == trunc(r), do: trunc(r), else: r
  end

  defp num(n), do: n

  defp delimit(n) when is_integer(n) and n >= 1000,
    do:
      "#{delimit(div(n, 1000))},#{n |> rem(1000) |> Integer.to_string() |> String.pad_leading(3, "0")}"

  defp delimit(n), do: to_string(n)

  defp file_url(project, rel), do: Clay.Project.url(project, Path.join(project.dir, rel))
end
