defmodule ClayWeb.UI.ToolbarTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a named toolbar of tools with shortcuts" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.glass_bar label="View" axis="vertical">
        <.tool_button icon="k-fit" label="Fit" shortcut="F" />
        <.tool_separator />
        <.tool_button icon="k-section" label="Section" pressed />
      </.glass_bar>
      """)

    assert attr_of(html, "[role=toolbar]", "aria-orientation") == "vertical"
    assert attr_of(html, "button[aria-label=Fit]", "aria-keyshortcuts") == "F"
    assert [_] = find(html, "button[aria-label=Fit] .k-tip kbd.k-kbd")
    assert attr_of(html, "button[aria-label=Section]", "aria-pressed") == "true"
    assert [_] = find(html, "[role=separator]")
  end
end
