defmodule Clay.CurveSplitTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.CurveSplit
  alias Clay.Plugins.Schema

  import Clay.CurveSplitFixtures

  @sha String.duplicate("a", 64)
  @manifest "plugins/curve_split/manifest.json" |> File.read!() |> Jason.decode!()

  describe "new/2 and the marks" do
    test "starts on step 1 with the manifest's defaults and nothing marked" do
      s = new()
      assert %{step: :mark, method: :tap, sign: :take, seeds: [], curve: [], busy: nil} = s
      props = @manifest["params"]["properties"]
      assert s.params == Map.new(s.params, fn {k, _} -> {k, props[k]["default"]} end)
      refute CurveSplit.ready?(s)
    end

    test "a tap that takes the piece makes it ready; keep taps alone don't" do
      assert CurveSplit.ready?(marked())

      {:ok, keep} =
        CurveSplit.put_mark(new(), %{"object" => "boy", "seeds" => [seed([0, 0, 1], true)]})

      refute CurveSplit.ready?(keep)
      refute CurveSplit.ready?(%{marked() | busy: :generating})
    end

    test "seeds keep their part rule and drop what doesn't hold" do
      {:ok, s} =
        CurveSplit.put_mark(new(), %{
          "seeds" => [
            %{
              "at" => [1, 2, 3],
              "face" => 7,
              "area_mm2" => 410.5,
              "part_mm2" => 9000,
              "stl_sha256" => @sha,
              "keep" => false
            },
            %{"at" => [4, 5, 6], "face" => -1, "stl_sha256" => "nope", "keep" => true}
          ]
        })

      assert s.seeds == [
               %{
                 "at" => [1, 2, 3],
                 "face" => 7,
                 "area_mm2" => 410.5,
                 "part_mm2" => 9000,
                 "stl_sha256" => @sha,
                 "keep" => false
               },
               %{"at" => [4, 5, 6], "keep" => true}
             ]

      assert {:error, "seeds[0] needs at" <> _} =
               CurveSplit.put_mark(new(), %{"seeds" => [%{"at" => [1, 2]}]})

      assert {:error, "At most 32 taps" <> _} =
               CurveSplit.put_mark(new(), %{"seeds" => List.duplicate(seed([0, 0, 0]), 33)})
    end

    test "a drawn curve is ready once it is closed" do
      loop = [[0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0]]

      {:ok, open} =
        CurveSplit.put_mark(new(), %{"method" => "draw", "curve" => [], "drawing" => 4})

      assert open.mark.drawing == 4
      refute CurveSplit.ready?(open)

      {:ok, closed} =
        CurveSplit.put_mark(open, %{
          "method" => "draw",
          "curve" => [loop],
          "closed" => true,
          "attached" => 2
        })

      assert closed.method == :draw and closed.mark.attached == 2
      assert CurveSplit.ready?(closed)
      assert CurveSplit.marking(closed) == %{"curve" => [loop]}

      assert {:error, "A curve takes at most 128" <> _} =
               CurveSplit.put_mark(new(), %{"curve" => [List.duplicate([0, 0, 0], 129)]})
    end

    test "switching the method forgets the mark summary" do
      s = CurveSplit.put(marked(), "method", "draw")
      assert s.method == :draw and s.mark == nil
      assert CurveSplit.put(s, "method", "draw") == s
    end
  end

  describe "put/3" do
    test "casts the form's fields; unknown fields and junk change nothing" do
      s = new()
      assert CurveSplit.put(s, "sign", "keep").sign == :keep
      assert CurveSplit.put(s, "snap", "false").snap == false
      assert CurveSplit.put(s, "taper", "18").params["taper"] == 18
      assert CurveSplit.put(s, "taper", "99").params["taper"] == 30
      assert CurveSplit.put(s, "height", "3.46").params["height"] == 3.5
      assert CurveSplit.put(s, "height", "1").params["height"] == 2
      assert CurveSplit.put(s, "fill", "planar").params["fill"] == "planar"
      assert CurveSplit.put(s, "taper", "ten") == s
      assert CurveSplit.put(s, "fill", "swirl") == s
      assert CurveSplit.put(s, "nonsense", "1") == s
    end

    test "area is a stop number, which needs the preview's stops" do
      assert CurveSplit.put(new(), "area", "2") == new()
      s = CurveSplit.put(surface(), "area", "2")
      assert s.params["area"] == 8.2
      assert CurveSplit.effective(s).stop == 2
    end

    test "a tolerance at a fit's gap is that fit; any other is exact" do
      s = new()
      assert %{"fit" => "free", "tolerance" => 0} = CurveSplit.put(s, "tolerance", "0.4").params
      # A press fit seats at 0.10, the least a tapered plug does.
      assert %{"fit" => "press", "tolerance" => 0} = CurveSplit.put(s, "tolerance", "0.1").params

      assert %{"fit" => "slip", "tolerance" => 0.27} =
               CurveSplit.put(s, "tolerance", "0.27").params

      assert CurveSplit.fits(s) == [{"Press", 0.1}, {"Slip", 0.2}, {"Free", 0.4}]
    end

    test "the plug goes only on a side with room; reset goes back to auto" do
      planar = surface(result(%{"stops" => Enum.map(result()["stops"], &no_room/1)}))
      assert CurveSplit.put(planar, "plug_on", "rest") == planar

      s = CurveSplit.put(surface(), "plug_on", "rest")
      assert s.params["plug_on"] == "rest"

      s = s |> CurveSplit.put("height", "4") |> CurveSplit.put("taper", "20")
      s = s |> CurveSplit.reset("height") |> CurveSplit.reset("taper")
      assert s.params["height"] == 0 and s.params["taper"] == 10
    end
  end

  describe "the preview" do
    test "an ok preview moves on to step 2; height, area and side don't make it stale" do
      s = surface()
      assert s.step == :surface and s.busy == nil and s.error == nil
      assert CurveSplit.ready?(s)

      s = s |> CurveSplit.put("height", "4") |> CurveSplit.put("area", "1")
      s = CurveSplit.put(s, "plug_on", "rest")
      refute CurveSplit.stale?(s)

      assert CurveSplit.stale?(CurveSplit.put(s, "taper", "15"))
      assert CurveSplit.stale?(CurveSplit.put(s, "tolerance", "0.3"))
      refute CurveSplit.ready?(CurveSplit.put(s, "taper", "15"))
    end

    test "preview_params asks for the marking and what the stops depend on" do
      assert CurveSplit.preview_params(marked()) == %{
               "seeds" => [seed([14.2, -3.0, 40.5])],
               "taper" => 10,
               "fit" => "slip",
               "tolerance" => 0,
               "fill" => "bulge",
               "plug_on" => "auto"
             }
    end

    test "a refusal stays on step 1 with its text" do
      s = surface(refused())
      assert s.step == :mark and s.error == "This piece can't slide off."
      refute CurveSplit.ready?(%{s | step: :surface})
    end

    test "added seams wait for the person before step 2" do
      s = surface(added_seams())
      assert s.step == :mark and s.confirm and CurveSplit.added(s) == 2
      assert %{step: :surface, confirm: false} = CurveSplit.accept(s)
    end

    test "a preview for marks changed since stays on step 1" do
      s = marked()
      request = CurveSplit.preview_params(s)
      {:ok, s} = CurveSplit.put_mark(s, %{"seeds" => [seed([1, 1, 1])]})

      s = CurveSplit.put_preview(s, %{base: "/x/", result: result(), request: request})
      assert s.step == :mark and s.preview.request == request and CurveSplit.stale?(s)
    end

    test "with no room for a plug anywhere, the fill is planar and says why" do
      s = surface(no_plug())
      refute CurveSplit.bulge?(s)
      assert CurveSplit.effective(s).fill == "planar"
      assert CurveSplit.no_bulge(s) =~ "No room for a plug"
      assert CurveSplit.put(s, "fill", "bulge") == s
      assert CurveSplit.summary(s) == "Glued flat"
      refute Enum.any?(CurveSplit.checks(s), &(&1.code in ~w(walls seat)))
      assert CurveSplit.to_args(s)["params"]["fill"] == "planar"
    end

    test "a marking with no room for a plug doesn't keep the next one from having one" do
      no_plug =
        result(%{
          "stops" => Enum.map(result()["stops"], &no_room/1),
          "auto" => %{"fill" => "planar", "why" => "No room."}
        })

      s = surface(no_plug)
      assert CurveSplit.effective(s).fill == "planar"

      {:ok, s} = CurveSplit.put_mark(%{s | step: :mark}, %{"seeds" => [seed([1, 1, 1])]})

      s =
        CurveSplit.put_preview(s, %{
          base: "/x/",
          result: result(),
          request: CurveSplit.preview_params(s)
        })

      assert s.step == :surface and CurveSplit.effective(s).fill == "bulge"
      assert CurveSplit.to_args(s)["params"]["fill"] == "bulge"
    end
  end

  describe "what the panel shows" do
    test "effective fills in auto: the preview's stop, height, side and the fit's gap" do
      e = CurveSplit.effective(surface())

      assert e == %{
               fill: "bulge",
               plug_on: "piece",
               stop: 3,
               area: 18.4,
               height: 2.9,
               taper: 10,
               tolerance: 0.2,
               wall: 2.5
             }
    end

    test "on the other side, that side's own stop, held to its room" do
      e = surface() |> CurveSplit.put("plug_on", "rest") |> CurveSplit.effective()
      assert %{plug_on: "rest", stop: 4, area: 32.7, height: 2.9} = e
    end

    # plug.py cuts the stop and height the panel shows only if neither is past the room.
    test "a height held to the room rounds down, never past it" do
      [s1, s2, s3, s4 | more] = result()["stops"]
      tight = put_in(s4, ["max_height", "rest"], 4.78)
      auto = Map.put(result()["auto"], "height", 5.0)
      s = surface(result(%{"stops" => [s1, s2, s3, tight | more], "auto" => auto}))

      assert %{plug_on: "rest", stop: 4, height: 4.7} =
               s |> CurveSplit.put("plug_on", "rest") |> CurveSplit.effective()
    end

    test "an area on a stop with no room takes the nearest stop that has, as the cut does" do
      # Stop 5 has no room on the piece: 51% is nearer stop 4 (33%) than stop 3.
      s = CurveSplit.put(surface(), "area", "5")
      assert %{stop: 4, area: 32.7, height: 2.9} = CurveSplit.effective(s)
      assert %{"area" => 32.7, "height" => 2.9} = CurveSplit.to_args(s)["params"]
    end

    test "Start cut waits while a slider is in a range it hatches" do
      s = surface()
      assert CurveSplit.max_plug(s) == 4.9
      assert CurveSplit.ready?(CurveSplit.put(s, "height", "4.9"))
      refute CurveSplit.ready?(CurveSplit.put(s, "height", "5"))

      # A gap under 0.10 mm, generated for: the plug wouldn't seat.
      tight = CurveSplit.put(marked(), "tolerance", "0.07")
      refute CurveSplit.ready?(surface(result(), tight))
      assert CurveSplit.ready?(surface(result(), CurveSplit.put(marked(), "tolerance", "0.12")))

      # A planar cut has no plug to hold.
      assert CurveSplit.ready?(surface(no_plug(), tight))
    end

    test "stops are judged on the plug's side; runs that don't fit are hatched" do
      s = surface()
      assert [true, true, true, true, false, false] == Enum.map(CurveSplit.stops(s), & &1.ok)

      assert [
               %{from: 4.5, to: 5.5, reason: "Too shallow for a 2 mm plug"},
               %{from: 5.5, to: 6, reason: "Walls under 1.2 mm"}
             ] = CurveSplit.blocked_stops(s)

      rest = CurveSplit.put(s, "plug_on", "rest")
      assert [%{from: 5.5, to: 6, reason: "Walls under 1.2 mm"}] = CurveSplit.blocked_stops(rest)
      assert CurveSplit.max_plug(s) == 4.9
    end

    test "summary and the piece in words" do
      s = surface()

      assert CurveSplit.summary(s) ==
               "Plug 2.9 mm on the piece · 18% of the cut · walls 2.5 mm · 0.20 mm gap"

      assert CurveSplit.piece_words(s) == "12 × 13 × 32 mm · 8% of Boy"
      assert CurveSplit.piece_words(new()) == nil

      # Under 10 mm a tenth shows, as on the viewer's chip.
      thin = put_in(s.mark.piece.size, [9.5, 12.6, 32.1])
      assert CurveSplit.piece_words(thin) == "9.5 × 13 × 32 mm · 8% of Boy"

      # The viewer's numbers: a size or share no part has is left out, not formatted.
      {:ok, odd} =
        CurveSplit.put_mark(s, %{
          "piece" => %{"count" => 3, "size" => [-1.0e300, 1, 1], "share" => 1.0e300}
        })

      assert odd.mark.piece == %{count: 3, size: nil, share: nil}
      assert CurveSplit.piece_words(odd) == nil

      assert [%{code: "slides_off", ok: true}, %{code: "fits", ok: false}] = CurveSplit.checks(s)
    end

    test "clearing a refused marking removes the preview's piece dimensions" do
      preview = Map.put(refused(), "piece", result()["piece"])
      s = surface(preview)
      assert CurveSplit.piece_words(%{s | mark: nil}) == "12 × 13 × 32 mm · 8% of Boy"

      {:ok, cleared} = CurveSplit.put_mark(s, %{"seeds" => [], "curve" => []})
      assert CurveSplit.stale?(cleared)
      assert CurveSplit.piece_words(cleared) == nil
    end

    test "fit_source names a measured fit's printer and material" do
      s =
        CurveSplit.new(%{id: "boy"},
          fit: Map.put(fit(), "source", "measured"),
          printer: %{"id" => "x1c", "title" => "Bambu Lab X1C"}
        )

      assert CurveSplit.fit_source(s, "petg") == "Measured on X1C, PETG"
      assert CurveSplit.fit_source(new(), "pla") == "Default fits"
    end
  end

  describe "from_params/2 and to_args/1" do
    test "the agent's seeds or curve and params; junk is left out" do
      s =
        CurveSplit.from_params(
          %{
            "seeds" => [%{"at" => [1, 2, 3]}],
            "fill" => "planar",
            "taper" => 15,
            "plug_on" => "sideways",
            "height" => -1
          },
          new()
        )

      assert s.seeds == [seed([1, 2, 3])] and s.method == :tap and s.restore
      assert s.params["fill"] == "planar" and s.params["taper"] == 15
      assert s.params["plug_on"] == "auto" and s.params["height"] == 0
      assert CurveSplit.ready?(s)

      loop = [[0, 0, 0], [1, 0, 0], [1, 1, 0]]
      d = CurveSplit.from_params(%{curve: [loop]}, new())
      assert d.method == :draw and d.curve == [loop] and CurveSplit.ready?(d)

      assert CurveSplit.from_params(%{"taper" => 12}, marked()).seeds == marked().seeds
    end

    test "to_args is the agent's plugin_run, with what the panel shows" do
      assert CurveSplit.to_args(surface()) == %{
               "plugin" => "curve_split",
               "inputs" => %{"object" => "boy"},
               "params" => %{
                 "seeds" => [seed([14.2, -3.0, 40.5])],
                 "fill" => "bulge",
                 "height" => 2.9,
                 "taper" => 10,
                 "area" => 18.4,
                 "fit" => "slip",
                 "tolerance" => 0,
                 "plug_on" => "piece"
               }
             }

      # Before a preview, auto stays auto.
      assert %{"area" => 0, "height" => 0, "plug_on" => "auto"} =
               CurveSplit.to_args(marked())["params"]

      # Whatever the panel holds, the plugin's manifest takes it.
      for s <- [
            surface(),
            marked(),
            surface(no_plug()),
            CurveSplit.put(surface(), "height", "20")
          ],
          do: assert({:ok, _} = Schema.cast(@manifest["params"], CurveSplit.to_args(s)["params"]))
    end

    test "a drawn curve sends only its closed loops, and seeds only to pick the side" do
      loop = [[0, 0, 0], [1, 0, 0], [1, 1, 0]]
      s = %{new() | method: :draw, curve: [loop, [[5, 5, 5]]], seeds: [seed([0, 0, 1])]}
      assert %{"curve" => [^loop], "seeds" => [_]} = CurveSplit.to_args(s)["params"]
    end

    @tag spec: "clay.plugins.split_and_color_parity"
    test "magnet pocket and keyed pentagonal peg fill modes cast cleanly and pass manifest schema" do
      mag =
        surface()
        |> CurveSplit.put("fill", "magnet")
        |> CurveSplit.put("magnet", "magnet_8x3")

      assert CurveSplit.effective(mag).fill == "magnet"
      assert CurveSplit.connector_values(mag).magnet_diameter == 8.0
      assert CurveSplit.connector_values(mag).magnet_depth == 3.0
      assert CurveSplit.summary(mag) =~ "Magnet pockets"
      assert {:ok, _} = Schema.cast(@manifest["params"], CurveSplit.to_args(mag)["params"])

      pent =
        surface()
        |> CurveSplit.put("fill", "pentagon")
        |> CurveSplit.put("peg_size", "7.5")
        |> CurveSplit.put("height", "4.5")
        |> CurveSplit.put("plug_on", "rest")

      assert CurveSplit.effective(pent).fill == "pentagon"
      assert CurveSplit.connector_values(pent).peg_size == 7.5
      assert CurveSplit.summary(pent) =~ "Keyed pentagonal peg"
      assert {:ok, _} = Schema.cast(@manifest["params"], CurveSplit.to_args(pent)["params"])
    end
  end
end
