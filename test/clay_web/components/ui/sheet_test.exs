defmodule ClayWeb.UI.SheetTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a closed modal sheet is a hidden dialog named by its title, at its first detent" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.sheet id="s" title="History" detents={[:medium, :large]} on_close="sheet">Body</.sheet>
      """)

    assert attr_of(html, "#s", "hidden") != nil
    assert attr_of(html, "#s", "data-show") == "false"
    assert attr_of(html, "#s-panel", "role") == "dialog"
    assert attr_of(html, "#s-panel", "aria-modal") == "true"
    assert attr_of(html, "#s-panel", "aria-labelledby") == "s-title"
    assert attr_of(html, "#s-panel", "data-detent") == "medium"
    assert attr_of(html, "#s", "data-detents") == "medium large"
    assert attr_of(html, "#s", "data-on-close") =~ ~s({"event":"sheet"})
    assert [_] = find(html, "button[aria-label='Resize sheet']")
    assert [_] = find(html, "#s .k-sheet-scrim")
  end

  test "the nonmodal sheet has no scrim and takes its name from label" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.sheet id="chat" show modal={false} label="Chat" detents={[:peek, :medium]} detent={:medium}>
        <:footer>Composer</:footer>
      </.sheet>
      """)

    assert attr_of(html, "#chat", "hidden") == nil
    assert attr_of(html, "#chat-panel", "role") == "region"
    assert attr_of(html, "#chat-panel", "aria-label") == "Chat"
    assert attr_of(html, "#chat-panel", "data-detent") == "medium"
    assert find(html, ".k-sheet-scrim") == []
    assert [_] = find(html, ".k-sheet-footer")
  end

  test "show_sheet and hide_sheet dispatch to the sheet" do
    assert inspect(show_sheet("s")) =~ "k:open"
    assert inspect(hide_sheet(JS.push("x"), "s")) =~ "k:close"
  end
end
