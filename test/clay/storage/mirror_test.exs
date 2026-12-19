defmodule Clay.Storage.MirrorTest do
  # Control's mirror of a promoted checkpoint, with checkpoints in MinIO. The
  # fixtures are packed and promoted as a worker would, then the job runs
  # hosted, where project URLs take the /project-assets route.
  # shared: application config hosted is global
  use Clay.DataCase, async: false
  @moduletag area: :storage
  setup do
    Clay.Test.Hosted.put_env(:history_thumbnails, true)
    :ok
  end

  @moduletag :integration
  use Oban.Testing, repo: Clay.Repo

  import Clay.StorageFixtures

  alias Clay.{Chat, Thumbnails}
  alias Clay.Projects.Record
  alias Clay.Storage.{Archive, Checkpoint, Checkpoints, Mirror, S3}
  alias Clay.Test.HeldStorage

  @moduletag :minio
  @moduletag :tmp_dir

  @worker "/project-assets/0b5c1c88-30d8-4c58-a0b2-3f1d1b3e4a6f"
  @pause %{"reason" => "wall_time", "hosted" => true}

  setup %{tmp_dir: tmp} do
    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)
    on_exit(fn -> delete_bucket(config) end)
    put_env(:project_storage, {S3, config})

    {actor, project} = project_fixture(Path.join(tmp, "project"))
    {:ok, lease} = Checkpoints.acquire(actor, project, Ecto.UUID.generate())

    # Control's own files: its project.json holds the allowance pause.
    write(project.dir, %{
      ".clay/project.json" => Jason.encode!(%{"title" => "Box", "allowance_pause" => @pause}),
      ".clay/media/photo.jpg" => "control's photo",
      ".clay/chat.jsonl" => "{}\n",
      "main.scad" => "cube(1); // the starter\n"
    })

    %{actor: actor, project: project, lease: lease, config: config, tmp: tmp, versions: 0}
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

  defp write(dir, files) do
    for {rel, body} <- files do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, body)
    end
  end

  # What a worker's turn leaves: sources, scene, render, history, card and
  # the files the mirror must never copy.
  defp turn_files(scad \\ "cube(10);\n") do
    manifest = %{
      "version" => 1_791_000_000_000,
      "objects" => [
        object("box", "#{@worker}/.clay/out/objects/box.stl?v=0123456789ab"),
        object("evil", "https://evil.example/x.stl"),
        object("up", "#{@worker}/.clay/out/objects/../../../etc/passwd"),
        object("scan", "#{@worker}/scans/scan.glb?v=1")
      ],
      "negatives" => [
        %{"part" => "box", "url" => "#{@worker}/.clay/out/negative/lid__1.stl?v=../x"}
      ],
      "collisions" => [%{"id" => "a__b", "url" => "#{@worker}/.clay/out/fit/a__b.stl?v=1"}]
    }

    %{
      "main.scad" => scad,
      "parts/lid.scad" => "cube(2);\n",
      ".clay/scene.json" => ~s({"objects": []}),
      ".clay/guide.json" => "{}",
      ".clay/project.json" => Jason.encode!(%{"title" => "Box", "allowance_pause" => nil}),
      ".clay/out/scene.json" => Jason.encode!(manifest),
      ".clay/out/card.png" => "card",
      ".clay/out/objects/box.stl" => "solid box",
      ".clay/out/objects/box.json" => "{}",
      ".clay/out/negative/lid__1.stl" => "solid negative",
      ".clay/out/negative/lid__1.json" => "{}",
      ".clay/history/0001/meta.json" => meta(1),
      ".clay/history/0001/main.scad" => scad,
      ".clay/history/0001/thumb.png" => "thumb",
      ".clay/media/worker.jpg" => "the worker's",
      ".clay/codex/clay-thread" => Ecto.UUID.generate(),
      ".clay/plugins/texture/run.json" => "{}",
      "scans/scan.stl" => "solid scan"
    }
  end

  defp object(id, url),
    do: %{"id" => id, "name" => String.capitalize(id), "role" => "part", "url" => url}

  defp meta(n, fields \\ %{}) do
    %{
      "n" => n,
      "files" => ["main.scad"],
      "label" => "Made a box.",
      "at" => "2026-10-10T00:00:00Z"
    }
    |> Map.put("source", "agent")
    |> Map.merge(fields)
    |> Jason.encode!()
  end

  # Revision `n`'s meta.json of exactly `size` bytes, its label padded.
  defp meta_of_size(n, size) do
    pad = size - byte_size(meta(n, %{"label" => ""}))
    meta(n, %{"label" => String.duplicate("x", pad)})
  end

  # Packs `files` as a checkpoint and promotes it, as the worker and the
  # checkpoints consumer would.
  defp promote(ctx, files) do
    source = Path.join(ctx.tmp, "source-#{System.unique_integer([:positive])}")
    write(source, files)
    archive = Path.join(ctx.tmp, "checkpoint-#{System.unique_integer([:positive])}.tar.zst")
    {:ok, %{path: path}} = Archive.pack(source, archive)
    promote_bytes(ctx, File.read!(path))
  end

  # A checkpoint no worker's disk could pack, such as a name over 255 bytes,
  # which erl_tar writes as a pax record.
  defp fake_version(ctx, files) do
    tar = Path.join(ctx.tmp, "forged-#{System.unique_integer([:positive])}.tar")

    :ok =
      :erl_tar.create(String.to_charlist(tar), for({rel, body} <- files, do: {~c"#{rel}", body}))

    promote_bytes(ctx, tar |> File.read!() |> :zstd.compress() |> IO.iodata_to_binary())
  end

  defp promote_bytes(ctx, data) do
    base = Repo.get!(Record, ctx.project.id).storage_version
    {:ok, claim} = Checkpoints.stage(ctx.actor, ctx.project, ctx.lease.token, data)

    {:ok, %{version: version}} =
      Checkpoints.promote(ctx.actor, ctx.project, ctx.lease.token, base, claim)

    version
  end

  defp mirror(ctx) do
    put_env(:hosted, true)

    try do
      perform_job(Mirror, %{project_id: ctx.project.id})
    after
      Application.put_env(:clay, :hosted, false)
    end
  end

  defp read(ctx, rel), do: File.read!(Path.join(ctx.project.dir, rel))
  defp exists?(ctx, rel), do: File.exists?(Path.join(ctx.project.dir, rel))
  defp marker(ctx), do: Jason.decode!(read(ctx, ".clay/mirror.json"))

  defp statuses(ctx),
    do: for(%{"kind" => "status", "text" => text} <- Chat.history(ctx.project), do: text)

  test "copies the allowlist and nothing else, keeping control's own files", ctx do
    write(ctx.project.dir, %{
      "old.scad" => "sphere(1);\n",
      ".clay/out/objects/gone.stl" => "solid gone",
      ".clay/out/objects/.mirror-7" => "a run that stopped",
      ".clay/out/looks/1.png" => "a look control drew"
    })

    version = promote(ctx, turn_files())
    assert :ok = mirror(ctx)

    assert read(ctx, "main.scad") == "cube(10);\n"
    assert read(ctx, "parts/lid.scad") == "cube(2);\n"
    assert read(ctx, ".clay/scene.json") == ~s({"objects": []})
    assert read(ctx, ".clay/guide.json") == "{}"
    assert read(ctx, ".clay/out/objects/box.stl") == "solid box"
    assert read(ctx, ".clay/out/negative/lid__1.stl") == "solid negative"
    assert read(ctx, ".clay/out/card.png") == "card"
    assert read(ctx, ".clay/history/0001/thumb.png") == "thumb"
    assert read(ctx, ".clay/history/0001/main.scad") == "cube(10);\n"
    assert %{"objects" => [_ | _]} = Jason.decode!(read(ctx, ".clay/out/scene.json"))

    for rel <- ~w(.clay/codex .clay/plugins .clay/media/worker.jpg .clay/out/objects/box.json
                  .clay/out/negative/lid__1.json scans/scan.stl),
        do: refute(exists?(ctx, rel), rel)

    # Control's files stay as they were; mirrored kinds this version lacks go.
    assert %{"allowance_pause" => @pause} = Jason.decode!(read(ctx, ".clay/project.json"))
    assert Clay.Projects.get!(ctx.project.id).allowance_pause == @pause
    assert read(ctx, ".clay/media/photo.jpg") == "control's photo"
    assert read(ctx, ".clay/chat.jsonl") == "{}\n"
    refute exists?(ctx, "old.scad")
    refute exists?(ctx, ".clay/out/objects/gone.stl")
    refute exists?(ctx, ".clay/out/objects/.mirror-7")
    assert exists?(ctx, ".clay/out/looks/1.png")

    assert marker(ctx) == %{
             "version" => version,
             "sha256" => sha(ctx),
             "skipped" => [],
             "skipped_count" => 0
           }

    # The next version drops parts/lid.scad and the revision's thumbnail.
    files =
      turn_files("cube(12);\n") |> Map.drop(["parts/lid.scad", ".clay/history/0001/thumb.png"])

    version = promote(ctx, files)
    assert :ok = mirror(ctx)
    assert read(ctx, "main.scad") == "cube(12);\n"
    refute exists?(ctx, "parts/lid.scad")
    refute File.dir?(Path.join(ctx.project.dir, "parts"))
    refute exists?(ctx, ".clay/history/0001/thumb.png")
    assert marker(ctx)["version"] == version
    assert Path.wildcard(Path.join(ctx.project.dir, "**/.mirror-*"), match_dot: true) == []
  end

  test "rebuilds the manifest's URLs for this project, or drops them", ctx do
    version = promote(ctx, turn_files())
    assert :ok = mirror(ctx)

    %{"objects" => objects, "negatives" => [negative], "collisions" => [collision]} =
      Jason.decode!(read(ctx, ".clay/out/scene.json"))

    urls = Map.new(objects, &{&1["id"], &1["url"]})
    id = ctx.project.id

    assert urls["box"] == "/project-assets/#{id}/.clay/out/objects/box.stl?v=0123456789ab"
    assert urls["evil"] == nil
    assert urls["up"] == nil
    assert urls["scan"] == nil
    assert negative["url"] == "/project-assets/#{id}/.clay/out/negative/lid__1.stl?v=#{version}"
    assert collision["url"] == nil
  end

  test "a file over its cap is skipped and listed in mirror.json", ctx do
    big = :binary.copy("x", 2 * 1024 * 1024)
    promote(ctx, Map.put(turn_files(), "big.scad", big))
    assert :ok = mirror(ctx)

    refute exists?(ctx, "big.scad")
    assert read(ctx, "main.scad") == "cube(10);\n"
    assert marker(ctx)["skipped"] == ["big.scad"]
  end

  test "mirror.json lists the first 100 skipped files and counts them all", ctx do
    # Every mount reads the marker, so a forged archive can't make it long.
    over =
      for n <- 1..150,
          into: %{},
          do: {".clay/history/#{n + 1}/meta.json", meta_of_size(n + 1, 4_097)}

    promote(ctx, Map.merge(turn_files(), over))
    assert :ok = mirror(ctx)

    assert %{"skipped" => listed, "skipped_count" => 150} = marker(ctx)
    assert listed == over |> Map.keys() |> Enum.sort() |> Enum.take(100)
    assert read(ctx, "main.scad") == "cube(10);\n"
  end

  test "runs once per version, and never at version 0", ctx do
    assert :ok = mirror(ctx)
    refute exists?(ctx, ".clay/mirror.json")
    assert read(ctx, "main.scad") == "cube(1); // the starter\n"

    version = promote(ctx, turn_files())
    assert :ok = mirror(ctx)
    assert marker(ctx)["version"] == version
    assert marker(ctx)["version"] == Repo.get!(Record, ctx.project.id).storage_version

    File.rm!(Path.join(ctx.project.dir, "main.scad"))
    Chat.subscribe(ctx.project.id)
    assert :ok = mirror(ctx)
    refute exists?(ctx, "main.scad")
    refute_received {:project, :changed}
  end

  test "broadcasts the project, the manifest and the history, and the card to the projects page",
       ctx do
    promote(ctx, turn_files())
    Chat.subscribe(ctx.project.id)
    Phoenix.PubSub.subscribe(Clay.PubSub, Thumbnails.topic(ctx.project.tenant_id))
    assert :ok = mirror(ctx)

    assert_received {:project, :changed}
    assert_received {:viewer, :scene, %{"objects" => [%{"id" => "box"} | _]}}
    assert_received {:history, :changed}
    project_id = ctx.project.id
    assert_received {:thumb, ^project_id}
  end

  test "a promotion while a run executes queues another, and the mirror ends at the newer version",
       ctx do
    promote(ctx, turn_files())
    {:ok, _} = Mirror.enqueue(ctx.project.id)
    {:ok, _} = Mirror.enqueue(ctx.project.id)
    assert [job] = all_enqueued(worker: Mirror)

    # The first run starts and mirrors version 1; version 2 commits meanwhile.
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "executing"])
    assert :ok = mirror(ctx)
    newer = promote(ctx, turn_files("cube(20);\n"))
    {:ok, _} = Mirror.enqueue(ctx.project.id)

    assert [%{state: "executing"}, %{state: "available"}] =
             Repo.all(
               from j in Oban.Job, where: j.worker == "Clay.Storage.Mirror", order_by: j.id
             )

    assert :ok = mirror(ctx)
    assert marker(ctx)["version"] == newer
    assert read(ctx, "main.scad") == "cube(20);\n"
  end

  test "a checkpoint that doesn't match, or is over 100 MB, keeps the old mirror and says so once",
       ctx do
    promote(ctx, turn_files())
    assert :ok = mirror(ctx)

    # Version 2's object holds other bytes than its recorded SHA-256.
    v2 = promote(ctx, turn_files("cube(20);\n"))
    key = Checkpoints.checkpoint_key(ctx.project.id, sha(ctx))
    :ok = S3.put(ctx.config, key, "other bytes")
    assert :ok = mirror(ctx)
    assert :ok = mirror(ctx)

    assert read(ctx, "main.scad") == "cube(10);\n"
    assert %{"version" => 1, "failed" => ^v2} = marker(ctx)

    assert statuses(ctx) == [
             "Clay couldn't show the latest version here. It's saved, so ask Clay to keep going."
           ]

    # A mount doesn't queue it again.
    Mirror.ensure(Clay.Projects.get!(ctx.project.id))
    refute_enqueued(worker: Mirror)

    v3 = promote(ctx, turn_files("cube(30);\n"))

    Repo.update_all(
      from(c in Checkpoint, where: c.project_id == ^ctx.project.id and c.version == ^v3),
      set: [size: 100_000_001]
    )

    assert :ok = mirror(ctx)
    assert read(ctx, "main.scad") == "cube(10);\n"
    assert marker(ctx)["failed"] == v3
    assert length(statuses(ctx)) == 2
  end

  test "a GET that fails is retried, on the next mount too, and marks nothing failed", ctx do
    promote(ctx, turn_files())
    assert :ok = mirror(ctx)

    # Version 2's object is missing for now: S3 trouble, not a bad checkpoint.
    promote(ctx, turn_files("cube(20);\n"))
    key = Checkpoints.checkpoint_key(ctx.project.id, sha(ctx))
    body = S3.get(ctx.config, key) |> elem(1)
    :ok = S3.delete(ctx.config, key)

    put_env(:hosted, true)
    assert {:error, :not_found} = perform_job(Mirror, %{project_id: ctx.project.id}, attempt: 5)
    refute Map.has_key?(marker(ctx), "failed")
    assert read(ctx, "main.scad") == "cube(10);\n"
    assert statuses(ctx) == []

    Mirror.ensure(Clay.Projects.get!(ctx.project.id))
    assert_enqueued(worker: Mirror, args: %{project_id: ctx.project.id})

    :ok = S3.put(ctx.config, key, body)
    assert :ok = mirror(ctx)
    assert read(ctx, "main.scad") == "cube(20);\n"
  end

  test "a version without a render empties an open viewer and drops the old manifest", ctx do
    promote(ctx, turn_files())
    assert :ok = mirror(ctx)

    promote(ctx, Map.delete(turn_files("cube(20);\n"), ".clay/out/scene.json"))
    Chat.subscribe(ctx.project.id)
    assert :ok = mirror(ctx)

    refute exists?(ctx, ".clay/out/scene.json")
    assert_received {:viewer, :scene, nil}

    assert statuses(ctx) == [
             "Clay didn't finish drawing this version. Ask Clay to draw it again."
           ]
  end

  test "a manifest past 1 MiB, as archived or once its URLs are rebuilt, is skipped and the chat says the version is too big",
       ctx do
    too_big = "This version is too big to show here. It's saved, so ask Clay to keep going."
    # Each empty row gains `"url":null`: `{"negatives":[…]}` with n rows is
    # 15 + 13n bytes rebuilt, so 80,658 rows fit in 1 MiB and 80,659 don't.
    rows = &Jason.encode!(%{"negatives" => List.duplicate(%{}, &1)})
    with_manifest = &Map.put(turn_files(&1), ".clay/out/scene.json", &2)

    promote(ctx, turn_files())
    assert :ok = mirror(ctx)
    Chat.subscribe(ctx.project.id)

    promote(ctx, with_manifest.("cube(20);\n", rows.(80_659)))
    assert :ok = mirror(ctx)

    refute exists?(ctx, ".clay/out/scene.json")
    assert read(ctx, "main.scad") == "cube(20);\n"
    assert read(ctx, ".clay/out/objects/box.stl") == "solid box"
    assert read(ctx, ".clay/history/0001/main.scad") == "cube(20);\n"
    assert ".clay/out/scene.json" in marker(ctx)["skipped"]
    assert_received {:viewer, :scene, nil}
    assert statuses(ctx) == [too_big]

    promote(ctx, with_manifest.("cube(30);\n", rows.(80_658)))
    assert :ok = mirror(ctx)
    assert File.stat!(Path.join(ctx.project.dir, ".clay/out/scene.json")).size == 1_048_569
    assert_received {:viewer, :scene, %{"negatives" => [%{"url" => nil} | _]}}
    assert statuses(ctx) == [too_big]

    # Over 1 MiB as archived, the reader skips it.
    archived = Jason.encode!(%{"objects" => [], "pad" => String.duplicate("x", 1_048_576)})
    promote(ctx, with_manifest.("cube(40);\n", archived))
    assert :ok = mirror(ctx)

    refute exists?(ctx, ".clay/out/scene.json")
    assert read(ctx, "main.scad") == "cube(40);\n"
    assert ".clay/out/scene.json" in marker(ctx)["skipped"]
    assert statuses(ctx) == [too_big, too_big]

    # Rows naming a mirrored mesh: 12,000 are 0.7 MB as archived and 0.16 MB
    # with nil URLs, but 1.2 MB once each URL is rebuilt for this project.
    named = %{"url" => "/project-assets/k/.clay/out/negative/lid__1.stl"}
    named_rows = Jason.encode!(%{"negatives" => List.duplicate(named, 12_000)})
    promote(ctx, with_manifest.("cube(50);\n", named_rows))
    assert :ok = mirror(ctx)

    refute exists?(ctx, ".clay/out/scene.json")
    assert read(ctx, "main.scad") == "cube(50);\n"
    assert statuses(ctx) == [too_big, too_big, too_big]
  end

  test "a manifest that isn't one says the version wasn't drawn, not that it's too big", ctx do
    promote(ctx, turn_files())
    assert :ok = mirror(ctx)
    Chat.subscribe(ctx.project.id)

    for {json, n} <- Enum.with_index(["not json", "[]", ~s({"objects": [)], 2) do
      promote(ctx, Map.put(turn_files("cube(#{n});\n"), ".clay/out/scene.json", json))
      assert :ok = mirror(ctx)

      refute exists?(ctx, ".clay/out/scene.json")
      assert read(ctx, "main.scad") == "cube(#{n});\n"
      assert_received {:viewer, :scene, nil}
    end

    undrawn = "Clay didn't finish drawing this version. Ask Clay to draw it again."
    assert statuses(ctx) == [undrawn, undrawn, undrawn]
  end

  test "keeps the manifest and revisions only in the shapes the pages read", ctx do
    matrix = Enum.map(1..16, &(&1 * 1.0))

    manifest = %{
      "objects" => [
        "not a row",
        %{"id" => "box", "name" => %{"a" => 1}, "role" => "part"},
        %{"id" => "lid", "name" => "Lid", "role" => ["part"]},
        Map.merge(object("base", "#{@worker}/.clay/out/objects/box.stl?v=1"), %{
          "anchors" => %{"top" => matrix, "bad" => ["x"], "short" => [1, 2]},
          "bbox" => %{"size" => ["1", 2, 3]},
          "warnings" => ["Carves nothing", 1, %{"a" => 1}],
          "error" => %{"a" => 1}
        }),
        Map.merge(object("knob", nil), %{
          "anchors" => [1],
          "bbox" => %{"size" => [1, 2, 3], "min" => [0, 0, 0]},
          "warnings" => "many",
          "error" => "Clay can't carve the Knob."
        })
      ],
      "negatives" => [7, %{"part" => "base", "url" => nil}],
      "collisions" => "many"
    }

    files =
      turn_files()
      |> Map.put(".clay/out/scene.json", Jason.encode!(manifest))
      |> Map.put(".clay/history/0002/meta.json", meta(2, %{"label" => %{"x" => 1}}))
      |> Map.put(".clay/history/0002/main.scad", "cube(1);\n")
      |> Map.put(".clay/history/0003/meta.json", meta_of_size(3, 4_097))
      |> Map.put(".clay/history/0004/meta.json", meta(4, %{"files" => [%{}]}))
      |> Map.put(".clay/history/0005/meta.json", meta_of_size(5, 4_096))
      |> Map.put(".clay/history/notes/todo.txt", "not a revision")
      |> Map.put(".clay/history/0001/deeper/x.scad", "cube(1);\n")

    promote(ctx, files)
    assert :ok = mirror(ctx)

    %{"objects" => objects, "negatives" => negatives, "collisions" => []} =
      Jason.decode!(read(ctx, ".clay/out/scene.json"))

    assert [%{"id" => "base"} = base, %{"id" => "knob"} = knob] = objects
    assert base["anchors"] == %{"top" => matrix}
    assert base["bbox"] == nil
    assert knob["anchors"] == %{}
    assert knob["bbox"] == %{"size" => [1, 2, 3], "min" => [0, 0, 0]}
    assert {base["warnings"], base["error"]} == {["Carves nothing"], nil}
    assert {knob["warnings"], knob["error"]} == {[], "Clay can't carve the Knob."}
    assert negatives == [%{"part" => "base", "url" => nil}]

    for n <- ~w(0002 0003 0004) do
      refute exists?(ctx, ".clay/history/#{n}/meta.json")
      assert ".clay/history/#{n}/meta.json" in marker(ctx)["skipped"]
    end

    assert read(ctx, ".clay/history/0001/meta.json") == meta(1)
    assert read(ctx, ".clay/history/0005/meta.json") == meta_of_size(5, 4_096)
    refute exists?(ctx, ".clay/history/notes/todo.txt")
    refute exists?(ctx, ".clay/history/0001/deeper/x.scad")
  end

  test "keeps 4,096 files at most, meshes first to go", ctx do
    # The turn's 11 mirrored files and 4,087 sources: two over.
    sources = for n <- 1..4_087, into: %{}, do: {"s/#{n}.scad", "cube(#{n});\n"}
    promote(ctx, Map.merge(turn_files(), sources))
    assert :ok = mirror(ctx)

    kept =
      Path.wildcard(Path.join(ctx.project.dir, "**"), match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, ctx.project.dir))

    control = ~w(.clay/project.json .clay/media/photo.jpg .clay/chat.jsonl .clay/mirror.json)
    assert length(kept -- control) == 4_096

    assert marker(ctx)["skipped"] == ~w(.clay/out/negative/lid__1.stl .clay/out/objects/box.stl)
    assert read(ctx, "s/4087.scad") == "cube(4087);\n"
    assert exists?(ctx, ".clay/out/card.png")
  end

  test "keeps sources at most three folders deep and negatives flat, whatever the archive holds",
       ctx do
    # A forged tree: each source in its own chain of 60 folders, which would
    # have made 12,000 folders for 200 files.
    deep =
      for n <- 1..200,
          into: %{},
          do: {String.duplicate("d#{n}/", 60) <> "x.scad", "cube(1);\n"}

    files = %{
      "a/b/c/kept.scad" => "cube(7);\n",
      "a/b/c/d/deep.scad" => "cube(8);\n",
      ".clay/out/negative/a/b/deep.stl" => "solid deep"
    }

    version = fake_version(ctx, turn_files() |> Map.merge(deep) |> Map.merge(files))
    assert :ok = mirror(ctx)

    assert read(ctx, "a/b/c/kept.scad") == "cube(7);\n"
    assert %{"version" => ^version, "skipped" => []} = marker(ctx)

    folders =
      for path <- Path.wildcard(Path.join(ctx.project.dir, "**"), match_dot: true),
          File.dir?(path),
          do: Path.relative_to(path, ctx.project.dir)

    assert Enum.sort(folders) ==
             ~w(.clay .clay/history .clay/history/0001 .clay/media .clay/out
                .clay/out/negative .clay/out/objects a a/b a/b/c parts)
  end

  test "keeps what fits in 256 folders, in the keep set's order, whatever the archive holds",
       ctx do
    # A forged tree: 300 sources, each in a folder of its own. They come
    # first, so with `.clay` they take all 256 and crowd out the rest.
    sources = for n <- 1..300, into: %{}, do: {"d#{n}/x.scad", "cube(#{n});\n"}
    version = fake_version(ctx, Map.merge(turn_files(), sources))
    assert :ok = mirror(ctx)

    folders =
      for path <- Path.wildcard(Path.join(ctx.project.dir, "**"), match_dot: true),
          File.dir?(path),
          rel = Path.relative_to(path, ctx.project.dir),
          rel != ".clay/media",
          do: rel

    assert length(folders) == 256

    {kept, crowded} = sources |> Map.keys() |> Enum.sort() |> Enum.split(255)
    assert %{"version" => ^version, "skipped" => skipped} = marker(ctx)
    assert Enum.all?(kept, &exists?(ctx, &1))
    assert crowded -- skipped == []

    assert ["parts/lid.scad", ".clay/history/0001/meta.json", ".clay/out/scene.json"] -- skipped ==
             []

    assert read(ctx, "main.scad") == "cube(10);\n"
    assert read(ctx, ".clay/scene.json") == ~s({"objects": []})
  end

  test "a run past its deadline is killed, keeps the old mirror and is never tried again",
       ctx do
    promote(ctx, turn_files())
    assert :ok = mirror(ctx)

    # Version 2's GET never answers.
    v2 = promote(ctx, turn_files("cube(20);\n"))
    put_env(:project_storage, {HeldStorage, %{test: self()}})
    put_env(:mirror_deadline, 1_000)
    assert :ok = mirror(ctx)

    assert_received {:held, held}
    refute Process.alive?(held)
    assert read(ctx, "main.scad") == "cube(10);\n"
    assert %{"version" => 1, "failed" => ^v2} = marker(ctx)

    assert statuses(ctx) == [
             "Clay couldn't show the latest version here. It's saved, so ask Clay to keep going."
           ]

    Mirror.ensure(Clay.Projects.get!(ctx.project.id))
    refute_enqueued(worker: Mirror)
  end

  test "mirrors a name as long as a disk allows, and one that starts like a temporary file",
       ctx do
    long = String.duplicate("a", 250) <> ".scad"
    files = %{long => "cube(3);\n", ".mirror-1.scad" => "cube(4);\n"}
    version = promote(ctx, Map.merge(turn_files(), files))
    assert :ok = mirror(ctx)

    assert read(ctx, long) == "cube(3);\n"
    assert read(ctx, ".mirror-1.scad") == "cube(4);\n"
    assert %{"version" => ^version, "skipped" => []} = marker(ctx)
  end

  test "leaves a carved part's uncut body and holes on the worker", ctx do
    files = %{
      ".clay/out/objects/box.body.stl" => "solid uncut box",
      ".clay/out/objects/box.body.json" => "{}",
      ".clay/out/objects/box.holes.stl" => "solid box's holes"
    }

    version = promote(ctx, Map.merge(turn_files(), files))
    assert :ok = mirror(ctx)

    assert read(ctx, ".clay/out/objects/box.stl") == "solid box"
    for rel <- Map.keys(files), do: refute(exists?(ctx, rel), rel)
    assert %{"version" => ^version, "skipped" => []} = marker(ctx)
  end

  test "a stale file where a folder goes, or a stale folder where a file goes, makes way", ctx do
    promote(
      ctx,
      Map.merge(turn_files(), %{"x.scad" => "cube(1);\n", "a.scad/b.scad" => "cube(2);\n"})
    )

    assert :ok = mirror(ctx)

    files = %{"x.scad/y.scad" => "cube(3);\n", "a.scad" => "cube(4);\n"}
    version = promote(ctx, Map.merge(turn_files(), files))
    assert :ok = mirror(ctx)

    assert read(ctx, "x.scad/y.scad") == "cube(3);\n"
    assert read(ctx, "a.scad") == "cube(4);\n"
    assert %{"version" => ^version, "skipped" => []} = marker(ctx)
  end

  test "a file this folder can't hold is skipped and listed, and the version mirrors", ctx do
    # A folder that isn't the mirror's where the version has a file, and a
    # name no disk takes.
    write(ctx.project.dir, %{"notes.scad/readme.txt" => "not the mirror's"})
    long = String.duplicate("b", 300) <> ".scad"
    files = %{"notes.scad" => "cube(5);\n", long => "cube(6);\n"}
    version = fake_version(ctx, Map.merge(turn_files(), files))
    assert :ok = mirror(ctx)

    assert %{"version" => ^version, "skipped" => skipped} = marker(ctx)
    assert skipped == Enum.sort([long, "notes.scad"])
    assert read(ctx, "notes.scad/readme.txt") == "not the mirror's"
    assert read(ctx, "main.scad") == "cube(10);\n"
    assert statuses(ctx) == []
  end

  test "a mount queues no run while one waits, runs or retries", ctx do
    promote(ctx, turn_files())
    project = Clay.Projects.get!(ctx.project.id)

    states = fn ->
      Repo.all(from j in Oban.Job, where: j.worker == "Clay.Storage.Mirror", select: j.state)
    end

    for state <- ~w(available executing retryable) do
      Repo.delete_all(Oban.Job)
      {:ok, job} = Mirror.enqueue(ctx.project.id)
      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: state])
      Mirror.ensure(project)
      assert states.() == [state]
    end

    # That run gave up after its attempts: the next mount tries again.
    Repo.update_all(Oban.Job, set: [state: "discarded"])
    Mirror.ensure(project)
    assert Enum.sort(states.()) == ~w(available discarded)
  end

  test "never recreates a project folder that is gone", ctx do
    promote(ctx, turn_files())
    File.rm_rf!(ctx.project.dir)

    put_env(:hosted, true)
    assert {:error, :no_project_folder} = perform_job(Mirror, %{project_id: ctx.project.id})
    refute File.exists?(ctx.project.dir)
  end

  test "a mount whose mirror is behind queues a run", ctx do
    project = Clay.Projects.get!(ctx.project.id)
    Mirror.ensure(project)
    refute_enqueued(worker: Mirror)

    promote(ctx, turn_files())
    Mirror.ensure(project)
    assert_enqueued(worker: Mirror, args: %{project_id: ctx.project.id})
  end

  defp sha(ctx), do: Repo.get!(Record, ctx.project.id).checkpoint_sha256

  test "an unsafe destination skips the file without following its link", ctx do
    promote(ctx, Map.put(turn_files(), "unsafe.scad", "cube(3);"))
    outside = Path.join(ctx.tmp, "outside.scad")
    File.write!(outside, "keep")
    File.ln_s!(outside, Path.join(ctx.project.dir, "unsafe.scad"))
    assert :ok = mirror(ctx)
    assert "unsafe.scad" in marker(ctx)["skipped"]
    assert File.read!(outside) == "keep"
  end
end
