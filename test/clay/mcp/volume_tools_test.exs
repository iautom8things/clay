defmodule Clay.MCP.VolumeToolsTest do
  # Carves and adds through the agent's tools (docs/SCENES.md, "Volumes"):
  # add_object and update_object take role volume, and scene, the render
  # summary, copies, removal and the refusals speak of them.
  # shared: application config settings_file, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :mcp
  import Clay.PluginFixtures, only: [run_plugin: 2]

  alias Clay.{Assembly, Projects, Scene, Settings}
  alias Clay.MCP.Tools

  # A 20 mm box part with a slider for its height and an anchor on its top.
  @stand """
  include <.clay/clay.scad>
  // Height
  h = 20; // [10:40]
  clay_anchor("top", [0, 0, h]);
  translate([-10, -10, 0]) cube([20, 20, h]);
  """
  @box %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]}

  setup do
    tmp = Path.join(System.tmp_dir!(), "clay_volume_tools_#{System.unique_integer([:positive])}")
    workspace = Application.fetch_env!(:clay, :workspace)
    settings = Application.get_env(:clay, :settings_file)
    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :settings_file, Path.join(tmp, "settings.json"))

    on_exit(fn ->
      Application.put_env(:clay, :workspace, workspace)
      Application.put_env(:clay, :settings_file, settings)
      Clay.History.settle()
      File.rm_rf(tmp)
    end)

    File.mkdir_p!(Path.join(tmp, "zt_volumes/.clay/out"))
    File.write!(Path.join(tmp, "zt_volumes/zt_volumes.scad"), "cube(10);\n")
    # The implicit main part goes, so the Stand is the only part.
    project = Projects.get!("zt_volumes")
    call("remove_object", %{"id" => "main", "render" => false})
    %{project: project}
  end

  defp call(name, args), do: Tools.call(name, args, "zt_volumes")
  defp text(%{content: [%{text: text} | _]}), do: text

  defp ok!(name, args) do
    result = call(name, args)
    refute result.isError, text(result)
    text(result)
  end

  defp refused(name, args) do
    result = call(name, args)
    assert result.isError
    text(result)
  end

  defp stand!(source \\ %{"type" => "scad", "file" => "stand.scad"}, extra \\ %{}) do
    args = %{"id" => "stand", "name" => "Stand", "role" => "part", "source" => source}
    args = if source["type"] == "scad", do: Map.put(args, "code", @stand), else: args
    ok!("add_object", args |> Map.merge(extra) |> Map.put("render", false))
  end

  defp carve(id, shape, extra) do
    Map.merge(
      %{
        "id" => id,
        "name" => "Hole",
        "role" => "volume",
        "parent" => "stand",
        "volume" => %{"kind" => "carve"},
        "source" => Map.put(shape, "type", "primitive"),
        "transform" => %{"translate" => [0, 0, -0.2]}
      },
      extra
    )
  end

  defp d(d, h), do: %{"shape" => "cylinder", "d" => d, "h" => h}

  # A box part a plugin made, as a derive leaves it: its old geometry is the source knob_src.
  defp knob!(project, extra \\ []) do
    {:ok, _} =
      Scene.add_objects(project, [
        %{"id" => "knob_src", "role" => "source", "source" => @box, "parent" => "knob"},
        %{
          "id" => "knob",
          "role" => "part",
          "source" => @box,
          "derived" => %{"from" => "knob_src", "plugin" => "grow", "run" => "r1"}
        }
        | extra
      ])
  end

  defp block(id, size, translate) do
    carve(id, %{"shape" => "box", "size" => size}, %{
      "name" => "Block",
      "volume" => %{"kind" => "add"},
      "transform" => %{"translate" => translate}
    })
  end

  defp sidecar(project, id),
    do: Jason.decode!(File.read!(Path.rootname(Assembly.stl_path(project, id)) <> ".json"))

  describe "carving through the tools" do
    @describetag :openscad
    @describetag timeout: to_timeout(minute: 15)

    test "add_object's exact d 6 h 3.2 carve takes 84.4 mm³ out of a 20 mm box, scene says how to write it into code, and a rewrite keeps it",
         %{project: project} do
      stand!()

      # Sent as a JSON string, as some models send nested objects.
      added =
        ok!("add_object", carve("stand_hole", d(6, 3.2), %{"volume" => ~s({"kind": "carve"})}))

      assert added =~ "Added stand_hole: volume carve on stand, cylinder d 6 h 3.2."

      %{"stats" => %{"volume_mm3" => volume}, "volumes" => %{"stand_hole" => effect}} =
        sidecar(project, "stand")

      # The 38-sided polygon of r 3, 3.0 mm deep in the box from its base.
      assert_in_delta effect["removed_mm3"], 84.4, 0.844
      assert_in_delta volume, 8000 - effect["removed_mm3"], 8
      assert added =~ "volumes: carve stand_hole #{effect["removed_mm3"] |> Float.round(2)} mm³"
      assert added =~ "- stand_hole (carve on stand): 6 x "

      # A measured slip fit with a hole allowance, which a round carve takes on its diameter.
      {:ok, _} =
        Settings.put_fit(project, nil, "pla", %{
          "slip" => 0.15,
          "hole" => 0.1,
          "tried" => ["slip"]
        })

      ok!(
        "add_object",
        carve("stand_top", d(3, 3.2), %{
          "anchor" => "top",
          "volume" => %{"kind" => "carve", "fit" => "slip"},
          "transform" => %{"translate" => [0, 0, -3]}
        })
      )

      # A box carve, clear of the round one.
      box = %{"shape" => "box", "size" => [4, 4, 4]}

      ok!(
        "add_object",
        carve("stand_slot", box, Map.merge(at([7, 7, -0.2]), %{"render" => false}))
      )

      scene = ok!("scene", %{})

      assert scene =~
               ~s|- stand "Stand": part, scad stand.scad; volumes: carves stand_hole, stand_top, stand_slot|

      assert scene =~ "anchors: top translate [0, 0, 20] (holds stand_top)"

      assert scene =~
               ~s(- stand_hole "Hole": volume carve on stand, cylinder d 6 h 3.2, exact size)

      assert scene =~ "in stand's frame: translate [0, 0, -0.2]; removes 84."

      assert scene =~
               "as code: multmatrix([[1,0,0,0],[0,1,0,0],[0,0,1,-0.2],[0,0,0,1]]) cylinder(d = 6, h = 3.2, $fa = 3, $fs = 0.5);"

      assert scene =~
               ~s|- stand_top "Hole": volume carve on stand, cylinder d 3 h 3.2, slip fit (+0.15 mm a side and 0.1 mm on the diameter, measured)|

      assert scene =~ "in stand's frame: translate [0, 0, 17]; removes"

      assert scene =~
               ~s|as code, at anchor top: <where stand.scad places clay_anchor "top"> multmatrix([[1,0,0,0],[0,1,0,0],[0,0,1,-3],[0,0,0,1]]) translate([0, 0, -0.15]) cylinder(d = 3.4, h = 3.5, $fa = 3, $fs = 0.5);|

      # A box takes no $fa or $fs.
      assert scene =~
               "as code: multmatrix([[1,0,0,7],[0,1,0,7],[0,0,1,-0.2],[0,0,0,1]]) translate([-2.0, -2.0, 0]) cube([4, 4, 4]);"

      assert scene =~ "A volume (role volume) is not a negative"

      rewrite = String.replace(@stand, "// Height", "// The stand's height")

      ok!("update_object", %{"id" => "stand", "code" => rewrite})

      assert File.read!(Path.join(project.dir, "stand.scad")) == rewrite
      assert Scene.get(Scene.load(project), "stand_hole")
      %{"volumes" => %{"stand_hole" => kept}} = sidecar(project, "stand")
      assert_in_delta kept["removed_mm3"], effect["removed_mm3"], 0.01
    end

    test "add_object carves a part a plugin made, cutting the plugin's result, and scene reads its source's carve from the source",
         %{project: project} do
      knob!(project)
      added = ok!("add_object", carve("knob_hole", d(6, 3.2), %{"parent" => "knob"}))
      assert added =~ "Added knob_hole: volume carve on knob"

      %{"volumes" => %{"knob_hole" => effect}} = sidecar(project, "knob")
      assert_in_delta effect["removed_mm3"], 84.4, 0.844
      refute sidecar(project, "knob_src")["volumes"]

      # A carve the source carries, as a plugin's derive leaves it, is cut into the source.
      {:ok, _} =
        Scene.add_objects(project, [
          carve("knob_src_hole", d(4, 3.2), Map.put(at([5, 5, -0.2]), "parent", "knob_src"))
        ])

      ok!("render", %{})
      %{"volumes" => %{"knob_src_hole" => cut}} = sidecar(project, "knob_src")
      assert cut["removed_mm3"] > 0

      text = ok!("scene", %{})
      assert text =~ ~s(- knob_src_hole "Hole": volume carve on knob, cylinder d 4 h 3.2)
      assert text =~ ~r/in knob's frame: translate \[5, 5, -0\.2\]; removes \d/
      refute text =~ "not carved yet"
    end

    test "after Texture moves an anchored carve to the stand's source, scene still marks the anchor it holds",
         %{project: project} do
      stand!()

      ok!(
        "add_object",
        carve("stand_top", d(3, 3.2), %{
          "anchor" => "top",
          "transform" => %{"translate" => [0, 0, -3]}
        })
      )

      assert {:ok, _} =
               run_plugin(project, %{"plugin" => "texture", "inputs" => %{"object" => "stand"}})

      assert Scene.get(Scene.load(project), "stand_top").parent == "stand_src"

      text = ok!("scene", %{})
      assert text =~ ~r/- stand "Stand": part, .*; volumes: carves stand_top/
      assert text =~ "anchors: top translate [0, 0, 20] (holds stand_top)"
    end
  end

  describe "adding through the tools" do
    @describetag :openscad
    @describetag timeout: to_timeout(minute: 15)

    test "an add over a pocket stops at it and stays a volume, one clear of it reads as code, and a slider that leaves them loose says so once",
         %{project: project} do
      scad = """
      include <.clay/clay.scad>
      h = 20; // [10:40]
      difference() {
        translate([-10, -10, 0]) cube([20, 20, h]);
        clay_negative("tape");
      }
      """

      stand!(%{"type" => "scad", "file" => "stand.scad"}, %{"code" => scad})

      ok!("add_object", %{
        "id" => "tape",
        "name" => "Tape",
        "role" => "fixture",
        "parent" => "stand",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [6, 6, 10]},
        "transform" => %{"translate" => [0, 0, 12]},
        "render" => false
      })

      ok!(
        "add_object",
        carve("stand_seal", d(2, 3.2), Map.put(at([-8, -8, 17.2]), "render", false))
      )

      ok!("add_object", carve("stand_hole", d(6, 3.2), %{"render" => false}))
      added = ok!("add_object", block("stand_block", [12, 12, 12], [0, 0, 19.8]))
      assert added =~ "Added stand_block: volume add on stand, box 12 x 12 x 12."

      %{"volumes" => %{"stand_block" => effect, "stand_hole" => carved, "stand_seal" => seal}} =
        sidecar(project, "stand")

      assert %{"trimmed_by" => ["tape"], "floats" => false} = effect

      assert added =~
               "volumes: carve stand_seal #{num(seal["removed_mm3"])} mm³, carve stand_hole #{num(carved["removed_mm3"])} mm³, add stand_block #{num(effect["added_mm3"])} mm³"

      ok!("add_object", block("stand_lug", [4, 4, 4], [7, 7, 19.8]))
      scene = ok!("scene", %{})

      assert scene =~
               ~s|- stand "Stand": part, scad stand.scad, cuts clay_negative of tape; volumes: carves stand_seal, stand_hole; adds stand_block, stand_lug|

      assert scene =~ ~s|- stand_block "Block": volume add on stand, box 12 x 12 x 12\n|

      assert scene =~
               "in stand's frame: translate [0, 0, 19.8]; adds #{num(effect["added_mm3"])} mm³; ! stops at the Tape's pocket\n"

      assert scene =~
               "as code: none: it stops at a pocket or hole the code cut, so it stays a volume"

      assert scene =~
               "as code, unioned with the body before its cuts: multmatrix([[1,0,0,7],[0,1,0,7],[0,0,1,19.8],[0,0,0,1]]) translate([-2.0, -2.0, 0]) cube([4, 4, 4]);"

      loose = ok!("set_params", %{"object" => "stand", "values" => %{"h" => 10}})

      assert loose =~
               "! stand_lug now floats free of the Stand (was joined): it would print as a loose piece"

      assert loose =~ "! Floats free of the Stand"

      again = ok!("render", %{})
      refute again =~ "now floats free"
      assert again =~ "! Floats free of the Stand"

      sealed = ok!("set_params", %{"object" => "stand", "values" => %{"h" => 30}})

      assert sealed =~
               "! stand_seal is now sealed inside the Stand (was open): it prints as a hidden hollow, and now removes"

      assert sealed =~ "! Sealed inside the Stand"

      assert ok!("scene", %{}) =~ "; ! sealed inside the Stand"

      again = ok!("render", %{})
      refute again =~ "is now sealed"
      assert again =~ "! Sealed inside the Stand"
      assert Scene.get(Scene.load(project), "stand_seal")
    end
  end

  test "update_object merges a fit in, copying a part brings its volumes with fresh ids, and scene reads a carve before it renders",
       %{project: project} do
    stand!(@box)
    ok!("add_object", carve("stand_hole", d(6, 3.2), %{"render" => false}))

    assert ok!("update_object", %{
             "id" => "stand_hole",
             "volume" => ~s({"fit": "slip"}),
             "render" => false
           }) =~ "Updated stand_hole: volume."

    copied = ok!("add_object", %{"id" => "stand_2", "copy" => "stand", "render" => false})
    assert copied =~ "Added stand_2 and its volume stand_2_hole: part, box 20 x 20 x 20."

    scene = Scene.load(project)
    hole = Scene.get(scene, "stand_hole")

    assert %{parent: "stand_2", volume: %{"fit" => "slip"}, transform: transform, name: "Hole"} =
             Scene.get(scene, "stand_2_hole")

    assert transform == hole.transform

    ok!("add_object", Map.put(block("stand_block", [4, 4, 4], [0, 0, 19.8]), "render", false))

    text = ok!("scene", %{})
    assert text =~ "slip fit (+0.2 mm a side, the default)"
    assert text =~ "in stand's frame: translate [0, 0, -0.2]; not carved yet"
    assert text =~ "in stand's frame: translate [0, 0, 19.8]; not added yet"
    # A box part has no code to write a carve into.
    refute text =~ "as code"
  end

  test "removing a part removes its volumes, and the headline names them", %{project: project} do
    stand!(@box)
    ok!("add_object", carve("stand_hole", d(6, 3.2), %{"render" => false}))
    ok!("add_object", carve("stand_slot", d(3, 3), %{"render" => false}))
    ok!("add_object", carve("stand_pin", d(2, 3), %{"render" => false}))

    assert ok!("remove_object", %{"id" => "stand_slot", "render" => false}) =~
             "Removed stand_slot. Not rendered"

    assert ok!("remove_object", %{"id" => "stand", "render" => false}) =~
             "Removed stand and its volumes stand_hole, stand_pin. Not rendered"

    assert Scene.load(project).objects == []
  end

  test "removing a part a plugin made names the volumes on its source too", %{project: project} do
    knob!(project, [carve("knob_hole", d(6, 3.2), %{"parent" => "knob_src"})])

    ok!("add_object", carve("knob_led", d(3, 3), %{"parent" => "knob", "render" => false}))

    assert ok!("remove_object", %{"id" => "knob", "render" => false}) =~
             "Removed knob and its volumes knob_led, knob_hole. Not rendered"

    assert Scene.load(project).objects == []
  end

  test "a volume on a laser part, a laser part with volumes, a joint on a volume and checking one print are refused" do
    stand!(@box)
    ok!("add_object", carve("stand_hole", d(6, 3.2), %{"render" => false}))

    assert refused("update_object", %{
             "id" => "stand",
             "laser" => %{"material" => "basswood_3"},
             "render" => false
           }) =~ "stand: has volumes (stand_hole), so it can't be laser cut: remove them first"

    ok!("add_object", %{
      "id" => "sign",
      "role" => "part",
      "source" => @box,
      "laser" => %{"material" => "basswood_3"},
      "render" => false
    })

    assert refused("add_object", carve("sign_hole", d(6, 3.2), %{"parent" => "sign"})) =~
             "sign_hole: sign is laser cut, so volumes can't change it: change its 2D drawing"

    assert refused("joint", %{
             "id" => "fix",
             "type" => "glue",
             "a" => "stand_hole",
             "b" => "sign",
             "purpose" => "The stand is glued to the sign."
           }) =~ "stand_hole is a volume on stand: join stand"

    for args <- [%{}, %{"rotate" => [90, 0, 0]}] do
      assert refused("printability", Map.put(args, "id", "stand_hole")) ==
               "stand_hole is a volume on stand: check stand"
    end
  end

  test "add_object and update_object take the volume map, kinds from this build" do
    for name <- ~w(add_object update_object) do
      %{inputSchema: %{properties: %{volume: volume, role: role}}} =
        Enum.find(Tools.definitions(), &(&1.name == name))

      assert volume.properties.kind.enum == [
               "carve",
               "add",
               "settings",
               "supports",
               "no_supports"
             ]

      assert is_map(volume.properties.settings)
      # Plugin-made parts take volumes too.
      refute volume.description =~ "plugin didn't make"
      assert volume.properties.fit.enum == ["press", "slip", "free", nil]
      assert "volume" in role.enum
    end
  end

  defp at(translate), do: %{"transform" => %{"translate" => translate}}

  # How the scene text and the render summary write a number.
  defp num(x) do
    r = Float.round(x * 1.0, 2)
    if r == trunc(r), do: "#{trunc(r)}", else: :erlang.float_to_binary(r, [:compact, decimals: 2])
  end
end
