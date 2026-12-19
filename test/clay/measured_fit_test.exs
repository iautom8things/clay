defmodule Clay.MeasuredFitTest do
  # The measured fit (docs/PLUGINS.md 4.11) reaches hardware holes, clay_fit
  # and the press check; unmeasured, all three stay as they were. These tests
  # change the settings file, so they get their own and run alone.
  # shared: application config settings_file is global
  use Clay.TestCase, async: false
  @moduletag area: :geometry

  alias Clay.{Assembly, Project, Settings}
  alias Clay.Assembly.Stl
  alias Clay.Hardware.Holes
  alias Clay.Mechanics.Spec
  alias Clay.Scene

  setup do
    previous = Application.get_env(:clay, :settings_file)
    id = System.unique_integer([:positive])
    file = Path.join(System.tmp_dir!(), "clay-fit-test-#{id}.json")
    dir = Path.join(System.tmp_dir!(), "clay-fit-test-#{System.pid()}-#{id}")
    File.mkdir_p!(Path.join(dir, ".clay"))
    Application.put_env(:clay, :settings_file, file)

    on_exit(fn ->
      Clay.History.settle()
      Application.put_env(:clay, :settings_file, previous)
      File.rm(file)
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  test "a measured hole delta grows every carved diameter of parts in that material" do
    scene =
      Scene.from_map(%{
        "objects" => [
          part("base"),
          part("lid", %{"print" => %{"material" => "petg"}}),
          %{
            "id" => "bolt",
            "role" => "hardware",
            "source" => %{"type" => "hardware", "item" => "m3_shcs", "length" => 16},
            "parent" => "base",
            "holes" => %{"base" => "counterbore", "lid" => "clearance"},
            "tolerance" => 0.1
          }
        ]
      })

    unmeasured = Holes.hole_rows(scene, %{}, "base")
    assert [["base", "bolt", _, [["cyl", 3.6, _, 0, nil], ["cyl", 6.6, 0, 50, nil]]]] = unmeasured

    {:ok, _} = Settings.put_fit("x1c", "pla", %{"hole" => 0.15})

    assert [["base", "bolt", _, [["cyl", 3.75, _, 0, nil], ["cyl", 6.75, 0, 50, nil]]]] =
             Holes.hole_rows(scene, %{}, "base")

    # The lid prints in PETG, which has no measured fit.
    assert [["lid", "bolt", _, [["cyl", 3.6, _, 50, nil]]]] = Holes.hole_rows(scene, %{}, "lid")

    {:ok, _} = Settings.put_fit("x1c", "pla", %{"hole" => 0.0})
    assert Holes.hole_rows(scene, %{}, "base") == unmeasured
  end

  @tag :openscad
  test "clay_fit returns the defaults, then the measured fit after the next render", %{dir: dir} do
    # 100 times the slip gap tall, so the height reads the fit.
    File.write!(Path.join(dir, "part.scad"), """
    include <.clay/clay.scad>
    cube([10, 10, clay_fit("slip") * 100]);
    """)

    File.write!(
      Path.join(dir, ".clay/scene.json"),
      Jason.encode!(%{"version" => 1, "objects" => [part("peg", %{}, "part.scad")]})
    )

    project = %Project{slug: "zt_fit_test", dir: dir, title: "test", main: "part.scad"}
    height = fn -> Stl.stats(Assembly.stl_path(project, "peg")).bbox.size |> Enum.at(2) end

    assert {:ok, _} = Assembly.render(project, views: false)
    assert_in_delta height.(), 20.0, 1.0e-6

    {:ok, _} = Settings.put_fit("x1c", "pla", %{"slip" => 0.15})
    assert {:ok, _} = Assembly.render(project, views: false)
    assert_in_delta height.(), 15.0, 1.0e-6

    assert File.read!(Path.join(dir, ".clay/clay.scad")) =~
             ~s(["peg", [0.05, 0.15, 0.4, 0, 0.15]])
  end

  test "a press joint's play limit follows a measured press fit", %{dir: dir} do
    project = %Project{slug: "zt_fit_test", dir: dir, title: "test", main: "part.scad"}

    scene =
      Scene.from_map(%{
        "objects" => [part("a"), part("b")],
        "joints" => [
          %{"id" => "fix", "type" => "press", "a" => "a", "b" => "b", "purpose" => "Pressed in."}
        ]
      })

    for id <- ~w(a b), do: File.write!(Assembly.stl_path(project, id) |> tap(&mkdir/1), "")
    press = fn -> Spec.build(project, scene, %{}, [], %{})["joints"] |> hd() end

    refute Map.has_key?(press.(), "press_play_mm")
    before = Spec.input_hash(project, scene, %{}, [])

    {:ok, _} = Settings.put_fit("x1c", "pla", %{"press" => 0.1})
    assert press.()["press_play_mm"] == 0.15
    refute Spec.input_hash(project, scene, %{}, []) == before
  end

  defp mkdir(path), do: File.mkdir_p!(Path.dirname(path))

  defp part(id, attrs \\ %{}, file \\ "plate.scad") do
    Map.merge(
      %{"id" => id, "role" => "part", "source" => %{"type" => "scad", "file" => file}},
      attrs
    )
  end
end
