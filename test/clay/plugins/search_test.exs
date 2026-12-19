defmodule Clay.Plugins.SearchTest do
  # The agent finds a plugin by passing the user's own words to
  # plugins_search (docs/PLUGINS.md 4.14), so the plugin that does the job
  # has to come first for the ways people actually say it.
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.Plugins.{Manifest, Search}

  @repo_plugins Path.expand("../../../plugins", __DIR__)

  # {what the user says, the plugins that may come first}
  @asks [
    {"texture this", ~w(texture)},
    {"knurl the grip of this knob", ~w(texture)},
    {"give the lid a leather texture on the sides", ~w(texture)},
    {"make the handle bumpy so it doesn't slip", ~w(texture)},
    {"put a hex pattern on the sides of the box", ~w(texture)},
    {"wood grain finish on the planter", ~w(texture)},
    {"split this so it fits the A1 mini", ~w(split)},
    {"it's too big for my printer, cut it in half with dowels", ~w(split)},
    {"cut the shelf into two pieces with dovetails", ~w(split)},
    {"chop this sign into tiles with jigsaw joints", ~w(split)},
    {"scale this statue down so it fits the bed", ~w(fit_bed)},
    {"fix this scan", ~w(repair)},
    {"the STL has holes and isn't watertight, repair it", ~w(repair)},
    {"close the holes in the scanned mesh", ~w(repair)},
    {"this scan is too heavy, reduce the triangles", ~w(simplify)},
    {"decimate the mesh, it's 2 million polygons", ~w(simplify)},
    {"where is this too thin to print", ~w(thickness)},
    {"check the wall thickness of the vase", ~w(thickness)},
    {"print a tolerance test for my A1 mini in PETG", ~w(tolerance)},
    {"the peg slides into .15 and presses into .05", ~w(tolerance)},
    {"calibrate my clearances for press fits", ~w(tolerance)},
    {"add an M8 thread to this scanned knob", ~w(thread bosl2)},
    {"tap a 1/4-20 thread into the base", ~w(thread threadlib bosl2)},
    {"make a G1/2 pipe thread adapter", ~w(threadlib)},
    {"make a garden hose adapter", ~w(threadlib)},
    {"a cap for the hose bib", ~w(threadlib)},
    {"add a garden hose thread to this scanned sprinkler", ~w(thread threadlib)},
    {"make a gridfinity baseplate for this 412 x 297 drawer", ~w(gridfinity_baseplate)},
    {"gridfinity grid for my drawer with magnets", ~w(gridfinity_baseplate)},
    {"labels for my screw bins", ~w(gridfinity_label)},
    {"make gridfinity labels for M3 nuts and M4 screws", ~w(gridfinity_label)},
    {"make a lithophane of this photo", ~w(lithophane)},
    {"a backlit lamp shade from this picture", ~w(lithophane)},
    {"turn this photo into a relief plaque", ~w(relief)},
    {"write KAI on the lid", ~w(emboss)},
    {"engrave my name into the side of the mug", ~w(emboss)},
    {"deboss the logo on the front", ~w(emboss)},
    {"paint the top white with the AMS", ~w(print_extras)},
    {"fuzzy skin on the handle", ~w(print_extras)},
    {"make this bracket stronger with more walls", ~w(print_extras)},
    {"add a brim to the tall vase", ~w(print_extras)},
    {"import this STEP file", ~w(step_import)},
    {"open the .stp from McMaster", ~w(step_import)},
    {"make a left-handed version of this", ~w(mirror)},
    {"mirror the bracket", ~w(mirror)},
    {"a print in place hinge in my scad", ~w(bosl2)}
  ]

  setup_all do
    manifests =
      for path <- Path.wildcard(Path.join(@repo_plugins, "*/manifest.json")),
          {:ok, m} <- [Manifest.load(Path.dirname(path))],
          do: m

    %{index: Search.index(Enum.sort_by(manifests, & &1["id"]))}
  end

  test "the plugin for the job comes first for #{length(@asks)} ways of asking", %{index: index} do
    misses =
      for {ask, want} <- @asks,
          hits = Enum.map(Search.search(index, ask), fn {m, _score} -> m["id"] end),
          List.first(hits) not in want,
          do: ~s("#{ask}": wanted #{Enum.join(want, " or ")}, got #{Enum.join(hits, ", ")})

    assert misses == [], Enum.join(misses, "\n")
  end

  # A US hose is GHT (3/4-11.5 NH): the BSPP G3/4 a guide once named doesn't mate with it.
  test "a garden hose adapter finds threadlib, whose example for it is GHT", %{index: index} do
    assert [{%{"id" => "threadlib", "examples" => examples}, _} | _] =
             Search.search(index, "garden hose adapter")

    assert %{"scad" => scad} = Enum.find(examples, &(&1["say"] =~ "garden hose"))
    assert scad =~ ~s(bolt("GHT")
    refute scad =~ ~s(bolt("G3/4")
  end

  test "words no plugin knows find nothing", %{index: index} do
    assert Search.search(index, "the weather tomorrow") == []
  end
end
