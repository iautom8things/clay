defmodule Clay.TemplatesTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.{Project, Scene, Templates}
  alias Clay.Assembly.Stl
  alias Clay.Scene.Object

  # Uses priv/templates/cleat_holder.scad and only what docs/TEMPLATES.md
  # promises of it: a `holds` list, the block_w/block_d/block_h sliders, a
  # pocket anchor.
  @moduletag :openscad

  # Other agents run tests concurrently in this checkout, so each test gets its own directory.
  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-templates-test-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)

    # A 40 x 20 x 50 mm tape lifting out, a root that stands on the holder's
    # pocket floor (z = floor_t = 3), which is 50.5 mm out from the wall.
    tape = %{
      "id" => "tape",
      "role" => "fixture",
      "source" => %{"type" => "primitive", "shape" => "box", "size" => [40, 20, 50]},
      "clearance" => 0.5,
      "transform" => %{"translate" => [0, -50.5, 3]},
      "motion" => %{"path" => [%{"translate" => [0, 0, 100]}]}
    }

    File.write!(
      Path.join(dir, ".clay/scene.json"),
      Jason.encode!(%{"version" => 1, "objects" => [tape]})
    )

    %{project: %Project{slug: "zt_templates_test", dir: dir, title: "Wall", main: nil}}
  end

  defp volume(p, id), do: Stl.stats(Path.join(p.dir, ".clay/out/objects/#{id}.stl")).volume_mm3

  @tag spec: "clay.history.restore_and_undo"
  test "makes a part from a template that carves what it holds", %{project: p} do
    parent = self()
    dir = p.dir

    Clay.History.hold(p, "user", fn _save ->
      maker =
        start_supervised!(
          {Task,
           fn ->
             receive do
               :make ->
                 result =
                   Templates.create(p, "cleat_holder", "holder", %{
                     holds: ["tape"],
                     params: %{"block_w" => 100}
                   })

                 send(parent, {:made, result})
             end
           end}
        )

      :erlang.trace(maker, true, [:send])
      send(maker, :make)

      assert_receive {:trace, ^maker, :send,
                      {:"$gen_call", _, {:set_lock, {{Clay.History, ^dir}, ^maker}}}, _},
                     10_000

      :erlang.trace(maker, false, [:send])
      refute File.exists?(Path.join(dir, "holder.scad"))
      refute Scene.get(Scene.load(p), "holder")
    end)

    assert_receive {:made,
                    {:ok,
                     %Object{id: "holder", role: "part", name: "French cleat holder"} = holder}},
                   30_000

    assert holder.source == %{"type" => "scad", "file" => "holder.scad"}
    source = File.read!(Path.join(p.dir, "holder.scad"))
    assert source =~ ~r/^holds = \["tape"\];  \/\/ fixture ids/m
    assert source =~ ~r/^block_w = 100; \/\/ \[/m

    assert {:ok, %Object{name: "Plain"}} =
             Templates.create(p, "cleat_holder", "plain", %{
               "name" => "Plain",
               "params" => %{"block_w" => 100}
             })

    # The pocket is the tape plus 0.5 mm, from 2.5 mm up through the 45 mm block's top.
    assert_in_delta volume(p, "plain") - volume(p, "holder"), 41 * 21 * 42.5, 300
    assert ["tape", "holder", "plain"] = Enum.map(Scene.load(p).objects, & &1.id)
  end

  test "refuses what it can't make, and leaves no file behind", %{project: p} do
    File.write!(Path.join(p.dir, "mine.scad"), "cube(1);\n")

    for {template, id, attrs, message} <- [
          {"cleat_holder", "tape", %{}, "tape is already in the scene"},
          {"cleat_holder", "mine", %{}, "mine.scad already exists"},
          {"cleat_holder", "Bad Id", %{}, "id must match [a-z0-9_]+"},
          {"../library/pencil", "x", %{}, "template must match"},
          {"no_such_template", "x", %{}, ~s(no template "no_such_template")},
          {"cleat_holder", "x", %{params: %{"blok_w" => 1}},
           "cleat_holder has no parameter blok_w (parameters: block_w,"},
          {"cleat_holder", "x", %{holds: ["tape", "chisel"]},
           ~s[holds: no object "chisel" (objects: tape)]},
          {"cleat_holder", "x", %{holds: ["x"]}, ~s(holds: no object "x")},
          {"cleat_holder", "x", %{parent: "wall"}, ~s(parent "wall" doesn't exist)}
        ] do
      assert {:error, msg} = Templates.create(p, template, id, attrs)
      assert msg =~ message
    end

    assert File.read!(Path.join(p.dir, "mine.scad")) == "cube(1);\n"
    assert Path.wildcard(Path.join(p.dir, "*.scad")) == [Path.join(p.dir, "mine.scad")]
    assert ["tape"] = Enum.map(Scene.load(p).objects, & &1.id)
  end

  test "a part that doesn't render is reported, and stays to be fixed", %{project: p} do
    # A hook this tall hits the rail above, which the template refuses.
    assert {:error, msg} =
             Templates.create(p, "cleat_holder", "tall", %{
               params: %{"hook_lip" => 25, "gap_above" => 5}
             })

    assert msg =~ "Made tall from cleat_holder, but it doesn't render"
    assert msg =~ "hook_lip is too tall"
    assert File.exists?(Path.join(p.dir, "tall.scad"))
    assert %Object{id: "tall"} = Scene.get(Scene.load(p), "tall")
  end
end
