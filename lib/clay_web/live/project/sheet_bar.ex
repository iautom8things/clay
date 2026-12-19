defmodule ClayWeb.Project.SheetBar do
  @moduledoc """
  The title bar every modal sheet in the project uses (DESIGN.md 7.7): an
  optional Back on the leading side, the title, and a round Close on the
  trailing side. Close tells the server the sheet is shut (the `sheet` event
  with an empty value) and runs the sheet's exit animation in the browser, so
  a sheet closes the same way from the button, Esc, the scrim or a drag.
  """
  use ClayWeb, :html

  @doc """
  The bar for the sheet `sheet` (its DOM id). Give the sheet the same `title`
  so `aria-labelledby` points at this bar's heading.

  * `back`: an event (`JS`) that pops the page pushed inside the sheet; the
    bar then shows "‹ `back_label`" on the leading side.
  * `close`: what Close runs before the sheet animates out; defaults to the
    `sheet` event with an empty value.
  """
  attr :sheet, :string, required: true
  attr :title, :string, default: nil
  attr :back, :any, default: nil
  attr :back_label, :string, default: "Back"
  attr :back_id, :string, default: nil
  attr :close, :any, default: nil
  slot :trailing, doc: "beside Close, such as a ⋯ menu"

  def sheet_bar(assigns) do
    ~H"""
    <.nav_bar title={@title} title_id={"#{@sheet}-title"}>
      <:leading>
        <.button
          :if={@back}
          id={@back_id}
          variant="plain"
          icon="hero-chevron-left-mini"
          class="-ml-1 px-1"
          phx-click={@back}
        >
          {@back_label}
        </.button>
      </:leading>
      <:trailing>
        {render_slot(@trailing)}
        <.icon_button
          icon="hero-x-mark-mini"
          label="Close"
          variant="gray"
          size="sm"
          tooltip={false}
          phx-click={close(@close, @sheet)}
        />
      </:trailing>
    </.nav_bar>
    """
  end

  @doc "Closes the sheet `id`: the server's `sheet` event, then the exit animation."
  def close(js \\ nil, id),
    do: hide_sheet(js || JS.push("sheet", value: %{sheet: ""}), id)

  @doc "What a modal sheet's `on_close` runs: the server forgets the open sheet."
  def on_close, do: JS.push("sheet", value: %{sheet: ""})
end
