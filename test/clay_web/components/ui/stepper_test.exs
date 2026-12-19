defmodule ClayWeb.UI.StepperTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  @steps ["Mark the piece", "Adjust cut surface", "Cut"]

  test "done steps check, the current one is marked, later ones keep their number" do
    assigns = %{steps: @steps}
    html = rendered_to_string(~H|<.stepper id="split-steps" steps={@steps} current={2} />|)

    assert attr_of(html, "ol#split-steps", "aria-label") == "Steps"

    assert html |> find("#split-steps > li") |> Enum.map(&LazyHTML.attribute(&1, "data-state")) ==
             [["done"], ["current"], ["next"]]

    assert attr_of(html, "#split-steps-2", "aria-current") == "step"
    assert attr_of(html, "#split-steps-1", "aria-current") == nil
    assert [_] = find(html, "#split-steps-1 .k-stepbar-dot .hero-check-micro")
    assert text(html, "#split-steps-1 .k-stepbar-label") == "Mark the piece, done"
    assert text(html, "#split-steps-3 .k-stepbar-dot") == "3"
    assert text(html, "#split-steps-3 .k-stepbar-label") == "Cut"
  end

  test "past the last step every step is done" do
    assigns = %{steps: @steps}
    html = rendered_to_string(~H|<.stepper id="s" steps={@steps} current={4} label="Split" />|)

    assert attr_of(html, "ol#s", "aria-label") == "Split"
    assert length(find(html, "li[data-state=done]")) == 3
    assert find(html, "li[aria-current]") == []
  end

  defp text(html, selector) do
    html |> find(selector) |> Enum.map_join(&LazyHTML.text/1) |> String.trim()
  end
end
