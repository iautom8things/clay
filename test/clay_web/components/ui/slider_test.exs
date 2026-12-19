defmodule ClayWeb.UI.SliderTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  test "a labelled range with its value, a start mark and detents" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <.slider
        id="param-size"
        name="size"
        label="Size"
        value={60}
        min={20}
        max={120}
        unit="mm"
        start={70}
        ticks={[45]}
      />
      """)

    assert attr_of(html, "#param-size", "phx-hook") == "ClayWeb.UI.Slider.Slider"
    assert attr_of(html, "label[for=param-size-input]", "class") =~ "k-slider-label"
    assert attr_of(html, "#param-size-input", "name") == "size"
    assert attr_of(html, "#param-size-input", "phx-debounce") == "150"

    assert html |> find("output") |> Enum.map(&LazyHTML.text/1) |> Enum.map(&String.trim/1) == [
             "60 mm"
           ]

    assert attr_of(html, ".k-slider-mark", "style") == "--at: 0.5"
    assert attr_of(html, ".k-slider-tick", "style") == "--at: 0.25"
  end

  test "editable puts an unnamed number field beside it, so the form gets one value" do
    assigns = %{}

    html =
      rendered_to_string(
        ~H|<.slider id="s" name="w" label="Wall" value="1.6" step="0.4" editable />|
      )

    assert attr_of(html, "[data-mirror]", "name") == nil
    assert attr_of(html, "[data-mirror]", "aria-label") == "Wall, exact value"
    assert find(html, "output") == []
  end

  test "without the new attributes there is no reset, readout or blocked line" do
    assigns = %{}
    html = rendered_to_string(~H|<.slider id="s" name="w" label="Wall" value={2} />|)

    assert find(html, "#s-reset") == []
    assert find(html, ".k-slider-blocked") == []
    assert attr_of(html, "#s", "data-display") == nil
    assert attr_of(html, "#s", "data-blocked") == nil
    assert attr_of(html, "[data-track]", "style") == nil
    assert attr_of(html, "#s-input", "aria-valuetext") == nil
  end

  test "reset sends the caller's event with the slider's name" do
    assigns = %{}

    html =
      rendered_to_string(~H|<.slider
  id="taper"
  name="taper"
  label="Taper angle"
  value={10}
  max={30}
  unit="°"
  reset="curve_split_reset"
/>|)

    assert attr_of(html, "#taper-reset", "phx-click") == "curve_split_reset"
    assert attr_of(html, "#taper-reset", "phx-value-name") == "taper"
    assert attr_of(html, "#taper-reset", "aria-label") == "Reset taper angle"
    assert output(html) == "10°"
  end

  test "display replaces the number and names the value for screen readers" do
    assigns = %{}

    html =
      rendered_to_string(
        ~H|<.slider id="area" name="area" label="Area" value={3} min={1} max={6} display="18%" />|
      )

    assert output(html) == "18%"
    assert attr_of(html, "#area", "data-display") != nil
    assert attr_of(html, "#area-input", "aria-valuetext") == "18%"
  end

  test "blocked ranges are hatched on the track; the reason shows while the value is inside" do
    assigns = %{blocked: [%{from: 4.5, to: 6, reason: "Walls under 1.2 mm"}]}

    inside =
      rendered_to_string(
        ~H|<.slider id="a" name="area" label="Area" value={5} min={1} max={6} blocked={@blocked} />|
      )

    assert attr_of(inside, "[data-track]", "style") =~
             ~r/^--k-range-blocked: repeating-linear-gradient\(.+\) calc\(.+\) 0 \/ calc\(.+\) 100% no-repeat$/

    assert Jason.decode!(attr_of(inside, "#a", "data-blocked")) == [
             %{"from" => 4.5, "to" => 6, "reason" => "Walls under 1.2 mm"}
           ]

    assert attr_of(inside, ".k-slider-blocked", "data-on") != nil
    assert reason(inside) == "Walls under 1.2 mm"

    # An edge is an allowed value; the slider's own end is not.
    for {value, on?} <- [{4, false}, {4.5, false}, {6, true}] do
      assigns = %{blocked: assigns.blocked, value: value}

      html =
        rendered_to_string(
          ~H|<.slider id="a" name="area" label="Area" value={@value} min={1} max={6} blocked={@blocked} />|
        )

      assert attr_of(html, ".k-slider-blocked", "data-on") != nil == on?, "value #{value}"
    end
  end

  test "blocked ranges take string keys, and one at the low end covers the minimum" do
    assigns = %{blocked: [%{"from" => 0, "to" => "2", "reason" => "Too short to hold"}]}

    html =
      rendered_to_string(
        ~H|<.slider id="h" name="height" label="Height" value="0" min="0" max="10" blocked={@blocked} />|
      )

    assert reason(html) == "Too short to hold"
    # From the bar's own end: no offset, a width up to the value 2's position.
    assert attr_of(html, "[data-track]", "style") =~
             "calc(0.0000px + 0.0000%) 0 / calc(8.4000px + 20.0000%)"

    # A range off the slider draws nothing, so the track keeps its fill.
    assigns = %{blocked: [%{from: 20, to: 30, reason: "Off the end"}]}

    html =
      rendered_to_string(
        ~H|<.slider id="h" name="height" label="Height" value="3" min="0" max="10" blocked={@blocked} />|
      )

    assert attr_of(html, "[data-track]", "style") == nil
    assert attr_of(html, ".k-slider-blocked", "data-on") == nil
  end

  defp output(html),
    do: html |> find("output") |> Enum.map_join(&LazyHTML.text/1) |> String.trim()

  defp reason(html),
    do: html |> find(".k-slider-blocked [data-reason]") |> Enum.map_join(&LazyHTML.text/1)
end
