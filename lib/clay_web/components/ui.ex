defmodule ClayWeb.UI do
  @moduledoc """
  Kiln's component library (docs/DESIGN.md section 5). `use ClayWeb.UI`
  imports every component; `ClayWeb.html_helpers/0` does it for every
  LiveView and component module. The living catalog is the `/design` page
  (`ClayWeb.DesignLive`).

  Rules every component keeps: no component-kit classes (Clay dropped daisyUI); no event names of its own
  (clickables take the caller's `phx-click`, an event name or a `JS`
  command); `class` is for layout tweaks, not restyling; icon-only controls
  require a `label`.
  """

  @modules [
    ClayWeb.UI.Glyph,
    ClayWeb.UI.Button,
    ClayWeb.UI.Menu,
    ClayWeb.UI.Sheet,
    ClayWeb.UI.Segmented,
    ClayWeb.UI.Stepper,
    ClayWeb.UI.List,
    ClayWeb.UI.Disclosure,
    ClayWeb.UI.Card,
    ClayWeb.UI.Thumbnail,
    ClayWeb.UI.Chip,
    ClayWeb.UI.Status,
    ClayWeb.UI.EmptyState,
    ClayWeb.UI.Field,
    ClayWeb.UI.Slider,
    ClayWeb.UI.Switch,
    ClayWeb.UI.Progress,
    ClayWeb.UI.Activity,
    ClayWeb.UI.Toast,
    ClayWeb.UI.Toolbar
  ]

  @doc "The library's modules, in catalog order."
  def modules, do: @modules

  # Catalog helpers stay out of the callers' namespace.
  @not_imported %{ClayWeb.UI.Glyph => [kiln_names: 0], ClayWeb.UI.Field => [palette: 0]}

  defmacro __using__(_opts) do
    for module <- @modules do
      quote do
        import unquote(module), except: unquote(Map.get(@not_imported, module, []))
      end
    end
  end

  @doc false
  # A caller's event name becomes a push; a JS command passes through.
  def to_js(nil), do: nil
  def to_js(%Phoenix.LiveView.JS{} = js), do: js
  def to_js(event) when is_binary(event), do: Phoenix.LiveView.JS.push(event)
end
