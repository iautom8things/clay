defmodule Clay.Plugins.TextTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.Plugins.Text

  # What plugin_run prints for a curve split: the structured result the guide sends the
  # agent to, as plugins/curve_split/main.py writes it.
  test "a curve split's run shows its plug, its seams and the seeds it resolved" do
    seed = %{"at" => [-15.6, -3.6, 34.5], "face" => 812, "area_mm2" => 259.2, "keep" => false}

    run = %{
      "plugin" => "curve_split",
      "version" => "1.0.0",
      "kind" => "split",
      "duration_s" => 3.2,
      "summary" => "Cut a 12 x 13 x 32 mm piece off Boy along a 68 mm seam.",
      "data" => %{
        "fill" => "bulge",
        "seams" => [
          %{"length_mm" => 67.8, "added" => false, "primary" => true},
          %{"length_mm" => 3.9, "added" => true, "primary" => false}
        ],
        "plug" => %{"on" => "piece", "stop" => 3, "area_pct" => 18.4, "height" => 2.9},
        "checks" => [],
        "seeds" => [seed]
      }
    }

    lines = run |> Text.run() |> String.split("\n")

    assert ~s(plug: {"area_pct":18.4,"height":2.9,"on":"piece","stop":3}) in lines
    assert "seams: 2, 1 added" in lines
    assert "seeds: #{Jason.encode!([seed])}" in lines
  end
end
