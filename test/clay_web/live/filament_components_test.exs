defmodule ClayWeb.FilamentComponentsTest do
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  import ClayWeb.FilamentComponents

  @beige %{"color" => "#F7E6DE", "material" => "pla"}
  @used [
    %{"color" => "#f7e6de", "material" => "pla", "name" => "PLA Basic Beige"},
    %{"color" => "#f7e6de", "material" => "pla", "name" => "PLA Basic Beige"},
    %{"color" => "#2c3a5a", "material" => "pla", "name" => "Navy trim"}
  ]

  defp page(opts) do
    assigns =
      Map.merge(
        %{current: @beige, tab: "filament", query: "", used: @used, suggested: nil},
        Map.new(opts)
      )

    rendered_to_string(~H"""
    <.filament_page
      id="fp"
      current={@current}
      material="pla"
      tab={@tab}
      query={@query}
      used={@used}
      suggested={@suggested}
      back="color_page"
      pick="color_pick"
      tab_event="color_tab"
      search="color_search"
      hex="color_hex"
    />
    """)
  end

  test "the top shows the current colour, its catalog name and the nearest filaments" do
    html = page([])

    assert attr_of(html, "#fp-back", "phx-click") == "color_page"
    assert attr_of(html, "#fp-face", "style") == "--swatch: #f7e6de"
    assert attr_of(html, "#fp-hex", "value") == "#F7E6DE"
    assert attr_of(html, "#fp-hex", "name") == "hex"
    assert attr_of(html, "#fp-hex-form", "phx-change") == "color_hex"
    assert attr_of(html, "#fp-hex-form", "phx-submit") == "color_hex"
    assert text(html, "#fp-name") == "PLA Basic Beige"

    suggested = find(html, "[id^=fp-suggested-]")
    assert length(suggested) == 3
    assert attr_of(html, "#fp-suggested-pla-f7e6de", "aria-pressed") == "true"
    assert attr_of(html, "#fp-suggested-pla-f7e6de", "phx-click") == "color_pick"
    assert attr_of(html, "#fp-suggested-pla-f7e6de", "phx-value-name") == "PLA Basic Beige"
  end

  test "a colour the catalog doesn't have keeps the caller's name, else is a custom color" do
    named = page(current: %{"color" => "#123456", "material" => "pla", "name" => "Navy trim"})
    assert text(named, "#fp-name") == "Navy trim"

    assert text(page(current: %{"color" => "#123456", "material" => "pla"}), "#fp-name") ==
             "Custom color"
  end

  test "the tabs send the caller's event; Filament shows search, used colours and every line" do
    html = page([])

    assert attr_of(html, "#fp-tab-filament", "aria-selected") == "true"

    assert ["push", %{"event" => "color_tab"}] =
             attr_of(html, "#fp-tab-custom", "phx-click") |> Jason.decode!() |> List.last()

    assert attr_of(html, "#fp-tab-custom", "phx-value-tab") == "custom"
    assert attr_of(html, "#fp-search-form", "phx-change") == "color_search"
    assert attr_of(html, "#fp-search", "name") == "q"
    assert find(html, "#fp-custom") == []

    # Used once each, with the catalog's name or the one it came with.
    assert html |> find("[id^=fp-used-]") |> length() == 2
    assert attr_of(html, "#fp-used-pla-2c3a5a", "aria-label") == "Navy trim"

    lines = html |> find("#fp-filament section h3") |> Enum.map(&LazyHTML.text/1)
    assert lines == ["Used in this project", "PLA Basic", "PLA Matte", "PETG HF", "ABS"]

    swatches = find(html, "[id^=fp-swatch-]")
    assert length(swatches) == length(Clay.Filaments.all())

    beige = "#fp-swatch-pla-f7e6de"
    assert attr_of(html, beige, "aria-pressed") == "true"
    assert attr_of(html, beige, "aria-label") == "PLA Basic Beige"
    assert attr_of(html, beige, "title") == "Beige"
    assert attr_of(html, beige, "phx-click") == "color_pick"
    assert attr_of(html, beige, "phx-value-color") == "#f7e6de"
    assert attr_of(html, beige, "phx-value-material") == "pla"
    assert attr_of(html, "#fp-swatch-pla_matte-ffffff", "aria-pressed") == "false"

    # The picked swatch's name sits beside its line's title.
    assert html |> find("#fp-filament section") |> Enum.at(1) |> LazyHTML.text() =~ "Beige"
  end

  test "the search keeps colours whose line, name or hex has every word" do
    html = page(query: "matte blue")

    assert html |> find("#fp-filament section h3") |> Enum.map(&LazyHTML.text/1) == ["PLA Matte"]

    for swatch <- find(html, "[id^=fp-swatch-]") do
      [label] = LazyHTML.attribute(swatch, "aria-label")
      assert label =~ "PLA Matte" and label =~ "Blue"
    end

    assert find(page(query: "#2c3a"), "[id^=fp-used-]") |> length() == 1
    assert find(page(query: "#2c3a"), "[id^=fp-swatch-]") == []
  end

  test "nothing found says so" do
    html = page(query: "plaid")

    assert find(html, "[id^=fp-swatch-]") == []
    assert text(html, "#fp-empty") == "No filaments match “plaid”"
  end

  test "Custom has the colour well and Use this color in the part's own material" do
    html = page(tab: "custom", current: %{"color" => "#2C3A5A", "material" => "pla"})

    assert find(html, "#fp-filament") == []
    assert attr_of(html, "#fp-custom", "role") == "tabpanel"
    assert attr_of(html, "#fp-custom-form", "phx-change") == "color_hex"
    assert attr_of(html, "#fp-well input[type=color]", "name") == "hex"
    assert attr_of(html, "#fp-well input[type=color]", "value") == "#2c3a5a"
    assert text(html, "#fp-custom .k-row:nth-child(2) .k-row-trail") == "PLA Basic"

    assert attr_of(html, "#fp-use", "phx-click") == "color_pick"
    assert attr_of(html, "#fp-use", "phx-value-color") == "#2c3a5a"
    assert attr_of(html, "#fp-use", "phx-value-material") == "pla"
    assert attr_of(html, "#fp-use", "phx-value-name") == "Custom color"
    assert html |> find("[id^=fp-used-]") |> length() == 2
  end

  test "suggested filaments can come from the caller" do
    html = page(suggested: [%{"color" => "#ff6a13", "material" => "abs", "name" => "Orange"}])

    assert [chip] = find(html, "[id^=fp-suggested-]")
    assert LazyHTML.attribute(chip, "id") == ["fp-suggested-abs-ff6a13"]
    assert LazyHTML.attribute(chip, "phx-value-name") == ["ABS Orange"]
  end

  defp text(html, selector),
    do: html |> find(selector) |> Enum.map_join(&LazyHTML.text/1) |> String.trim()
end
