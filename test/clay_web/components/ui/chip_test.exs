defmodule ClayWeb.UI.ChipTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a filter chip with phx-click is a pressed-state button" do
    assigns = %{}
    html = rendered_to_string(~H|<.chip variant="filter" selected phx-click="f">Parts</.chip>|)

    assert attr_of(html, "button.k-chip-filter", "aria-pressed") == "true"
  end

  test "an attachment's remove button has a name and the caller's event" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.chip variant="attachment" image="/a.png" on_remove="cancel_upload" remove_label="Remove photo">
        IMG
      </.chip>
      """)

    assert attr_of(html, ".k-chip-remove", "aria-label") == "Remove photo"
    assert attr_of(html, ".k-chip-remove", "phx-click") =~ "cancel_upload"
    assert [_] = find(html, "span.k-chip-attachment img")
  end

  test "with a name it is a checkbox in a label, for forms" do
    assigns = %{}

    html =
      rendered_to_string(
        ~H|<.chip variant="filter" name="role" value="part" selected>Part</.chip>|
      )

    assert attr_of(html, "label.k-chip input[type=checkbox]", "checked") != nil
  end

  test "badges carry a tone and object dots a color" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.badge tone="fail">Collision</.badge>
      <.object_dot color="#123456" label="Navy" />
      """)

    assert attr_of(html, ".k-badge", "data-tone") == "fail"
    assert attr_of(html, ".k-dot", "style") == "--k-dot: #123456"
    assert attr_of(html, ".k-dot", "role") == "img"
  end
end
