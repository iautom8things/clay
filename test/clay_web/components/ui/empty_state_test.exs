defmodule ClayWeb.UI.EmptyStateTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a glyph, a title, a line of body and the first steps" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.empty_state id="e" icon="hero-cube" title="No objects yet">
        Add one.
        <:actions><.button>Add object</.button></:actions>
      </.empty_state>
      """)

    assert [_] = find(html, "#e .k-empty-glyph .hero-cube")
    assert html |> find(".k-empty-title") |> Enum.map(&LazyHTML.text/1) == ["No objects yet"]
    assert [_] = find(html, ".k-empty-actions button")
  end
end
