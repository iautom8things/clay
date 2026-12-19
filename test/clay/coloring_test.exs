defmodule Clay.ColoringTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.Coloring
  alias Clay.Scene
  alias Clay.Scene.Object

  @sha String.duplicate("a", 64)
  @beige "#f7e6de"
  @navy "#0a2989"

  defp part_rule(face, area),
    do: %{
      "at" => [1.0, 2.0, face * 1.0],
      "face" => face,
      "area_mm2" => area,
      "part_mm2" => 1000.0,
      "stl_sha256" => @sha
    }

  defp painted(color, rule, extra \\ %{}),
    do:
      Map.merge(
        %{
          "color" => color,
          "material" => "pla",
          "region" => %{"include" => [%{"part" => rule}]},
          "faces" => "out/boy.faces.npz",
          "key" => "paint_0",
          "count" => 10,
          "area_mm2" => 100.0
        },
        extra
      )

  defp boy(paint, opts \\ []) do
    Object.from_map(%{
      "id" => "boy",
      "role" => "part",
      "color" => Keyword.get(opts, :color, "#E8E8E8"),
      "print" => %{"material" => "pla", "extras" => %{"print_extras" => %{"paint" => paint}}}
    })
  end

  defp scene(objects), do: %Scene{objects: objects}

  # Stored paint: two Colors strokes with an eraser between them, a selection's paint and
  # an emboss colour volume, which Colors leaves alone.
  defp stored do
    [
      painted(@beige, part_rule(1, 400.0), %{"area_mm2" => 220.0}),
      %{
        "color" => "#2c3a5a",
        "material" => "pla",
        "region" => %{"include" => [%{"selection" => "sel_1"}]}
      },
      %{
        "erase" => true,
        "color" => "#e8e8e8",
        "material" => "pla",
        "region" => %{"include" => [%{"part" => part_rule(2, 50.0)}]}
      },
      painted(@navy, part_rule(3, 80.0), %{"area_mm2" => 80.0}),
      %{"color" => "#ffffff", "material" => "pla", "volume" => "out/text.stl", "region" => %{}}
    ]
  end

  test "open splits the stored paint into strokes and the paint it can't change" do
    opened = Coloring.open(boy(stored()))

    assert opened.base == %{"color" => "#e8e8e8", "material" => "pla"}
    # The paint view's owner bytes count every entry from 1.
    assert opened.locked == [2, 5]

    assert opened.held == [
             %{"color" => "#2c3a5a", "material" => "pla"},
             %{"color" => "#ffffff", "material" => "pla"}
           ]

    assert [
             %{
               "color" => @beige,
               "material" => "pla",
               "name" => "PLA Basic Beige",
               "erase" => false,
               "part" => p1
             },
             %{"color" => "#e8e8e8", "material" => "pla", "erase" => true, "part" => p2},
             %{"color" => @navy, "erase" => false, "part" => p3}
           ] = opened.strokes

    assert p1 == part_rule(1, 400.0)
    assert p2["face"] == 2
    assert p3["face"] == 3
  end

  test "a part with no paint opens with none, and a region with more than one rule is locked" do
    assert %{strokes: [], locked: [], held: []} = Coloring.open(boy([]))

    assert %{strokes: [], locked: []} =
             Coloring.open(Object.from_map(%{"id" => "x", "role" => "part"}))

    two = %{"include" => [%{"part" => part_rule(1, 4.0)}, %{"side" => "top"}]}

    assert %{strokes: [], locked: [1]} =
             Coloring.open(boy([%{"color" => @navy, "material" => "pla", "region" => two}]))
  end

  test "locked paint the strokes cover entirely stays locked but holds no filament" do
    covered = %{
      "color" => "#2c3a5a",
      "material" => "pla",
      "region" => %{"include" => [%{"selection" => "sel_1"}]},
      "count" => 0
    }

    assert %{locked: [1], held: []} = Coloring.open(boy([covered]))
  end

  test "to_args is the plugin_run that applies the strokes, biggest part first, erasers as the part's own colour" do
    c = Coloring.session(scene([boy(stored())]), boy(stored()))

    assert Coloring.to_args(c) == %{
             "plugin" => "print_extras",
             "inputs" => %{"object" => "boy"},
             "params" => %{
               "repaint" => true,
               "paint" => [
                 %{
                   "color" => @beige,
                   "material" => "pla",
                   "region" => %{"include" => [%{"part" => part_rule(1, 400.0)}]}
                 },
                 %{
                   "color" => @navy,
                   "material" => "pla",
                   "region" => %{"include" => [%{"part" => part_rule(3, 80.0)}]}
                 },
                 %{
                   "color" => "#e8e8e8",
                   "material" => "same",
                   "region" => %{"include" => [%{"part" => part_rule(2, 50.0)}]}
                 }
               ]
             }
           }

    # The args pass print_extras' own schema.
    manifest =
      Path.join(File.cwd!(), "plugins/print_extras/manifest.json")
      |> File.read!()
      |> Jason.decode!()

    assert {:ok, _} = Clay.Plugins.Schema.cast(manifest["params"], Coloring.to_args(c)["params"])
  end

  test "equal parts keep the strokes' order, and a part with no area yet goes under the rest" do
    c = Coloring.session(scene([boy([])]), boy([]))

    {:ok, c} =
      Coloring.put_strokes(c, [
        %{"color" => @navy, "material" => "pla", "part" => part_rule(1, 80.0)},
        %{"color" => @beige, "material" => "pla", "part" => part_rule(2, 80.0)},
        %{"erase" => true, "part" => %{"at" => [0, 0, 0]}},
        %{"color" => @navy, "material" => "pla", "part" => part_rule(3, 400.0)}
      ])

    parts =
      for p <- Coloring.to_args(c)["params"]["paint"], do: hd(p["region"]["include"])["part"]

    assert parts == [
             %{"at" => [0, 0, 0]},
             part_rule(3, 400.0),
             part_rule(1, 80.0),
             part_rule(2, 80.0)
           ]
  end

  test "the session is dirty only once the strokes differ from what is stored" do
    o = boy(stored())
    c = Coloring.session(scene([o]), o)
    refute Coloring.dirty?(c)
    assert c.restore == c.strokes

    {:ok, same} = Coloring.put_strokes(c, c.strokes)
    refute Coloring.dirty?(same)

    # Different parts paint the same in any order: smaller ones sit on top.
    {:ok, reordered} = Coloring.put_strokes(c, Enum.reverse(c.strokes))
    refute Coloring.dirty?(reordered)

    assert Coloring.dirty?(Coloring.clear(c))
    assert Coloring.to_args(Coloring.clear(c))["params"] == %{"repaint" => true, "paint" => []}
  end

  test "put_strokes checks each stroke and names it from the catalog" do
    c = Coloring.session(scene([boy([])]), boy([]))

    {:ok, c} =
      Coloring.put_strokes(c, [
        %{"color" => "#F7E6DE", "material" => "pla", "part" => part_rule(5, 10.0), "twin" => 1},
        %{"erase" => true, "part" => %{"at" => [0, 0, 0]}}
      ])

    assert [
             %{"color" => @beige, "name" => "PLA Basic Beige", "erase" => false, "twin" => 1},
             %{
               "color" => "#e8e8e8",
               "material" => "pla",
               "erase" => true,
               "part" => %{"at" => [0, 0, 0]}
             }
           ] = c.strokes

    assert {:error, msg} =
             Coloring.put_strokes(c, [%{"color" => "red", "part" => %{"at" => [0, 0]}}])

    assert msg =~ "strokes[0].color must be #rrggbb"
    assert msg =~ "strokes[0].part.at must be a point"

    assert {:error, "strokes[0].material must be one of pla, pla_matte, petg, abs"} =
             Coloring.put_strokes(c, [
               %{"color" => @navy, "material" => "nylon", "part" => part_rule(1, 1.0)}
             ])

    assert {:error, "strokes must be a list"} = Coloring.put_strokes(c, "strokes")
  end

  test "a pick while replacing a colour is the viewer's recolour; the part's own colour erases" do
    o = boy(stored())
    c = Coloring.session(scene([o]), o)
    navy = Coloring.color(c, %{"color" => @navy, "material" => "pla"})

    assert Coloring.swap(c, "pla-f7e6de", navy) == %{
             from: %{"color" => @beige, "material" => "pla"},
             to: Map.put(navy, "erase", false)
           }

    own = Coloring.color(c, %{"color" => "#E8E8E8", "material" => "pla"})
    assert %{to: %{"erase" => true}} = Coloring.swap(c, "pla-0a2989", own)

    # The viewer recolours and reports the strokes: the pick only leaves the page.
    replacing = Coloring.pick(%{c | page: {:replace, "pla-f7e6de"}}, navy)
    assert %{page: :main, current: current, strokes: strokes} = replacing
    assert current == c.current
    assert strokes == c.strokes

    picked = Coloring.pick(c, navy)
    assert picked.current["color"] == @navy
    assert picked.strokes == c.strokes
  end

  test "rows count strokes per colour and the share of the part they cover" do
    o = boy(stored())
    c = Coloring.session(scene([o]), o)

    assert [
             %{
               "key" => "pla-f7e6de",
               "strokes" => 1,
               "share" => 0.22,
               "name" => "PLA Basic Beige"
             },
             %{"key" => "pla-0a2989", "strokes" => 1, "share" => 0.08}
           ] = Coloring.rows(c)

    # The viewer's areas replace the stored ones; without them the share is unknown.
    assert Coloring.areas([
             %{"color" => @beige, "material" => "pla", "area_mm2" => 500},
             %{"color" => @navy, "material" => %{}, "area_mm2" => 80},
             %{"color" => @navy, "material" => "nylon", "area_mm2" => 80}
           ]) == %{"pla-f7e6de" => 500}

    assert [%{"share" => nil}, %{"share" => nil}] = Coloring.rows(%{c | areas: nil})
  end

  test "the palette: this part's paint, colours picked, then the project's, the part's own marked" do
    other =
      Object.from_map(%{
        "id" => "cap",
        "role" => "part",
        "color" => "#C12E1F",
        "print" => %{
          "extras" => %{"print_extras" => %{"paint" => [painted("#ffffff", part_rule(1, 1.0))]}}
        }
      })

    fixture = Object.from_map(%{"id" => "jig", "role" => "fixture", "color" => "#123456"})
    o = boy(stored())
    s = scene([o, other, fixture])
    c = Coloring.session(s, o)
    c = Coloring.pick(c, Coloring.color(c, %{"color" => "#00ae42", "material" => "pla"}))

    keys = s |> Coloring.palette(c) |> Enum.map(&Coloring.key/1)

    assert keys ==
             ~w(pla-f7e6de pla-0a2989 pla-2c3a5a pla-ffffff pla-00ae42 pla-e8e8e8 pla-c12e1f)

    assert [%{"own" => true}] = s |> Coloring.palette(c) |> Enum.filter(& &1["own"])

    # The filament page's "Used in this project" leaves out a colour only picked.
    used = s |> Coloring.in_project(c) |> Enum.map(&Coloring.key/1)
    assert used == ~w(pla-f7e6de pla-0a2989 pla-2c3a5a pla-ffffff pla-e8e8e8 pla-c12e1f)
  end

  test "the first colour: the last one used on the part, else the project's, else PLA Basic Beige" do
    o = boy(stored())
    assert Coloring.session(scene([o]), o).current["color"] == @navy

    other = Object.from_map(%{"id" => "cap", "role" => "part", "color" => "#C12E1F"})
    assert Coloring.session(scene([boy([]), other]), boy([])).current["color"] == "#c12e1f"

    assert Coloring.session(scene([boy([])]), boy([])).current == %{
             "color" => @beige,
             "material" => "pla",
             "name" => "PLA Basic Beige"
           }
  end

  test "the cap counts the paint locked under the strokes, as print_extras counts its entries" do
    o = boy(stored())
    c = Coloring.session(scene([o]), o)
    stroke = %{"color" => @navy, "material" => "pla", "part" => part_rule(9, 1.0)}

    # Two locked entries (the selection's paint and the volume) leave room for 198.
    assert {:ok, _} = Coloring.put_strokes(c, List.duplicate(stroke, 198))
    assert {:error, msg} = Coloring.put_strokes(c, List.duplicate(stroke, 199))
    assert msg =~ "more than 198 strokes on one part, with 2 areas painted another way"
  end

  test "rebase follows the stored paint: unchanged strokes take it, the person's own stay" do
    o = boy(stored())
    c = Coloring.session(scene([o]), o)
    assert Coloring.rebase(c, o) == c

    # The agent paints a z band and a new part rule.
    band = %{
      "color" => "#2c3a5a",
      "material" => "pla",
      "region" => %{"include" => [%{"z" => [0, 1]}]}
    }

    agent = boy(stored() ++ [band, painted(@beige, part_rule(7, 30.0))])

    followed = Coloring.rebase(c, agent)
    assert followed.locked == [2, 5, 6]
    assert length(followed.held) == 3
    assert [_, _, _, %{"part" => %{"face" => 7}}] = followed.strokes
    assert followed.restore == followed.strokes
    refute followed.changed
    refute Coloring.dirty?(followed)

    # Strokes of the person's own stay, unapplied, and Apply would replace the agent's.
    {:ok, mine} = Coloring.put_strokes(c, [hd(c.strokes)])
    kept = Coloring.rebase(mine, agent)
    assert kept.strokes == mine.strokes
    assert kept.stored == followed.stored
    assert kept.changed
    assert Coloring.dirty?(kept)
  end

  test "a session closed unapplied comes back while the stored paint hasn't changed" do
    o = boy(stored())
    c = Coloring.session(scene([o]), o)
    kept = Coloring.clear(c)

    assert Coloring.session(scene([o]), o, kept).strokes == []
    assert Coloring.session(scene([o]), o, kept).restore == []

    repainted = boy(Enum.take(stored(), 1))
    assert length(Coloring.session(scene([repainted]), repainted, kept).strokes) == 1
  end

  test "the filament count: every part's colour and paint, this part's paint being the session" do
    other =
      Object.from_map(%{
        "id" => "cap",
        "role" => "part",
        "color" => "#C12E1F",
        "print" => %{
          "extras" => %{"print_extras" => %{"paint" => [painted(@beige, part_rule(1, 1.0))]}}
        }
      })

    o = boy(stored())
    s = scene([o, other])
    c = Coloring.session(s, o)

    # boy's grey, beige, navy, the selection's #2c3a5a and the volume's white; cap's red.
    assert Coloring.filament_count(s, c) == 6
    assert Coloring.filament_count(s, Coloring.clear(c)) == 5

    {:ok, more} =
      Coloring.put_strokes(
        c,
        c.strokes ++
          [%{"color" => "#00ae42", "material" => "pla_matte", "part" => part_rule(9, 1.0)}]
      )

    assert Coloring.filament_count(s, more) == 7
  end

  @tag spec: "clay.plugins.split_and_color_parity"
  test "clean_specks drops tiny painted strokes and includes simplify.min_island_mm2 in to_args" do
    o = boy([])
    c = Coloring.session(scene([o]), o)

    {:ok, c} =
      Coloring.put_strokes(c, [
        %{"color" => @beige, "material" => "pla", "part" => part_rule(1, 120.0)},
        %{"color" => @navy, "material" => "pla", "part" => part_rule(2, 2.5)}
      ])

    cleaned = Coloring.clean_specks(c, 5.0)
    assert length(cleaned.strokes) == 1
    assert hd(cleaned.strokes)["color"] == @beige
    assert cleaned.min_island_mm2 == 5.0
    assert Coloring.dirty?(cleaned)
    assert %{"simplify" => %{"min_island_mm2" => 5.0}} = Coloring.to_args(cleaned)["params"]
  end

  @tag spec: "clay.plugins.split_and_color_parity"
  test "simplify reduces painted colours to at most max_filaments using CIE L*a*b* nearest match" do
    o = boy([])
    c = Coloring.session(scene([o]), o)

    {:ok, c} =
      Coloring.put_strokes(c, [
        %{"color" => "#dc2626", "material" => "pla", "part" => part_rule(1, 200.0)},
        %{"color" => "#2563eb", "material" => "pla", "part" => part_rule(2, 180.0)},
        %{"color" => "#16a34a", "material" => "pla", "part" => part_rule(3, 150.0)},
        %{"color" => "#b91c1c", "material" => "pla", "part" => part_rule(4, 20.0)},
        %{"color" => "#eeeeee", "material" => "pla", "part" => part_rule(5, 10.0)}
      ])

    reduced = Coloring.simplify(c, 4)

    # Base grey + top 3 painted (red, blue, green) = 4 total; #b91c1c merges into #dc2626 and #eeeeee merges into base.
    assert length(Coloring.rows(reduced)) <= 3
    colors = Enum.map(reduced.strokes, & &1["color"])
    assert "#dc2626" in colors
    assert "#2563eb" in colors
    assert "#16a34a" in colors
    refute "#b91c1c" in colors
    refute "#eeeeee" in colors

    assert Clay.Filaments.color_distance("#b91c1c", "#dc2626") <
             Clay.Filaments.color_distance("#b91c1c", "#2563eb")
  end
end
