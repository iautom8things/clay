defmodule ClayWeb.UI.Field do
  @moduledoc """
  Inputs (DESIGN.md 5.4): `field/1` (the row that holds a control),
  `text_field/1`, `number_field/1`, `picker/1` (a styled native select) and
  `color_well/1`. Every text input is at least 16 px, so iOS never zooms the
  page on focus. Each works with a `Phoenix.HTML.FormField` or plain
  `name`/`value`; events stay the caller's (`phx-change` on the form,
  `phx-blur`, `phx-debounce` through the rest attributes).
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph
  import ClayWeb.UI.Chip, only: [object_dot: 1]

  alias Phoenix.HTML.FormField

  @palette ~w(#D3C1AC #F2EFEA #3A3633 #8A8F98 #1F3A68 #4AA3D2 #2F6B4F #8DB48E #C9A227 #7E5AA6 #B8333A #E4B7A0)

  @doc "The default object palette the color well offers."
  def palette, do: @palette

  @doc """
  The row that holds a control: `label`, an optional `value` slot (trailing,
  label 2), `help` and `error` under it. `inline` puts the label and the
  control on one line (a switch, a picker); `stacked` puts the control below
  (text, sliders).

  ## Examples

      <.field label="Label" for="history-label" help="Shown in History">
        <.text_field id="history-label" name="label" label="Label" />
      </.field>
      <.field label="Supports" layout="inline"><.switch name="supports" label="Supports" /></.field>
  """
  attr :label, :string, required: true
  attr :for, :string, default: nil
  attr :help, :string, default: nil
  attr :error, :any, default: nil, doc: "a message or a list of them"
  attr :layout, :string, default: "stacked", values: ~w(stacked inline)
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  slot :value
  slot :inner_block, required: true

  def field(assigns) do
    assigns = assign(assigns, :errors, List.wrap(assigns.error))

    ~H"""
    <div id={@id} class={["k-field", @layout == "inline" && "k-field-inline", @class]}>
      <div class="k-field-label-row">
        <label for={@for} class="k-field-label">{@label}</label>
        <span :if={@value != []} class="k-field-value">{render_slot(@value)}</span>
      </div>
      {render_slot(@inner_block)}
      <p :if={@help} class="k-field-help">{@help}</p>
      <p :for={msg <- @errors} class="k-field-error">
        <.glyph name="hero-exclamation-circle-mini" class="size-4" />{msg}
      </p>
    </div>
    """
  end

  @doc """
  A text input: 48 px, filled, body text. `variant="search"` is a 40 px
  capsule with a magnifying glass and a clear button. `clearable` adds the
  clear button to any variant; it empties the field and fires `input`, so
  `phx-change` sees it. The clear button needs an `id`.

  ## Examples

      <.text_field field={@form[:label]} label="Version label" placeholder="Name it (optional)" />
      <.text_field id="project-search" name="q" variant="search" label="Search projects" placeholder="Search" phx-debounce="150" />
  """
  attr :field, FormField, default: nil
  attr :id, :string, default: nil
  attr :name, :string, default: nil
  attr :value, :any, default: nil
  attr :type, :string, default: "text", values: ~w(text search email url password tel)
  attr :label, :string, required: true, doc: "the accessible name"
  attr :placeholder, :string, default: nil
  attr :icon, :string, default: nil
  attr :variant, :string, default: "default", values: ~w(default search)
  attr :clearable, :boolean, default: nil, doc: "defaults to true for search"
  attr :errors, :list, default: []
  attr :class, :any, default: nil

  attr :rest, :global,
    include:
      ~w(autocomplete autocapitalize autocorrect spellcheck enterkeyhint inputmode maxlength minlength pattern readonly required disabled form)

  def text_field(assigns) do
    assigns = from_field(assigns)
    search? = assigns.variant == "search"

    assigns =
      assign(assigns,
        icon: assigns.icon || (search? && "hero-magnifying-glass-mini"),
        clearable: if(assigns.clearable == nil, do: search?, else: assigns.clearable),
        type: if(search? and assigns.type == "text", do: "search", else: assigns.type)
      )

    ~H"""
    <div
      id={@id && "#{@id}-wrap"}
      class={["k-input", @variant == "search" && "k-input-search", @class]}
      data-invalid={@errors != []}
      phx-hook={@clearable && @id && "ClayWeb.UI.Field.TextField"}
    >
      <.glyph :if={@icon} name={@icon} class="size-5" />
      <input
        id={@id}
        type={@type}
        name={@name}
        value={Phoenix.HTML.Form.normalize_value(@type, @value)}
        placeholder={@placeholder || " "}
        aria-label={@label}
        aria-invalid={@errors != [] && "true"}
        {@rest}
      />
      <button
        :if={@clearable}
        type="button"
        class="k-input-clear"
        aria-label="Clear"
        data-clear
        tabindex="-1"
      >
        <.glyph name="hero-x-mark-micro" class="size-3.5" />
      </button>
    </div>
    <p :for={msg <- @errors} class="k-field-error mt-1">
      <.glyph name="hero-exclamation-circle-mini" class="size-4" />{msg}
    </p>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".TextField">
      // The clear button empties the field and tells phx-change, as typing would.
      export default {
        mounted() {
          this.el.addEventListener("click", e => {
            if (!e.target.closest("[data-clear]")) return
            const input = this.el.querySelector("input")
            input.value = ""
            input.dispatchEvent(new Event("input", {bubbles: true}))
            input.focus()
          })
        }
      }
    </script>
    """
  end

  @doc """
  A number you can type: right-aligned tabular digits, a `unit` suffix, a
  decimal keypad on phones. Focused, it turns `surface` with a tint ring.
  Enter commits (blurs). `stepper` adds − and + halves of a capsule that move
  by `step` within `min` and `max` and fire `input` and `change`. Enter and
  the stepper need an `id` (the hook's element is `<id>-wrap`).

  ## Examples

      <.number_field name="h" value={85} unit="mm" label="Height" phx-blur="resize" />
      <.number_field id="copies" name="copies" value={2} label="Copies" stepper min="1" max="10" step="1" />
  """
  attr :field, FormField, default: nil
  attr :id, :string, default: nil
  attr :name, :string, default: nil
  attr :value, :any, default: nil
  attr :unit, :string, default: nil
  attr :label, :string, required: true, doc: "the accessible name"
  attr :step, :any, default: "any"
  attr :min, :any, default: nil
  attr :max, :any, default: nil
  attr :stepper, :boolean, default: false
  attr :block, :boolean, default: false, doc: "fill the width of its container"
  attr :errors, :list, default: []
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(readonly required disabled form placeholder autocomplete)

  def number_field(assigns) do
    assigns = from_field(assigns)

    ~H"""
    <div
      id={@id && "#{@id}-wrap"}
      class={[
        cond do
          @stepper -> "k-stepper"
          @block -> "flex"
          true -> "inline-flex"
        end,
        @class
      ]}
      phx-hook={@id && "ClayWeb.UI.Field.NumberField"}
      data-step={@step}
    >
      <button
        :if={@stepper}
        type="button"
        data-step-by="-1"
        aria-label={"Decrease #{@label}"}
      >
        <.glyph name="hero-minus-mini" class="size-4.5" />
      </button>
      <label class={["k-num", @block && !@stepper && "flex-1"]} data-invalid={@errors != []}>
        <input
          id={@id}
          type="number"
          inputmode="decimal"
          name={@name}
          value={@value}
          step={@step}
          min={@min}
          max={@max}
          aria-label={@label}
          aria-invalid={@errors != [] && "true"}
          {@rest}
        />
        <span :if={@unit} class="k-num-unit">{@unit}</span>
      </label>
      <button
        :if={@stepper}
        type="button"
        data-step-by="1"
        aria-label={"Increase #{@label}"}
      >
        <.glyph name="hero-plus-mini" class="size-4.5" />
      </button>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".NumberField">
      // Enter commits by leaving the field; focus selects the value; the stepper buttons
      // move by `step` within min and max and fire input and change like typing does.
      export default {
        mounted() {
          const input = this.el.querySelector("input")
          input.addEventListener("keydown", e => {
            if (e.key === "Enter") { e.preventDefault(); input.blur() }
          })
          // A tap means "type a new value": select what is there.
          input.addEventListener("focus", () => setTimeout(() => input.select(), 0))
          this.el.addEventListener("click", e => {
            const btn = e.target.closest("[data-step-by]")
            if (!btn) return
            const step = parseFloat(this.el.dataset.step) || 1
            const decimals = (String(step).split(".")[1] || "").length
            let v = (parseFloat(input.value) || 0) + step * +btn.dataset.stepBy
            if (input.min !== "") v = Math.max(+input.min, v)
            if (input.max !== "") v = Math.min(+input.max, v)
            input.value = v.toFixed(decimals)
            input.dispatchEvent(new Event("input", {bubbles: true}))
            input.dispatchEvent(new Event("change", {bubbles: true}))
          })
        }
      }
    </script>
    """
  end

  @doc """
  A styled native `<select>`: the platform's own menu opens (pleasant on iOS,
  keyboard friendly on desktop). `variant="row"` looks like a list row's
  trailing value with an up-down chevron; `"filled"` is a gray capsule.
  `options` is anything `Phoenix.HTML.Form.options_for_select/2` takes.

  ## Examples

      <.list_row title="Role">
        <:trailing><.picker name="role" value={@role} options={~w(part fixture context)} label="Role" /></:trailing>
      </.list_row>
  """
  attr :field, FormField, default: nil
  attr :id, :string, default: nil
  attr :name, :string, default: nil
  attr :value, :any, default: nil
  attr :options, :list, required: true
  attr :prompt, :string, default: nil
  attr :label, :string, required: true, doc: "the accessible name"
  attr :variant, :string, default: "row", values: ~w(row filled)
  attr :block, :boolean, default: false
  attr :errors, :list, default: []
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled form required)

  def picker(assigns) do
    assigns = from_field(assigns)

    ~H"""
    <span class={[
      "k-picker",
      @variant == "filled" && "k-picker-filled",
      @block && "k-picker-block",
      @class
    ]}>
      <select id={@id} name={@name} aria-label={@label} {@rest}>
        <option :if={@prompt} value="">{@prompt}</option>
        {Phoenix.HTML.Form.options_for_select(@options, @value)}
      </select>
      <.glyph name="hero-chevron-up-down-mini" class="size-4" />
    </span>
    """
  end

  @doc """
  An object color: an `object_dot` face that opens a popover of the scene
  palette swatches plus Custom (the native color input). Picking fires
  `input` and `change` on the color input named `name`, so the form's
  `phx-change` sees it.

  ## Examples

      <.form for={%{}} phx-change="object_change">
        <.color_well id="stand-color" name="color" value={@object.color} />
      </.form>
  """
  attr :id, :string, required: true
  attr :name, :string, default: nil
  attr :value, :string, default: nil
  attr :palette, :list, default: @palette
  attr :label, :string, default: "Color"
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled form)

  def color_well(assigns) do
    assigns = assign(assigns, :value, assigns.value || hd(assigns.palette))

    ~H"""
    <span id={@id} class={["k-well-wrap", @class]} phx-hook=".ColorWell">
      <button
        type="button"
        class="k-well k-focus"
        popovertarget={"#{@id}-pop"}
        aria-label={"#{@label}: #{@value}"}
        style={"anchor-name: --k-well-#{@id}"}
      >
        <.object_dot size="lg" color={@value} />
      </button>
      <div
        id={"#{@id}-pop"}
        popover="auto"
        class="k-menu k-well-pop"
        data-placement="bottom-start"
        style={"position-anchor: --k-well-#{@id}"}
        aria-label={@label}
        role="dialog"
      >
        <div class="k-well-swatches">
          <button
            :for={color <- @palette}
            type="button"
            class="k-well-swatch"
            style={"--k-dot: #{color}"}
            data-color={color}
            aria-label={color}
            aria-pressed={to_string(String.downcase(color) == String.downcase(@value))}
          >
          </button>
        </div>
        <label class="k-well-custom">
          <span>Custom</span>
          <input type="color" name={@name} value={@value} {@rest} />
        </label>
      </div>
    </span>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ColorWell">
      // A swatch sets the color input, fires input and change for the form, and closes the
      // popover; the face follows the input either way.
      export default {
        mounted() {
          const input = this.el.querySelector("input[type=color]")
          const face = () => {
            this.el.querySelector(".k-well .k-dot").style.setProperty("--k-dot", input.value)
            for (const s of this.el.querySelectorAll("[data-color]"))
              s.setAttribute("aria-pressed", String(s.dataset.color.toLowerCase() === input.value.toLowerCase()))
          }
          input.addEventListener("input", face)
          this.el.addEventListener("click", e => {
            const swatch = e.target.closest("[data-color]")
            if (!swatch) return
            input.value = swatch.dataset.color.toLowerCase()
            input.dispatchEvent(new Event("input", {bubbles: true}))
            input.dispatchEvent(new Event("change", {bubbles: true}))
            this.el.querySelector("[popover]").hidePopover()
          })
        }
      }
    </script>
    """
  end

  defp from_field(%{field: %FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil)
    |> assign(:id, assigns.id || field.id)
    |> assign(:name, assigns.name || field.name)
    |> assign(:value, if(assigns.value == nil, do: field.value, else: assigns.value))
    |> assign(:errors, Enum.map(errors, &ClayWeb.CoreComponents.translate_error/1))
  end

  defp from_field(assigns), do: assigns
end
