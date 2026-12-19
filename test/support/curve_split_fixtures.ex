defmodule Clay.CurveSplitFixtures do
  @moduledoc """
  Curve split panel states (`Clay.CurveSplit`) for the model's and the
  panel's tests: Generating's results as `clay-py curve-split` returns them
  (docs/PLUGINS.md 8.1), and the boy's arm marked, generated and on step 2.
  """

  alias Clay.CurveSplit

  @fit %{"press" => 0.05, "slip" => 0.2, "free" => 0.4, "source" => "default"}

  def fit, do: @fit

  # Stop 6 has no room on either side, stop 5 only on the rest, and auto put a 2.9 mm plug
  # on the piece.
  def result(overrides \\ %{}) do
    piece = [6.2, 5.8, 4.9, 3.5, 0.0, 0.0]
    rest = [9.8, 8.0, 7.1, 6.0, 4.0, 0.0]
    pcts = [2.0, 8.2, 18.4, 32.7, 51.0, 73.5]
    ts = [4.1, 3.4, 2.7, 2.0, 1.3, 0.6]

    stops =
      for k <- 1..6 do
        ok = Enum.at(rest, k - 1) >= 2.0

        %{
          "stop" => k,
          "area_pct" => Enum.at(pcts, k - 1),
          "t" => Enum.at(ts, k - 1),
          "max_height" => %{"piece" => Enum.at(piece, k - 1), "rest" => Enum.at(rest, k - 1)},
          "ok" => ok,
          "why" => if(ok, do: "", else: "Walls under 1.2 mm")
        }
      end

    Map.merge(
      %{
        "ok" => true,
        "key" => "3f9a000000000000",
        "sha256" => String.duplicate("b", 64),
        "piece" => %{
          "file" => "piece.bin",
          "count" => 1100,
          "size" => [12.0, 12.6, 32.1],
          "share" => 0.077
        },
        "seams" => [%{"length_mm" => 67.8, "added" => false, "primary" => true, "points" => []}],
        "stops" => stops,
        "auto" => %{
          "fill" => "bulge",
          "stop" => 3,
          "area_pct" => 18.4,
          "height" => 2.9,
          "taper" => 10,
          "tolerance" => 0.2,
          "plug_on" => "piece",
          "why" => ""
        },
        "checks" => [
          %{"code" => "slides_off", "ok" => true, "text" => "Slides off straight"},
          %{"code" => "fits", "ok" => false, "text" => "A piece is too big for the X1C"}
        ]
      },
      overrides
    )
  end

  @doc "No room for a plug at any stop: the cut is planar."
  def no_plug do
    result(%{
      "stops" => Enum.map(result()["stops"], &no_room/1),
      "checks" => [
        %{"code" => "slides_off", "ok" => true, "text" => "Slides off straight"},
        %{"code" => "walls", "ok" => false, "text" => "No room for a plug"},
        %{"code" => "seat", "ok" => true, "text" => "0.20 mm gap round the plug"}
      ],
      "auto" => %{
        "fill" => "planar",
        "stop" => 0,
        "height" => 0.0,
        "plug_on" => "piece",
        "why" => "No room for a plug: the cut is 4.3 mm across and a plug needs 5.5."
      }
    })
  end

  def no_room(stop),
    do: %{stop | "max_height" => %{"piece" => 0.0, "rest" => 0.0}, "ok" => false}

  @doc "A refusal: the piece can't come off."
  def refused do
    %{
      "ok" => false,
      "sha256" => String.duplicate("b", 64),
      "refusal" => %{"code" => "hooked", "text" => "This piece can't slide off.", "where" => []}
    }
  end

  @doc "Generating added two seams where the piece still touched the rest."
  def added_seams do
    result(%{
      "seams" => [
        %{"length_mm" => 60.0, "added" => false, "drawn" => true},
        %{"length_mm" => 3.9, "added" => true},
        %{"length_mm" => 7.2, "added" => true}
      ]
    })
  end

  def new, do: CurveSplit.new(%{id: "boy", name: "Boy"}, fit: @fit)

  def seed(at, keep \\ false), do: %{"at" => at, "keep" => keep}

  def marked(state \\ new()) do
    {:ok, s} =
      CurveSplit.put_mark(state, %{
        "object" => "boy",
        "method" => "tap",
        "seeds" => [seed([14.2, -3.0, 40.5])],
        "piece" => %{"count" => 1100, "size" => [12.0, 12.6, 32.1], "share" => 0.077}
      })

    s
  end

  @doc "Marked (`state`, the arm by default) and Generated with `result`: on step 2 when it found the cut."
  def surface(result \\ result(), state \\ marked()) do
    CurveSplit.put_preview(%{state | busy: :generating}, %{
      base: "/files/p/.clay/out/curve_split/boy/3f9a/",
      result: result,
      request: CurveSplit.preview_params(state)
    })
  end
end
