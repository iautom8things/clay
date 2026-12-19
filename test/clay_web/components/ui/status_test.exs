defmodule ClayWeb.UI.StatusTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "each tone pairs with a glyph shape" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.status tone="pass" label="Pass" />
      <.status tone="warn" />
      <.status tone="note" glyph="clock" />
      """)

    assert [_] = find(html, "[data-tone=pass][role=img][aria-label=Pass] .hero-check-mini")
    assert [_] = find(html, "[data-tone=warn] .hero-exclamation-triangle-mini")
    assert [_] = find(html, "[data-tone=note] .hero-clock-mini")
  end

  test "a failing notice is an alert, the others are status" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.notice id="a" tone="fail" title="Failed">Why</.notice>
      <.notice id="b" tone="note">Offline</.notice>
      """)

    assert attr_of(html, "#a", "role") == "alert"
    assert attr_of(html, "#b", "role") == "status"
  end
end
