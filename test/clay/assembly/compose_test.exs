defmodule Clay.Assembly.ComposeTest do
  # Carves and adds baked into their part (docs/SCENES.md, "Volumes"): what
  # they remove or add, the pockets and holes adds keep open, what they say
  # about it, and what each edit renders again.
  use Clay.DataCase, async: true
  @moduletag area: :geometry

  alias Clay.{Assembly, Project, Scene, Studio}
  alias Clay.Assembly.{Compose, Sources, Stl}
  alias Clay.Scene.Volume

  # A 20 mm box part, on z = 0 and centred in XY like a primitive box.
  @box "translate([-10, -10, 0]) cube(20);\n"
  @d6 %{"shape" => "cylinder", "d" => 6, "h" => 3.2}
  # The render key builds before volumes gave a d 6 h 3.2 primitive, which no
  # project's cache may lose.
  @golden_peg_key "7cf4db3ae8258c78c2e462e0077742a52653de85649626c8230635a5d5b1624c"

  # Other agents run these tests concurrently in the same checkout, so each run gets its own directory.
  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-compose-test-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)

    on_exit(fn ->
      Clay.History.settle()
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  describe "Sources.primitive_body/2" do
    test "is today's text without a fit, and with nothing to grow by" do
      box = %{"shape" => "box", "size" => [10, 20, 5]}
      sphere = %{"shape" => "sphere", "d" => 10}

      for gap <- [nil, %{g: 0.0, hole: 0.0}] do
        assert Sources.primitive_body(box, gap) ==
                 "translate([-5.0, -10.0, 0]) cube([10, 20, 5]);"

        assert Sources.primitive_body(@d6, gap) == "cylinder(d = 6, h = 3.2);"
        assert Sources.primitive_body(sphere, gap) == "sphere(d = 10);"
      end

      assert Sources.primitive_body(%{"shape" => "cone"}, nil) == nil
    end

    test "grows a fit carve by its gap on every face, and a cylinder's diameter by the hole allowance too" do
      slip = %{g: 0.2, hole: 0.0}

      assert Sources.primitive_body(%{"shape" => "box", "size" => [10, 20, 5]}, slip) ==
               "translate([-5.2, -10.2, -0.2]) cube([10.4, 20.4, 5.4]);"

      assert Sources.primitive_body(@d6, slip) ==
               "translate([0, 0, -0.2]) cylinder(d = 6.4, h = 3.6);"

      assert Sources.primitive_body(%{"shape" => "sphere", "d" => 10}, slip) ==
               "sphere(d = 10.4);"

      assert Sources.primitive_body(@d6, %{g: 0.1, hole: 0.1}) ==
               "translate([0, 0, -0.1]) cylinder(d = 6.3, h = 3.4);"

      assert Sources.primitive_body(%{"shape" => "cone"}, slip) == nil
    end
  end

  describe "Volume.gap/3" do
    test "is the fit of the part's material, measured when that fit was read off a print" do
      scope = Clay.AccountsFixtures.user_scope_fixture()

      assert {:ok, _} =
               Clay.Settings.put_fit(scope, "x1c", "petg", %{
                 "slip" => 0.12,
                 "press" => 0.02,
                 "hole" => 0.1,
                 "tried" => ["slip"]
               })

      project = %Project{slug: "zt_compose_gap", dir: "/nowhere", tenant_id: scope.tenant_id}

      scene =
        Scene.from_map(%{
          "objects" => [
            stand(%{"print" => %{"material" => "petg"}}),
            hole("slip", @d6, %{"volume" => %{"kind" => "carve", "fit" => "slip"}}),
            hole("press", @d6, %{"volume" => %{"kind" => "carve", "fit" => "press"}}),
            hole("exact", @d6)
          ]
        })

      gap = &Volume.gap(project, scene, Scene.get(scene, &1))
      assert gap.("slip") == %{g: 0.12, hole: 0.1, source: :measured}
      assert gap.("press") == %{g: 0.02, hole: 0.1, source: :default}
      assert gap.("exact") == nil
      assert gap.("stand") == nil
    end
  end

  describe "Volume.notes/2" do
    test "words what a bake measured, under today's names, for the part and each carve" do
      ball = hole("ball", %{"shape" => "sphere", "d" => 2})
      scene = Scene.from_map(%{"objects" => [stand(), hole("a", @d6), ball]})

      raw = fn facts ->
        Volume.notes(scene, %{"stand" => Map.merge(%{"volumes" => %{}}, facts)})
      end

      assert raw.(%{"repaired" => %{"loops" => 1, "widest_mm" => 2.0, "flipped" => false}}) ==
               %{"stand" => ["Clay closed a small gap in the Stand's surface before carving it."]}

      assert raw.(%{"repaired" => %{"loops" => 3, "widest_mm" => 4.9, "flipped" => true}}) ==
               %{
                 "stand" => [
                   "Clay closed 3 small gaps in the Stand's surface before carving it.",
                   "Clay turned the Stand's surface right side out before carving it."
                 ]
               }

      assert raw.(%{"repaired" => %{"loops" => 2, "widest_mm" => 40.4, "flipped" => false}}) ==
               %{
                 "stand" => [
                   "Clay closed a 40 mm opening in the Stand's surface before carving it: check it looks right."
                 ]
               }

      assert raw.(%{"pieces" => %{"body" => 1, "U" => 1, "F" => 2}}) ==
               %{"stand" => ["Carving cuts the Stand into 2 pieces."]}

      assert raw.(%{"repaired" => nil, "pieces" => %{"body" => 1, "U" => 1, "F" => 1}}) == %{}

      # A d 2 sphere is 4.2 mm³, so taking 0.5 mm³ carves something. A carve
      # that left the scene says nothing.
      effects = %{
        "a" => %{"removed_mm3" => 0.4, "sealed" => false},
        "ball" => %{"removed_mm3" => 0.5, "sealed" => false},
        "gone" => %{"removed_mm3" => 0.0, "sealed" => false}
      }

      assert raw.(%{"volumes" => effects}) ==
               %{"a" => ["Carves nothing: the Stand has no material there."]}

      assert Volume.notes(scene, %{"nothing" => %{"volumes" => effects}}) == %{}
    end

    test "words a repair by what the bake did to the part: carving, adding to or changing it" do
      scene = Scene.from_map(%{"objects" => [stand(), hole("a", @d6), block("b", [12, 12, 12])]})
      carve = %{"a" => %{"removed_mm3" => 50.0, "sealed" => false}}
      add = %{"b" => %{"added_mm3" => 1000.0, "trimmed_by" => [], "floats" => false}}
      repaired = %{"loops" => 1, "widest_mm" => 2.0, "flipped" => true}

      notes = fn effects ->
        Volume.notes(scene, %{"stand" => %{"volumes" => effects, "repaired" => repaired}})
      end

      assert notes.(carve) == %{
               "stand" => [
                 "Clay closed a small gap in the Stand's surface before carving it.",
                 "Clay turned the Stand's surface right side out before carving it."
               ]
             }

      assert notes.(add) == %{
               "stand" => [
                 "Clay closed a small gap in the Stand's surface before adding to it.",
                 "Clay turned the Stand's surface right side out before adding to it."
               ]
             }

      assert notes.(Map.merge(carve, add)) == %{
               "stand" => [
                 "Clay closed a small gap in the Stand's surface before changing it.",
                 "Clay turned the Stand's surface right side out before changing it."
               ]
             }
    end

    test "words what an add did: nothing, loose, or stopped at the cuts the part's code made" do
      tape = %{
        "id" => "tape",
        "name" => "Tape",
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]},
        "parent" => "stand"
      }

      blocks = for id <- ~w(a b c d e), do: block(id, [12, 12, 12])
      scene = Scene.from_map(%{"objects" => [stand(), tape | blocks]})
      add = &%{"added_mm3" => &1, "trimmed_by" => &2, "floats" => &3}

      # 12 mm blocks are 1728 mm³, so 0.5 mm³ is nothing.
      effects = %{
        "a" => add.(0.5, [], false),
        "b" => add.(0.0, ["tape"], false),
        "c" => add.(1460.0, ["tape", "clay_holes()"], false),
        "d" => add.(1728.0, [], true),
        # A fixture that has just left still names its pocket by its id.
        "e" => add.(1000.0, ["tape", "gone", "clay_holes()"], false)
      }

      assert Volume.notes(scene, %{"stand" => %{"volumes" => effects}}) == %{
               "a" => ["Adds nothing: the Stand already fills it."],
               "b" => ["Adds nothing: it stops at the Tape's pocket."],
               "c" => ["Stops at the Tape's pocket and the Stand's screw holes."],
               "d" => ["Floats free of the Stand: it would print as a loose piece."],
               "e" => [
                 "Stops at the Tape's pocket, the gone's pocket and the Stand's screw holes."
               ]
             }
    end
  end

  describe "Compose.holes/3" do
    test "takes clay_holes() and the calls that name hardware holing the part, and nothing without hardware" do
      scene = Scene.from_map(%{"objects" => [stand(), block("stand_block", [12, 12, 12])]})
      magnet = %{holes: [["stand", "magnet", List.duplicate(0.0, 16), []]]}

      holes = fn calls, rows ->
        uses = %{"stand" => for(call <- calls, do: {"holes", call})}
        ctx = %{scene: scene, uses: uses, volumes: %{"stand" => ["stand_block"]}}
        Compose.holes(ctx, Scene.get(scene, "stand"), rows)
      end

      assert %{calls: ["*"]} = all = holes.(["*"], magnet)
      assert holes.(["stray", "*"], magnet) == all
      assert %{calls: ["magnet"]} = holes.(["magnet", "stray"], magnet)
      assert holes.(["stray"], magnet) == nil
      # clay_holes() with no hardware holing the part would draw nothing.
      assert holes.(["*"], %{holes: []}) == nil
    end
  end

  describe "printability/2" do
    test "reports an unknown object and a scene without parts", %{dir: dir} do
      project = scene!(dir, @box, [])
      assert {:error, "no object nope"} = Assembly.printability(project, "nope")
      assert {:error, "the scene has no part"} = Assembly.printability(project)
    end

    test "reports a part whose source is missing without launching a renderer", %{dir: dir} do
      project = scene!(dir, @box, [stand()])
      File.rm!(Path.join(dir, "stand.scad"))
      assert {:error, "stand doesn't render"} = Assembly.printability(project, "stand")
    end

    test "is refused on a volume, which is checked with its part", %{dir: dir} do
      project = scene!(dir, @box, [stand(), hole("stand_hole", @d6)])

      assert Assembly.printability(project, "stand_hole") ==
               {:error, "stand_hole is a volume on stand: check stand"}
    end
  end

  # From here on, tests need openscad and clay-py, like the app itself.

  describe "removal" do
    @describetag :openscad

    test "an exact carve removes its polygon's volume, and a slip carve the grown one", %{
      dir: dir
    } do
      project = scene!(dir, @box, [stand(), hole("stand_hole", @d6)])
      assert {:ok, result} = Assembly.render(project, views: false)

      # 38 sides of r 3, 3.0 mm inside the box from its base.
      %{"removed_mm3" => removed} = effect = sidecar(dir, "stand")["volumes"]["stand_hole"]
      assert_in_delta removed, 84.4, 0.844
      assert effect == %{"removed_mm3" => removed, "sealed" => false}
      assert_in_delta result.objects["stand"].stats["volume_mm3"], 8000 - removed, 7.9
      assert result.objects["stand_hole"].warnings == []
      assert result.objects["stand"].warnings == []

      row = object(result.manifest, "stand_hole")
      assert row["volume"] == %{"kind" => "carve", "of" => "stand"}
      stl = File.read!(Assembly.stl_path(project, "stand_hole"))
      hash = Base.encode16(:crypto.hash(:sha256, stl), case: :lower)
      assert row["h"] == hash

      assert URI.parse(row["url"]).path ==
               "/files/#{Clay.Project.key(project)}/.clay/out/objects/stand_hole.#{hash}.stl"

      refute Map.has_key?(object(result.manifest, "stand"), "volume")

      assert {:ok, _} =
               Scene.update_object(project, "stand_hole", %{"volume" => %{"fit" => "slip"}})

      assert {:ok, result} = Assembly.render(project, views: false)

      # The default slip, 0.2 mm a face: 41 sides of r 3.2, 3.2 mm inside the box.
      %{"removed_mm3" => removed} = effect = sidecar(dir, "stand")["volumes"]["stand_hole"]
      assert_in_delta removed, 102.5, 1.025
      assert effect["already"] == false
      # What it removes changed; `already`, which only a fit carve measures, is no change.
      assert [%{"field" => "removed_mm3"}] = result.objects["stand"].changed
      assert_in_delta result.objects["stand"].stats["volume_mm3"], 8000 - removed, 7.9

      # The scene keeps the nominal size; the volume's own STL is the cutter.
      assert Scene.get(Scene.load(project), "stand_hole").source["d"] == 6

      assert %{bbox: %{min: [_, _, z0], max: [_, _, z1]}} =
               Stl.stats(result.objects["stand_hole"].stl)

      assert_in_delta z0, -0.2, 1.0e-4
      assert_in_delta z1, 3.4, 1.0e-4

      # A carve added to an already-carved part speaks in its own warnings, not in what changed.
      inside = hole("inside", %{"shape" => "cylinder", "d" => 3, "h" => 3}, at([5, 5, 8]))
      assert {:ok, _} = Scene.add_objects(project, [inside])
      assert {:ok, result} = Assembly.render(project, views: false)
      assert result.objects["stand"].changed == []

      assert result.objects["inside"].warnings == [
               "Sealed inside the Stand: it prints as a hidden hollow. To seal a magnet in, use a catalog magnet's captive pocket."
             ]
    end

    test "says when a carve is sealed inside, carves nothing or is already a hole, and not for a pin hole",
         %{dir: dir} do
      # The Stand's own code makes a d 6 hole 3 mm into its base.
      scad = """
      difference() {
        translate([-10, -10, 0]) cube(20);
        translate([0, 0, -1]) cylinder(d = 6, h = 4, $fa = 3, $fs = 0.5);
      }
      """

      slip = %{"volume" => %{"kind" => "carve", "fit" => "slip"}}

      project =
        scene!(dir, scad, [
          stand(),
          hole("over", @d6, slip),
          hole("inside", %{"shape" => "cylinder", "d" => 3, "h" => 3}, at([5, 5, 8])),
          hole("outside", @d6, at([40, 0, 0])),
          hole("pin", %{"shape" => "cylinder", "d" => 1, "h" => 1}, at([-6, -6, 19.2]))
        ])

      assert {:ok, result} = Assembly.render(project, views: false)
      warnings = &result.objects[&1].warnings

      assert warnings.("over") == [
               "Already a hole in the Stand: this only makes it bigger by its fit."
             ]

      assert warnings.("inside") == [
               "Sealed inside the Stand: it prints as a hidden hollow. To seal a magnet in, use a catalog magnet's captive pocket."
             ]

      assert warnings.("outside") == ["Carves nothing: the Stand has no material there."]
      assert warnings.("pin") == []
      assert warnings.("stand") == []

      for id <- ~w(over inside outside),
          do: assert(object(result.manifest, id)["warnings"] == warnings.(id))

      refute Map.has_key?(object(result.manifest, "pin"), "warnings")
    end
  end

  describe "adds" do
    @describetag :openscad

    test "an add across a fixture pocket leaves the pocket open, and check_fit clean", %{
      dir: dir
    } do
      scad = """
      include <.clay/clay.scad>
      clay_anchor("pocket", [0, 0, 8]);
      difference() {
        translate([-15, -15, 0]) cube([30, 30, 20]);
        clay_negative("tape");
      }
      """

      # The tape lifts straight out, so its pocket is swept up through the top.
      tape =
        fixture("tape", [10, 10, 10], %{
          "anchor" => "pocket",
          "motion" => %{"path" => [%{"translate" => [0, 0, 100]}]}
        })

      slab = block("stand_block", [30, 30, 4], at([0, 0, 19.8]))
      project = scene!(dir, scad, [stand(), tape, slab])
      assert {:ok, result} = Assembly.render(project, views: false)

      # The slab less the pocket's 11 mm opening, above the top it stands 0.2 mm into. The swept
      # pocket errs toward cutting more, by a few mm³ here.
      effect = sidecar(dir, "stand")["volumes"]["stand_block"]
      assert_in_delta effect["added_mm3"], (900 - 11 * 11) * 3.8, 10
      assert %{"trimmed_by" => ["tape"], "floats" => false} = effect
      assert result.objects["stand_block"].warnings == ["Stops at the Tape's pocket."]
      assert result.objects["stand"].warnings == []

      body = read_json(dir, "stand.body.json")["stats"]["volume_mm3"]
      assert_in_delta result.objects["stand"].stats["volume_mm3"], body + effect["added_mm3"], 0.5

      spec = Jason.decode!(File.read!(Path.join(dir, ".clay/out/gen/stand.compose.json")))
      assert [%{"id" => "tape", "stl" => negative}] = spec["protect"]
      assert negative =~ ~r{/out/negative/tape__\w+\.stl$}

      # Without the trim, the tape would hit the slab on its way out.
      assert {:ok, %{"pairs" => [pair], "collisions" => []}} = Assembly.check_fit(project)
      assert %{"other" => "tape", "part" => "stand", "status" => "ok"} = pair
    end

    test "an add over a clay_holes() hole leaves the hole, from a holes render it keeps until no add needs it",
         %{dir: dir} do
      scad = """
      include <.clay/clay.scad>
      difference() {
        translate([-10, -10, 0]) cube(20);
        clay_holes();
      }
      """

      # A 6 x 2 magnet glued into the top: a d 6.2 pocket 2.2 mm deep, open above it.
      magnet = magnet("magnet", %{"holes" => %{"stand" => "glue"}})
      cube = block("stand_block", [12, 12, 12], at([0, 0, 19.8]))
      project = scene!(dir, scad, [stand(), magnet, cube])
      assert {:ok, result} = Assembly.render(project, views: false)

      # The block less the 72-sided d 6.2 column the pocket keeps open above the top.
      column = 36 * 3.1 * 3.1 * :math.sin(:math.pi() / 36)
      effect = sidecar(dir, "stand")["volumes"]["stand_block"]
      assert_in_delta effect["added_mm3"], (144 - column) * 11.8, 1.5
      assert %{"trimmed_by" => ["clay_holes()"], "floats" => false} = effect
      assert result.objects["stand_block"].warnings == ["Stops at the Stand's screw holes."]

      assert_in_delta result.objects["stand"].stats["volume_mm3"],
                      8000 - column * 2.2 + effect["added_mm3"],
                      8

      holes = ~w(stand.holes.stl stand.holes.json)
      assert File.read!(Path.join(dir, ".clay/out/gen/stand.holes.scad")) =~ "\nclay_holes();\n"
      kept = inodes(dir, holes)
      assert {:ok, _} = Scene.update_object(project, "stand_block", at([1, 0, 19.8]))
      assert {:ok, _} = Assembly.render(project, views: false)
      assert inodes(dir, holes) == kept, "moving the block renders no holes again"

      # A holes render that fails fails the part, which keeps its last good STL.
      good = File.read!(object_stl(dir, "stand"))
      body = read_json(dir, "stand.body.json")
      [[self, hw, matrix, _shapes]] = body["rows"]["holes"]
      flat = [[self, hw, matrix, [["cyl", 6.2, 0, 0, nil]]]]
      write_json(dir, "stand.body.json", put_in(body, ["rows", "holes"], flat))

      assert {:error, %{"stand" => error}} = Assembly.render(project, views: false)
      assert error =~ "Clay couldn't keep the Stand's screw holes open: "
      assert error =~ "top level object is empty"
      assert File.read!(object_stl(dir, "stand")) == good
      # Its old key goes before it renders, so no key vouches for holes it didn't make.
      refute File.exists?(Path.join(dir, ".clay/out/objects/stand.holes.json"))

      # One call names its hardware, and the holes render draws that one.
      write_json(dir, "stand.body.json", body)
      named = String.replace(scad, "clay_holes();", ~s|clay_holes("magnet");|)
      scene!(dir, named, [stand(), magnet, cube])
      assert {:ok, _} = Assembly.render(project, views: false)

      assert File.read!(Path.join(dir, ".clay/out/gen/stand.holes.scad")) =~
               ~s|\nclay_holes("magnet");\n|

      assert sidecar(dir, "stand")["volumes"]["stand_block"]["trimmed_by"] == ["clay_holes()"]

      # A carve needs no holes render.
      scene!(dir, scad, [stand(), magnet, hole("stand_hole", @d6)])
      assert {:ok, _} = Assembly.render(project, views: false)
      assert Path.wildcard(Path.join(dir, ".clay/out/{objects,gen}/stand.holes.*")) == []
    end

    test "an add on a part whose clay_holes() calls cut nothing renders no holes", %{dir: dir} do
      # The magnet holes the Stand, but the code's one call cuts only the spare's holes.
      scad = """
      include <.clay/clay.scad>
      difference() {
        translate([-10, -10, 0]) cube(20);
        clay_holes("spare");
      }
      """

      spare = magnet("spare", at([0, 0, 10]))
      magnet = magnet("magnet", %{"holes" => %{"stand" => "glue"}})
      cube = block("stand_block", [12, 12, 12], at([0, 0, 19.8]))
      project = scene!(dir, scad, [stand(), spare, magnet, cube])
      assert {:ok, _} = Assembly.render(project, views: false)
      assert sidecar(dir, "stand")["volumes"]["stand_block"]["trimmed_by"] == []
      assert Path.wildcard(Path.join(dir, ".clay/out/{objects,gen}/stand.holes.*")) == []
    end

    test "an add across two pockets names them in one order, whichever the code cuts first", %{
      dir: dir
    } do
      cut = fn first, second ->
        """
        include <.clay/clay.scad>
        difference() {
          translate([-15, -15, 0]) cube([30, 30, 20]);
          clay_negative("#{first}");
          clay_negative("#{second}");
        }
        """
      end

      objects = [
        stand(),
        fixture("tape", [6, 6, 12], at([-7, 0, 10])),
        fixture("phone", [6, 6, 12], at([7, 0, 10])),
        block("stand_block", [30, 30, 2], at([0, 0, 19.8]))
      ]

      project = scene!(dir, cut.("tape", "phone"), objects)
      assert {:ok, _} = Assembly.render(project, views: false)
      assert sidecar(dir, "stand")["volumes"]["stand_block"]["trimmed_by"] == ["phone", "tape"]

      # Swapping the calls renders the body and the bake again, and the add has no news.
      scene!(dir, cut.("phone", "tape"), objects)
      assert {:ok, result} = Assembly.render(project, views: false)
      assert sidecar(dir, "stand")["volumes"]["stand_block"]["trimmed_by"] == ["phone", "tape"]
      assert result.objects["stand"].changed == []
    end

    test "a detent the code puts inside its pocket stays when a carve and an add are applied", %{
      dir: dir
    } do
      scad = """
      include <.clay/clay.scad>
      difference() {
        translate([-10, -10, 0]) cube(20);
        clay_negative("tape");
      }
      // A detent on the pocket's wall, put back inside the pocket.
      translate([3.5, -2, 13]) cube([2.5, 4, 4]);
      """

      tape = fixture("tape", [10, 10, 12], at([0, 0, 10]))
      slab = block("stand_block", [24, 24, 2], at([0, 0, 19.8]))
      project = scene!(dir, scad, [stand(), tape, slab, hole("stand_hole", @d6)])
      assert {:ok, result} = Assembly.render(project, views: false)

      %{"stand_block" => added, "stand_hole" => carved} = sidecar(dir, "stand")["volumes"]
      assert added["trimmed_by"] == ["tape"]
      assert_in_delta carved["removed_mm3"], 84.4, 0.844

      # Nothing of the body goes but what the carve takes: the detent stays.
      body = read_json(dir, "stand.body.json")["stats"]["volume_mm3"]

      assert_in_delta result.objects["stand"].stats["volume_mm3"],
                      body + added["added_mm3"] - carved["removed_mm3"],
                      0.5
    end

    test "an add that touches nothing floats free, and the order of adds and carves doesn't change the key",
         %{dir: dir} do
      away = block("stand_block", [12, 12, 12], at([40, 0, 0]))
      project = scene!(dir, @box, [stand(), hole("stand_hole", @d6), away])
      assert {:ok, result} = Assembly.render(project, views: false)

      assert result.objects["stand_block"].warnings == [
               "Floats free of the Stand: it would print as a loose piece."
             ]

      assert %{"added_mm3" => 1728.0, "floats" => true} =
               sidecar(dir, "stand")["volumes"]["stand_block"]

      # The loose block is a piece of its own before any carve, so carving isn't blamed.
      assert sidecar(dir, "stand")["pieces"] == %{"body" => 1, "U" => 2, "F" => 2}
      assert result.objects["stand"].warnings == []

      key = sidecar(dir, "stand")["key"]
      inode = File.stat!(object_stl(dir, "stand")).inode
      scene!(dir, @box, [away, stand(), hole("stand_hole", @d6)])
      assert {:ok, _} = Assembly.render(project, views: false)
      assert sidecar(dir, "stand")["key"] == key
      assert File.stat!(object_stl(dir, "stand")).inode == inode
    end
  end

  describe "a volume that doesn't render" do
    @describetag :openscad

    test "fails its part, which keeps its last good STL", %{dir: dir} do
      project = scene!(dir, @box, [stand(), hole("stand_hole", @d6)])
      assert {:ok, _} = Assembly.render(project, views: false)
      cut = File.read!(object_stl(dir, "stand"))

      # Valid, but too thin for OpenSCAD to make anything of.
      thin = %{
        "source" => %{"type" => "primitive", "shape" => "cylinder", "d" => 0.00001, "h" => 3}
      }

      assert {:ok, _} = Scene.update_object(project, "stand_hole", thin)
      assert {:error, %{"stand" => error} = failed} = Assembly.render(project, views: false)
      assert error == "The Stand didn't render: its Hole didn't."
      assert Map.has_key?(failed, "stand_hole")
      assert File.read!(object_stl(dir, "stand")) == cut
      # Its body never rendered, so removing its volumes isn't the fix.
      refute Map.has_key?(object(Assembly.manifest(project), "stand"), "carve_failed")
    end
  end

  describe "an uncut body" do
    @describetag :openscad

    test "is repaired, turned right side out, or fails in words for its volumes' kinds and keeps its last STL without copying it again",
         %{dir: dir} do
      File.cp!(
        Application.app_dir(:clay, "priv/eval/files/broken_planter.stl"),
        Path.join(dir, "planter.stl")
      )

      cube = cube()
      # A shell inside out beside one right side out: no turn makes it positive.
      half =
        cube ++ Enum.map(cube, fn {a, b, c} -> {shift(a, 40), shift(c, 40), shift(b, 40)} end)

      meshes = %{
        "flipped" => Enum.map(cube, fn {a, b, c} -> {a, c, b} end),
        # A third face on the box's top edge: no repair closes that.
        "fin" => cube ++ [{[10, 10, 20], [10, -10, 20], [30, 0, 30]}],
        "half" => half,
        # The Half again, with an add and with a carve and an add.
        "shelf" => half,
        "plinth" => half,
        # Two boxes overlapping in one mesh, so the carve over the overlap takes it twice.
        "crossed" => cube ++ cube([5, -5, 5], [15, 5, 15]),
        "gone" => cube,
        "nan" => List.update_at(cube, 0, fn {_a, b, c} -> {:nan, b, c} end)
      }

      for {id, triangles} <- meshes, do: File.write!(Path.join(dir, "#{id}.stl"), stl(triangles))

      parts =
        for id <- ["planter" | Map.keys(meshes)] do
          mesh_part(id, String.capitalize(id), "#{id}.stl")
        end

      project = scene!(dir, "", parts)
      assert {:ok, _} = Assembly.render(project, views: false)
      before = Map.new(parts, &{&1["id"], File.read!(object_stl(dir, &1["id"]))})

      volumes = [
        hole("planter_hole", @d6, %{"parent" => "planter"}),
        hole("flipped_hole", @d6, %{"parent" => "flipped"}),
        hole("fin_hole", @d6, %{"parent" => "fin"}),
        hole("half_hole", @d6, %{"parent" => "half"}),
        hole(
          "crossed_hole",
          %{"shape" => "box", "size" => [4, 4, 4]},
          %{"parent" => "crossed", "transform" => %{"translate" => [7.5, 0, 8]}}
        ),
        hole(
          "gone_hole",
          %{"shape" => "box", "size" => [30, 30, 30]},
          %{"parent" => "gone", "transform" => %{"translate" => [0, 0, -5]}}
        ),
        hole("nan_hole", @d6, %{"parent" => "nan"}),
        block("shelf_block", [4, 4, 4], %{"parent" => "shelf"}),
        hole("plinth_hole", @d6, %{"parent" => "plinth"}),
        block("plinth_block", [4, 4, 4], %{"parent" => "plinth"})
      ]

      scene!(dir, "", parts ++ volumes)
      assert {:error, failed} = Assembly.render(project, views: false)

      # A part with only adds is added to, and one with both is changed.
      assert failed == %{
               "fin" =>
                 "Clay can't carve the Fin: its surface has gaps it couldn't close (2 open edges). Ask in the chat to repair it, or remove what's carved and added.",
               "half" =>
                 "Clay can't carve the Half: its surface is inside out. Ask in the chat to repair it.",
               "shelf" =>
                 "Clay can't add to the Shelf: its surface is inside out. Ask in the chat to repair it.",
               "plinth" =>
                 "Clay can't change the Plinth: its surface is inside out. Ask in the chat to repair it.",
               "crossed" =>
                 "Clay couldn't carve the Crossed cleanly: its surface crosses itself. Ask in the chat to repair it.",
               "gone" => "Carving takes away all of the Gone.",
               "nan" =>
                 "Clay couldn't carve the Nan: nan.body.stl has no triangles, or a corner that isn't a number"
             }

      for id <- Map.keys(failed),
          do: assert(File.read!(object_stl(dir, id)) == before[id], "#{id} kept its last STL")

      # Each failed part's render and body share a key, so trying again copies
      # neither way: not the body again, and not back when its volumes go.
      files = &~w(#{&1}.stl #{&1}.json #{&1}.body.stl #{&1}.body.json)
      kept = Map.new(Map.keys(failed), &{&1, inodes(dir, files.(&1))})
      assert {:error, ^failed} = Assembly.render(project, views: false)
      for {id, ino} <- kept, do: assert(inodes(dir, files.(id)) == ino, "#{id} was copied again")

      manifest = Assembly.manifest(project)

      # Each failed part's body rendered, so removing its volumes renders it again.
      for id <- Map.keys(failed), do: assert(object(manifest, id)["carve_failed"] == true)
      refute Map.has_key?(object(manifest, "planter"), "carve_failed")

      # 24 openings, the widest 23 mm across.
      assert object(manifest, "planter")["warnings"] == [
               "Clay closed a 23 mm opening in the Planter's surface before carving it: check it looks right."
             ]

      assert object(manifest, "flipped")["warnings"] == [
               "Clay turned the Flipped's surface right side out before carving it."
             ]

      assert_in_delta Stl.stats(object_stl(dir, "flipped")).volume_mm3, 8000 - 84.4, 7.9

      scene!(dir, "", parts)
      assert {:ok, _} = Assembly.render(project, views: false)

      for {id, ino} <- kept do
        assert inodes(dir, ~w(#{id}.stl #{id}.json)) == Map.take(ino, ~w(#{id}.stl #{id}.json)),
               "#{id} was copied back"
      end

      assert Path.wildcard(Path.join(dir, ".clay/out/objects/*.body.*")) == []
    end
  end

  describe "caching" do
    @describetag :openscad

    test "the first volume costs only the bake, moving it only the bake, moving the part nothing, and removing it puts the part back",
         %{dir: dir} do
      scad = """
      include <.clay/clay.scad>
      clay_anchor("top", [0, 0, 20]);
      translate([-10, -10, 0]) cube(20);
      """

      project = scene!(dir, scad, [stand()])
      assert {:ok, _} = Assembly.render(project, views: false)
      eval_key = read_json(dir, "stand.eval.json")["key"]
      body_key = sidecar(dir, "stand")["key"]
      uncut = File.read!(object_stl(dir, "stand"))

      # A render of the body from here on would write its sidecar without this.
      write_json(dir, "stand.json", Map.put(sidecar(dir, "stand"), "marker", true))

      scene!(dir, scad, [stand(), hole("stand_hole", @d6)])
      assert {:ok, _} = Assembly.render(project, views: false)

      assert read_json(dir, "stand.eval.json")["key"] == eval_key
      assert %{"key" => ^body_key, "marker" => true} = read_json(dir, "stand.body.json")
      assert File.read!(object_stl(dir, "stand.body")) == uncut
      final = sidecar(dir, "stand")
      assert final["body_key"] == body_key
      assert final["key"] != body_key
      refute File.read!(object_stl(dir, "stand")) == uncut
      assert File.regular?(Path.join(dir, ".clay/out/gen/stand.compose.json"))

      body = inodes(dir, ~w(stand.body.stl stand.body.json))

      assert {:ok, _} =
               Scene.update_object(project, "stand_hole", %{
                 "transform" => %{"translate" => [2, 0, -0.2]}
               })

      assert {:ok, _} = Assembly.render(project, views: false)
      assert inodes(dir, ~w(stand.body.stl stand.body.json)) == body
      assert read_json(dir, "stand.body.json")["key"] == body_key
      moved = sidecar(dir, "stand")["key"]
      assert moved != final["key"]

      files = inodes(dir, ~w(stand.stl stand.json stand.body.stl stand.body.json))
      # No part needs a holes render before adds.
      File.write!(Path.join(dir, ".clay/out/objects/stand.holes.stl"), "solid holes")
      File.write!(Path.join(dir, ".clay/out/gen/stand.holes.scad"), "clay_holes();\n")

      assert {:ok, _} =
               Scene.update_object(project, "stand", %{
                 "transform" => %{"translate" => [50, 0, 0], "rotate" => [0, 0, 90]}
               })

      assert {:ok, _} = Assembly.render(project, views: false)
      assert inodes(dir, ~w(stand.stl stand.json stand.body.stl stand.body.json)) == files
      assert sidecar(dir, "stand")["key"] == moved
      assert Path.wildcard(Path.join(dir, ".clay/out/{objects,gen}/stand.holes.*")) == []

      assert {:ok, _} = Scene.remove_object(project, "stand_hole")
      assert {:ok, _} = Assembly.render(project, views: false)
      assert File.read!(object_stl(dir, "stand")) == uncut
      assert sidecar(dir, "stand")["key"] == body_key

      assert Path.wildcard(Path.join(dir, ".clay/out/{objects,gen}/stand.{body,compose}.*")) ==
               []
    end

    test "a project without volumes renders and caches as it always did", %{dir: dir} do
      # The golden project: a part that carves a mesh fixture with clay_negative, and a primitive.
      File.write!(Path.join(dir, "tape.stl"), stl(cube([-5, -5, 0], [5, 5, 10])))

      scad = """
      include <.clay/clay.scad>
      difference() {
        translate([-10, -10, 0]) cube(20);
        clay_negative("tape");
      }
      """

      project =
        scene!(dir, scad, [
          stand(),
          %{
            "id" => "tape",
            "role" => "fixture",
            "source" => %{"type" => "mesh", "file" => "tape.stl"},
            "parent" => "stand",
            "transform" => %{"translate" => [0, 0, 12]}
          },
          %{
            "id" => "peg",
            "role" => "context",
            "source" => Map.put(@d6, "type", "primitive"),
            "transform" => %{"translate" => [30, 0, 0]}
          }
        ])

      assert {:ok, result} = Assembly.render(project, views: false)

      # The primitive's source and key are byte for byte what builds before volumes made:
      # primitive_body/2 is the only render text volumes changed. The rest is pinned only
      # to hold from one render to the next.
      assert File.read!(Path.join(dir, ".clay/out/gen/peg.scad")) ==
               "$fa = 3;\n$fs = 0.5;\ncylinder(d = 6, h = 3.2);\n"

      assert sidecar(dir, "peg")["key"] == @golden_peg_key

      out = Path.wildcard(Path.join(dir, ".clay/out/{objects,gen,negative}/*"))
      refute Enum.any?(out, &(&1 =~ ~r/\.(body|holes|compose)\./))
      refute Enum.any?(result.manifest["objects"], &Map.has_key?(&1, "volume"))

      stats = Map.new(out, &{&1, File.stat!(&1)})
      assert {:ok, _} = Assembly.render(project, views: false)
      assert Path.wildcard(Path.join(dir, ".clay/out/{objects,gen,negative}/*")) == out

      for {path, stat} <- stats,
          do: assert(File.stat!(path).inode == stat.inode, "#{path} was written again")
    end
  end

  describe "anchors" do
    @describetag :openscad

    test "a carve whose anchor is gone fails its part and cuts nothing at the origin", %{dir: dir} do
      scad = fn anchor? ->
        """
        include <.clay/clay.scad>
        #{if anchor?, do: ~s{clay_anchor("base", [5, 0, 0]);}}
        translate([-10, -10, 0]) cube(20);
        """
      end

      pinned = hole("stand_hole", @d6, %{"anchor" => "base"})
      project = scene!(dir, scad.(true), [stand(), pinned])
      assert {:ok, _} = Assembly.render(project, views: false)
      cut = File.read!(object_stl(dir, "stand"))

      File.write!(Path.join(dir, "stand.scad"), scad.(false))
      assert {:error, failed} = Assembly.render(project, views: false)

      assert failed == %{
               "stand" =>
                 "Hole lost its spot: the Stand no longer has a Base anchor. Pin it again, or ask in the chat to put the anchor back."
             }

      assert File.read!(object_stl(dir, "stand")) == cut
      assert sidecar(dir, "stand")["body_key"] != read_json(dir, "stand.body.json")["key"]

      assert {:ok, _} = Scene.update_object(project, "stand_hole", %{"anchor" => "arm"})

      assert {:error,
              %{"stand" => "Hole lost its spot: the Stand no longer has an Arm anchor." <> _}} =
               Assembly.render(project, views: false)

      assert File.read!(object_stl(dir, "stand")) == cut
    end

    test "a part that has never carved evaluates with its body's boxes, so its cache holds", %{
      dir: dir
    } do
      scad = """
      include <.clay/clay.scad>
      b = clay_box("tool");
      translate([-10, -10, 0]) cube(20);
      """

      tool = %{
        "id" => "tool",
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [4, 4, 4]},
        "transform" => %{"translate" => [30, 0, 0]}
      }

      project = scene!(dir, scad, [stand(), tool, hole("stand_hole", @d6, %{"anchor" => "nope"})])

      assert {:error, %{"stand" => "Hole lost its spot" <> _}} =
               Assembly.render(project, views: false)

      refute File.exists?(object_stl(dir, "stand"))
      eval = inodes(dir, ~w(stand.eval.json))

      assert {:error, %{"stand" => "Hole lost its spot" <> _}} =
               Assembly.render(project, views: false)

      assert inodes(dir, ~w(stand.eval.json)) == eval
    end

    test "a carve on an anchor made from clay_box renders once that box settles", %{dir: dir} do
      # On a first render the anchors pass knows no boxes, so the corner appears only once the
      # body's render has measured the tool.
      scad = """
      include <.clay/clay.scad>
      b = clay_box("tool");
      if (!is_undef(b)) clay_anchor("corner", [b[1][0], b[1][1], 20]);
      translate([-30, -30, 0]) cube([60, 60, 20]);
      """

      tool = %{
        "id" => "tool",
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 5]},
        "transform" => %{"translate" => [10, 10, 0]}
      }

      pinned =
        hole("stand_hole", @d6, %{
          "anchor" => "corner",
          "transform" => %{"translate" => [0, 0, -3]}
        })

      project = scene!(dir, scad, [stand(), tool, pinned])

      assert {:ok, result} = Assembly.render(project, views: false)
      assert_in_delta sidecar(dir, "stand")["volumes"]["stand_hole"]["removed_mm3"], 84.4, 0.844
      assert result.objects["stand"].warnings == []
    end

    test "a glob anchor is refused", %{dir: dir} do
      project = scene!(dir, @box, [stand(), hole("stand_hole", @d6, %{"anchor" => "magnet_*"})])
      assert {:error, %{"scene" => msg}} = Assembly.render(project, views: false)
      assert msg =~ "stand_hole: a volume can't use a glob anchor (magnet_*) yet"
    end
  end

  describe "what changed" do
    @describetag :openscad

    test "a slider that seals a carve says so in that render's result, once", %{dir: dir} do
      scad = """
      h = 20; // [10:40]
      translate([-10, -10, 0]) cube([20, 20, h]);
      """

      project = scene!(dir, scad, [stand(), hole("stand_hole", @d6, at([0, 0, 17.2]))])
      assert {:ok, result} = Assembly.render(project, views: false)
      assert result.objects["stand"].changed == []
      assert result.objects["stand_hole"].warnings == []

      assert :ok = Studio.set_params(project, %{"h" => 30})
      assert {:ok, result} = Assembly.render(project, views: false)

      assert %{"id" => "stand_hole", "field" => "sealed", "was" => false, "now" => true} in result.objects[
               "stand"
             ].changed

      assert [sealed] = result.objects["stand_hole"].warnings
      assert sealed =~ "Sealed inside the Stand"

      assert {:ok, result} = Assembly.render(project, views: false)
      assert result.objects["stand"].changed == []
      assert result.objects["stand_hole"].warnings == [sealed]
    end

    test "is still said when another part settles in a second round", %{dir: dir} do
      # The board's corner comes from the tool's box, so moving the tool renders everything twice.
      File.write!(Path.join(dir, "board.scad"), """
      include <.clay/clay.scad>
      b = clay_box("tool");
      clay_anchor("corner", is_undef(b) ? [0, 0, 0] : [b[1][0], b[1][1], 2]);
      cube([10, 10, 2]);
      """)

      scad = """
      h = 20; // [10:40]
      translate([-10, -10, 0]) cube([20, 20, h]);
      """

      board = %{
        "id" => "board",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "board.scad"},
        "transform" => %{"translate" => [100, 0, 0]}
      }

      tool = %{
        "id" => "tool",
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 10, 5]},
        "parent" => "board",
        "transform" => %{"translate" => [30, 40, 0]}
      }

      flag = %{
        "id" => "flag",
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [2, 2, 2]},
        "parent" => "board",
        "anchor" => "corner"
      }

      objects = [stand(), hole("stand_hole", @d6, at([0, 0, 17.2])), board, tool, flag]
      project = scene!(dir, scad, objects)
      assert {:ok, first} = Assembly.render(project, views: false)

      assert Enum.map([3, 7, 11], &Enum.at(first.anchors["board"]["corner"], &1)) == [
               40.0,
               45.0,
               2.0
             ]

      assert Enum.at(object(first.manifest, "flag")["matrix"], 3) == 140.0
      assert Enum.at(object(first.manifest, "flag")["matrix"], 7) == 45.0

      assert :ok = Studio.set_params(project, %{"h" => 30}, "stand")

      assert {:ok, _} =
               Scene.update_object(project, "tool", %{
                 "transform" => %{"translate" => [50, 40, 0]}
               })

      assert {:ok, result} = Assembly.render(project, views: false)

      assert Enum.map([3, 7, 11], &Enum.at(result.anchors["board"]["corner"], &1)) == [
               60.0,
               45.0,
               2.0
             ]

      assert result.objects["board"].warnings == []
      assert Enum.at(object(result.manifest, "flag")["matrix"], 3) == 160.0
      assert Enum.at(object(result.manifest, "flag")["matrix"], 7) == 45.0

      assert %{"id" => "stand_hole", "field" => "sealed", "was" => false, "now" => true} in result.objects[
               "stand"
             ].changed
    end
  end

  defp project(dir),
    do: %Project{slug: "zt_compose_test", dir: dir, title: "test", main: "stand.scad"}

  # Writes the parts' source, stand.scad, and `.clay/scene.json`.
  defp scene!(dir, scad, objects) do
    File.write!(Path.join(dir, "stand.scad"), scad)
    File.mkdir_p!(Path.join(dir, ".clay"))
    scene = %{"version" => 1, "objects" => objects}
    File.write!(Path.join(dir, ".clay/scene.json"), Jason.encode!(scene))
    project(dir)
  end

  defp stand(attrs \\ %{}) do
    source = %{"type" => "scad", "file" => "stand.scad"}
    Map.merge(%{"id" => "stand", "name" => "Stand", "role" => "part", "source" => source}, attrs)
  end

  defp mesh_part(id, name, file),
    do: %{
      "id" => id,
      "name" => name,
      "role" => "part",
      "source" => %{"type" => "mesh", "file" => file}
    }

  # A carve on the Stand, 0.2 mm proud of its base unless `attrs` say otherwise.
  defp hole(id, shape, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "name" => "Hole",
        "role" => "volume",
        "volume" => %{"kind" => "carve"},
        "source" => Map.put(shape, "type", "primitive"),
        "parent" => "stand",
        "transform" => %{"translate" => [0, 0, -0.2]}
      },
      attrs
    )
  end

  # An add on the Stand: a box block.
  defp block(id, size, attrs \\ %{}) do
    shape = %{"shape" => "box", "size" => size}
    hole(id, shape, Map.merge(%{"name" => "Block", "volume" => %{"kind" => "add"}}, attrs))
  end

  defp fixture(id, size, attrs) do
    Map.merge(
      %{
        "id" => id,
        "name" => String.capitalize(id),
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => size},
        "parent" => "stand",
        "clearance" => 0.5
      },
      attrs
    )
  end

  # A 6 x 2 magnet on the Stand's top, holing nothing unless `attrs` say so.
  defp magnet(id, attrs) do
    Map.merge(
      %{
        "id" => id,
        "role" => "hardware",
        "source" => %{"type" => "hardware", "item" => "magnet_6x2"},
        "parent" => "stand",
        "transform" => %{"translate" => [0, 0, 20]}
      },
      attrs
    )
  end

  defp at(translate), do: %{"transform" => %{"translate" => translate}}

  defp object(manifest, id), do: Enum.find(manifest["objects"], &(&1["id"] == id))

  defp object_stl(dir, id), do: Path.join(dir, ".clay/out/objects/#{id}.stl")
  defp sidecar(dir, id), do: read_json(dir, "#{id}.json")

  defp read_json(dir, name),
    do: Jason.decode!(File.read!(Path.join(dir, ".clay/out/objects/#{name}")))

  defp write_json(dir, name, map),
    do: File.write!(Path.join(dir, ".clay/out/objects/#{name}"), Jason.encode!(map))

  defp inodes(dir, names),
    do: Map.new(names, &{&1, File.stat!(Path.join(dir, ".clay/out/objects/#{&1}")).inode})

  # The 12 triangles of a box from `lo` to `hi`, facing out.
  defp cube(lo \\ [-10, -10, 0], hi \\ [10, 10, 20]) do
    v = fn x, y, z ->
      Enum.zip_with([[x, y, z], lo, hi], fn [t, a, b] -> if t == 0, do: a, else: b end)
    end

    quads = [
      {v.(0, 0, 0), v.(0, 1, 0), v.(1, 1, 0), v.(1, 0, 0)},
      {v.(0, 0, 1), v.(1, 0, 1), v.(1, 1, 1), v.(0, 1, 1)},
      {v.(0, 0, 0), v.(1, 0, 0), v.(1, 0, 1), v.(0, 0, 1)},
      {v.(0, 1, 0), v.(0, 1, 1), v.(1, 1, 1), v.(1, 1, 0)},
      {v.(0, 0, 0), v.(0, 0, 1), v.(0, 1, 1), v.(0, 1, 0)},
      {v.(1, 0, 0), v.(1, 1, 0), v.(1, 1, 1), v.(1, 0, 1)}
    ]

    Enum.flat_map(quads, fn {a, b, c, d} -> [{a, b, c}, {a, c, d}] end)
  end

  defp shift([x, y, z], dx), do: [x + dx, y, z]

  # A binary STL of `triangles`, corners bit for bit; a corner :nan is not a number.
  defp stl(triangles) do
    facets =
      for {a, b, c} <- triangles, into: <<>> do
        points = for p <- [a, b, c], into: <<>>, do: corner(p)
        <<0::size(96), points::binary, 0::little-16>>
      end

    [String.duplicate(" ", 80), <<length(triangles)::little-32>>, facets]
  end

  defp corner(:nan), do: :binary.copy(<<0, 0, 192, 127>>, 3)
  defp corner(xyz), do: for(x <- xyz, into: <<>>, do: <<x * 1.0::little-float-32>>)
end
