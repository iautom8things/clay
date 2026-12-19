defmodule ClayWeb.UI.CardTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a card shows at most two actions" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.card title="Textured" meta="Knurl" variant="on_canvas">
        Body
        <:action><.button>One</.button></:action>
        <:action><.button>Two</.button></:action>
        <:action><.button>Three</.button></:action>
      </.card>
      """)

    assert attr_of(html, "article", "class") =~ "k-card-canvas"
    assert length(find(html, ".k-card-actions button")) == 2
  end

  test "a stat is a number, a unit and a caption" do
    assigns = %{}

    html =
      rendered_to_string(~H|<.stat_group><.stat value="52" unit="g" label="PLA" /></.stat_group>|)

    assert html |> find(".k-stat-n small") |> Enum.map(&LazyHTML.text/1) == ["g"]
    assert html |> find(".k-stat-k") |> Enum.map(&LazyHTML.text/1) == ["PLA"]
  end
end
