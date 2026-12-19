defmodule Clay.BedArrangeTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry
  @moduletag spec: "clay.studio_feedback.hot_path_reads"

  alias Clay.{BedArrange, Scene}
  alias Clay.Scene.Object

  defp prim(id, shape, dims, opts \\ []) do
    source = Map.merge(%{"type" => "primitive", "shape" => shape}, dims)

    Object.from_map(%{
      "id" => id,
      "name" => Keyword.get(opts, :name, String.capitalize(id)),
      "role" => Keyword.get(opts, :role, "part"),
      "visible" => Keyword.get(opts, :visible, true),
      "parent" => Keyword.get(opts, :parent),
      "source" => source,
      "transform" => Keyword.get(opts, :transform, %{}),
      "print" => Keyword.get(opts, :print)
    })
  end

  test "arrange/4 places overlapping, tilted, and pinned printable parts flat and non-overlapping centered on bed" do
    scene = %Scene{
      objects: [
        prim("base", "box", %{"size" => [80, 60, 20]},
          transform: %{"translate" => [50, 40, 15], "rotate" => [15, 0, 0]}
        ),
        prim("lid", "box", %{"size" => [80, 60, 10]},
          parent: "base",
          print: %{"rotate" => [180, 0, 0]}
        ),
        prim("knob", "sphere", %{"d" => 30}, transform: %{"translate" => [50, 40, 0]}),
        # Non-printable context and carve volume must be ignored by Auto-Arrange.
        prim("wall", "box", %{"size" => [300, 10, 200]}, role: "context"),
        prim("hole", "cylinder", %{"d" => 10, "h" => 12}, role: "volume", parent: "base")
      ]
    }

    assert {:ok, result} = BedArrange.arrange(scene, %{}, [256, 256, 250], spacing: 8.0)
    assert result.count == 3
    assert result.overflow == 0
    assert Enum.sort(Map.keys(result.updates)) == ["base", "knob", "lid"]

    # Every placed part sits cleanly inside [-128, 128] x [-128, 128] and non-overlapping with >= 8 mm gap.
    placements = result.placements

    for p <- placements do
      assert p.x0 >= -128.0
      assert p.x1 <= 128.0
      assert p.y0 >= -128.0
      assert p.y1 <= 128.0
    end

    for a <- placements, b <- placements, a.id < b.id do
      sep_x = max(a.x0 - b.x1, b.x0 - a.x1)
      sep_y = max(a.y0 - b.y1, b.y0 - a.y1)
      assert max(sep_x, sep_y) >= 7.9, "parts #{a.id} and #{b.id} overlap or violate spacing"
    end

    # Sphere (centered at z=0 locally, min_z=-15) is lifted to tz=+15 so bottom rests on z=0.
    assert result.updates["knob"]["transform"]["translate"] |> Enum.at(2) == 15.0

    # Upside-down lid (print.rotate=[180,0,0], h=10) is lifted to tz=+10 so top becomes flat at z=0.
    assert result.updates["lid"]["transform"]["translate"] |> Enum.at(2) == 10.0
    assert result.updates["lid"]["parent"] == nil
  end

  test "arrange/4 handles single part and non-overlapping overflow beyond small beds" do
    single = %Scene{objects: [prim("a", "box", %{"size" => [50, 30, 15]})]}
    assert {:ok, res} = BedArrange.arrange(single, %{}, [180, 180, 180])
    assert res.count == 1
    assert res.overflow == 0
    assert res.updates["a"]["transform"]["translate"] == [0.0, 0.0, 0.0]

    many = %Scene{
      objects:
        for i <- 1..5 do
          prim("p#{i}", "box", %{"size" => [90, 90, 20]})
        end
    }

    assert {:ok, packed} = BedArrange.arrange(many, %{}, [180, 180, 180], spacing: 8.0)
    assert packed.count == 5
    assert packed.overflow > 0

    for a <- packed.placements, b <- packed.placements, a.id < b.id do
      sep_x = max(a.x0 - b.x1, b.x0 - a.x1)
      sep_y = max(a.y0 - b.y1, b.y0 - a.y1)
      assert max(sep_x, sep_y) >= 7.9
    end
  end

  test "fit_to_bed/5 pulls an off-edge part onto the bed and scales an oversized primitive to fit" do
    off_edge = %Scene{
      objects: [
        prim("clip", "box", %{"size" => [40, 40, 20]}, transform: %{"translate" => [110, 0, 0]})
      ]
    }

    assert {:updates, updates, ["Clip"], false} =
             BedArrange.fit_to_bed(off_edge, %{}, %{}, [180, 180, 180], "clip")

    [tx, ty, tz] = updates["clip"]["transform"]["translate"]
    assert tx <= 70.0 and tx >= -70.0
    assert ty == 0.0
    assert tz == 0.0

    oversized = %Scene{
      objects: [prim("tray", "box", %{"size" => [220, 160, 40]})]
    }

    assert {:updates, scale_updates, ["Tray"], true} =
             BedArrange.fit_to_bed(oversized, %{}, %{}, [180, 180, 180], "tray")

    [nw, nd, nh] = scale_updates["tray"]["source"]["size"]
    assert nw <= 176.5
    assert nd < 160.0
    assert nh < 40.0
    assert scale_updates["tray"]["transform"]["translate"] == [0.0, 0.0, 0.0]
  end
end
