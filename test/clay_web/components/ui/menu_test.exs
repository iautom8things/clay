defmodule ClayWeb.UI.MenuTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  @tag spec: "clay.ui_feedback.pending_controls"
  test "the trigger opens the popover, and section headers show when the section changes" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.menu id="m" label="Menu">
        <:item section="Project" label="History" id="menu-history" phx-click={JS.push("sheet")} />
        <:item section="Project" label="Plugins" />
        <:item section="Appearance" label="Dark" checked />
        <:item label="Projects" navigate="/" />
        <:item label="Start over" id="menu-reset" popovertarget="confirm" />
      </.menu>
      """)

    assert attr_of(html, "button[aria-label=Menu]", "popovertarget") == "m"
    assert attr_of(html, "#m", "popover") == "auto"

    assert html |> find(".k-menu-section") |> Enum.map(&LazyHTML.text/1) == [
             "Project",
             "Appearance"
           ]

    assert attr_of(html, "#menu-history", "popovertargetaction") == "hide"

    assert [["push", %{"event" => "sheet", "loading" => "#m-trigger"}]] =
             attr_of(html, "#menu-history", "phx-click") |> Jason.decode!()

    assert attr_of(html, "[role=menuitemcheckbox]", "aria-checked") == "true"
    assert [_] = find(html, "a[role=menuitem][href='/']")
    # An item that opens an action sheet closes the menu itself (the .Menu hook).
    assert attr_of(html, "#menu-reset", "data-opens") == "confirm"
    assert attr_of(html, "#menu-reset", "popovertarget") == nil
  end

  test "the action sheet's destructive button pushes the caller's event and closes it" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.action_sheet
        id="confirm"
        title="Start over?"
        confirm_label="Start over"
        on_confirm="scene_reset"
      />
      """)

    assert attr_of(html, "#confirm", "role") == "alertdialog"
    assert attr_of(html, "#confirm-confirm", "phx-click") =~ ~s(["push",{"event":"scene_reset"}])
    assert attr_of(html, "#confirm-confirm", "popovertargetaction") == "hide"
  end
end
