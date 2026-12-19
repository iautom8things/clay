defmodule ClayWeb.CurveSplitComponentsTest do
  # The panel's states past step 1's marking, which a LiveView test reaches only with the
  # real CLI: rendered straight from the model.
  use ClayWeb.UICase, async: true
  @moduletag area: :ui

  import Clay.CurveSplitFixtures

  alias Clay.CurveSplit
  alias ClayWeb.CurveSplitComponents

  defp panel(split) do
    render_component(&CurveSplitComponents.panel/1,
      split: split,
      object: %{id: "boy", name: "Boy"},
      material: "pla"
    )
  end

  defp text(html, selector), do: find(html, selector) |> Enum.map_join(&LazyHTML.text/1)

  test "step 2 with a plug: its controls, the summary and the checks; Start cut ready" do
    html = panel(surface())

    assert [_] = find(html, "#curve-split-panel[data-step=surface]")
    assert [_] = find(html, "#curve-split-steps-2[aria-current=step]")

    for id <- ~w(fill height taper area tolerance plug-on checks),
        do: assert([_ | _] = find(html, "#curve-split-#{id}"), id)

    assert text(html, "#curve-split-summary") =~ "Plug 2.9 mm on the piece"
    assert [_] = find(html, "#curve-split-apply:not([disabled])")
  end

  test "a height past the room behind the cut holds Start cut back" do
    html = panel(CurveSplit.put(surface(), "height", "6"))
    assert [_] = find(html, "#curve-split-apply[disabled]")
  end

  test "preview warnings stay visible under folded Checks for either fill" do
    warnings = [
      "Cutting there leaves 5 loose bits: they stay on the piece.",
      "A press fit uses a 0.10 mm gap, the least a tapered plug seats at."
    ]

    checks = Enum.filter(result()["checks"], & &1["ok"])
    state = surface(result(%{"warnings" => warnings, "checks" => checks}))

    for fill <- ~w(bulge planar) do
      html = panel(CurveSplit.put(state, "fill", fill))

      assert [_] = find(html, "#curve-split-checks:not([open])")
      assert [] = find(html, "#curve-split-checks #curve-split-warnings")

      assert Enum.map(find(html, "#curve-split-checks, #curve-split-warnings"), fn node ->
               LazyHTML.attribute(node, "id")
             end) == [["curve-split-checks"], ["curve-split-warnings"]]

      for {warning, index} <- Enum.with_index(warnings),
          do: assert(String.trim(text(html, "#curve-split-warning-#{index}")) == warning)

      assert [_] = find(html, "#curve-split-apply:not([disabled])")
    end
  end

  test "missing or empty preview warnings leave no empty warning block" do
    for preview <- [result(), result(%{"warnings" => []})] do
      html = panel(surface(preview))
      assert [] = find(html, "#curve-split-warnings")
      assert [_] = find(html, "#curve-split-apply:not([disabled])")
    end
  end

  test "warnings do not enable a cut held back by its settings" do
    state =
      surface(
        result(%{"warnings" => ["Cutting there leaves 5 loose bits: they stay on the piece."]})
      )

    html = panel(CurveSplit.put(state, "height", "6"))

    assert [_] = find(html, "#curve-split-warnings")
    assert [_] = find(html, "#curve-split-apply[disabled]")
  end

  test "no room for a plug: planar, says why, and has no plug controls" do
    html = panel(surface(no_plug()))

    assert text(html, "#curve-split-no-bulge") =~ "No room for a plug"
    assert [] = find(html, "#curve-split-plug")
    assert text(html, "#curve-split-summary") =~ "Glued flat"
    assert [_] = find(html, "#curve-split-apply:not([disabled])")
  end

  test "a refusal stays on step 1 with its text, and Continue" do
    html = panel(surface(refused()))

    assert [_] = find(html, "#curve-split-panel[data-step=mark]")
    assert text(html, "#curve-split-error") =~ "This piece can't slide off."
    assert [_] = find(html, "#curve-split-continue")
  end

  test "added seams ask before step 2, with Draw them myself" do
    html = panel(surface(added_seams()))

    assert text(html, "#curve-split-added") =~ "Added 2 cuts"
    assert [_] = find(html, "#curve-split-redraw")
    assert text(html, "#curve-split-summary") =~ "Keep the added cuts?"
  end

  @tag spec: "clay.ui_feedback.pending_controls"
  test "cutting: step 3, the controls locked, Cancel stops the plugin run" do
    html = panel(%{surface() | step: :cut, busy: :cutting})

    assert [_] = find(html, "#curve-split-steps-3[aria-current=step]")
    assert [_] = find(html, "#curve-split-busy")
    assert [_] = find(html, "#curve-split-apply[data-loading][aria-busy=true]")
    assert attr_of(html, "#curve-split-cancel", "phx-click") == "plugin_cancel"
    assert [_] = find(html, "#curve-split-apply[disabled]")
    assert [_] = find(html, "fieldset[disabled]")
  end

  test "step 2 connector picker switches cleanly to Magnet pocket and Keyed pentagonal peg" do
    mag = surface() |> CurveSplit.put("fill", "magnet") |> CurveSplit.put("magnet", "magnet_8x3")
    mag_html = panel(mag)

    assert [_] = find(mag_html, "#curve-split-magnet")
    assert [_] = find(mag_html, "#curve-split-magnet-preset")
    assert [_] = find(mag_html, "#curve-split-magnet-diameter")
    assert [_] = find(mag_html, "#curve-split-magnet-depth")
    assert text(mag_html, "#curve-split-summary") =~ "Magnet pockets"
    assert [_] = find(mag_html, "#curve-split-apply:not([disabled])")

    pent = surface() |> CurveSplit.put("fill", "pentagon") |> CurveSplit.put("peg_size", "8")
    pent_html = panel(pent)

    assert [_] = find(pent_html, "#curve-split-pentagon")
    assert [_] = find(pent_html, "#curve-split-peg-size")
    assert [_] = find(pent_html, "#curve-split-pentagon-height")
    assert [_] = find(pent_html, "#curve-split-pentagon-on")
    assert text(pent_html, "#curve-split-summary") =~ "Keyed pentagonal peg"
    assert [_] = find(pent_html, "#curve-split-apply:not([disabled])")
  end
end
