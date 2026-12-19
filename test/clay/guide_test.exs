defmodule Clay.GuideTest do
  use Clay.DataCase, async: true
  @moduletag area: :print

  alias Clay.{Guide, Project}
  alias Clay.Guide.{Page, Pictures, Steps}

  @identity [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
  @out [1, 0, 0, 0, 0, 1, 0, -120, 0, 0, 1, 0, 0, 0, 0, 1]

  setup do
    unique = "#{System.pid()}_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "clay-guide-test-#{unique}")
    File.mkdir_p!(Path.join(dir, ".clay/out/mechanics"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)

    project = %Project{slug: "zt_guide_#{unique}", dir: dir, title: "Seed box"}
    Phoenix.PubSub.subscribe(Clay.PubSub, Clay.Chat.topic(Clay.Project.key(project)))

    write(dir, ".clay/scene.json", %{
      "version" => 1,
      "objects" => [
        part("main", "Box"),
        part("lid", "Lid", %{"parent" => "main"}),
        part("tray", "Seed tray (swappable)", %{
          "parent" => "main",
          "motion" => %{"path" => [%{"translate" => [0, -120, 0]}]}
        }),
        part("coupon", "Test: lid fit", %{"print" => %{"test" => true}}),
        %{
          "id" => "lid_screws",
          "name" => "Lid screws",
          "role" => "hardware",
          "source" => %{"type" => "hardware", "item" => "m3_shcs", "length" => 12},
          "parent" => "lid",
          "holes" => %{"lid" => "counterbore", "main" => "tap"}
        }
      ],
      "joints" => [
        %{
          "id" => "lid_fix",
          "type" => "screw",
          "a" => "lid",
          "b" => "main",
          "hardware" => ["lid_screws"],
          "purpose" => "Four screws hold the lid on the box."
        },
        %{
          "id" => "tray_slide",
          "type" => "slide",
          "a" => "tray",
          "b" => "main",
          "removable" => true,
          "retained_by" => "gravity",
          "purpose" => "The tray slides out the front to refill."
        }
      ]
    })

    write(dir, ".clay/out/scene.json", %{
      "objects" => [
        %{
          "id" => "tray",
          "matrix" => @identity,
          "frames" => [@identity, @out],
          "times" => [0, 1]
        },
        %{"id" => "lid_screws", "hardware" => %{"count" => 4, "label" => "4 × M3 x 12 SHCS"}}
      ]
    })

    report(dir, true)
    %{project: project, dir: dir}
  end

  defp part(id, name, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "name" => name,
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      },
      extra
    )
  end

  defp write(dir, rel, map), do: File.write!(Path.join(dir, rel), Jason.encode!(map))

  defp report(dir, ok, hash \\ "h1") do
    steps = [
      %{
        "n" => 1,
        "objects" => ["main"],
        "action" => "place",
        "base" => true,
        "joints" => [],
        "direction" => nil,
        "distance_mm" => 0
      },
      %{
        "n" => 2,
        "objects" => ["coupon"],
        "action" => "place",
        "joints" => [],
        "direction" => [0, 0, -1],
        "distance_mm" => 10
      },
      %{
        "n" => 3,
        "objects" => ["lid"],
        "action" => "place",
        "joints" => ["lid_fix"],
        "direction" => [0, 0, -1],
        "distance_mm" => 30
      },
      %{
        "n" => 4,
        "objects" => ["lid_screws"],
        "action" => "screw",
        "joints" => ["lid_fix"],
        "direction" => [0, 0, -1],
        "distance_mm" => 20,
        "tool" => "2.5 mm hex key"
      },
      %{
        "n" => 5,
        "objects" => ["tray"],
        "action" => "slide",
        "joints" => ["tray_slide"],
        "direction" => [0, 1, 0],
        "distance_mm" => 120,
        "path" => %{"object" => "tray", "from_t" => 1}
      }
    ]

    write(dir, ".clay/out/mechanics/report.json", %{
      "version" => 1,
      "input_hash" => hash,
      "ground" => ["main"],
      "issues" =>
        if(ok,
          do: [],
          else: [
            %{
              "code" => "no_sequence",
              "severity" => "error",
              "message" => "lid can't come out: +Z is blocked by main."
            }
          ]
        ),
      "sequence" => %{"ok" => ok, "steps" => if(ok, do: steps, else: []), "stuck" => nil}
    })
  end

  test "generate turns the sequence into titled steps, fasteners with their part and a check after a moving joint",
       %{project: p} do
    assert {:ok, guide} = Guide.generate(p, check: false)
    assert_receive {:guide, ^guide}

    assert Enum.map(guide["steps"], &{&1["n"], &1["title"]}) == [
             {1, "Set up the box"},
             {2, "Place the lid on the box and screw it down with 4 × M3 x 12 screws"},
             {3, "Slide the seed tray in from the front"},
             {4, "Check: the seed tray slides out and drops back into place"}
           ]

    lid = Enum.at(guide["steps"], 1)
    assert lid["id"] == "lid+lid_screws"
    assert Guide.chips(lid) == ["4 × M3 x 12 SHCS"]
    assert "2.5 mm hex key" in lid["tools"]
    assert lid["notes"] =~ "Four screws hold the lid on the box."
    assert lid["notes"] =~ "threads cut in PLA strip"

    assert Enum.map(lid["moves"], &{&1["object"], &1["stage"], &1["with"]}) ==
             [{"lid", nil, nil}, {"lid_screws", 1, "lid"}]

    assert Guide.load(p) == guide
    refute Guide.stale?(guide, %{"input_hash" => "h1"})
    assert Guide.stale?(guide, %{"input_hash" => "h2"})
  end

  test "an edited step keeps its text when the guide is made again", %{project: p, dir: dir} do
    {:ok, _} = Guide.generate(p, check: false)

    assert {:ok, _, step} =
             Guide.edit_step(p, 2, %{"title" => "Screw the lid on", "notes" => "Snug, not tight."})

    assert step["edited"]
    assert {:ok, _, nil} = Guide.edit_step(p, "intro", %{"notes" => "A box for seed."})

    assert {:error, "No step 9: the guide has steps 1 to 4."} =
             Guide.edit_step(p, 9, %{"title" => "x"})

    assert {:error, "camera must be null or {\"azimuth\": deg, \"elevation\": deg, \"zoom\": n}"} =
             Guide.edit_step(p, 1, %{"camera" => %{"azimuth" => "left"}})

    report(dir, true, "h2")
    assert Guide.stale?(Guide.load(p), Guide.report(p))
    {:ok, again} = Guide.generate(p, check: false)
    assert again["from"] == "h2"
    assert again["intro"] == "A box for seed."

    assert %{"title" => "Screw the lid on", "notes" => "Snug, not tight.", "edited" => true} =
             Guide.find_step(again, "lid+lid_screws")
  end

  test "screws the check put after another part keep their place, titled by what they hold",
       %{project: p, dir: dir} do
    path = Path.join(dir, ".clay/out/mechanics/report.json")
    r = path |> File.read!() |> Jason.decode!()
    [base, coupon, lid, screws, tray] = r["sequence"]["steps"]
    r = put_in(r, ["sequence", "steps"], [base, coupon, lid, tray, screws])
    File.write!(path, Jason.encode!(r))

    {:ok, guide} = Guide.generate(p, check: false)

    assert Enum.map(guide["steps"], &{&1["id"], &1["title"]}) == [
             {"main", "Set up the box"},
             {"lid", "Place the lid on the box"},
             {"tray", "Slide the seed tray in from the front"},
             {"lid_screws", "Screw the lid down with 4 × M3 x 12 screws"},
             {"check_tray_slide", "Check: the seed tray slides out and drops back into place"}
           ]
  end

  test "no sequence means no guide, and the check's reason is the answer", %{project: p, dir: dir} do
    report(dir, false)
    assert {:error, msg} = Guide.generate(p, check: false)
    assert msg =~ "lid can't come out"
  end

  test "the viewer payload: the step before at rest, older ones ghosted, fasteners riding their part",
       %{project: p} do
    {:ok, guide} = Guide.generate(p, check: false)

    two = Guide.viewer_payload(guide, 2)
    assert two["shown"] == ["main"]
    assert two["ghost"] == []
    assert two["highlight"] == ["lid_screws"]

    assert [%{"id" => "lid"}, %{"id" => "lid_screws", "with" => "lid", "stage" => 1}] =
             two["current"]

    three = Guide.viewer_payload(guide, 3)
    assert Enum.sort(three["shown"]) == ["lid", "lid_screws"]
    assert three["ghost"] == ["main"]
    assert [%{"id" => "tray", "path" => %{"from_t" => 1}}] = three["current"]

    check = Guide.viewer_payload(guide, 4)
    assert check["motion"] == %{"id" => "tray"}
    assert check["current"] == []
    assert Enum.sort(check["shown"]) == ["lid", "lid_screws", "main", "tray"]
    assert Guide.viewer_payload(guide, 99)["step"] == 4
  end

  @tag :openscad
  @tag timeout: to_timeout(minute: 3)
  test "export writes a picture per step, the page and, with Chrome, the PDF", %{
    project: p,
    dir: dir
  } do
    {:ok, _} = Clay.Assembly.render(p, views: false)
    {:ok, _} = Guide.generate(p, check: false)
    formats = if Page.chrome?(), do: ~w(png html pdf), else: ~w(png html)
    assert {:ok, %{files: files} = result} = Guide.export(p, formats)

    assert "export/guide/step_00.png" in files
    guide = Guide.load(p)

    assert length(Enum.filter(files, &String.ends_with?(&1, ".png"))) ==
             length(guide["steps"]) + 1

    html = File.read!(Path.join(dir, "export/seed_box_assembly.html"))
    for step <- guide["steps"], do: assert(html =~ Page.escape(step["title"]))
    assert html =~ "data:image/png;base64,"
    refute html =~ "<script"

    if Page.chrome?() do
      assert result.pages >= 3
      assert File.regular?(result.preview)
    end
  end

  test "a two-leg move keeps its last leg, so the piece drops into its seat instead of passing through",
       %{project: p, dir: dir} do
    path = Path.join(dir, ".clay/out/mechanics/report.json")
    report = path |> File.read!() |> Jason.decode!()

    report =
      update_in(report, ["sequence", "steps"], fn steps ->
        Enum.map(steps, fn
          %{"objects" => ["lid"]} = s ->
            Map.merge(s, %{
              "direction" => [0, 1, 0],
              "distance_mm" => 40,
              "then" => %{"direction" => [0, 0, -1], "distance_mm" => 8}
            })

          s ->
            s
        end)
      end)

    File.write!(path, Jason.encode!(report))
    assert {:ok, guide} = Guide.generate(p, check: false)
    step = Enum.find(guide["steps"], &("lid" in (&1["objects"] || [])))

    assert %{"then" => %{"direction" => [0, 0, -1], "distance_mm" => 8}} =
             Enum.find(step["moves"], &(&1["object"] == "lid"))

    current = Guide.viewer_payload(guide, step["n"])["current"]
    assert %{"then" => %{"distance_mm" => 8}} = Enum.find(current, &(&1["id"] == "lid"))
  end

  test "tools that name the same thing are one" do
    assert Steps.distinct_tools([
             "Soldering iron with an M3 insert tip",
             "soldering iron with an insert tip",
             "2.5 mm hex key"
           ]) ==
             ["Soldering iron with an M3 insert tip", "2.5 mm hex key"]
  end

  test "the automatic camera doesn't look at a panel edge on, nor along its move" do
    # A roof panel tilted 45° about Y, coming down along its normal.
    n = [-:math.sqrt(0.5), 0, :math.sqrt(0.5)]

    faces = [
      {[:math.sqrt(0.5), 0, :math.sqrt(0.5)], 6 * 188},
      {[0, 1, 0], 167 * 6},
      {n, 167 * 188}
    ]

    u = Enum.map(n, &(-&1))
    {az, el} = Pictures.best_view(u, faces)

    d = [
      :math.cos(el * :math.pi() / 180) * :math.cos(az * :math.pi() / 180),
      :math.cos(el * :math.pi() / 180) * :math.sin(az * :math.pi() / 180),
      :math.sin(el * :math.pi() / 180)
    ]

    facing = d |> Enum.zip_with(n, &*/2) |> Enum.sum() |> abs()
    assert facing > 0.5
    assert facing < 0.87
  end

  test "durations read as hours and minutes" do
    assert Page.duration(23_220) == "6 h 27 min"
    assert Page.duration(3600) == "1 h"
    assert Page.duration(300) == "5 min"
  end
end
