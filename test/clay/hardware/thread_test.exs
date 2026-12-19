defmodule Clay.Hardware.ThreadTest do
  # The `thread` hole feature (docs/ASSEMBLY.md 2.3): a modelled ISO thread
  # that clay_holes cuts with BOSL2 at the measured $slop. These tests change
  # the settings file and OPENSCADPATH, so they run alone.
  # shared: application config settings_file is global
  use Clay.TestCase, async: false
  @moduletag area: :geometry

  alias Clay.{Assembly, Project, ScadLib, Settings}
  alias Clay.Assembly.Stl
  alias Clay.Hardware.Holes
  alias Clay.Scene

  @bosl2 Path.expand("../../../plugins/bosl2/lib", __DIR__)

  setup do
    previous = Application.get_env(:clay, :settings_file)
    path = System.get_env("OPENSCADPATH")
    id = System.unique_integer([:positive])
    file = Path.join(System.tmp_dir!(), "clay-thread-test-#{id}.json")
    dir = Path.join(System.tmp_dir!(), "clay-thread-test-#{System.pid()}-#{id}")
    File.mkdir_p!(Path.join(dir, ".clay"))
    Application.put_env(:clay, :settings_file, file)
    System.put_env("OPENSCADPATH", Enum.join(Enum.reject([path, @bosl2], &is_nil/1), ":"))

    on_exit(fn ->
      Clay.History.settle()
      Application.put_env(:clay, :settings_file, previous)
      if path, do: System.put_env("OPENSCADPATH", path), else: System.delete_env("OPENSCADPATH")
      File.rm(file)
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  test "an M8 thread runs from past the tip to the bearing face, then a plain bore" do
    assert Holes.shapes(%{"item" => "m8_shcs", "length" => 25}, "thread") == [
             ["thread", 8.0, 1.25, -26.0, 0, nil, 0.15],
             ["cyl", 8.6, 0, 50, nil]
           ]
  end

  test "the measured slop reaches the thread rows" do
    scene = Scene.from_map(%{"objects" => [part("knob"), bolt()]})
    assert [["knob", "bolt", _, [["thread", 8.0, 1.25, _, 0, nil, 0.15] | _]]] = rows(scene)

    {:ok, _} = Settings.put_fit("x1c", "pla", %{"slop" => 0.1})
    assert [["knob", "bolt", _, [["thread", 8.0, 1.25, _, 0, nil, 0.1] | _]]] = rows(scene)
  end

  test "clay.scad includes BOSL2 only while the scene has a thread hole", %{dir: dir} do
    project = project(dir)

    scene = fn holes ->
      write_scene(dir, [part("knob"), bolt(%{"holes" => %{"knob" => holes}})])
    end

    included? = fn -> File.read!(ScadLib.path(project)) =~ "include <BOSL2/threading.scad>" end

    scene.("clearance")
    :ok = ScadLib.ensure(project)
    refute included?.()

    # Before any part renders, so the first render of the thread has BOSL2.
    scene.("thread")
    :ok = ScadLib.ensure(project)
    assert included?.()

    scene.("tap")
    :ok = ScadLib.ensure(project)
    refute included?.()
  end

  @tag :openscad
  test "a knob renders with a printed M8 thread through it", %{dir: dir} do
    File.write!(Path.join(dir, "knob.scad"), """
    include <.clay/clay.scad>
    difference() { cylinder(h = 20, d = 30, $fn = 96); clay_holes(); }
    """)

    # The bolt's bearing face on the knob's top: 20 mm of thread down through it.
    write_scene(dir, [
      part("knob"),
      bolt(%{"transform" => %{"translate" => [0, 0, 20], "rotate" => [0, 0, 0]}})
    ])

    project = project(dir)
    assert {:ok, _} = Assembly.render(project, views: false)

    stats = Stl.stats(Assembly.stl_path(project, "knob"))
    # Between a smooth bore at the mask's minor diameter (7.25 mm leaves
    # 13,311 mm³) and one at its major (8.6 mm leaves 12,975 mm³): the flanks.
    assert stats.volume_mm3 > 12_975 and stats.volume_mm3 < 13_311
    assert stats.triangles > 2_000
  end

  defp rows(scene), do: Holes.hole_rows(scene, %{}, "knob")

  defp project(dir),
    do: %Project{slug: "zt_thread_test", dir: dir, title: "test", main: "knob.scad"}

  defp write_scene(dir, objects),
    do:
      File.write!(
        Path.join(dir, ".clay/scene.json"),
        Jason.encode!(%{"version" => 1, "objects" => objects})
      )

  defp part(id),
    do: %{"id" => id, "role" => "part", "source" => %{"type" => "scad", "file" => "#{id}.scad"}}

  defp bolt(attrs \\ %{}) do
    Map.merge(
      %{
        "id" => "bolt",
        "role" => "hardware",
        "source" => %{"type" => "hardware", "item" => "m8_shcs", "length" => 25},
        "parent" => "knob",
        "holes" => %{"knob" => "thread"}
      },
      attrs
    )
  end
end
