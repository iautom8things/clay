defmodule Clay.ProjectsCardTest do
  # shared: application config local_owner and workspace are global
  use Clay.DataCase, async: false
  @moduletag area: :storage
  @moduletag :tmp_dir

  import ExUnit.CaptureLog

  alias Clay.{Accounts, Assembly, Projects, Repo, Thumbnails}
  alias Clay.Accounts.Scope
  alias Clay.Projects.{Card, Record}

  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    local_owner = Application.get_env(:clay, :local_owner, false)
    Application.put_env(:clay, :workspace, tmp)
    # Clay Local imports new workspace folders when it lists projects.
    Application.put_env(:clay, :local_owner, true)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Application.put_env(:clay, :local_owner, local_owner)
    end)

    %{scope: Scope.for_user(Accounts.local_owner!())}
  end

  @tag spec: "clay.projects.bounded_card_reads"
  test "a new project's row holds its card, and a title change refreshes it", %{scope: scope} do
    {:ok, project} = Projects.create(scope, "Knurled knob")

    assert %{"title" => "Knurled knob", "parts" => 0, "objects" => 0, "collision" => false} =
             card(project)

    assert card(project)["touched"] == Projects.touched_at(project)

    Projects.update(project, title: "Larger knurled knob")
    assert card(project)["title"] == "Larger knurled knob"
  end

  @tag spec: "clay.projects.bounded_card_reads"
  test "a refreshed card shows the manifest's counts, collision and picture", %{scope: scope} do
    {:ok, project} = Projects.create(scope, "Tray")

    write_scene!(project, %{
      "objects" => [%{"role" => "part"}, %{"role" => "part"}, %{"role" => "fixture"}],
      "collisions" => [%{"a" => "tray", "b" => "lid"}]
    })

    File.write!(Thumbnails.path(project), "png")
    assert :ok = Projects.refresh_card(project)

    view = Card.view(Repo.get!(Record, project.id))
    assert %{parts: 2, objects: 3, collision: true, photo: false} = view
    assert view.thumb =~ "/files/#{project.id}/.clay/out/card.png?v="
  end

  @tag :openscad
  @tag spec: "clay.projects.bounded_card_reads"
  test "a render through Assembly refreshes the card's counts", %{scope: scope} do
    {:ok, project} = Projects.create(scope, "Block")
    assert {:ok, _} = Assembly.render(project, views: false)

    objects = Assembly.manifest(project)["objects"]
    assert objects != []
    assert card(project)["objects"] == length(objects)
    assert card(project)["parts"] == Enum.count(objects, &(&1["role"] == "part"))
  end

  @tag :openscad
  @tag :clay_py
  @tag spec: "clay.projects.bounded_card_reads"
  test "a finished card picture refreshes the card", %{scope: scope} do
    {:ok, project} = Projects.create(scope, "Picture block")
    assert Card.stale_thumb?(card(project))
    Phoenix.PubSub.subscribe(Clay.PubSub, Thumbnails.topic(scope.tenant_id))

    Thumbnails.ensure_cards(Projects.cards(scope))
    project_id = project.id
    assert_receive {:thumb, ^project_id}, 120_000

    assert card(project)["picture"] == ".clay/out/card.png"
    refute Card.stale_thumb?(card(project))
  end

  @tag spec: "clay.projects.bounded_card_reads"
  test "a refresh from a draft or scratch folder leaves the parent's card alone", %{
    scope: scope
  } do
    {:ok, project} = Projects.create(scope, "Parent")
    before = card(project)

    draft = %{project | dir: Path.join(project.dir, ".clay/drafts/try"), title: "Draft"}
    File.mkdir_p!(draft.dir)
    assert :ok = Projects.refresh_card(draft)
    assert :ok = Projects.refresh_card(%{project | id: nil, title: "Scratch"})

    assert card(project) == before
  end

  @tag spec: "clay.projects.bounded_card_reads"
  test "an older read that commits last leaves the newer card", %{scope: scope} do
    {:ok, project} = Projects.create(scope, "Raced")
    newer = System.os_time(:microsecond) + 60_000_000

    Repo.update_all(from(r in Record, where: r.id == ^project.id),
      set: [card: %{"v" => 1, "title" => "Newer read"}, card_read_at: newer]
    )

    assert :ok = Projects.refresh_card(%{project | title: "Older read"})
    assert card(project)["title"] == "Newer read"
  end

  @tag spec: "clay.projects.bounded_card_reads"
  test "listing imports a new workspace folder, fills its card and drops it once removed", %{
    scope: scope,
    tmp_dir: tmp
  } do
    dir = Path.join(tmp, "handmade")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "part.scad"), "cube(10);")

    assert [%Record{slug: "handmade", card: nil} = record] = Projects.cards(scope)
    assert Card.view(record).title == "Handmade"

    assert :ok = Projects.fill_cards(scope, [record.id])
    assert [%Record{card: %{"title" => "Handmade", "v" => 1}}] = Projects.cards(scope)

    File.rm_rf!(dir)
    assert Projects.cards(scope) == []
  end

  @tag spec: "clay.projects.bounded_card_reads"
  test "a malformed project.json leaves a placeholder card instead of failing the listing", %{
    scope: scope,
    tmp_dir: tmp
  } do
    dir = Path.join(tmp, "broken")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "part.scad"), "cube(10);")
    [record] = Projects.cards(scope)

    File.mkdir_p!(Path.join(dir, ".clay"))
    File.write!(Path.join(dir, ".clay/project.json"), "{not json")

    assert capture_log(fn -> assert :ok = Projects.fill_cards(scope, [record.id]) end) =~
             record.id

    assert [%Record{card: nil} = record] = Projects.cards(scope)
    assert Card.view(record).title == "Broken"
  end

  @tag spec: "clay.projects.bounded_card_reads"
  test "cards come newest first by the touched time their cards read", %{scope: scope} do
    {:ok, old} = Projects.create(scope, "Old one")
    {:ok, new} = Projects.create(scope, "New one")
    now = System.os_time(:second)

    for {project, at} <- [{old, now - 3_600}, {new, now - 60}] do
      File.touch!(Path.join(project.dir, ".clay"), at)
      File.touch!(Path.join(project.dir, project.main), at)
      assert :ok = Projects.refresh_card(project)
    end

    assert Enum.map(Projects.cards(scope), & &1.id) == [new.id, old.id]
    assert Enum.map(Projects.list(scope), & &1.id) == [new.id, old.id]
  end

  test "deleting a project cancels its background thumbnail render and never recreates its folder",
       %{scope: scope} do
    on_exit(fn -> Clay.History.settle() end)
    {:ok, project} = Projects.create(scope, "Transient hinge")

    Thumbnails.ensure_cards(Projects.cards(scope))
    # Synchronize with the Thumbnails GenServer so the project is actively queued or drawing.
    _ = Thumbnails.pending()

    assert :ok = Projects.delete(scope, project.id)
    refute File.exists?(project.dir)
    refute MapSet.member?(Thumbnails.pending(), project.id)
    assert {:error, :not_found} = Projects.get(scope, project.id)

    # Settling all background thumbnail and reel tasks must not recreate the deleted folder.
    :ok = Clay.History.settle()
    refute File.exists?(project.dir)

    # A stale card refresh on the deleted struct is a safe no-op.
    assert :ok = Projects.refresh_card(project)
    refute File.exists?(project.dir)
  end

  defp card(project), do: Repo.get!(Record, project.id).card

  defp write_scene!(project, manifest) do
    path = Assembly.manifest_path(project)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(manifest))
  end
end
