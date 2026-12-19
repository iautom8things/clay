defmodule Clay.Workpad.DraftsTest do
  use Clay.TestCase, async: true
  @moduletag area: :history

  alias Clay.{Project, Projects, Scene}
  alias Clay.Workpad.Drafts

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-drafts-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    %{project: %Project{slug: "drafts", dir: dir, title: "Drafts", main: "box.scad"}}
  end

  @tag spec: "clay.drafting_areas.opens_empty_or_with_objects"
  test "an area starts empty without an implicit part", %{project: project} do
    File.write!(Path.join(project.dir, "box.scad"), "cube(10);")
    assert {:ok, meta} = Drafts.open(project, "Sliding lid", [])
    assert meta["id"] == "sliding-lid"
    target = Drafts.project(project, meta)
    assert target.id == nil and target.main == nil
    assert Project.key(target) != Project.key(project)
    assert target.slug == "drafts__draft_sliding-lid"
    assert Scene.load(target).objects == []
    assert File.ls!(target.dir) == [".clay"]
    assert Enum.sort(File.ls!(Project.clay_dir(target))) == ~w(draft.json scene.json)
    assert File.read!(Path.join(project.dir, "box.scad")) == "cube(10);"
  end

  @tag spec: "clay.drafting_areas.safe_names"
  test "names produce safe unique ids and reject duplicate or reserved names", %{project: p} do
    assert {:ok, a} = Drafts.open(p, " Pequeña caja! ")
    assert a["name"] == "Pequeña caja!"
    assert a["id"] == "pequena-caja"
    assert {:ok, b} = Drafts.open(p, "Pequena caja")
    assert b["id"] == "pequena-caja-2"
    assert {:ok, c} = Drafts.open(p, "小箱")
    assert c["id"] == "draft"

    for {name, reason} <- [
          {"", "Give the draft a name with letters or digits."},
          {"!!!", "Give the draft a name with letters or digits."},
          {"MAIN", "Main is the design, so choose another draft name."},
          {"main", "Main is the design, so choose another draft name."},
          {"Pequeña caja!",
           "A draft named Pequeña caja! is already open. Reuse it or choose another name."},
          {String.duplicate("a", 41), "Keep the draft name to at most 40 characters."},
          {<<255>>, "Give the draft a readable name."},
          {nil, "Give the draft a name as text."},
          {%{}, "Give the draft a name as text."}
        ] do
      assert {:error, ^reason} = Drafts.open(p, name)
    end
  end

  @tag spec: "clay.drafting_areas.safe_names"
  test "display names retain decimals while only ids are slugged", %{project: p} do
    assert {:ok, meta} = Drafts.open(p, " Wall 2.6 mm ")
    assert meta["name"] == "Wall 2.6 mm"
    assert Drafts.valid_id?(meta["id"])
    assert {:ok, ^meta} = Drafts.get(p, meta["id"])
    assert Drafts.project(p, meta).title == "Wall 2.6 mm"
    assert [^meta] = Drafts.list(p)
  end

  @tag spec: "clay.drafting_areas.safe_names"
  test "bad ids and mismatched metadata cannot touch files", %{project: p} do
    assert {:ok, meta} = Drafts.open(p, "Safe")
    before = File.read!(Path.join(p.dir, ".clay/drafts/safe/.clay/draft.json"))

    for id <- ["..", "a/b", ".", "Sliding-Lid", "main", String.duplicate("a", 41), nil, 1, %{}] do
      reason = "No open draft #{inspect(id)}. Use list_drafts to see open drafts."
      assert {:error, ^reason} = Drafts.get(p, id)
      assert {:error, ^reason} = Drafts.discard(p, id)
    end

    assert File.read!(Path.join(p.dir, ".clay/drafts/safe/.clay/draft.json")) == before

    File.write!(
      Path.join(p.dir, ".clay/drafts/safe/.clay/draft.json"),
      Jason.encode!(%{meta | "id" => "wrong"})
    )

    assert {:error, "No open draft \"safe\". Use list_drafts to see open drafts."} =
             Drafts.get(p, "safe")
  end

  @tag spec: "clay.drafting_areas.safe_names"
  test "invalid metadata names, timestamps and maps cannot appear as open drafts", %{project: p} do
    assert {:ok, meta} = Drafts.open(p, "Safe")
    file = Project.path(p, "drafts/safe/.clay/draft.json")

    for fields <- [
          %{"name" => "main"},
          %{"at" => nil},
          %{"at" => "not-a-date"},
          %{"pulled" => []},
          %{"context" => []},
          %{"clean" => []}
        ] do
      bytes = Jason.encode!(Map.merge(meta, fields))
      File.write!(file, bytes)

      assert {:error, "No open draft \"safe\". Use list_drafts to see open drafts."} =
               Drafts.get(p, "safe")

      assert Drafts.list(p) == []
      assert File.read!(file) == bytes
    end

    File.write!(file, Jason.encode!(meta))
    assert {:ok, ^meta} = Drafts.get(p, "safe")
  end

  @tag spec: "clay.drafting_areas.no_symlinks"
  test "opening refuses a symlinked drafts root without writing outside the project", %{
    project: p
  } do
    outside = p.dir <> "-outside"
    File.mkdir!(outside)
    on_exit(fn -> File.rm_rf(outside) end)
    File.ln_s!(outside, Project.path(p, "drafts"))

    assert {:error, "Draft files must stay inside the project, without symlinks."} =
             Drafts.open(p, "Safe")

    assert File.ls!(outside) == []
  end

  @tag spec: "clay.drafting_areas.no_symlinks"
  test "a refused id reservation keeps the draft intact", %{project: p} do
    assert {:ok, meta} = Drafts.open(p, "Safe")
    target = Drafts.project(p, meta)
    File.ln_s!(p.dir, Project.path(p, "drafts/.discarded-safe"))

    assert {:error, "Draft files must stay inside the project, without symlinks."} =
             Drafts.discard(p, meta["id"])

    assert {:ok, ^meta} = Drafts.get(p, meta["id"])
    assert File.dir?(target.dir)
    # Only the regular file a discard writes reserves an id.
    assert Drafts.discarded(p) == []
    assert Enum.map(Drafts.list(p), & &1["id"]) == ["safe"]
    assert Drafts.open?(p, "safe")

    # A folder by that name is no reservation either, so the draft stays.
    File.rm!(Project.path(p, "drafts/.discarded-safe"))
    File.mkdir!(Project.path(p, "drafts/.discarded-safe"))

    assert {:error, "Could not discard the draft: its reservation is not a file"} =
             Drafts.discard(p, meta["id"])

    assert File.dir?(target.dir)
    assert Drafts.discarded(p) == []
    assert Drafts.open?(p, "safe")
  end

  test "discard reports a removal failure and leaves the inaccessible bytes", %{project: p} do
    assert {:ok, meta} = Drafts.open(p, "Safe")
    target = Drafts.project(p, meta)
    locked = Path.join(target.dir, "locked")
    File.mkdir!(locked)
    File.write!(Path.join(locked, "keep"), "draft bytes")
    File.chmod!(locked, 0)
    on_exit(fn -> File.chmod(locked, 0o700) end)

    assert {:error, "Could not delete the draft's files: " <> _} = Drafts.discard(p, meta["id"])

    File.chmod!(locked, 0o700)
    assert File.read!(Path.join(locked, "keep")) == "draft bytes"
  end

  @tag spec: "clay.drafting_areas.no_symlinks"
  test "a draft has no symlink and retention can read the project", %{project: p} do
    assert {:ok, meta} = Drafts.open(p, "Lid")
    target = Drafts.project(p, meta)
    assert {:ok, _} = Clay.Retention.Files.entries(p.dir)
    assert File.lstat!(target.dir).type == :directory
    assert File.lstat!(Project.path(target, "draft.json")).type == :regular
    bytes = File.read!(Project.path(target, "draft.json"))
    refute bytes =~ p.dir
    File.rename!(target.dir, target.dir <> "-real")
    File.ln_s!(target.dir <> "-real", target.dir)

    assert {:error, "No open draft \"lid\". Use list_drafts to see open drafts."} =
             Drafts.get(p, meta["id"])

    assert {:error, "No open draft \"lid\". Use list_drafts to see open drafts."} =
             Drafts.discard(p, meta["id"])

    assert File.exists?(target.dir <> "-real")
  end

  @tag spec: "clay.drafting_areas.opens_empty_or_with_objects"
  test "opening a large root brings no root files", %{project: p} do
    for n <- 1..512, do: File.write!(Path.join(p.dir, "#{n}.scad"), "cube(1);")
    assert {:ok, meta} = Drafts.open(p, "One thing")
    assert File.ls!(Drafts.project(p, meta).dir) == [".clay"]
  end

  @tag spec: "clay.drafting_areas.lasts_across_turns"
  test "listing skips half built and unreadable folders and discard keeps pictures", %{project: p} do
    assert {:ok, meta} = Drafts.open(p, "Lid")
    File.mkdir_p!(Project.path(p, "drafts/.tmp-1"))
    File.mkdir_p!(Project.path(p, "drafts/broken/.clay"))
    File.write!(Project.path(p, "drafts/broken/.clay/draft.json"), "broken")
    File.write!(Project.path(p, "drafts/copies.jsonl"), "{}\n")
    File.mkdir_p!(Project.path(p, "workpad"))
    File.write!(Project.path(p, "workpad/picture.png"), "picture")
    assert Drafts.list(p) == [meta]
    assert :ok = Drafts.discard(p, meta["id"])
    assert Drafts.list(p) == []
    assert File.read!(Project.path(p, "workpad/picture.png")) == "picture"
  end

  # A discard reserves the id, then removes the folder. A draft whose discard
  # is under way or failed partway is closed, though get/2 still finds it, so
  # discard can run again by id.
  @tag spec: "clay.drafting_areas.lasts_across_turns"
  test "a reserved id closes its draft while the files are still going", %{project: p} do
    assert Drafts.discarded(p) == []
    {:ok, _} = Drafts.open(p, "Going")
    {:ok, _} = Drafts.open(p, "Kept")

    for name <- ~w(going zeta alpha Bad main),
        do: File.write!(Project.path(p, "drafts/.discarded-" <> name), "")

    assert Drafts.discarded(p) == ["alpha", "going", "zeta"]
    assert Enum.map(Drafts.list(p), & &1["id"]) == ["kept"]
    refute Drafts.open?(p, "going")
    assert Drafts.open?(p, "kept")
    refute Drafts.open?(p, "zeta")
    assert {:ok, _} = Drafts.get(p, "going")
    assert :ok = Drafts.discard(p, "going")
    refute File.exists?(Project.path(p, "drafts/going"))
  end

  @tag spec: "clay.studio_landing.discard"
  test "discard waits for an admitted render and a late render cannot recreate it", %{project: p} do
    {:ok, meta} = Drafts.open(p, "In flight")
    draft = Drafts.project(p, meta)
    supervisor = start_supervised!(Task.Supervisor)
    parent = self()

    render =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Clay.Assembly.while_idle(draft, fn ->
          send(parent, {:render_admitted, self()})

          receive do
            :finish_render -> Clay.Assembly.render(draft, views: false)
          end
        end)
      end)

    assert_receive {:render_admitted, rendering}

    discard =
      Task.Supervisor.async_nolink(supervisor, fn ->
        send(parent, :discard_requested)
        Drafts.discard(p, meta["id"])
      end)

    assert_receive :discard_requested
    send(rendering, :finish_render)
    assert {:ok, _} = Task.await(render)
    assert :ok = Task.await(discard)

    assert {:error, %{"scene" => "This draft was discarded. Choose Main or an open draft."}} =
             Clay.Assembly.render(draft, views: false)

    refute File.exists?(draft.dir)
    {:ok, next} = Drafts.open(p, "In flight")
    refute next["id"] == meta["id"]
  end

  @tag spec: "clay.drafting_areas.runaway_guard"
  test "the draft past the open limit is refused as a loop guard", %{project: p} do
    assert Drafts.max_open() == 50
    at = DateTime.to_iso8601(DateTime.utc_now())

    for n <- 1..2 do
      file = Project.path(p, "drafts/draft-#{n}/.clay/draft.json")
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, Jason.encode!(%{id: "draft-#{n}", name: "Draft #{n}", at: at}))
    end

    assert length(Drafts.list(p)) == 2
    assert {:ok, _} = Drafts.open(p, "Draft 3", max_open: 3)
    assert {:error, message} = Drafts.open(p, "One more", max_open: 3)

    assert message ==
             "3 drafts are open, which only happens when something loops. Discard the ones you're done with, or ask the person."

    assert length(Drafts.list(p)) == 3
  end

  @tag spec: "clay.drafting_areas.no_symlinks"
  test "metadata and files keep working when the project folder moves", %{project: p} do
    assert {:ok, meta} = Drafts.open(p, "Lid")
    moved = p.dir <> "-moved"
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(moved) end)
    File.rename!(p.dir, moved)
    p = %{p | dir: moved}
    assert {:ok, ^meta} = Drafts.get(p, meta["id"])
    assert {:ok, target} = Drafts.project(p, meta["id"])
    assert Scene.load(target).objects == []
    assert {:ok, _} = Projects.safe_path(p, Path.join(target.dir, ".clay/scene.json"))
  end

  @tag spec: "clay.drafting_areas.retention"
  test "sweep drops only idle render output and protects the current target", %{project: p} do
    areas =
      for n <- 1..3 do
        {:ok, meta} = Drafts.open(p, "Draft #{n}")
        target = Drafts.project(p, meta)
        File.mkdir_p!(Project.path(target, "out"))
        File.write!(Path.join(target.dir, "part.scad"), "cube(1);")
        File.write!(Project.path(target, "out/scene.json"), String.duplicate("a", 100))
        {meta, target}
      end

    [{_, old}, {_, middle}, {current, target}] = areas
    now = System.os_time(:second)

    for {_, area} <- areas do
      age =
        cond do
          area == old -> 90_000
          area == middle -> 10
          true -> 0
        end

      for file <- [
            Scene.path(area),
            Path.join(area.dir, "part.scad"),
            Project.path(area, "out/scene.json")
          ],
          do: File.touch!(file, now - age)
    end

    assert :ok = Drafts.sweep(p, current: current["id"], budget: 100)
    refute File.exists?(Project.path(old, "out"))
    refute File.exists?(Project.path(middle, "out"))
    assert File.exists?(Project.path(target, "out/scene.json"))

    for {_, area} <- areas do
      assert File.read!(Path.join(area.dir, "part.scad")) == "cube(1);"
      assert File.regular?(Scene.path(area))
      assert File.regular?(Project.path(area, "draft.json"))
    end
  end

  @tag spec: "clay.drafting_areas.lasts_across_turns"
  test "a scene edit dates the draft and moves it to the top of the list", %{project: p} do
    {:ok, first} = Drafts.open(p, "First")
    {:ok, second} = Drafts.open(p, "Second")
    scene = Scene.path(Drafts.project(p, first))
    {:ok, opened, _} = DateTime.from_iso8601(first["at"])

    # Opening can write the scene in the whole second after "at". That is no edit.
    File.touch!(scene, DateTime.to_unix(opened) + 1)
    assert Drafts.list(p) == [second, first]

    edited = System.os_time(:second) + 3600
    File.touch!(scene, edited)

    assert [%{"id" => "first", "at" => at}, %{"id" => "second"}] = Drafts.list(p)
    assert at == edited |> DateTime.from_unix!() |> DateTime.to_iso8601()
  end

  @tag spec: "clay.drafting_areas.lasts_across_turns"
  test "a render alone neither dates a draft nor moves it up the list", %{project: p} do
    {:ok, first} = Drafts.open(p, "First")
    {:ok, second} = Drafts.open(p, "Second")
    # A Take preview or a copy renders its source and rewrites the manifest, cache hit or not.
    # A render also writes generated SCAD and Clay's library.
    target = Drafts.project(p, first)

    for file <- [
          Clay.Assembly.manifest_path(target),
          Project.path(target, "out/gen/box.scad"),
          Project.path(target, "clay.scad")
        ] do
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "{}")
      File.touch!(file, System.os_time(:second) + 3600)
    end

    assert Drafts.list(p) == [second, first]
  end

  @tag spec: "clay.drafting_areas.retention"
  test "sweep drops the idle output of a draft that has no scad file", %{project: p} do
    {:ok, meta} = Drafts.open(p, "Primitives")
    target = Drafts.project(p, meta)
    File.mkdir_p!(Project.path(target, "out"))
    File.write!(Project.path(target, "out/scene.json"), "{}")
    idle = System.os_time(:second) - 2 * 86_400

    for file <- [Scene.path(target), Project.path(target, "out/scene.json")],
        do: File.touch!(file, idle)

    assert :ok = Drafts.sweep(p)
    refute File.exists?(Project.path(target, "out"))
    assert File.regular?(Scene.path(target))
  end

  @tag spec: "clay.print_flow.source"
  test "a print snapshot leaves out render output and history", %{project: p} do
    {:ok, meta} = Drafts.open(p, "Printed")
    source = Drafts.project(p, meta)
    File.write!(Path.join(source.dir, "part.scad"), "cube(1);")

    for rel <- ~w(.clay/out/part.stl .clay/history/1/meta.json export/old.3mf) do
      File.mkdir_p!(Path.dirname(Path.join(source.dir, rel)))
      File.write!(Path.join(source.dir, rel), "old")
    end

    assert {:ok, snapshot} = Drafts.print_snapshot(p, source)
    on_exit(fn -> File.rm_rf(snapshot.dir) end)

    assert File.read!(Path.join(snapshot.dir, "part.scad")) == "cube(1);"
    assert File.regular?(Scene.path(snapshot))
    refute File.exists?(Path.join(snapshot.dir, ".clay/out"))
    refute File.exists?(Path.join(snapshot.dir, ".clay/history"))
    refute File.exists?(Path.join(snapshot.dir, "export"))
  end

  @tag spec: "clay.drafting_areas.inputs_stay_on_the_project"
  test "new media is copied on the next call and scad inputs stay independent", %{project: p} do
    {:ok, meta} = Drafts.open(p, "Lid")
    File.mkdir_p!(Project.media_dir(p))
    File.write!(Project.path(p, "media/later.png"), "later")
    File.write!(Project.path(p, "media/code.scad"), "cube(2);")
    assert :ok = Drafts.refresh_links(p, meta)
    target = Drafts.project(p, meta)

    refute File.stat!(Project.path(p, "media/later.png")).inode ==
             File.stat!(Project.path(target, "media/later.png")).inode

    refute File.stat!(Project.path(p, "media/code.scad")).inode ==
             File.stat!(Project.path(target, "media/code.scad")).inode

    File.write!(Project.path(p, "media/replacement.png"), "new bytes")
    File.rename!(Project.path(p, "media/replacement.png"), Project.path(p, "media/later.png"))
    assert :ok = Drafts.refresh_links(p, meta)
    assert File.read!(Project.path(target, "media/later.png")) == "new bytes"
  end

  @tag spec: "clay.drafting_areas.inputs_stay_on_the_project"
  test "refresh refuses missing metadata and a symlinked destination", %{project: p} do
    assert {:ok, meta} = Drafts.open(p, "Safe")
    target = Drafts.project(p, meta)
    File.mkdir_p!(Project.media_dir(p))
    source = Project.path(p, "media/photo.png")
    File.write!(source, "original photo")
    assert :ok = Drafts.refresh_links(p, meta)
    copy = Project.path(target, "media/photo.png")
    File.rm!(copy)
    File.ln_s!(source, copy)

    assert {:error, "Draft files must stay inside the project, without symlinks."} =
             Drafts.refresh_links(p, meta)

    assert File.read!(source) == "original photo"
    File.rm!(Project.path(target, "draft.json"))

    assert {:error, "No open draft \"safe\". Use list_drafts to see open drafts."} =
             Drafts.refresh_links(p, meta)

    assert File.read!(source) == "original photo"
  end

  @tag spec: "clay.drafting_areas.inputs_stay_on_the_project"
  test "refresh ignores absent and symlinked source inputs while retaining the last copy", %{
    project: p
  } do
    assert {:ok, meta} = Drafts.open(p, "Safe")
    target = Drafts.project(p, meta)
    File.mkdir_p!(Project.media_dir(p))
    source = Project.path(p, "media/photo.png")
    File.write!(source, "original photo")
    assert :ok = Drafts.refresh_links(p, meta)
    copy = Project.path(target, "media/photo.png")
    File.rm!(source)
    assert :ok = Drafts.refresh_links(p, meta)
    assert File.read!(copy) == "original photo"

    File.ln_s!(copy, source)
    assert :ok = Drafts.refresh_links(p, meta)
    assert File.read!(copy) == "original photo"
    assert File.read_link!(source) == copy
  end

  @tag spec: "clay.drafting_areas.no_symlinks"
  test "scratch leaves drafts and workpad behind", %{project: p} do
    {:ok, meta} = Drafts.open(p, "Lid")
    File.mkdir_p!(Project.path(p, "workpad"))

    for {source, index} <- Enum.with_index([p, Drafts.project(p, meta)]) do
      work = Path.join(p.dir, "scratch-#{index}")
      # Put scratch outside its source to avoid linking its own folder.
      work = if source == p, do: p.dir <> "-scratch", else: work
      on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(work) end)
      Projects.scratch(source, work)
      refute File.exists?(Path.join(work, ".clay/drafts"))
      refute File.exists?(Path.join(work, ".clay/workpad"))
    end
  end

  @tag spec: "clay.drafting_areas.no_symlinks"
  test "scratch copies cached negatives and never links to or through a link", %{project: p} do
    outside = Path.join(p.dir <> "-outside", "target.stl")
    File.mkdir_p!(Path.dirname(outside))
    File.write!(outside, "outside")
    on_exit(fn -> File.rm_rf(Path.dirname(outside)) end)
    scratches = p.dir <> "-scratch"
    on_exit(fn -> File.rm_rf(scratches) end)
    negatives = Project.path(p, "out/negative")
    File.mkdir_p!(negatives)
    File.write!(Path.join(negatives, "hole.stl"), "solid hole")
    File.ln_s!(outside, Path.join(negatives, "planted.stl"))
    File.write!(Path.join(p.dir, "main.scad"), "cube(10);\n")

    # A regular negative arrives as a copy, so writing the copy leaves the
    # original alone. A link in the project's negatives is left out.
    work = Path.join(scratches, "copied")
    Projects.scratch(p, work)
    copy = Path.join(work, ".clay/out/negative/hole.stl")
    assert File.read!(copy) == "solid hole"
    File.write!(copy, "changed")
    assert File.read!(Path.join(negatives, "hole.stl")) == "solid hole"
    refute File.exists?(Path.join(work, ".clay/out/negative/planted.stl"))

    # A negatives folder that is a link carries nothing.
    File.rename!(negatives, negatives <> "-real")
    File.ln_s!(Path.dirname(outside), negatives)
    work = Path.join(scratches, "linked-folder")
    Projects.scratch(p, work)
    assert File.ls!(Path.join(work, ".clay/out/negative")) == []
    File.rm!(negatives)
    File.rename!(negatives <> "-real", negatives)

    # A link planted in the work folder itself gets nothing written through it.
    work = Path.join(scratches, "planted")
    File.mkdir_p!(Path.join(work, ".clay/out/negative"))
    File.ln_s!(outside, Path.join(work, ".clay/out/negative/hole.stl"))
    Projects.scratch(p, work)
    assert File.read!(outside) == "outside"
  end

  @tag spec: "clay.drafting_areas.lasts_across_turns"
  test "the reminder names an original that moved without refusing unrelated edits", %{project: p} do
    File.write!(Path.join(p.dir, "box.scad"), "cube(10);\n")
    {:ok, meta} = Drafts.open(p, "Box tweak", objects: ["main"])
    refute Drafts.reminder_line(p) =~ "moved in main"
    File.write!(Path.join(p.dir, "other.scad"), "cube(5);\n")
    refute Drafts.reminder_line(p) =~ "moved in main"
    File.write!(Path.join(p.dir, "box.scad"), "cube(12);\n")
    assert Drafts.reminder_line(p) =~ ~s|#{meta["id"]} "Box tweak": main (moved in main)|
    result = Clay.MCP.Tools.Drafts.run("list_drafts", %{}, p)
    assert hd(result.content).text =~ "Changed in main: main"
  end

  @tag spec: "clay.drafting_views.manifest_urls_resolve"
  test "viewer manifests rebase every nested URL, keep unknown URLs and survive a move", %{
    project: p
  } do
    p = %{p | id: Ecto.UUID.generate()}
    Clay.Chat.subscribe(Project.key(p))
    assert :ok = Drafts.sweep(p)
    assert_receive {:areas, :changed}
    assert {:ok, meta} = Drafts.open(p, "Lid with spaces")
    assert_receive {:areas, :changed}
    draft = Drafts.project(p, meta)
    refute Drafts.rendered?(p, meta["id"])
    File.mkdir_p!(Project.path(draft, "out"))
    old = fn rel -> "/files/old-folder/#{URI.encode(rel)}?v=render%20one" end

    manifest = %{
      "version" => "one",
      "objects" => [
        %{
          "url" => old.(".clay/out/lid one.stl"),
          "marks" => %{"url" => old.(".clay/out/marks.json")},
          "paint" => %{"url" => old.(".clay/out/paint.json")}
        }
      ],
      "negatives" => [%{"url" => old.(".clay/out/negative.stl")}],
      "collisions" => [%{"url" => old.(".clay/out/collision.stl")}],
      "other" => %{"url" => "https://example.com/keep.png"}
    }

    File.write!(Clay.Assembly.manifest_path(draft), Jason.encode!(manifest))
    assert Drafts.rendered?(p, meta["id"])

    expected = fn rel ->
      Clay.Downloads.fetch_url(p, ".clay/drafts/lid-with-spaces/#{rel}", "render one")
    end

    shown = Drafts.viewer_manifest(p, meta["id"])
    [object] = shown["objects"]
    assert object["url"] == expected.(".clay/out/lid one.stl")
    assert object["marks"]["url"] == expected.(".clay/out/marks.json")
    assert object["paint"]["url"] == expected.(".clay/out/paint.json")
    assert hd(shown["negatives"])["url"] == expected.(".clay/out/negative.stl")
    assert hd(shown["collisions"])["url"] == expected.(".clay/out/collision.stl")
    assert shown["other"]["url"] == "https://example.com/keep.png"
    moved = p.dir <> "-moved"
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(moved) end)
    File.rename!(p.dir, moved)
    assert Drafts.viewer_manifest(%{p | dir: moved}, meta["id"]) == shown
    assert :ok = Drafts.discard(%{p | dir: moved}, meta["id"])
    assert_receive {:areas, :changed}
    refute Drafts.rendered?(p, "../bad")
    assert Drafts.viewer_manifest(p, "../bad") == nil
  end

  @tag spec: "clay.drafting_areas.lasts_across_turns"
  test "a draft pulled from another draft reports changes in that source", %{project: p} do
    {:ok, a} = Drafts.open(p, "From A")
    {:ok, b} = Drafts.open(p, "Into B")
    source = Drafts.project(p, a)

    object =
      Clay.Scene.Object.from_map(%{
        "id" => "widget",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "widget.scad"}
      })

    :ok = Scene.save(source, %Scene{objects: [object]})
    File.write!(Path.join(source.dir, "widget.scad"), "cube(1);")
    assert {:ok, _} = Clay.Workpad.Drafts.Copy.copy(p, a["id"], b["id"], ["widget"], [])
    {:ok, b} = Drafts.get(p, b["id"])
    assert Drafts.origin_changes(p, b) == %{}
    File.write!(Path.join(source.dir, "widget.scad"), "cube(2);")
    assert Drafts.origin_changes(p, b) == %{"widget" => a["id"]}
    assert Drafts.reminder_line(p) =~ "widget (moved in from-a)"
    result = Clay.MCP.Tools.Drafts.run("list_drafts", %{}, p)
    assert hd(result.content).text =~ "Changed in from-a: widget"
  end

  @tag :fix1
  @tag spec: "clay.drafting_areas.no_symlinks"
  test "T1 in-place writes to cloned meshes and media cannot change Main", %{project: p} do
    File.write!(Path.join(p.dir, "logo.stl"), "original mesh")
    File.mkdir_p!(Project.media_dir(p))
    File.write!(Project.path(p, "media/photo.png"), "original photo")
    {:ok, meta} = Drafts.open(p, "Independent")
    assert :ok = Drafts.bring_named(p, meta, %{"file" => "logo.stl"})
    target = Drafts.project(p, meta)

    for mode <- [:fresh, :legacy], rel <- ["logo.stl", ".clay/media/photo.png"] do
      source = Path.join(p.dir, rel)
      copy = Path.join(target.dir, rel)
      original = File.read!(source)

      if mode == :legacy do
        File.rm!(copy)
        File.ln!(source, copy)
        assert :ok = Drafts.refresh_links(p, meta)
        assert :ok = Drafts.bring_named(p, meta, %{"file" => "logo.stl"})
      else
        assert File.read!(copy) == original
      end

      refute File.stat!(source).inode == File.stat!(copy).inode
      File.write!(copy, "changed in draft")
      assert File.read!(source) == original
    end
  end

  @tag :fix1
  @tag spec: "clay.drafting_areas.lasts_across_turns"
  test "L5 malformed draft objects remain identifiable without hiding healthy drafts", %{
    project: p
  } do
    {:ok, healthy} = Drafts.open(p, "Healthy")

    for {object, index} <-
          Enum.with_index([
            %{"id" => "x", "role" => "part", "source" => "abc"},
            %{"id" => %{"bad" => 1}, "role" => "part", "source" => %{}}
          ]) do
      {:ok, meta} = Drafts.open(p, "Bad #{index}")
      target = Drafts.project(p, meta)
      bytes = Jason.encode!(%{version: 1, objects: [object]})
      File.write!(Scene.path(target), bytes)
      File.mkdir_p!(Project.path(target, "out"))

      File.write!(
        Project.path(target, "out/scene.json"),
        Jason.encode!(%{version: "stale", objects: []})
      )

      assert {:error, message} = Drafts.read_scene(target)
      assert message =~ "won't load"
      reminder = Drafts.reminder_line(p)
      assert reminder =~ meta["name"] and reminder =~ healthy["name"]
      assert reminder =~ "won't load"
      result = Clay.MCP.Tools.Drafts.run("list_drafts", %{}, p)
      assert hd(result.content).text =~ "won't load"
      assert Drafts.viewer_manifest(p, meta["id"]) == nil
      assert File.read!(Scene.path(target)) == bytes
      assert :ok = Drafts.discard(p, meta["id"])
    end

    assert {:ok, %Scene{objects: []}} = Drafts.read_scene(Drafts.project(p, healthy))
  end
end
