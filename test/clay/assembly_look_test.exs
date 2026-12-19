defmodule Clay.Assembly.LookTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.Assembly.Look
  alias Clay.Scene
  alias Clay.Scene.{Math, Object}

  # A holder on a wall rail, and a tape measure pinned in it that lifts out.
  defp scene do
    box = fn size -> %{"type" => "primitive", "shape" => "box", "size" => size} end

    %Scene{
      objects: [
        Object.from_map(%{"id" => "rail", "role" => "context", "source" => box.([300, 20, 90])}),
        Object.from_map(%{
          "id" => "holder",
          "role" => "part",
          "source" => box.([60, 50, 40]),
          "parent" => "rail",
          "transform" => %{"translate" => [0, -35, 40]}
        }),
        Object.from_map(%{
          "id" => "tape",
          "role" => "fixture",
          "source" => box.([40, 30, 60]),
          "parent" => "holder",
          "transform" => %{"translate" => [0, 0, 3]},
          "motion" => %{"path" => [%{"translate" => [0, 0, 90]}]}
        })
      ]
    }
  end

  defp rendered do
    for {id, [x, y, z]} <- [rail: [300, 20, 90], holder: [60, 50, 40], tape: [40, 30, 60]],
        into: %{},
        do: {to_string(id), %{bbox: %{min: [-x / 2, -y / 2, 0], max: [x / 2, y / 2, z]}}}
  end

  defp origin(m), do: Math.transform_point(m, [0, 0, 0])

  test "a view frames a hidden object without drawing it, so a pocket can be looked into" do
    rendered = Map.new(rendered(), fn {id, r} -> {id, Map.put(r, :stl, "#{id}.stl")} end)
    opts = [hide: ["tape"], views: [%{"preset" => "front", "fit" => ["tape"]}]]

    assert {:ok, spec} = Look.spec(scene(), %{}, rendered, opts)
    assert [%{"fit" => ["tape"]}] = spec["views"]
    tape = Enum.find(spec["objects"], &(&1["id"] == "tape"))
    assert tape["alpha"] == 0.0
    assert Enum.find(spec["objects"], &(&1["id"] == "holder"))["alpha"] == 1.0

    # Not framed by any view, a hidden object stays out altogether.
    assert {:ok, spec} = Look.spec(scene(), %{}, rendered, hide: ["tape"], views: ["front"])
    refute Enum.any?(spec["objects"], &(&1["id"] == "tape"))
  end

  test "explode lifts a fixture out along its removal path and spreads the rest like the viewer" do
    scene = scene()
    seated = Map.new(scene.objects, &{&1.id, Scene.world_matrix(scene, &1.id, %{}, 0)})
    exploded = Look.explode(seated, scene, %{}, rendered(), 0.5)

    [hx, hy, hz] = origin(exploded["holder"])
    [tx, ty, tz] = origin(exploded["tape"])

    # The tape follows its own path (half of the 90 mm lift plus the push) on top of the holder's offset.
    assert_in_delta tx - hx, 0.0, 1.0e-6
    assert_in_delta ty - hy, 0.0, 1.0e-6
    assert tz - hz > 3 + 45

    # The holder moves away from the rail it hangs on, out into the room (-Y).
    [_rx, ry, _rz] = origin(exploded["rail"])
    assert hy - ry < -35 - 20
    assert Look.explode(seated, scene, %{}, rendered(), 0) == seated
  end
end
