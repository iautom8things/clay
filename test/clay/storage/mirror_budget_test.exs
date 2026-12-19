defmodule Clay.Storage.MirrorBudgetTest do
  # Control's mirrors under one disk budget, with checkpoints in the Local
  # backend: a run past the budget evicts mirrors past their account's share
  # first, then the least recently opened, and opening an evicted project
  # mirrors it again.
  #
  # Not covered here: that eviction holds the project row's share lock, and
  # that it writes the new marker before it deletes any file. The sandbox
  # shares one connection, so the lock never waits, and the order only shows
  # when a run dies between the two steps.
  # shared: application config hosted is global
  use Clay.DataCase, async: false
  @moduletag area: :storage
  use Oban.Testing, repo: Clay.Repo

  import Clay.StorageFixtures
  import ExUnit.CaptureLog

  alias Clay.{Chat, Projects}
  alias Clay.Projects.Record
  alias Clay.Storage.{Archive, Checkpoint, Checkpoints, Local, Mirror, MirrorRecord}

  @moduletag :tmp_dir

  # Control's own files, which eviction never touches.
  @control %{
    ".clay/project.json" => ~s({"title": "Box"}),
    ".clay/media/photo.jpg" => "control's photo",
    ".clay/chat.jsonl" => "{}\n"
  }

  setup %{tmp_dir: tmp} do
    put_env(:project_storage, {Local, %{root: Path.join(tmp, "objects")}})
    projects = for name <- ~w(a b c), into: %{}, do: {name, project(tmp, name)}
    %{tmp: tmp, projects: projects}
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:clay, key)
    Application.put_env(:clay, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:clay, key, old)
        :error -> Application.delete_env(:clay, key)
      end
    end)
  end

  defp project(tmp, name) do
    {actor, project} = project_fixture(Path.join(tmp, name))
    write(project.dir, @control)
    {:ok, lease} = Checkpoints.acquire(actor, project, Ecto.UUID.generate())
    %{actor: actor, project: project, lease: lease, tmp: tmp}
  end

  # Another project of `p`'s account.
  defp sibling(p, tmp, name) do
    {:ok, project} = Projects.create(p.actor, name, workspace: tmp)
    write(project.dir, @control)
    {:ok, lease} = Checkpoints.acquire(p.actor, project, Ecto.UUID.generate())
    %{p | project: project, lease: lease}
  end

  defp write(dir, files) do
    for {rel, body} <- files do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, body)
    end
  end

  defp turn_files(scad \\ "cube(10);\n") do
    url = "/project-assets/0b5c1c88-30d8-4c58-a0b2-3f1d1b3e4a6f/.clay/out/objects/box.stl?v=1"
    box = %{"id" => "box", "name" => "Box", "role" => "part", "url" => url}

    meta = %{
      "n" => 1,
      "files" => ["main.scad"],
      "label" => "Made a box.",
      "at" => "2026-10-10T00:00:00Z",
      "source" => "agent"
    }

    %{
      "main.scad" => scad,
      ".clay/scene.json" => ~s({"objects": []}),
      ".clay/out/scene.json" => Jason.encode!(%{"objects" => [box]}),
      ".clay/out/card.png" => "card",
      ".clay/out/objects/box.stl" => :binary.copy("solid box\n", 4096),
      ".clay/history/0001/meta.json" => Jason.encode!(meta),
      ".clay/history/0001/main.scad" => scad
    }
  end

  # A turn whose mesh is 280 KiB, about twice the mirror of `turn_files/1`.
  defp big_files,
    do: Map.put(turn_files(), ".clay/out/objects/box.stl", :binary.copy("solid box\n", 28_672))

  defp promote(p, files) do
    source = Path.join(p.tmp, "source-#{System.unique_integer([:positive])}")
    write(source, files)
    archive = Path.join(p.tmp, "checkpoint-#{System.unique_integer([:positive])}.tar.zst")
    {:ok, %{path: path}} = Archive.pack(source, archive)
    base = Repo.get!(Record, p.project.id).storage_version
    {:ok, claim} = Checkpoints.stage(p.actor, p.project, p.lease.token, File.read!(path))

    {:ok, %{version: version}} =
      Checkpoints.promote(p.actor, p.project, p.lease.token, base, claim)

    version
  end

  defp mirror(p) do
    put_env(:hosted, true)

    try do
      Mirror.perform(%Oban.Job{args: %{"project_id" => p.project.id}})
    after
      Application.put_env(:clay, :hosted, false)
    end
  end

  defp open(p), do: Mirror.ensure(Projects.get!(p.project.id))

  defp ledger(p), do: Repo.get(MirrorRecord, p.project.id)
  defp total, do: Repo.aggregate(MirrorRecord, :sum, :bytes) |> Decimal.to_integer()

  defp marker(p),
    do: p.project.dir |> Path.join(".clay/mirror.json") |> File.read!() |> Jason.decode!()

  # Every file in the project but control's.
  defp mirrored(p) do
    dir = p.project.dir

    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        File.regular?(path),
        rel = Path.relative_to(path, dir),
        not Map.has_key?(@control, rel),
        into: %{},
        do: {rel, File.read!(path)}
  end

  # The charge recomputed from the disk: each file its size in 4 KiB blocks
  # and at least 16 KiB, each folder holding them 16 KiB.
  defp charge_on_disk(p) do
    files = mirrored(p)

    folders =
      for {rel, _body} <- files,
          folder <- rel |> Path.split() |> Enum.drop(-1) |> Enum.scan(&Path.join(&2, &1)),
          into: MapSet.new(),
          do: folder

    blocks = for {_rel, body} <- files, do: max(div(byte_size(body) + 4095, 4096) * 4096, 16_384)
    Enum.sum(blocks) + MapSet.size(folders) * 16_384
  end

  # No ledger row and no mirrored file but the marker; control's files as
  # they were.
  defp evicted?(p) do
    ledger(p) == nil and Map.keys(mirrored(p)) -- [".clay/mirror.json"] == [] and
      Enum.all?(@control, fn {rel, body} -> File.read!(Path.join(p.project.dir, rel)) == body end)
  end

  @tag spec: "clay.history.restore_and_undo"
  test "a run past the budget evicts the least recently opened, and opening one mirrors it again",
       %{projects: %{"a" => a, "b" => b, "c" => c}} do
    for p <- [a, b, c], do: promote(p, turn_files())

    assert :ok = mirror(a)
    one = ledger(a).bytes
    assert one == charge_on_disk(a)

    # Room for two and a half mirrors: a third evicts one.
    put_env(:mirror_budget, div(one * 5, 2))

    assert :ok = mirror(b)
    assert ledger(b).bytes == charge_on_disk(b)
    b_files = mirrored(b)
    # Opened since b was mirrored, so b goes first.
    open(a)
    refute_enqueued(worker: Mirror)

    assert :ok = mirror(c)
    assert evicted?(b)
    assert marker(b) == %{"evicted" => 1}
    assert ledger(a).bytes == charge_on_disk(a)
    assert ledger(c).bytes == charge_on_disk(c)
    assert total() <= div(one * 5, 2)

    # Opening b queues a run, which mirrors the latest checkpoint again and
    # evicts a, now the least recently opened.
    open(b)
    assert_enqueued(worker: Mirror, args: %{project_id: b.project.id})
    assert :ok = mirror(b)

    assert mirrored(b) == b_files
    assert ledger(b).bytes == charge_on_disk(b)
    assert evicted?(a)
    assert ledger(c).bytes == charge_on_disk(c)
    assert total() <= div(one * 5, 2)
  end

  test "an evicted project keeps its refused version refused",
       %{projects: %{"a" => a, "b" => b}} do
    promote(a, turn_files())
    assert :ok = mirror(a)

    # Version 2's object holds other bytes than its recorded SHA-256.
    v2 = promote(a, turn_files("cube(20);\n"))
    sha = Repo.get!(Record, a.project.id).checkpoint_sha256
    {Local, config} = Application.fetch_env!(:clay, :project_storage)
    :ok = Local.put(config, Checkpoints.checkpoint_key(a.project.id, sha), "other bytes")
    assert :ok = mirror(a)
    assert %{"version" => 1, "failed" => ^v2} = marker(a)

    put_env(:mirror_budget, 1)
    promote(b, turn_files())
    assert :ok = mirror(b)

    assert evicted?(a)
    assert marker(a) == %{"evicted" => 1, "failed" => v2}
    open(a)
    refute_enqueued(worker: Mirror)
  end

  test "a version without a render says so once, not again when mirrored after eviction",
       %{projects: %{"a" => a, "b" => b}} do
    undrawn = "Clay didn't finish drawing this version. Ask Clay to draw it again."
    statuses = fn -> Enum.count(Chat.history(a.project), &(&1["text"] == undrawn)) end

    promote(a, Map.delete(turn_files(), ".clay/out/scene.json"))
    assert :ok = mirror(a)
    a_files = mirrored(a)
    assert statuses.() == 1

    put_env(:mirror_budget, 1)
    promote(b, turn_files())
    assert :ok = mirror(b)
    assert evicted?(a)

    open(a)
    assert :ok = mirror(a)
    assert mirrored(a) == a_files
    assert statuses.() == 1
  end

  test "an account past its share loses its own mirrors first, so another's stays",
       %{tmp: tmp, projects: %{"a" => h1, "c" => t}} do
    h2 = sibling(h1, tmp, "h2")
    for p <- [h1, h2, t], do: promote(p, turn_files())

    assert :ok = mirror(h1)
    one = ledger(h1).bytes
    # Room for two and a half mirrors: each account's share is one and a
    # quarter, so one account holding two is past it.
    put_env(:mirror_budget, div(one * 5, 2))
    assert :ok = mirror(h2)

    assert :ok = mirror(t)
    assert evicted?(h1)

    # Its owner keeps both pages open: each run mirroring the evicted one
    # again evicts the other, never t's.
    for evicted <- [h1, h2, h1] do
      open(h1)
      open(h2)
      assert :ok = mirror(evicted)
      assert ledger(evicted).bytes == charge_on_disk(evicted)
      assert evicted?(if evicted == h1, do: h2, else: h1)

      open(t)
      assert ledger(t).bytes == charge_on_disk(t)
      refute_enqueued(worker: Mirror, args: %{project_id: t.project.id})
      assert total() <= div(one * 5, 2)
    end
  end

  test "when the budget holds less than a mirror per account, the account holding the most loses its mirrors first",
       %{tmp: tmp, projects: %{"a" => h1, "b" => t, "c" => u}} do
    h2 = sibling(h1, tmp, "h2")
    v = project(tmp, "v")
    for p <- [h1, h2, t, u, v], do: promote(p, turn_files())
    for p <- [t, u, v, h1, h2], do: assert(:ok = mirror(p))
    one = ledger(t).bytes
    # Every page opened, H's last.
    for p <- [t, u, v, h1, h2], do: open(p)

    # Room for three and a half mirrors: each of the four accounts' share
    # is less than one mirror, so each keeps its newest one in its share.
    put_env(:mirror_budget, div(one * 7, 2))
    promote(h1, turn_files("cube(20);\n"))
    assert :ok = mirror(h1)

    # The run reserved h1's old mirror and its new one, so three others go:
    # H's other mirror first, past H's share, then the least recently opened.
    assert evicted?(h2)
    assert evicted?(t)
    assert evicted?(u)
    refute evicted?(v)
    assert ledger(h1).bytes == charge_on_disk(h1)
    assert total() <= div(one * 7, 2)
  end

  test "an account's newest mirror counts within its share, so one just opened outlasts an idle one",
       %{projects: %{"a" => x, "b" => y, "c" => z}} do
    promote(y, turn_files())
    assert :ok = mirror(y)
    small = ledger(y).bytes
    promote(x, big_files())
    assert :ok = mirror(x)
    big = ledger(x).bytes
    open(x)

    # z's run reserves at least a small mirror, so one more must go. Each of
    # the three accounts' share is less than x's mirror and more than y's.
    budget = big + 2 * small - 1
    assert big > div(budget, 3) and small < div(budget, 3)
    put_env(:mirror_budget, budget)
    promote(z, turn_files())
    assert :ok = mirror(z)

    assert evicted?(y)
    refute evicted?(x)
    assert total() <= budget
  end

  test "a run counts its own mirror at what its write leaves, so the account's other mirror stays",
       %{tmp: tmp, projects: %{"a" => a1, "b" => b}} do
    a2 = sibling(a1, tmp, "a2")
    promote(b, big_files())
    assert :ok = mirror(b)
    big = ledger(b).bytes
    for p <- [a1, a2], do: promote(p, turn_files())
    for p <- [a1, a2], do: assert(:ok = mirror(p))
    small = ledger(a1).bytes
    open(a2)

    # a1's new version: its run holds the old mirror and the new one, three
    # small mirrors with a2's, so one more must go. Once written, A holds
    # two, within its share; counting both of a1's put a2 past it.
    budget = big + 3 * small - 1
    assert 2 * small <= div(budget, 2) and 3 * small > div(budget, 2)
    put_env(:mirror_budget, budget)
    promote(a1, turn_files("cube(20);\n"))
    assert :ok = mirror(a1)

    assert evicted?(b)
    refute evicted?(a2)
    assert ledger(a1).bytes == charge_on_disk(a1)
    assert total() <= budget
  end

  test "a run that keeps failing after its writes holds one reservation, not one per attempt",
       %{projects: %{"a" => a}} do
    promote(a, turn_files())
    # A folder where the marker goes: each attempt writes the files, then
    # can't write the marker.
    blocker = Path.join(a.project.dir, ".clay/mirror.json")
    File.mkdir_p!(blocker)

    held =
      for _attempt <- 1..3 do
        capture_log(fn -> assert {:error, {".clay/mirror.json", :eisdir}} = mirror(a) end)
        assert ledger(a).bytes >= charge_on_disk(a)
        ledger(a).bytes
      end

    # The first attempt found nothing on disk; the next two each find its
    # files and reserve the same again.
    assert [_first, second, second] = held

    File.rmdir!(blocker)
    assert :ok = mirror(a)
    assert ledger(a).bytes == charge_on_disk(a)
  end

  # Control stops as a run records the measured charge, its last step, so
  # the ledger keeps what the run reserved.
  defp stop_before_measure do
    Repo.query!("""
    CREATE FUNCTION pg_temp.stopped() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'control stopped'; END
    $$
    """)

    Repo.query!(
      "CREATE TRIGGER mirror_budget_test_stopped BEFORE UPDATE OF bytes ON project_mirrors FOR EACH ROW EXECUTE FUNCTION pg_temp.stopped()"
    )
  end

  test "a run stopped after its writes, before it records their charge, leaves the ledger at least the disk's",
       %{projects: %{"a" => a}} do
    # Rows naming the mirrored mesh: 0.1 MB with nil URLs, 0.7 MB once each
    # URL is rebuilt, which the reservation must cover.
    named = %{"url" => "/project-assets/k/.clay/out/objects/box.stl"}
    rows = Jason.encode!(%{"negatives" => List.duplicate(named, 8_000)})
    promote(a, Map.put(turn_files(), ".clay/out/scene.json", rows))
    stop_before_measure()

    capture_log(fn ->
      assert {:error,
              {%Postgrex.Error{postgres: %{code: :raise_exception, message: "control stopped"}},
               [_ | _]}} = mirror(a)
    end)

    assert %{"version" => 1} = marker(a)
    assert File.stat!(Path.join(a.project.dir, ".clay/out/scene.json")).size > 700_000
    assert ledger(a).bytes >= charge_on_disk(a)
  end

  test "a manifest past 1 MiB once rebuilt is neither written nor reserved",
       %{projects: %{"a" => a}} do
    # 300 KB as archived, 1.3 MB once each row gains `"url":null`.
    rows = Jason.encode!(%{"negatives" => List.duplicate(%{}, 100_000)})
    promote(a, Map.put(turn_files(), ".clay/out/scene.json", rows))
    stop_before_measure()

    capture_log(fn ->
      assert {:error,
              {%Postgrex.Error{postgres: %{code: :raise_exception, message: "control stopped"}},
               [_ | _]}} = mirror(a)
    end)

    refute File.exists?(Path.join(a.project.dir, ".clay/out/scene.json"))
    assert ledger(a).bytes >= charge_on_disk(a)
    assert ledger(a).bytes - charge_on_disk(a) < 1_048_576
  end

  test "a mirror whose project folder is gone is evicted by dropping its row",
       %{projects: %{"a" => a, "b" => b}} do
    promote(a, turn_files())
    assert :ok = mirror(a)
    File.rm_rf!(a.project.dir)

    put_env(:mirror_budget, 1)
    promote(b, turn_files())
    assert :ok = mirror(b)
    assert ledger(a) == nil
    refute File.exists?(a.project.dir)
  end

  test "an erased project's ledger row goes with it", %{projects: %{"a" => a}} do
    promote(a, turn_files())
    assert :ok = mirror(a)
    assert %MirrorRecord{} = ledger(a)

    Repo.delete_all(from c in Checkpoint, where: c.project_id == ^a.project.id)
    Repo.delete!(Repo.get!(Record, a.project.id))
    assert ledger(a) == nil
  end
end
