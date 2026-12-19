defmodule Clay.HardwareTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.{Assembly, Hardware, Project, Scene}
  alias Clay.Hardware.Holes
  alias Clay.Scene.Math

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-hardware-test-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    %{dir: dir}
  end

  defp project(dir, scad \\ "cube(10);\n") do
    File.write!(Path.join(dir, "plate.scad"), scad)
    %Project{slug: "zt_hardware_test", dir: dir, title: "Plate", main: "plate.scad"}
  end

  defp part(id, extra \\ %{}),
    do:
      Map.merge(
        %{"id" => id, "role" => "part", "source" => %{"type" => "scad", "file" => "plate.scad"}},
        extra
      )

  defp screws(extra \\ %{}) do
    Map.merge(
      %{
        "id" => "screws",
        "role" => "hardware",
        "source" => %{"type" => "hardware", "item" => "m3_shcs", "length" => 12},
        "parent" => "lid",
        "anchor" => "screw_*",
        "holes" => %{"lid" => "counterbore", "base" => "tap"}
      },
      extra
    )
  end

  defp errors(objects, joints \\ []) do
    case Scene.validate(Scene.from_map(%{"objects" => objects, "joints" => joints})) do
      :ok -> ""
      {:error, msg} -> msg
    end
  end

  defp anchor(x, y, z), do: Math.from_transform(%{"translate" => [x, y, z]})

  describe "catalog" do
    test "has every kind the agent needs, each with its default holes among its features" do
      items = Hardware.catalog()["items"]
      kinds = items |> Enum.map(& &1["kind"]) |> MapSet.new()

      assert MapSet.subset?(
               MapSet.new(~w(screw wood_screw nut washer insert magnet bearing pin spring)),
               kinds
             )

      for id <-
            ~w(m2_shcs m6_flat m3_button wood8_flat m3_insert m5_insert m3_nut m3_washer magnet_6x3 bearing_608 bearing_625 dowel_4 filament_pin spring_compression) do
        assert %{"features" => features, "default_holes" => defaults} = Hardware.item(id), id
        assert Enum.all?(defaults, &Map.has_key?(features, &1)), id
      end

      assert Map.keys(Hardware.materials()) |> Enum.sort() == ~w(abs petg pla pla_matte)
      matte = Hardware.materials()["pla_matte"]
      assert matte["e_mpa"] < Hardware.materials()["pla"]["e_mpa"]
      assert matte["mu_low"] == 0
    end

    test "a length must be a stock length, and the error names the nearest ones" do
      assert Hardware.source_errors(%{"item" => "m3_shcs", "length" => 12}) == []

      assert [msg] = Hardware.source_errors(%{"item" => "m3_shcs", "length" => 13})
      assert msg =~ "M3 x 13 isn't a stock length"
      assert msg =~ "12 or 14"

      assert [_] = Hardware.source_errors(%{"item" => "m3_shcs"})
      assert [_] = Hardware.source_errors(%{"item" => "m3_insert", "length" => 5})
      assert [msg] = Hardware.source_errors(%{"item" => "m3_bolt"})
      assert msg =~ "isn't in the hardware catalog"

      assert [_] =
               Hardware.source_errors(%{
                 "item" => "spring_compression",
                 "params" => %{"pitch" => 1}
               })
    end

    test "titles, labels and a spring's derived values" do
      assert Hardware.title(%{"item" => "m3_shcs", "length" => 12}) ==
               "M3 x 12 mm socket head cap screw"

      assert Hardware.title(%{"item" => "wood8_flat", "length" => 31.75}) ==
               "#8 x 1-1/4 in flat head wood screw"

      assert Hardware.label(%{"item" => "m3_shcs", "length" => 12}, 8) == "8 × M3 x 12 SHCS"
      assert Hardware.label(%{"item" => "m3_insert"}, 4) == "4 × M3 insert"

      p = Hardware.params(%{"item" => "spring_compression", "params" => %{"coils" => 8}})
      assert p["od"] == 6 and p["coils"] == 8
      assert_in_delta p["solid_length"], 0.6 * 10, 1.0e-9
      # k = G d^4 / (8 D^3 n) = 79000 * 0.1296 / (8 * 157.464 * 8)
      assert_in_delta p["rate_n_mm"], 1.0161, 1.0e-3
    end
  end

  describe "scene validation" do
    test "hardware needs a parent, holes in parts, and features of its item" do
      ok = [part("lid"), part("base"), screws()]
      assert errors(ok) == ""

      msg = errors([part("lid"), screws(%{"parent" => nil, "anchor" => nil})])
      assert msg =~ "hardware needs a parent"
      assert msg =~ ~s(holes key "base" must be a part)

      msg = errors([part("lid"), part("base"), screws(%{"holes" => %{"lid" => "insert"}})])
      assert msg =~ ~s(holes.lid: "insert" isn't a feature of m3_shcs)

      assert errors([part("lid"), part("base"), screws(%{"tolerance" => 2})]) =~ "tolerance"
      assert errors([part("lid", %{"holes" => %{}})]) =~ "only hardware takes holes"
    end

    test "print is for parts and is checked key by key" do
      assert errors([
               part("lid", %{
                 "print" => %{
                   "rotate" => [0, 90, 0],
                   "plate" => "Roof",
                   "material" => "petg",
                   "test" => true
                 }
               })
             ]) == ""

      msg =
        errors([
          part("lid", %{
            "print" => %{"rotate" => [0, 90], "plate" => "", "material" => "wood", "speed" => 1}
          })
        ])

      assert msg =~ "print.rotate must be 3 numbers"
      assert msg =~ "print.plate"
      assert msg =~ "print.material must be one of abs, petg, pla"
      assert msg =~ "print doesn't take speed"

      assert errors([part("lid"), part("base"), screws(%{"print" => %{}})]) =~
               "only parts take print"
    end

    test "joints and print round-trip through scene.json, joints only when there are any", %{
      dir: dir
    } do
      project = project(dir)

      joint = %{
        "id" => "lid_fix",
        "type" => "screw",
        "a" => "lid",
        "b" => "base",
        "hardware" => ["screws"],
        "purpose" => "Holds the lid."
      }

      scene =
        Scene.from_map(%{
          "objects" => [part("lid", %{"print" => %{"plate" => "Lids"}}), part("base"), screws()],
          "joints" => [joint]
        })

      assert :ok = Scene.save(project, scene)
      json = project |> Scene.path() |> File.read!() |> Jason.decode!()
      assert json["joints"] == [joint]
      assert hd(json["objects"])["print"] == %{"plate" => "Lids"}
      refute Map.has_key?(Enum.at(json["objects"], 1), "print")

      assert {:ok, read} = Scene.read(project)
      assert read.joints == [joint]
      assert Scene.get(read, "screws").holes == %{"lid" => "counterbore", "base" => "tap"}

      assert {:ok, []} = Scene.change_joints(project, fn _ -> {:ok, []} end)
      refute project |> Scene.path() |> File.read!() |> Jason.decode!() |> Map.has_key?("joints")
    end

    test "removing an object drops it from joints and from hardware holes", %{dir: dir} do
      project = project(dir)

      joints = [
        %{
          "id" => "lid_fix",
          "type" => "press",
          "a" => "lid",
          "b" => "base",
          "hardware" => ["screws"],
          "purpose" => "p"
        },
        %{"id" => "base_glue", "type" => "glue", "a" => "base", "b" => "foot", "purpose" => "p"}
      ]

      :ok =
        Scene.save(
          project,
          Scene.from_map(%{
            "objects" => [part("lid"), part("base"), part("foot"), screws()],
            "joints" => joints
          })
        )

      # A screw joint can't lose its last screws: the joint must change first.
      screw_joint = %{
        "id" => "s",
        "type" => "screw",
        "a" => "lid",
        "b" => "base",
        "hardware" => ["screws"],
        "purpose" => "p"
      }

      {:ok, _} = Scene.change_joints(project, &{:ok, &1 ++ [screw_joint]})
      assert {:error, msg} = Scene.remove_object(project, "screws", %{})
      assert msg =~ "s: a screw joint needs hardware"
      {:ok, _} = Scene.change_joints(project, &{:ok, Enum.reject(&1, fn j -> j["id"] == "s" end)})

      {:ok, _} = Scene.remove_object(project, "screws", %{})

      assert [%{"id" => "lid_fix", "hardware" => []}, %{"id" => "base_glue"}] =
               Scene.load(project).joints

      {:ok, _} = Scene.remove_object(project, "foot", %{})
      assert [%{"id" => "lid_fix"}] = Scene.load(project).joints

      :ok =
        Scene.save(project, %{
          Scene.load(project)
          | objects: Scene.load(project).objects ++ [Scene.Object.from_map(screws())]
        })

      {:ok, _} = Scene.remove_object(project, "base", %{})
      assert Scene.get(Scene.load(project), "screws").holes == %{"lid" => "counterbore"}
      assert Scene.load(project).joints == []
    end
  end

  test "removing the piece a retaining joint names drops it from retained_by", %{dir: dir} do
    project = project(dir)

    joints = [
      %{"id" => "click", "type" => "glue", "a" => "clip", "b" => "base", "purpose" => "p"},
      %{
        "id" => "lid_slide",
        "type" => "slide",
        "a" => "lid",
        "b" => "base",
        "axis" => [0, -1, 0],
        "removable" => true,
        "retained_by" => "gravity",
        "purpose" => "p"
      }
    ]

    :ok =
      Scene.save(
        project,
        Scene.from_map(%{
          "objects" => [part("lid"), part("base"), part("clip")],
          "joints" => joints
        })
      )

    # A detent on the lid would be the usual retainer; any joint whose `a` is the lid works.
    {:ok, _} =
      Scene.change_joints(project, fn js ->
        {:ok,
         [
           %{"id" => "catch", "type" => "glue", "a" => "lid", "b" => "clip", "purpose" => "p"}
           | Enum.map(
               js,
               &if(&1["id"] == "lid_slide", do: Map.put(&1, "retained_by", "catch"), else: &1)
             )
         ]}
      end)

    {:ok, _} = Scene.remove_object(project, "clip", %{})
    assert [%{"id" => "lid_slide"} = slide] = Scene.load(project).joints
    refute Map.has_key?(slide, "retained_by")
  end

  describe "copies" do
    defp lid_anchors do
      %{
        "lid" => %{
          "screw_10" => anchor(10, 0, 0),
          "screw_2" => anchor(2, 0, 0),
          "screw_1" => anchor(1, 0, 0),
          "seat" => anchor(0, 0, 5)
        }
      }
    end

    test "a glob anchor gives one copy per match in natural order; world_matrix is the first" do
      scene =
        Scene.from_map(%{
          "objects" => [part("lid", %{"transform" => %{"translate" => [0, 0, 100]}}), screws()]
        })

      xs =
        for m <- Scene.instance_matrices(scene, "screws", lid_anchors()),
            do: hd(Math.transform_point(m, [0, 0, 0]))

      assert xs == [1.0, 2.0, 10.0]

      assert Scene.world_matrix(scene, "screws", lid_anchors()) ==
               hd(Scene.instance_matrices(scene, "screws", lid_anchors()))

      assert Scene.anchor_names(lid_anchors(), "lid", "screw_*") == ~w(screw_1 screw_2 screw_10)
    end

    test "hardware pinned to hardware has a copy under each copy of its parent" do
      washers = %{
        "id" => "washers",
        "role" => "hardware",
        "source" => %{"type" => "hardware", "item" => "m3_washer"},
        "parent" => "screws",
        "transform" => %{"translate" => [0, 0, -3]}
      }

      scene = Scene.from_map(%{"objects" => [part("lid"), screws(), washers]})

      points =
        for m <- Scene.instance_matrices(scene, "washers", lid_anchors()),
            do: Math.transform_point(m, [0, 0, 0])

      assert points == [[1.0, 0.0, -3.0], [2.0, 0.0, -3.0], [10.0, 0.0, -3.0]]
    end

    test "a glob matching nothing is a missing anchor" do
      scene = Scene.from_map(%{"objects" => [part("lid"), screws(%{"anchor" => "bolt_*"})]})
      assert Scene.missing_anchors(scene, lid_anchors()) == [{"screws", "lid", "bolt_*"}]

      assert Scene.missing_anchors(
               Scene.from_map(%{"objects" => [part("lid"), screws()]}),
               lid_anchors()
             ) == []
    end
  end

  describe "holes" do
    test "each feature type becomes the primitives of the contract, widened by the tolerance" do
      source = %{"item" => "m3_shcs", "length" => 12}

      assert Hardware.shapes(source, "counterbore", 0, nil) ==
               [["cyl", 3.5, -62, 0, nil], ["cyl", 6.5, 0, 50, nil]]

      assert Hardware.shapes(source, "tap", 0.2, nil) == [["cyl", 2.7, -13.0, 50, nil]]

      assert Hardware.shapes(%{"item" => "m3_insert"}, "insert", 0, nil) == [
               ["cyl", 4.0, -6.7, 50, nil]
             ]

      assert [["hex", 5.8, -2.7, 0], ["hex", 5.8, -50, -2.7]] =
               Hardware.shapes(%{"item" => "m3_nut"}, "trap", 0, nil)

      assert [["hexslot", 5.8, -2.7, 0, 50]] =
               Hardware.shapes(%{"item" => "m3_nut"}, "slot", 0, nil)

      assert [["cyl", 4.05, -8.5, 8.5, nil]] =
               Hardware.shapes(%{"item" => "dowel_4", "length" => 16}, "press", 0, nil)

      assert [["cyl", 6.6, 0, 50, nil]] =
               Hardware.shapes(%{"item" => "spring_compression"}, "pocket", 0, nil)

      [_, ["cone", d0, d1, z0, 0, nil], _] =
        Hardware.shapes(%{"item" => "m3_flat", "length" => 10}, "countersink", 0, nil)

      assert {d0, d1} == {3.5, 7.12}
      assert_in_delta z0, -(7.12 - 3.5) / 2, 1.0e-4
    end

    test "rows place each copy in the part's frame, with a teardrop when the hole lies down as printed" do
      bolt = %{
        "id" => "bolt",
        "role" => "hardware",
        "source" => %{"type" => "hardware", "item" => "m3_shcs", "length" => 16},
        "parent" => "arm",
        "anchor" => "bolt",
        "holes" => %{"arm" => "clearance", "base" => "relief"}
      }

      anchors = %{
        "arm" => %{
          "bolt" => Math.from_transform(%{"translate" => [35, 0, 10], "rotate" => [0, 90, 0]})
        }
      }

      flat = %{"print" => %{"rotate" => [0, 90, 0]}}
      scene = Scene.from_map(%{"objects" => [part("base"), part("arm", flat), bolt]})

      [["base", "bolt", m, [["cyl", 3.5, -17.0, 50, tear]]]] =
        Holes.hole_rows(scene, anchors, "base")

      assert close(Math.transform_point(m, [0, 0, 0]), [35, 0, 10])
      # the bolt's +X points down in the world, so "up" in its frame is 180°
      assert tear == 180.0

      [["arm", "bolt", _m, [["cyl", 3.5, _, _, nil]]]] = Holes.hole_rows(scene, anchors, "arm")
      assert Holes.hole_rows(scene, anchors, "bolt") == []
    end
  end

  describe "bom" do
    test "one line per item and length over copies, glue from glue joints, and the text" do
      anchors = %{"lid" => %{"screw_1" => anchor(1, 0, 0), "screw_2" => anchor(2, 0, 0)}}

      inserts = %{
        "id" => "inserts",
        "role" => "hardware",
        "source" => %{"type" => "hardware", "item" => "m3_insert"},
        "parent" => "base",
        "holes" => %{"base" => "insert"}
      }

      more = screws(%{"id" => "more_screws", "anchor" => nil})

      wood = %{
        "id" => "mount",
        "name" => "Mount screws, exterior",
        "role" => "hardware",
        "parent" => "base",
        "source" => %{"type" => "hardware", "item" => "wood8_flat", "length" => 25.4}
      }

      scene =
        Scene.from_map(%{
          "objects" => [part("lid"), part("base"), screws(), more, inserts, wood],
          "joints" => [
            %{
              "id" => "foot_glue",
              "type" => "glue",
              "a" => "lid",
              "b" => "base",
              "purpose" => "p"
            }
          ]
        })

      lines = Hardware.Bom.lines(scene, anchors)
      assert [screw, wood_line, insert, glue] = lines

      assert %{
               "item" => "m3_shcs",
               "count" => 3,
               "objects" => ["screws", "more_screws"],
               "tool" => "2.5 mm hex key"
             } = screw

      assert wood_line["buy"] == "#8 x 1 in flat head exterior wood screw"
      assert insert["count"] == 1
      assert %{"item" => "glue", "count" => 1, "objects" => ["foot_glue"]} = glue

      text = Hardware.bom_text(lines, "Plate")

      assert text =~
               "Hardware to buy for Plate:\n- 3 × M3 x 12 mm socket head cap screw, ISO 4762 / DIN 912, A2 stainless (screws, more_screws)"

      assert text =~
               "Tools: 2.5 mm hex key, #2 Phillips screwdriver, soldering iron with an insert tip."

      assert Hardware.bom_text([]) == "No hardware to buy."

      # The mount screws say the design goes outdoors: Bambu's carbon steel M3 x 12
      # (AA038) is flagged, not bought; the stainless one comes from a search.
      assert screw["outdoor"]

      assert %{"vendor" => "amazon", "url" => "https://www.amazon.com/s?k=" <> _} =
               screw["buy_from"]

      assert screw["note"] =~ "Bambu AA038 is carbon steel, which rusts"
      assert %{"vendor" => "mcmaster", "code" => "94459A140"} = insert["buy_from"]
      assert text =~ "  Buy: McMaster-Carr 94459A140: https://www.mcmaster.com/94459A140/"
    end

    test "indoors, Bambu's part is bought by the pack, and says how it differs" do
      lines =
        Hardware.Bom.lines(
          Scene.from_map(%{"objects" => [part("lid"), part("base"), screws()]}),
          %{"lid" => Map.new(1..21, &{"screw_#{&1}", anchor(&1, 0, 0)})}
        )

      assert [%{"count" => 21, "packs" => 2, "outdoor" => false} = line] = lines

      assert %{"vendor" => "bambu", "code" => "AA038", "pack" => 20, "fit" => "close"} =
               line["buy_from"]

      assert line["buy_from"]["url"] =~ "us.store.bambulab.com/products/"
      assert line["note"] == "Bambu AA038 is carbon steel, not A2 stainless."
      assert Clay.Hardware.Sources.packs_text(line) == "2 packs of 20, $2.36"
      assert Enum.map(line["sources"], & &1["vendor"]) == ["bambu", "amazon"]
    end
  end

  describe "render and check" do
    @describetag :openscad

    # A 30 x 20 x 6 plate on a 30 x 20 x 10 block, held by two M3 x 12 screws.
    @plate """
    include <.clay/clay.scad>
    part = "lid";
    if (part == "lid") for (i = [0 : 1]) clay_anchor(str("screw_", i + 1), [i == 0 ? -8 : 8, 0, 3]);
    if (part == "lid") difference() { translate([-15, -10, 0]) cube([30, 20, 6]); clay_holes(); }
    else difference() { translate([-15, -10, -10]) cube([30, 20, 10]); clay_holes(); }
    """

    test "holes are carved, copies reach the manifest, and the check finds what grips the screws",
         %{dir: dir} do
      project = project(dir, @plate)

      base =
        part("base", %{
          "source" => %{
            "type" => "scad",
            "file" => "plate.scad",
            "defines" => %{"part" => "base"}
          }
        })

      lid =
        part("lid", %{
          "source" => %{"type" => "scad", "file" => "plate.scad", "defines" => %{"part" => "lid"}}
        })

      :ok =
        Scene.save(
          project,
          Scene.from_map(%{
            "objects" => [
              base,
              lid,
              screws(%{"holes" => %{"lid" => "counterbore", "base" => "clearance"}})
            ]
          })
        )

      assert {:ok, %{manifest: manifest, objects: objects}} =
               Assembly.render(project, views: false)

      row = Enum.find(manifest["objects"], &(&1["id"] == "screws"))

      assert row["hardware"] == %{
               "item" => "m3_shcs",
               "length" => 12,
               "count" => 2,
               "label" => "2 × M3 x 12 SHCS"
             }

      assert [first, second] = row["instances"]
      assert close(Math.transform_point(first, [0, 0, 0]), [0, 0, 0])
      assert close(Math.transform_point(second, [0, 0, 0]), [16, 0, 0])
      # two counterbored clearance holes out of a 30 x 20 x 6 plate
      assert objects["lid"].stats["volume_mm3"] <
               3600 - 2 * (:math.pi() * 1.75 ** 2 * 3) - 2 * (:math.pi() * 3.25 ** 2 * 3) + 5

      assert {:ok, %{"issues" => issues}} = Hardware.check(project)

      assert ["no_thread"] =
               issues |> Enum.filter(&(&1["severity"] == "error")) |> Enum.map(& &1["code"])

      {:ok, _} =
        Scene.update_object(project, "screws", %{
          "holes" => %{"lid" => "counterbore", "base" => "tap"},
          "source" => %{"length" => 10}
        })

      {:ok, _} = Assembly.render(project, views: false)
      assert {:ok, %{"issues" => [], "fasteners" => [f | _]}} = Hardware.check(project)
      assert %{"engage_mm" => engage} = Enum.find(f["parts"], &(&1["id"] == "base"))
      assert_in_delta engage, 7.0, 0.3
    end
  end

  defp close(a, b), do: Enum.zip(a, b) |> Enum.all?(fn {x, y} -> abs(x - y) < 1.0e-6 end)
end
