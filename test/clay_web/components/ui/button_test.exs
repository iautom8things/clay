defmodule ClayWeb.UI.ButtonTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a button carries its variant and size, and is type=button" do
    assigns = %{}
    html = rendered_to_string(~H|<.button variant="filled" size="lg" block>Download</.button>|)

    assert attr_of(html, "button", "class") =~ "k-btn k-btn-filled k-btn-lg k-btn-block"
    assert attr_of(html, "button", "type") == "button"
  end

  test "navigate renders a link" do
    assigns = %{}
    html = rendered_to_string(~H|<.button navigate="/p/x" variant="plain">Open</.button>|)

    assert [_] = find(html, "a.k-btn[href='/p/x']")
    assert find(html, "button") == []
  end

  test "loading marks the button and keeps the spinner, which replaces the leading icon" do
    assigns = %{}
    html = rendered_to_string(~H|<.button loading icon="hero-arrow-up">Send</.button>|)

    assert [_] = find(html, "button[data-loading][aria-busy=true] .k-btn-spin[aria-hidden=true]")
    assert [_] = find(html, "button .k-btn-lead.hero-arrow-up")
  end

  test "icon buttons are named by their label and pressed is a toggle state" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.icon_button icon="k-section" label="Section" pressed={false} />
      <.icon_button icon="hero-plus" label="Add" variant="gray" size="sm" />
      """)

    assert attr_of(html, "button[aria-label=Section]", "aria-pressed") == "false"
    assert [_] = find(html, "button[aria-label=Section] svg.k-glyph")
    assert attr_of(html, "button[aria-label=Add]", "aria-pressed") == nil
    assert attr_of(html, "button[aria-label=Add]", "class") =~ "k-icon-btn-gray k-icon-btn-sm"
  end
end
