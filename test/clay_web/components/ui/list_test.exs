defmodule ClayWeb.UI.ListTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a row is a button with phx-click, a link with navigate, a label on request, else a div" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.group header="Project" footer="Help">
        <.list_row id="a" title="History" icon="hero-clock" chevron phx-click="sheet" />
        <.list_row id="b" title="Home" navigate="/" />
        <.list_row id="c" title="Supports" as="label" />
        <.list_row id="d" title="Width" subtitle="mm" selected />
      </.group>
      """)

    assert [_] = find(html, "button#a.k-row.k-row-lead")
    assert [_] = find(html, "#a .k-row-chev")
    assert [_] = find(html, "a#b[href='/']")
    assert [_] = find(html, "label#c")
    assert [_] = find(html, "div#d.k-row-2[data-selected]")
    assert html |> find(".k-group-head") |> Enum.map(&LazyHTML.text/1) == ["Project"]
    assert html |> find(".k-group-foot") |> Enum.map(&LazyHTML.text/1) == ["Help"]
  end
end
