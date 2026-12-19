defmodule ClayWeb.UI.ToastTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "keeps id=toast and data-place, is polite, and closes through the caller's event" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.toast place="viewer" on_close="toast_close">
        Restored
        <:action><.button id="toast-undo">Undo</.button></:action>
      </.toast>
      """)

    assert attr_of(html, "#toast", "data-place") == "viewer"
    assert attr_of(html, "#toast", "aria-live") == "polite"
    assert attr_of(html, "#toast", "data-on-close") =~ "toast_close"
    assert [_] = find(html, "#toast-undo")
    assert attr_of(html, "button[aria-label=Dismiss]", "phx-click") =~ "toast_close"
  end

  @tag spec: "clay.studio_shell.toasts"
  test "an info flash closes itself after 4 s and an error waits to be dismissed" do
    html =
      rendered_to_string(
        ClayWeb.Layouts.flash_group(%{
          flash: %{"info" => "Comparison ended.", "error" => "Preview the draft parts again."}
        })
      )

    assert attr_of(html, "#flash-info", "data-expire") == "4000"
    assert attr_of(html, "#flash-info", "data-on-close") =~ "lv:clear-flash"
    assert [_] = find(html, "#flash-error")
    assert attr_of(html, "#flash-error", "data-expire") == nil
  end
end
