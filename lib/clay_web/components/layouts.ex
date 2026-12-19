defmodule ClayWeb.Layouts do
  @moduledoc """
  The root layout and the page-level pieces every screen shares: flash
  messages as toasts, the connection notice, and the appearance choices the
  menus offer.
  """
  use ClayWeb, :html

  embed_templates "layouts/*"

  def starting(assigns) do
    ~H"""
    <.app flash={%{}} class="grid place-content-center px-6">
      <.empty_state id="clay-starting" icon="hero-cube" title="Clay is starting">
        Your projects will appear when Clay is ready. Trying again automatically.
      </.empty_state>
    </.app>
    """
  end

  @doc """
  A plain page on the canvas, for screens without a shell of their own.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :current_scope, :any, default: nil
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <main
      class={["min-h-dvh bg-canvas text-label", @class]}
      data-longpoll-fallback={Clay.Hosted.enabled?()}
    >
      {render_slot(@inner_block)}
    </main>
    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Flash messages as toasts, and the "Offline, reconnecting" notice that shows
  while the LiveView socket is down (DESIGN.md 6.5). An info flash leaves
  after 4 s like a toast; an error stays until dismissed (DESIGN.md 5.5).

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id}>
      <.toast
        :for={{kind, icon} <- [info: "hero-check-circle-mini", error: "hero-exclamation-circle-mini"]}
        :if={Phoenix.Flash.get(@flash, kind)}
        id={"flash-#{kind}"}
        icon={icon}
        expire={if(kind == :info, do: to_timeout(second: 4))}
        on_close={JS.push("lv:clear-flash", value: %{key: kind}) |> JS.hide(to: "#flash-#{kind}")}
      >
        {Phoenix.Flash.get(@flash, kind)}
      </.toast>
      <.notice
        id="connection"
        tone="warn"
        icon="hero-wifi-mini"
        class="shell-connection"
        hidden
        phx-disconnected={
          JS.remove_attribute("hidden",
            to: ".phx-client-error #connection, .phx-server-error #connection"
          )
        }
        phx-connected={JS.set_attribute({"hidden", ""}, to: "#connection")}
      >
        Offline, reconnecting
      </.notice>
    </div>
    """
  end

  @doc """
  Appearance as one segmented row (System, Light, Dark), for a menu's footer.
  The theme lives in the browser (`localStorage`), so the server never knows
  it: the radios sit in an ignored container and the colocated hook checks the
  stored one, then hands a pick to the app shell's `phx:set-theme` handler.

  ## Examples

      <.menu id="settings">
        <:footer><Layouts.theme_picker id="settings-theme" /></:footer>
      </.menu>
  """
  attr :id, :string, required: true

  def theme_picker(assigns) do
    ~H"""
    <div id={@id} phx-update="ignore" phx-hook=".ThemePicker">
      <.segmented
        name={"#{@id}-choice"}
        label="Appearance"
        options={[
          %{value: "system", label: "System", id: "#{@id}-system"},
          %{value: "light", label: "Light", id: "#{@id}-light"},
          %{value: "dark", label: "Dark", id: "#{@id}-dark"}
        ]}
      />
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ThemePicker">
      export default {
        mounted() {
          this.sync = () => {
            const preference = document.documentElement.dataset.themePreference || "system"
            const input = this.el.querySelector(`input[value="${preference}"]`)
            if (input) input.checked = true
          }
          this.sync()
          window.addEventListener("clay:theme", this.sync)
          this.el.addEventListener("change", e => {
            e.target.dataset.phxTheme = e.target.value
            e.target.dispatchEvent(new Event("phx:set-theme", {bubbles: true}))
          })
        },
        destroyed() { window.removeEventListener("clay:theme", this.sync) }
      }
    </script>
    """
  end
end
