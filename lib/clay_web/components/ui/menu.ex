defmodule ClayWeb.UI.Menu do
  @moduledoc """
  Menus (DESIGN.md 5.1): `menu/1`, a popover anchored to its trigger, and
  `action_sheet/1`, the confirm for irreversible actions. Both are native
  `popover` elements: they open and close in the browser with no server round
  trip, and the platform gives light dismiss and Esc.
  """
  use Phoenix.Component

  import ClayWeb.UI.Glyph
  import ClayWeb.UI.Button

  @item_keys ~w(__slot__ inner_block icon label detail checked destructive navigate patch href section id class popovertarget)a

  @doc """
  A popover menu with its trigger. The trigger is an `icon_button` (`icon`,
  `label`, `variant`) unless the `trigger` slot gives its content.

  Items take `icon`, `label`, `detail` (a trailing value), `checked`,
  `destructive`, `section` (a header shown when the section changes from the
  item before), and either `navigate`/`patch`/`href` or the caller's
  `phx-click`. A tap on an item also closes the menu. An item with
  `popovertarget` closes the menu and opens that popover (an `action_sheet`).
  The `footer` slot holds a row under the items, such as a segmented control.

  Placement follows the trigger with CSS anchor positioning, flipping when it
  would leave the screen; browsers without it get a positioned fallback.

  ## Examples

      <.menu id="project-menu" label="Menu" variant="glass">
        <:header>47.1 × 40.8 × 85.0 mm</:header>
        <:item section="Project" icon="hero-clock" label="History" id="menu-history" phx-click={JS.push("sheet", value: %{sheet: "history"})} />
        <:item section="Appearance" icon="hero-moon" label="Dark" checked phx-click={JS.dispatch("phx:set-theme")} data-phx-theme="dark" />
        <:item icon="hero-trash" label="Start over" destructive popovertarget="confirm-reset" />
      </.menu>
  """
  attr :id, :string, required: true
  attr :label, :string, default: "Menu", doc: "the trigger's accessible name"
  attr :icon, :string, default: "hero-ellipsis-horizontal"
  attr :variant, :string, default: "plain", doc: "the trigger's icon_button variant"
  attr :size, :string, default: "md", doc: "the trigger's icon_button size"

  attr :placement, :string,
    default: "bottom-end",
    values: ~w(bottom-end bottom-start top-end top-start)

  attr :class, :any, default: nil, doc: "on the trigger"
  attr :loading, :boolean, default: false
  attr :menu_class, :any, default: nil, doc: "on the popover"
  attr :rest, :global, doc: "on the trigger"

  slot :trigger, doc: "custom trigger content, inside a button"
  slot :header, doc: "a footnote line at the top of the menu"
  slot :footer, doc: "a row under the items, such as a segmented control"

  # Item attributes are open (any phx-*, popovertarget, data-*), so they are listed in the
  # docs above rather than declared.
  slot :item,
    validate_attrs: false,
    doc: "label, icon, detail, checked, destructive, section, navigate/patch/href, id"

  def menu(assigns) do
    assigns =
      assign(assigns,
        anchor: "--k-menu-#{assigns.id}",
        items: with_sections(assigns.item)
      )

    ~H"""
    <.icon_button
      :if={@trigger == []}
      id={"#{@id}-trigger"}
      loading={@loading}
      icon={@icon}
      label={@label}
      variant={@variant}
      size={@size}
      class={@class}
      popovertarget={@id}
      aria-haspopup="menu"
      tooltip={false}
      style={"anchor-name: #{@anchor}"}
      {@rest}
    />
    <button
      :if={@trigger != []}
      id={"#{@id}-trigger"}
      type="button"
      data-loading={@loading}
      aria-busy={@loading && "true"}
      class={["k-focus k-menu-trigger", @class]}
      popovertarget={@id}
      aria-haspopup="menu"
      aria-label={@label}
      style={"anchor-name: #{@anchor}"}
      {@rest}
    >
      {render_slot(@trigger)}
    </button>
    <div
      id={@id}
      popover="auto"
      role="menu"
      aria-label={@label}
      class={["k-menu", @menu_class]}
      data-placement={@placement}
      style={"position-anchor: #{@anchor}"}
      phx-hook=".Menu"
    >
      <div :if={@header != []} class="k-menu-head">{render_slot(@header)}</div>
      <%= for {item, section} <- @items do %>
        <div :if={section} class="k-menu-section" role="presentation">{section}</div>
        <.menu_item item={item} menu={@id} />
      <% end %>
      <div :if={@footer != []} class="k-menu-foot">{render_slot(@footer)}</div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Menu">
      export default {
        mounted() {
          // An item that opens another popover (an action sheet) closes the menu first, so
          // the new one isn't nested in it and the menu doesn't linger after.
          this.el.addEventListener("click", e => {
            const item = e.target.closest("[data-opens]")
            if (!item) return
            this.el.hidePopover()
            document.getElementById(item.dataset.opens)?.showPopover()
          })
          // Browsers without CSS anchor positioning place the menu under its trigger by hand.
          if (CSS.supports("position-area: bottom")) return
          this.el.addEventListener("beforetoggle", e => {
            if (e.newState !== "open") return
            const trigger = document.querySelector(`[popovertarget="${this.el.id}"]`)
            if (!trigger) return
            const r = trigger.getBoundingClientRect()
            const up = this.el.dataset.placement.startsWith("top")
            const end = this.el.dataset.placement.endsWith("end")
            Object.assign(this.el.style, {
              position: "fixed", inset: "auto", margin: "0",
              top: up ? "" : `${r.bottom + 6}px`,
              bottom: up ? `${innerHeight - r.top + 6}px` : "",
              left: end ? "" : `${Math.max(8, r.left)}px`,
              right: end ? `${Math.max(8, innerWidth - r.right)}px` : "",
            })
          })
        }
      }
    </script>
    """
  end

  defp with_sections(items) do
    {pairs, _} =
      Enum.map_reduce(items, nil, fn item, last ->
        section = item[:section]
        {{item, section != last && section}, section || last}
      end)

    pairs
  end

  attr :item, :map, required: true
  attr :menu, :string, required: true

  defp menu_item(assigns) do
    item = assigns.item

    assigns =
      assign(assigns,
        rest: pending_trigger(assigns_to_attributes(item, @item_keys), assigns.menu),
        link?: Enum.any?(~w(navigate patch href)a, &item[&1])
      )

    ~H"""
    <.link
      :if={@link?}
      id={@item[:id]}
      navigate={@item[:navigate]}
      patch={@item[:patch]}
      href={@item[:href]}
      role="menuitem"
      class="k-menu-item"
      data-destructive={@item[:destructive]}
      {@rest}
    >
      <.menu_item_inside item={@item} />
    </.link>
    <button
      :if={!@link?}
      id={@item[:id]}
      type="button"
      role={if(@item[:checked] != nil, do: "menuitemcheckbox", else: "menuitem")}
      aria-checked={@item[:checked] != nil && to_string(@item[:checked])}
      class="k-menu-item"
      data-destructive={@item[:destructive]}
      popovertarget={!@item[:popovertarget] && @menu}
      popovertargetaction={!@item[:popovertarget] && "hide"}
      data-opens={@item[:popovertarget]}
      aria-haspopup={@item[:popovertarget] && "dialog"}
      {@rest}
    >
      <.menu_item_inside item={@item} />
    </button>
    """
  end

  defp pending_trigger(rest, menu) do
    case Keyword.get(rest, :"phx-click") do
      nil ->
        rest

      click ->
        js = ClayWeb.UI.to_js(click)

        ops =
          Enum.map(js.ops, fn
            ["push", opts] -> ["push", Map.put_new(opts, :loading, "##{menu}-trigger")]
            op -> op
          end)

        Keyword.put(rest, :"phx-click", %{js | ops: ops})
    end
  end

  defp menu_item_inside(assigns) do
    ~H"""
    <.glyph :if={@item[:icon]} name={@item.icon} class="size-5" />
    <span class="k-menu-item-label">{@item.label}</span>
    <span :if={@item[:detail]} class="k-menu-item-detail">{@item.detail}</span>
    <.glyph :if={@item[:checked]} name="hero-check-mini" class="k-menu-item-check size-5" />
    """
  end

  @doc """
  The confirm for an irreversible action: a small modal card at the bottom of
  the phone (centred on desktop) with a title, an optional message, one
  destructive button and Cancel. Open it from any button with
  `popovertarget={id}`; `on_confirm` (an event name or `JS`) runs on the
  destructive button, which also closes it.

  ## Examples

      <.button variant="destructive" popovertarget="confirm-reset">Start over</.button>
      <.action_sheet
        id="confirm-reset"
        title="Start over?"
        message="Sets the broken scene aside and starts an empty one."
        confirm_label="Start over"
        on_confirm="scene_reset"
      />
  """
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :message, :string, default: nil
  attr :confirm_label, :string, required: true
  attr :cancel_label, :string, default: "Cancel"
  attr :on_confirm, :any, required: true, doc: "an event name or a JS command"
  attr :class, :any, default: nil
  attr :rest, :global

  def action_sheet(assigns) do
    ~H"""
    <div
      id={@id}
      popover="auto"
      role="alertdialog"
      aria-labelledby={"#{@id}-title"}
      class={["k-action-sheet", @class]}
      {@rest}
    >
      <div class="k-action-sheet-card">
        <div id={"#{@id}-title"} class="k-action-sheet-title">{@title}</div>
        <div :if={@message} class="k-action-sheet-msg">{@message}</div>
        <div class="k-action-sheet-actions">
          <.button
            id={"#{@id}-confirm"}
            variant="destructive"
            size="lg"
            block
            phx-click={ClayWeb.UI.to_js(@on_confirm)}
            popovertarget={@id}
            popovertargetaction="hide"
          >
            {@confirm_label}
          </.button>
          <.button size="lg" block popovertarget={@id} popovertargetaction="hide">
            {@cancel_label}
          </.button>
        </div>
      </div>
    </div>
    """
  end
end
