defmodule Clay.ExportTest do
  use Clay.DataCase, async: true
  @moduletag area: :print

  alias Clay.{Export, Project, Scene}
  alias Clay.Export.Spec
  alias Clay.MCP.Tools.Export, as: Tools
  alias Clay.Scene.Object

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-export-test-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)

    on_exit(fn ->
      Clay.History.settle()
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  describe "Spec.part/4" do
    test "gives captive pockets and flex beams in the part's own frame", %{dir: dir} do
      scene = %Scene{
        objects: [
          Object.from_map(%{
            "id" => "box",
            "name" => "Box",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "box.scad"},
            "color" => "#10b981",
            "transform" => %{"translate" => [100, 0, 0]},
            "print" => %{"plate" => "Boxes", "material" => "petg"}
          }),
          Object.from_map(%{
            "id" => "mags",
            "name" => "Box magnets, N up",
            "role" => "hardware",
            "source" => %{"type" => "hardware", "item" => "magnet_6x3"},
            "parent" => "box",
            "anchor" => "magnet_*",
            "holes" => %{"box" => "captive"}
          })
        ],
        joints: [
          %{
            "id" => "lid_snap",
            "type" => "snap",
            "a" => "lid",
            "b" => "box",
            "flex" => %{"body" => "box", "axis" => [0, 1, 0]}
          }
        ]
      }

      anchors = %{
        "box" => %{"magnet_1" => lifted([5, 5, 29.4]), "magnet_2" => lifted([-5, 5, 29.4])}
      }

      project = %Project{slug: "zt_export_spec", dir: dir, title: "t"}

      part = Spec.part(project, scene, anchors, Scene.get(scene, "box"))

      assert part["material"] == "petg"
      assert part["plate"] == "Boxes"
      # Its magnet pockets were shaped for printing as modelled, so it isn't turned.
      assert part["rotate"] == [0, 0, 0] and part["holes_as_modelled"]
      assert part["flex"] == [%{"id" => "lid_snap", "axis" => [0, 1, 0]}]
      # Two copies on one axis are one orientation hint.
      assert [%{"feature" => "captive", "axis" => axis}] = part["holes"]
      assert_vec(axis, [0, 0, 1])

      assert [first, second] = part["captive"]
      assert_vec(first["point"], [5, 5, 29.4])
      assert_vec(second["point"], [-5, 5, 29.4])
      assert first["depth"] == 3.2
      assert first["label"] == "6x3 magnets"
      assert first["note"] == "N up"
    end

    test "parts/2 rejects ids that aren't parts" do
      scene = %Scene{
        objects: [Object.from_map(%{"id" => "a", "role" => "part", "source" => %{}})]
      }

      assert {:ok, [%Object{id: "a"}]} = Spec.parts(scene)
      assert {:error, "not printed parts of this scene: b"} = Spec.parts(scene, ["a", "b"])
    end

    test "parts/2 prints a part without its carve, which is baked into the part's STL" do
      scene =
        Scene.from_map(%{
          "objects" => [
            %{"id" => "stand", "role" => "part", "source" => %{"type" => "scad"}},
            %{
              "id" => "stand_hole",
              "role" => "volume",
              "volume" => %{"kind" => "carve"},
              "parent" => "stand",
              "source" => %{"type" => "primitive", "shape" => "cylinder", "d" => 6, "h" => 3}
            }
          ]
        })

      assert {:ok, [%Object{id: "stand"}]} = Spec.parts(scene)

      assert {:error, "not printed parts of this scene: stand_hole"} =
               Spec.parts(scene, ["stand_hole"])
    end
  end

  describe "tool text" do
    test "export_print says what each plate holds, how long it takes and where it pauses" do
      text = Tools.export_text(report())

      assert text =~
               "Exported export/box.3mf: 2 plates, 1 h 00 min, 29 g of PLA. Sliced in Bambu Studio without errors."

      assert text =~
               "Filaments: 1 Bambu Green PLA (#10b981): box; 2 Orange PLA (#f59e0b): lid, knob."

      assert text =~ "Process settings: wall_loops = 4."

      assert text =~
               "1. Box, Lid: box (as modelled, picked), lid (turned [180, 0, 0]). 48 min, 28 g. Filaments 1, 2, 120 filament changes."

      assert text =~ "2. Knob: knob (turned [180, 0, 0]). 12 min, 1 g. Filament 2."

      assert text =~ "Pauses: plate 1 at 29.6 mm: insert 4 × 6x3 magnets into box, N up."
      assert text =~ "Orientation picked by the export for box"
      assert text =~ "export/bom.md"
    end

    test "export_print says where each part sits, its pieces and which the planner moved" do
      report =
        report()
        |> update_in(["plates", Access.at(1)], fn plate ->
          plate
          |> Map.update!("objects", fn [knob] ->
            [
              Map.merge(knob, %{
                "at" => [60.25, 70.0],
                "turn_z" => 15.0,
                "custom" => true,
                "pieces" => 3
              })
            ]
          end)
          |> Map.put("moved", [%{"id" => "knob", "reason" => "overlap"}])
        end)

      text = Tools.export_text(report)

      assert text =~
               "2. Knob: knob (turned [180, 0, 0], 3 pieces, at [60.25, 70] turn_z 15 where the user put it)."

      assert text =~ "Moved to fit: knob on plate 2 sat too close to another part."
    end

    test "export_print refuses an arrangement it can't keep, before writing anything", %{
      dir: dir
    } do
      project = %Project{slug: "zt_arrange", dir: dir, title: "Arrange", main: "parts.scad"}
      File.mkdir_p!(Path.join(dir, ".clay"))
      plates = [[%{"id" => "box", "at" => [60, 70]}]]

      for {args, said} <- [
            {%{"plates" => [["box"]]}, "plates is a list of plates"},
            {%{"plates" => []}, "plates is a list of plates"},
            {%{"plates" => "pack"}, "plates is \"auto\" or"},
            {%{"plates" => plates}, "box: not printed parts"},
            {%{"plates" => plates, "printer" => "nope"}, "no printer \"nope\""},
            {%{"plates" => "auto", "printer" => "nope"}, "no printer \"nope\""},
            {%{"plates" => plates, "printer" => "a1mini"}, "the account's printer (x1c) only"}
          ] do
        assert %{isError: true, content: [%{text: text}]} =
                 Tools.run("export_print", args, project)

        assert text =~ said
      end

      refute File.exists?(Clay.Plates.custom_path(project))
    end

    test "export_print names paint slots and what the export hooks wrote" do
      report =
        report()
        |> update_in(["filaments"], fn [a, b] -> [a, Map.put(b, "painted", ["box"])] end)
        |> Map.put("extras", [
          %{"plugin" => "print_extras", "summary" => "box: wall_loops 6.", "warnings" => []}
        ])

      report =
        Map.put(report, "seams", [
          %{
            "object" => "box",
            "name" => "Box",
            "position" => "aligned",
            "note" => "Rear edge hidden by the wall."
          }
        ])

      text = Tools.export_text(report)
      assert text =~ "Expected seams on Box: aligned. Rear edge hidden by the wall."
      assert text =~ "2 Orange PLA (#f59e0b): lid, knob, paint on box."
      assert text =~ "Print extras (print_extras): box: wall_loops 6."
      refute text =~ " for the "
    end

    test "the MakerWorld sheet lists Maker's Supply codes in packs, then other parts with links",
         %{dir: dir} do
      project = %Project{slug: "box", dir: dir, title: "Box"}

      bambu = %{
        "vendor" => "bambu",
        "code" => "CA004",
        "title" => "D6x2 mm Round Magnet (20PCS)",
        "pack" => 20,
        "url" => "https://us.store.bambulab.com/products/round-magnet?id=1"
      }

      search = Clay.Hardware.Sources.amazon("Medium-viscosity cyanoacrylate glue")

      lines = [
        %{"count" => 24, "title" => "6 x 2 mm disc magnet", "buy" => "6 x 2 mm magnet"}
        |> Map.merge(%{"buy_from" => bambu, "packs" => 2, "note" => nil, "objects" => ["m"]}),
        %{"count" => 1, "title" => "Superglue", "buy" => "Medium-viscosity cyanoacrylate glue"}
        |> Map.merge(%{"buy_from" => search, "packs" => nil, "note" => nil, "objects" => ["j"]})
      ]

      sheet = Clay.Export.MakerWorld.sheet(project, report(), lines)

      assert sheet =~
               "| CA004 | 2 | 24 of 40 | D6x2 mm Round Magnet (20PCS) |  |"

      assert sheet =~
               "| Superglue | 1 | Medium-viscosity cyanoacrylate glue. Amazon search: https://www.amazon.com/s?k=Medium-viscosity+cyanoacrylate+glue |"

      [makers, other, description] =
        Enum.map(["### Maker's Supply parts", "### Other parts", "## Description"], fn h ->
          :binary.match(sheet, h) |> elem(0)
        end)

      assert makers < other and other < description
      assert sheet =~ "none yet: make the assembly guide"
      assert sheet =~ "- 24 × 6 x 2 mm magnet: Bambu CA004 https://us.store.bambulab.com/"
    end

    test "print_orientation lists the candidates, best first" do
      candidate = fn rotate, score ->
        %{
          "rotate" => rotate,
          "score" => score,
          "size_mm" => [60.0, 40.0, 6.0],
          "bed_contact_mm2" => 2400.0,
          "overhang_area_mm2" => 0.0,
          "fits_bed" => true,
          "notes" => []
        }
      end

      best = candidate.([180.0, 0.0, 0.0], -1188.0)

      text =
        Tools.orientation_text("lid", %{
          "candidates" => [best, candidate.([0.0, 0.0, 0.0], 900.0)],
          "best" => [180.0, 0.0, 0.0],
          "shown" => best,
          "current" => nil,
          "saved" => [180.0, 0.0, 0.0]
        })

      assert text =~ "Saved lid's print orientation: rotate [180, 0, 0]."

      assert text =~
               "1. rotate [180, 0, 0]: score -1188, 60 x 40 x 6 mm, 2400 mm² on the bed, no support."
    end
  end

  describe "Spec.copies/5" do
    @describetag spec: "clay.connector_printing.four_build_items"

    test "a cut connector prints its installed copy and one spare from the same entry", %{
      dir: dir
    } do
      project = %Project{slug: "copies", dir: dir, title: "Copies", main: "box.scad"}

      key =
        Object.from_map(%{
          "id" => "neck_key_1",
          "name" => "Neck key",
          "role" => "part",
          "source" => %{"type" => "mesh", "file" => "key.stl"},
          "derived" => %{"cut_role" => "connector"},
          "print" => %{
            "rotate" => [90, 0, 0],
            "material" => "petg",
            "extras" => %{"tag" => %{"note" => "hi"}}
          }
        })

      plain =
        Object.from_map(%{
          "id" => "bracket",
          "role" => "part",
          "source" => %{"type" => "mesh", "file" => "bracket.stl"},
          "print" => %{"spares" => 2}
        })

      scene = %Scene{objects: [key, plain]}

      assert [use, spare] = Spec.copies(project, scene, %{}, key, :spares)
      assert %{"id" => "neck_key_1", "copy" => 0, "copy_role" => "use"} = use
      assert %{"id" => "neck_key_1-spare-1", "copy" => 1, "copy_role" => "spare"} = spare
      assert spare["name"] == "Neck key, spare 1"
      assert spare["source_object_id"] == "neck_key_1"

      for field <- ~w(stl rotate material plate flex holes captive source_object_id),
          do: assert(spare[field] == use[field], field)

      assert [%{"id" => "neck_key_1"}] = Spec.copies(project, scene, %{}, key, :one)

      # Print extras reach both copies, so they print alike.
      assert [%{"plugin" => "tag", "objects" => objects}] = Spec.hooks(scene, [key, plain])

      assert objects == %{
               "neck_key_1" => %{"note" => "hi"},
               "neck_key_1-spare-1" => %{"note" => "hi"}
             }

      assert [%{"objects" => %{"neck_key_1" => _} = one}] = Spec.hooks(scene, [key], :one)
      assert map_size(one) == 1
      assert Spec.copy_ids(plain) == ~w(bracket bracket-spare-1 bracket-spare-2)
      assert Spec.copy_ids(plain, :one) == ["bracket"]
    end
  end

  describe "run/2" do
    @describetag :openscad
    unless Export.cli() && File.exists?(Export.cli()),
      do: @describetag(skip: "Bambu Studio isn't installed")

    @describetag timeout: to_timeout(minute: 5)

    test "writes a 3MF that Bambu Studio slices, the STLs, the BOM and a report that goes stale",
         %{dir: dir} do
      File.write!(Path.join(dir, "parts.scad"), """
      part = "base";
      if (part == "base") cube([40, 30, 10]);
      // A cap with a lip, modelled as it sits: it prints better upside down.
      else { translate([0, 0, 2]) cube([40, 30, 2]); translate([2, 2, 0]) cube([36, 26, 2]); }
      """)

      File.mkdir_p!(Path.join(dir, ".clay"))

      File.write!(
        Path.join(dir, ".clay/scene.json"),
        Jason.encode!(%{
          "version" => 1,
          "objects" => [
            scad("base", "#10b981", %{"rotate" => [0, 0, 0]}),
            # Another material, so the slice runs with two filaments on two plates
            # (small parts of one material share a plate, each in its own colour).
            scad("cap", "#f59e0b", %{"material" => "petg"})
          ]
        })
      )

      slug = "zt_export_test_#{System.unique_integer([:positive])}"
      project = %Project{slug: slug, dir: dir, title: "Two parts", main: "parts.scad"}

      assert {:ok, report} = Export.run(project)
      assert report["sliced"], inspect(report["issues"])
      assert %{"export_id" => id, "scope" => "full", "copy_policy" => "spares"} = report
      pkg = "export/#{id}"
      # Named for the title, not the folder.
      assert report["file"] == "#{pkg}/two_parts.3mf"

      assert [%{"name" => "Base"}, %{"name" => "Cap"}] =
               Enum.sort_by(report["plates"], & &1["name"])

      assert Enum.all?(report["plates"], &(&1["time_s"] > 0 and &1["grams"] > 0))
      # The cap is modelled lip down; the export turns it over so its flat top is on the bed.
      assert [%{"objects" => [%{"id" => "cap", "rotate" => rotate, "auto" => true}]}] =
               Enum.filter(report["plates"], &(&1["name"] == "Cap"))

      assert_vec(rotate, [180, 0, 0])

      for rel <- ~w(two_parts.3mf stl/base.stl stl/cap.stl bom.md bom.json makerworld.md),
          do: assert({:ok, _} = Export.package_file(project, id, rel), rel)

      assert Export.file(project) == Path.join(dir, report["file"])

      {:ok, zip} = :zip.zip_open(String.to_charlist(Path.join(dir, report["file"])), [:memory])
      {:ok, {_, settings}} = :zip.zip_get(~c"Metadata/model_settings.config", zip)
      :zip.zip_close(zip)
      assert settings =~ ~s(<metadata key="plater_name" value="Cap"/>)

      assert %{"stale" => false} = Export.last(project)
      {:ok, _} = Scene.update_object(project, "base", %{"name" => "Base plate"})
      assert %{"stale" => true} = Export.last(project)
    end

    test "an A1 mini export uses its presets and bed, and falls back to PLA for ABS", %{dir: dir} do
      File.write!(Path.join(dir, "parts.scad"), "cube([150, 60, 10]);")
      File.mkdir_p!(Path.join(dir, ".clay"))

      write_scene = fn print ->
        File.write!(
          Path.join(dir, ".clay/scene.json"),
          Jason.encode!(%{"version" => 1, "objects" => [scad("plank", "#10b981", print)]})
        )
      end

      write_scene.(%{"rotate" => [0, 0, 0]})
      slug = "zt_export_a1m_#{System.unique_integer([:positive])}"
      project = %Project{slug: slug, dir: dir, title: "Plank", main: "parts.scad"}

      assert {:ok, report} = Export.run(project, printer: "a1mini", slice: false)
      assert report["printer"] == "Bambu Lab A1 mini 0.4 nozzle"
      assert report["process"] == "0.20mm Standard @BBL A1M"
      assert report["printer_id"] == "a1mini"
      assert [%{"preset" => "Bambu PLA Basic @BBL A1M"}] = report["filaments"]
      # Centred on the 180 mm bed, which has no excluded corner, to the 0.1 mm grid `at` keeps.
      assert [%{"objects" => [%{"at" => [x, y]}]}] = report["plates"]
      assert_in_delta x, 90, 0.1
      assert_in_delta y, 90, 0.1
      assert %{"stale" => false} = Export.last(project)
      assert Tools.export_text(report) =~ "plank.3mf for the A1 mini: 1 plate"

      write_scene.(%{"rotate" => [0, 0, 0], "material" => "abs"})

      assert {:ok, fallback_report} = Export.run(project, printer: "a1mini", slice: false)
      assert File.regular?(Path.join(dir, fallback_report["file"]))

      assert [%{"preset" => "Bambu PLA Basic @BBL A1M", "material" => "pla"}] =
               fallback_report["filaments"]

      assert Enum.any?(
               fallback_report["issues"],
               &(&1["code"] == "material_fallback" && &1["severity"] == "warning")
             )

      assert {:error, "no printer \"k1\"" <> _} = Export.run(project, printer: "k1")
    end

    test "publishes a completed 3MF marked stale if inputs change before publish", %{dir: dir} do
      File.write!(Path.join(dir, "parts.scad"), "cube([20, 20, 10]);")
      File.mkdir_p!(Path.join(dir, ".clay"))

      File.write!(
        Path.join(dir, ".clay/scene.json"),
        Jason.encode!(%{
          "version" => 1,
          "objects" => [scad("plank", "#10b981", %{"rotate" => [0, 0, 0]})]
        })
      )

      slug = "zt_export_stale_#{System.unique_integer([:positive])}"
      project = %Project{slug: slug, dir: dir, title: "Stale Publish", main: "parts.scad"}

      assert {:ok, report} =
               Export.run(project,
                 slice: false,
                 barrier: fn
                   :staged ->
                     {:ok, _} = Scene.update_object(project, "plank", %{"name" => "Renamed"})

                   _ ->
                     :ok
                 end
               )

      assert report["stale"] == true
      assert File.regular?(Path.join(dir, report["file"]))
      assert %{"export_id" => id, "stale" => true} = Export.last(project)
      assert id == report["export_id"]
    end
  end

  defp scad(id, color, print) do
    %{
      "id" => id,
      "name" => String.capitalize(id),
      "role" => "part",
      "source" => %{"type" => "scad", "file" => "parts.scad", "defines" => %{"part" => id}},
      "color" => color,
      "transform" => %{"translate" => [if(id == "cap", do: 60, else: 0), 0, 0]}
    }
    |> then(&if(print, do: Map.put(&1, "print", print), else: &1))
  end

  defp lifted([x, y, z]), do: [1, 0, 0, x, 0, 1, 0, y, 0, 0, 1, z, 0, 0, 0, 1]

  defp assert_vec(got, want) do
    for {g, w} <- Enum.zip(got, want), do: assert_in_delta(g, w, 1.0e-6)
  end

  defp report do
    %{
      "file" => "export/box.3mf",
      "sliced" => true,
      "total_time_s" => 3600,
      "total_grams" => 29.2,
      "filaments" => [
        %{
          "slot" => 1,
          "material" => "pla",
          "color" => "#10b981",
          "name" => "Bambu Green",
          "objects" => ["box"]
        },
        %{
          "slot" => 2,
          "material" => "pla",
          "color" => "#f59e0b",
          "name" => "Orange",
          "objects" => ["lid", "knob"]
        }
      ],
      "process_settings" => %{"wall_loops" => "4"},
      "plates" => [
        %{
          "n" => 1,
          "name" => "Box, Lid",
          "filaments" => [1, 2],
          "filament_changes" => 120,
          "time_s" => 2880,
          "grams" => 28.0,
          "support" => false,
          "objects" => [
            %{"id" => "box", "rotate" => [0.0, 0.0, 0.0], "auto" => true},
            %{"id" => "lid", "rotate" => [180.0, 0.0, 0.0], "auto" => false}
          ],
          "pauses" => [%{"z" => 29.6, "message" => "Insert 4 × 6x3 magnets into box, N up"}]
        },
        %{
          "n" => 2,
          "name" => "Knob",
          "filaments" => [2],
          "filament_changes" => 0,
          "time_s" => 720,
          "grams" => 1.2,
          "support" => false,
          "objects" => [%{"id" => "knob", "rotate" => [180.0, 0.0, 0.0], "auto" => false}],
          "pauses" => []
        }
      ],
      "issues" => [
        %{
          "code" => "auto_orientation",
          "severity" => "info",
          "objects" => ["box"],
          "message" => "box: picked",
          "fix" => nil
        }
      ]
    }
  end
end
