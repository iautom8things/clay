defmodule ClayWeb.DesignLiveTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :ui

  import Phoenix.LiveViewTest

  @tag spec: [
         "clay.studio_shell.destinations",
         "clay.drafting_pictures.bounded_page",
         "clay.drafting_areas.tells_drafts_apart",
         "clay.drafting_views.switcher",
         "clay.studio_shell.palette"
       ]
  test "/design renders every section of the catalog", %{conn: conn} do
    assert conn |> get(~p"/design") |> html_response(200)
    {:ok, view, _html} = live(conn, ~p"/design")

    for id <- ~w(foundations actions navigation content inputs feedback canvas shell chat panels) do
      assert has_element?(view, "section##{id}")
    end

    assert has_element?(view, "#design-theme input[value=dark]")
    assert has_element?(view, "#demo-sheet[data-show=false]")

    for title <- ["Clay didn't start on this", "Review requested", "Cleared after review"] do
      assert has_element?(view, "section#chat .kc-screening", title)
    end

    for n <- 1..3,
        do:
          assert(
            has_element?(view, "section#navigation #demo-steps-#{n}-#{n}[aria-current=step]")
          )

    assert has_element?(view, "#demo-steps-narrow-2[aria-current=step]")

    assert has_element?(view, "section#inputs #demo-slider-height-reset")
    assert has_element?(view, "#demo-slider-height [data-track][style*='--k-range-blocked']")
    assert has_element?(view, "#demo-slider-area output", "9.6%")

    assert has_element?(
             view,
             "#demo-slider-area .k-slider-blocked[data-on]",
             "Walls under 1.2 mm"
           )

    assert has_element?(view, "section#foundations svg.k-glyph[aria-hidden]")
    assert has_element?(view, "section#foundations", "k-bucket")

    assert has_element?(view, "section#panels #design-filament #design-filament-tab-filament")
    assert has_element?(view, "#design-filament-swatch-pla-f7e6de[aria-pressed=true]")

    assert has_element?(
             view,
             "section#panels #design-filament-custom #design-filament-custom-use"
           )

    assert has_element?(view, "#pad-strip-activity-w1 #pad-tile-demo-pad-8")
    assert has_element?(view, "#pad-more-activity-w1", "+3")
    assert has_element?(view, "#pad-row-activity-t1", "7 pictures, 2 notes")
    assert has_element?(view, "#demo-turn-1-tray")
    assert has_element?(view, "#pad-tile-demo-draft-5.kc-turn-chapter", "Hinged lid")
    assert has_element?(view, "#pad-tile-demo-draft-options.kc-turn-chapter", "Sliding lid")
    assert has_element?(view, "#pad-strip-activity-demo-draft-1", "Hinged lid")
    assert has_element?(view, "#pad-strip-activity-demo-draft-1", "Sliding lid")
    assert has_element?(view, "#pad-tile-demo-draft-options", "Drew options")
    assert has_element?(view, "#pad-row-demo-drafts-done", "2 drafts, 8 pictures, 1 note")
    refute has_element?(view, "#turn-demo-drafts-done .k-activity-tray img")
    assert has_element?(view, "#pad-option-demo-partial-options-0", "Thin: wall 1.6")

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(".kc-pad-option[id^=pad-option-demo-partial-options-]")
           |> Enum.count() == 3

    assert has_element?(
             view,
             "#pad-option-demo-partial-options-1 .k-status-text[data-tone=fail]",
             "This option did not render."
           )

    assert has_element?(
             view,
             "#pad-option-demo-partial-options-2 .k-empty",
             "This picture is no longer kept"
           )

    assert has_element?(view, "#design-area-switcher #area-main[aria-pressed=true]")

    assert has_element?(
             view,
             "#design-area-switcher #area-sliding-lid .k-dot[style*='--k-agent']"
           )

    render_hook(view, "studio_resume", %{})
    view |> element("#design-area-switcher #area-sliding-lid") |> render_click()
    assert has_element?(view, "#design-area-switcher #area-sliding-lid[aria-pressed=true]")
    assert has_element?(view, "#area-panel #area-object-catalog-lid", "Sliding lid")
    assert has_element?(view, "#area-panel #area-object-catalog-box", "Context")
    assert has_element?(view, "#area-panel #area-option-design-lid-options")

    assert has_element?(
             view,
             "#area-option-design-lid-options img[alt='Loose fit: clearance 0.4']"
           )

    assert has_element?(
             view,
             "#area-option-design-lid-options img[alt='Close fit: clearance 0.2']"
           )

    assert has_element?(view, "#tune-tab fieldset[disabled]")
    assert has_element?(view, "#tune-tab", "This view is read-only")
    assert has_element?(view, "#tune-tab input[name=width][value='60']")
    refute has_element?(view, "#tune-tab form[phx-change], #tune-tab form[phx-submit]")

    view |> element("#design-area-switcher #area-hook-latch") |> render_click()
    assert has_element?(view, "#area-panel #area-empty", "Nothing here yet")
    refute has_element?(view, "#tune-tab")

    view |> element("#design-area-switcher #area-main") |> render_click()
    assert has_element?(view, "#design-area-main")
    refute has_element?(view, "#area-panel")

    for choice <- ~w(system light dark) do
      assert has_element?(view, "#design-theme-#{choice} input[value=#{choice}]")
    end
  end
end
