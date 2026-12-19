defmodule Clay.PlatesTest do
  # The workspace is app config, so this can't run alongside tests that swap it.
  # shared: application config bambu_cli, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :print

  alias Clay.{Export, Plates, Project, Projects}
  alias Clay.Test.PlatesFixture

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_plates_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    File.mkdir_p!(Path.join(tmp, "zt_plates/.clay/out"))

    File.write!(
      Path.join(tmp, "zt_plates/.clay/scene.json"),
      Jason.encode!(%{
        "version" => 1,
        "objects" =>
          for id <- ~w(base lid pin) do
            %{
              "id" => id,
              "role" => "part",
              "source" => %{
                "type" => "scad",
                "file" => "parts.scad",
                "defines" => %{"part" => id}
              }
            }
          end
      })
    )

    project = Projects.get!("zt_plates")
    %{project: project, layout: PlatesFixture.cache!(project)}
  end

  test "a cached layout holds until what it depends on changes", %{
    project: project,
    layout: layout
  } do
    assert Plates.cached(project)["plates"] == layout["plates"]
    assert Plates.cached(project, "a1mini") == nil

    # Each printer keeps its own.
    mini =
      project
      |> PlatesFixture.layout()
      |> Map.merge(%{
        "printer_id" => "a1mini",
        "input_hash" => Plates.input_hash(project, "a1mini")
      })

    PlatesFixture.cache!(project, mini)
    assert Plates.cached(project, "a1mini")["printer_id"] == "a1mini"
    assert Plates.cached(project)["printer_id"] == "x1c"

    File.write!(Path.join(project.dir, ".clay/scene.json"), ~s({"objects": []}))
    assert Plates.cached(project) == nil
    assert %{"stale" => true} = Plates.last(project)
  end

  test "a drop moves the part and keeps the whole arrangement as the user's", %{
    project: project,
    layout: layout
  } do
    assert {:ok, moved} = Plates.place(project, layout, "lid", 2, [60.123, 70], 375)

    assert [
             %{"n" => 1, "name" => "Base", "objects" => [%{"id" => "base", "custom" => true}]},
             %{
               "n" => 2,
               "name" => "Pin, Lid",
               "objects" => [_, %{"id" => "lid", "at" => [60.12, 70.0], "turn_z" => 15.0}]
             }
           ] = moved["plates"]

    # base's 40 x 40 on the usable 244 x 244
    assert_in_delta hd(moved["plates"])["fill"], 1600 / 244 ** 2, 0.001
    assert moved["custom"]
    assert Plates.plate_of(moved, "lid") == 2

    assert %{
             "plates" => [
               %{"objects" => [%{"id" => "base", "at" => [100.0, 100.0], "turn_z" => +0.0}]},
               %{"objects" => [_, _]}
             ]
           } =
             Plates.custom(project, "x1c")

    assert Plates.custom(project, "a1mini") == nil
    # The arrangement is part of the layout's inputs, and it stays cached.
    assert Plates.cached(project)["plates"] == moved["plates"]
  end

  test "a plate left empty closes up; one past the last opens a new plate", %{
    project: project,
    layout: layout
  } do
    {:ok, closed} = Plates.place(project, layout, "pin", 1, [200, 200], 0)
    assert [%{"n" => 1, "objects" => [_, _, %{"id" => "pin"}]}] = closed["plates"]

    {:ok, opened} = Plates.place(project, closed, "base", 2, [128, 128], 90)

    assert [
             %{"n" => 1},
             %{"n" => 2, "name" => "Base", "objects" => [%{"id" => "base", "turn_z" => 90.0}]}
           ] = opened["plates"]
  end

  test "a move within a plate keeps the planner's names; a move between plates renames both", %{
    project: project,
    layout: layout
  } do
    layout =
      update_in(
        layout,
        ["plates", Access.at(0)],
        &Map.merge(&1, %{"name" => "Test prints", "kind" => "test"})
      )

    {:ok, turned} = Plates.place(project, layout, "lid", 1, [170, 120], 90)

    assert [%{"name" => "Test prints", "kind" => "test"}, %{"name" => "Pin"}] = turned["plates"]

    {:ok, moved} = Plates.place(project, turned, "lid", 2, [60, 70], 0)
    assert [%{"name" => "Base", "kind" => "test"}, %{"name" => "Pin, Lid"}] = moved["plates"]
  end

  test "a drop on a layout laid out before the scene changed is refused as stale", %{
    project: project,
    layout: layout
  } do
    File.write!(Path.join(project.dir, ".clay/scene.json"), ~s({"objects": []}))
    assert {:error, :stale} = Plates.place(project, layout, "lid", 2, [60, 70], 0)
    refute File.exists?(Plates.custom_path(project))
    assert Plates.cached(project) == nil
  end

  test "a plate of two colours with no tower yet needs one", %{layout: layout} do
    layout =
      layout
      |> put_in(["parts", "base", "color"], "#10B981")
      |> put_in(["parts", "lid", "color"], "#10b981")
      |> put_in(["parts", "pin", "color"], "#f59e0b")

    refute Plates.needs_tower?(layout, 1)

    two = update_in(layout, ["plates", Access.at(0), "objects"], &(&1 ++ [%{"id" => "pin"}]))
    assert Plates.needs_tower?(two, 1)
    refute Plates.needs_tower?(put_in(two, ["plates", Access.at(0), "tower"], [12, 200]), 1)

    # One part's colour and the colour its print extras paint on it are two filaments.
    painted = put_in(layout, ["parts", "pin", "paint"], ["#1c1a18"])
    assert Plates.needs_tower?(painted, 2)
    refute Plates.needs_tower?(layout, 2)
  end

  test "a drop that names no part or plate is refused", %{project: project, layout: layout} do
    assert {:error, "bracket isn't a printed part"} =
             Plates.place(project, layout, "bracket", 1, [10, 10], 0)

    assert {:error, "there is no plate 4"} = Plates.place(project, layout, "lid", 4, [10, 10], 0)

    assert {:error, "that isn't a place on a plate"} =
             Plates.place(project, layout, "lid", 1, ["far", 10], 0)

    refute File.exists?(Plates.custom_path(project))
  end

  test "Arrange forgets the arrangement, and Undo puts it back", %{
    project: project,
    layout: layout
  } do
    assert Plates.reset(project, "x1c") == nil
    {:ok, _} = Plates.place(project, layout, "lid", 2, [60, 70], 0)
    kept = Plates.custom(project, "x1c")

    # Only the printer it was made for gives it up.
    assert Plates.reset(project, "a1mini") == nil
    assert Plates.custom(project, "x1c") == kept

    body = Plates.reset(project, "x1c")
    assert Plates.custom(project, "x1c") == nil
    :ok = Plates.restore(project, body)
    assert Plates.custom(project, "x1c") == kept
  end

  test "the agent's plates become the arrangement, checked for shape", %{project: project} do
    Clay.Chat.subscribe(project.id)

    assert :ok =
             Plates.put_custom(project, "x1c", [
               [%{"id" => "lid", "at" => [40, 50], "turn_z" => -30}]
             ])

    assert %{
             "plates" => [
               %{"objects" => [%{"id" => "lid", "at" => [40.0, 50.0], "turn_z" => 330.0}]}
             ]
           } = Plates.custom(project, "x1c")

    assert_receive {:plates, :changed}

    for bad <- [
          [[%{"id" => "lid"}]],
          ["lid"],
          [],
          [[]],
          [[%{"id" => "lid", "at" => [1, 2], "turn_z" => "90"}]],
          "lid"
        ] do
      assert {:error, "plates is a list of plates" <> _} = Plates.put_custom(project, "x1c", bad)
    end

    assert {:error, "bracket: not printed parts" <> _} =
             Plates.put_custom(project, "x1c", [[%{"id" => "bracket", "at" => [1, 2]}]])

    assert {:error, "lid: on more than one plate"} =
             Plates.put_custom(project, "x1c", [
               [%{"id" => "lid", "at" => [1, 2]}],
               [%{"id" => "lid", "at" => [3, 4]}]
             ])

    assert Plates.custom(project, "x1c")["plates"]
           |> hd()
           |> Map.get("objects")
           |> hd()
           |> Map.get("id") == "lid"
  end

  test "an identical normalized arrangement preserves its bytes, hash and change notifications",
       %{
         project: project
       } do
    Clay.Chat.subscribe(Project.key(project))

    stored = %{
      "printer" => "x1c",
      "plates" => [
        %{"objects" => [%{"id" => "lid", "at" => [40.001, 50], "turn_z" => -30}]}
      ]
    }

    body = Jason.encode!(stored)
    File.write!(Plates.custom_path(project), body)
    hash = Plates.input_hash(project, "x1c")

    assert :ok =
             Plates.put_custom(project, "x1c", [
               [%{"id" => "lid", "at" => [40, 50.0], "turn_z" => 330}]
             ])

    assert File.read!(Plates.custom_path(project)) == body
    assert Plates.input_hash(project, "x1c") == hash
    refute_receive {:plates, :changed}

    assert :ok =
             Plates.put_custom(project, "x1c", [
               [%{"id" => "lid", "at" => [41, 50], "turn_z" => 330}]
             ])

    assert_receive {:plates, :changed}
    refute Plates.input_hash(project, "x1c") == hash
  end

  test "an arrangement file in any other shape isn't one", %{project: project} do
    File.write!(
      Plates.custom_path(project),
      ~s({"printer": "x1c", "plates": [{"objects": [{"id": "lid", "at": [1, 2], "turn_z": "x"}]}]})
    )

    assert Plates.custom(project, "x1c") == nil

    File.write!(Plates.custom_path(project), ~s({"printer": "x1c", "plates": ["lid"]}))
    assert Plates.custom(project, "x1c") == nil
  end

  test "an arrangement makes the last export stale", %{project: project, layout: layout} do
    before = Export.input_hash(project, nil, "x1c")
    {:ok, _} = Plates.place(project, layout, "lid", 2, [60, 70], 0)
    refute Export.input_hash(project, nil, "x1c") == before
  end

  test "run/2 refuses hosted processing before writing plates", %{project: project} do
    original = Application.fetch_env!(:clay, :hosted)
    Application.put_env(:clay, :hosted, true)
    on_exit(fn -> Application.put_env(:clay, :hosted, original) end)

    output = Project.path(project, "out/plates")
    File.rm_rf!(output)
    refute File.exists?(output)
    assert {:error, "not available in hosted Clay"} = Plates.run(project)
    refute File.exists?(output)
  end

  test "run/2 refuses an unknown printer before rendering", %{project: project} do
    File.rm_rf!(Project.path(project, "out/plates"))
    assert {:error, "no printer \"k1\"" <> _} = Plates.run(project, printer: "k1")
    refute File.exists?(Project.path(project, "out/plates"))
  end

  test "run/2 reports rendering failures before laying out plates", %{project: project} do
    File.rm_rf!(Project.path(project, "out/plates"))
    File.rm(Path.join(project.dir, "parts.scad"))

    assert {:error, "the parts don't render, so there are no plates to lay out:\n" <> reason} =
             Plates.run(project)

    for id <- ~w(base lid pin), do: assert(reason =~ "#{id}:")
    assert reason =~ "parts.scad"
    refute File.exists?(Project.path(project, "out/plates"))
  end

  describe "run/2" do
    @describetag :openscad
    @describetag timeout: to_timeout(minute: 5)

    setup %{project: project} do
      # Plain plates, without Bambu Studio's profiles.
      cli = Application.get_env(:clay, :bambu_cli)
      Application.put_env(:clay, :bambu_cli, nil)
      on_exit(fn -> Application.put_env(:clay, :bambu_cli, cli) end)

      File.write!(Path.join(project.dir, "parts.scad"), """
      part = "base";
      if (part == "base") cube([40, 30, 10]); else cube([20, 20, 4]);
      """)

      part = fn id ->
        %{
          "id" => id,
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "parts.scad", "defines" => %{"part" => id}}
        }
      end

      File.write!(
        Path.join(project.dir, ".clay/scene.json"),
        Jason.encode!(%{"version" => 1, "objects" => [part.("base"), part.("lid")]})
      )

      File.rm_rf!(Project.path(project, "out/plates"))
      :ok
    end

    test "lays out the plates once, and the layout stays cached until the scene changes", %{
      project: project
    } do
      assert {:ok, layout} = Plates.run(project)
      assert %{"plates" => [_ | _], "parts" => %{"base" => _, "lid" => _}} = layout
      # Hashed before the run read the scene, after it rendered: what it reads is what it hashed.
      assert Plates.cached(project)["input_hash"] == layout["input_hash"]
      assert File.ls!(Project.path(project, "out/plates")) == ["x1c.json"]

      {:ok, _} = Clay.Scene.update_object(project, "lid", %{"name" => "Lid"})
      assert Plates.cached(project) == nil
      assert {:error, :stale} = Plates.place(project, layout, "lid", 1, [60, 70], 0)
      assert Plates.cached(project) == nil
    end
  end
end
