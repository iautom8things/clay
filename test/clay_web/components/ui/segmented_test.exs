defmodule ClayWeb.UI.SegmentedTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  @tag spec: "clay.ui_feedback.selection_before_push"
  test "as tabs, each option is a tab that sends the caller's event with its value" do
    html =
      render_component(&ClayWeb.UI.Segmented.segmented/1,
        tabs: true,
        label: "Sections",
        value: "objects",
        event: "tab",
        param: "tab",
        options: [
          %{value: "chat", label: "Chat", id: "tab-chat"},
          %{value: "objects", label: "Objects", id: "tab-objects", count: 9}
        ]
      )

    assert attr_of(html, ".k-seg", "role") == "tablist"
    assert attr_of(html, ".k-seg", "style") =~ "--n: 2"
    assert attr_of(html, "#tab-chat", "aria-selected") == "false"
    assert attr_of(html, "#tab-objects", "aria-selected") == "true"

    assert [
             [
               "dispatch",
               %{
                 "event" => "k:select",
                 "detail" => %{"attr" => "aria-selected", "confirm" => true}
               }
             ],
             ["push", %{"event" => "tab"}]
           ] = attr_of(html, "#tab-objects", "phx-click") |> Jason.decode!()

    assert attr_of(html, "#tab-objects", "phx-value-tab") == "objects"
    assert html |> find("#tab-objects .k-seg-count") |> Enum.map(&LazyHTML.text/1) == ["9"]
  end

  test "with a name it is a radio group for a form" do
    assigns = %{}

    html =
      rendered_to_string(
        ~H|<.segmented name="axis" label="Axis" value="y" options={[{"x", "X"}, {"y", "Y"}]} />|
      )

    assert attr_of(html, ".k-seg", "role") == "radiogroup"
    assert [_, _] = find(html, "input[type=radio][name=axis]")
    assert attr_of(html, "input[checked]", "value") == "y"
  end
end
