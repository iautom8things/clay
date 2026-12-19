defmodule Clay.Plugins.SeamValidationTest do
  # shared: application config plugins_dir is global
  use Clay.TestCase, async: false
  @moduletag area: :geometry

  alias Clay.Plugins.{Registry, Schema}
  alias Clay.Scene
  alias Clay.Scene.Object

  setup_all do
    previous = Application.fetch_env!(:clay, :plugins_dir)
    Application.put_env(:clay, :plugins_dir, Path.expand("../../../plugins", __DIR__))

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, previous)
      Registry.reload()
    end)

    catalog = Registry.reload()
    assert %{"extras" => %{"schema" => schema}} = catalog.plugins["print_extras"]
    %{schema: schema}
  end

  test "optional stored plans need no fabricated defaults", %{schema: schema} do
    assert [] = Schema.errors(schema, "extras.schema", defaults: false)
    assert {:ok, entry} = Schema.cast(schema, %{})
    refute Map.has_key?(entry, "seam")
    assert :ok = Scene.validate(scene(nil))
  end

  test "scene admission rejects malformed modes, notes, required fields and face references" do
    valid = %{"position" => "aligned", "note" => "Rear edge away from the plaque."}

    face = %{
      "region" => %{"include" => [%{"side" => "back"}]},
      "faces" => ".clay/plugins/runs/a/out/ball.faces.npz",
      "key" => "seam_enforce",
      "count" => 2,
      "area_mm2" => 10
    }

    assert :ok = Scene.validate(scene(valid))
    assert :ok = Scene.validate(scene(Map.put(valid, "enforce", face)))

    for key <- ~w(region faces key count area_mm2) do
      assert {:error, message} =
               Scene.validate(scene(Map.put(valid, "enforce", Map.delete(face, key))))

      assert message =~ "seam.enforce.#{key} is required"
    end

    for invalid <- [
          %{},
          Map.delete(valid, "position"),
          Map.delete(valid, "note"),
          Map.put(valid, "position", "rear"),
          Map.put(valid, "position", %{}),
          Map.put(valid, "note", %{"untrusted" => "value"}),
          Map.put(valid, "note", "  "),
          Map.put(valid, "enforce", "bad"),
          Map.put(valid, "enforce", %{}),
          Map.put(valid, "enforce", Map.put(face, "count", -1)),
          Map.put(valid, "enforce", Map.put(face, "faces", "/tmp/outside.npz")),
          Map.put(valid, "enforce", Map.put(face, "faces", "../outside.npz")),
          Map.put(valid, "enforce", Map.put(face, "key", "")),
          Map.put(valid, "enforce", Map.put(face, "key", "seam_avoid")),
          Map.put(valid, "enforce", Map.put(face, "area_mm2", -1)),
          Map.put(
            valid,
            "enforce",
            Map.put(face, "region", %{
              "include" => [%{"selection" => %{"id" => "s", "file" => "/tmp/foreign"}}]
            })
          )
        ] do
      assert {:error, message} = Scene.validate(scene(invalid)), inspect(invalid)
      assert message =~ "print.extras.print_extras.seam"
    end
  end

  defp scene(seam) do
    entry = if is_nil(seam), do: %{}, else: %{"seam" => seam}

    %Scene{
      objects: [
        Object.from_map(%{
          "id" => "ball",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "ball.scad"},
          "print" => %{"extras" => %{"print_extras" => entry}}
        })
      ]
    }
  end
end
