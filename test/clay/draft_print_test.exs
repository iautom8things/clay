defmodule Clay.DraftPrintTest do
  # shared: application config bambu_cli, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :print

  alias Clay.{Export, History, Jobs, Project, Scene}
  import Ecto.Query
  alias Clay.Export.PrintJob
  alias Clay.Workpad.Drafts

  @moduletag :openscad
  @moduletag timeout: to_timeout(minute: 3)

  setup do
    dir = Path.join(System.tmp_dir!(), "clay-draft-print-#{Ecto.UUID.generate()}")
    File.mkdir_p!(dir)
    parent = %Project{slug: "print_parent", dir: dir, title: "Parent"}
    Scene.save(parent, %Scene{})
    {:ok, meta} = Drafts.open(parent, "Test lid")
    draft = Drafts.project(parent, meta)
    File.write!(Path.join(draft.dir, "lid.scad"), "cube([23, 17, 4]);")

    Scene.save(
      draft,
      Scene.from_map(%{
        "objects" => [
          %{
            "id" => "lid",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "lid.scad"},
            "print" => %{"rotate" => [0, 0, 0]}
          }
        ]
      })
    )

    cli = Application.get_env(:clay, :bambu_cli)
    Application.put_env(:clay, :bambu_cli, nil)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :bambu_cli, cli)
      File.rm_rf!(dir)
    end)

    %{parent: parent, draft: draft, id: meta["id"]}
  end

  @tag spec: [
         "clay.print_flow.source",
         "clay.print_flow.scope",
         "clay.drafting_areas.isolated_from_main",
         "clay.drafting_areas.material_reaches_the_chat"
       ]
  test "draft print snapshots geometry under the parent and survives discard and folder move",
       ctx do
    before = hashes(ctx.draft)
    main = History.fingerprint(ctx.parent)
    revisions = History.list(ctx.parent)
    Clay.Chat.subscribe(Project.key(ctx.parent))

    assert {:ok, report} =
             Clay.ExportFixtures.run_export(ctx.parent, fn ->
               PrintJob.run(ctx.parent, source: ctx.id, slice: false)
             end)

    assert report["scope"] == "draft"
    assert report["source"] == ctx.id
    assert report["source_name"] == "Test lid"
    assert String.starts_with?(report["file"], ".clay/out/drafts/#{report["export_id"]}/")
    assert [%{id: job_id, status: :done}] = Jobs.list(Project.key(ctx.parent))
    assert job_id == report["job_id"]
    assert Jobs.list(Project.key(ctx.draft)) == []
    assert hashes(ctx.draft) == before
    assert History.fingerprint(ctx.parent) == main
    assert History.list(ctx.parent) == revisions
    assert Export.last(ctx.parent) == nil
    refute_receive {:viewer, :scene, _}
    refute_receive {:rendering, :started}

    id = report["export_id"]
    assert {:ok, bytes} = Export.package_file(ctx.parent, id, "stl/lid.stl")
    assert byte_size(bytes) > 84

    assert %{size: [23.0, 17.0, 4.0]} =
             Clay.Studio.stl_bbox(
               Path.join(ctx.parent.dir, Path.dirname(report["file"]) <> "/stl/lid.stl")
             )

    :ok = Drafts.sweep(ctx.parent, budget: 0)
    :ok = Drafts.discard(ctx.parent, ctx.id)
    moved = %{ctx.parent | dir: ctx.parent.dir <> "-moved"}
    File.rename!(ctx.parent.dir, moved.dir)
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(moved.dir) end)
    assert {:ok, ^bytes} = Export.package_file(moved, id, "stl/lid.stl")
    assert {:ok, %{"source" => source, "scope" => "draft"}} = Export.get(moved, id)
    assert source == ctx.id
    assert {:error, message} = Export.again(moved, id, slice: false)
    assert message =~ "No open draft"
    File.write!(Path.join(Export.package_dir(moved, id), "stl/lid.stl"), "tampered")
    assert {:error, :changed} = Export.package_file(moved, id, "stl/lid.stl")
  end

  @tag spec: [
         "clay.print_flow.source",
         "clay.print_flow.scope",
         "clay.drafting_areas.tool_lists",
         "clay.drafting_areas.material_reaches_the_chat"
       ]
  test "MCP resolves the draft to its parent while History and plugin calls still refuse", ctx do
    actor = %Clay.MCP.LocalActor{
      tenant_id: ctx.parent.tenant_id,
      project_id: Project.key(ctx.parent)
    }

    assert {:ok, parent, args, nil} =
             Clay.MCP.DraftCalls.target(
               "export_print",
               %{"draft" => ctx.id, "slice" => false},
               ctx.parent,
               actor
             )

    assert parent == ctx.parent
    refute Map.has_key?(args, "draft")
    assert args["source"] == ctx.id

    result =
      Clay.ExportFixtures.run_export(parent, fn ->
        Clay.MCP.Tools.Export.run("export_print", args, parent)
      end)

    refute result.isError, inspect(result)

    assert [%{"scope" => "draft"} | _] =
             Enum.reverse(Clay.Chat.history(parent)) |> Enum.filter(&(&1["kind"] == "files"))

    key = Project.key(ctx.draft)
    assert is_nil(Clay.Repo.get(Clay.Chat.Log, key))
    refute Clay.Repo.exists?(from e in Clay.Chat.Event, where: e.project_id == ^key)
    assert Jobs.list(key) == []

    for {name, reason} <- [
          {"history",
           "History holds the main design only. To keep a draft's state, copy the object into another draft."},
          {"plugin_run",
           "A plugin run saves to History and posts its card in the chat, so it only runs on the main design. Copy the object there first, then run it."},
          {"export_guide",
           "Print files and guides come from the main design. Copy the object there first with `copy_objects`."}
        ] do
      assert {:error, ^reason} =
               Clay.MCP.DraftCalls.target(name, %{"draft" => ctx.id}, parent, actor)
    end

    assert Jobs.list(Project.key(ctx.draft)) == []
  end

  @tag spec: ["clay.print_flow.source", "clay.print_flow.scope"]
  test "expired and tampered sources refuse without falling back to Main", ctx do
    assert :ok = Drafts.discard(ctx.parent, ctx.id)
    assert {:error, message} = Export.run(ctx.parent, source: ctx.id, slice: false)
    assert message =~ "No open draft"

    assert {:error, "No open draft \"../main\". Use list_drafts to see open drafts."} =
             Export.run(ctx.parent, source: "../main", slice: false)

    assert {:error, "That contender is no longer available in this project."} =
             Export.source(ctx.parent, "proposal-invalid")

    assert Export.last(ctx.parent) == nil
  end

  @tag spec: "clay.print_flow.source"
  test "operational failure preserves scoped original STL bytes", ctx do
    Application.put_env(:clay, :bambu_cli, "/missing/Bambu")
    assert {:error, message} = Export.run(ctx.parent, source: ctx.id)
    assert message =~ "Operational error"
    assert message =~ "STL recovery"
    [folder] = Path.wildcard(Path.join(ctx.parent.dir, ".clay/out/drafts/*-draft-*"))
    id = Path.basename(folder)
    assert {:ok, %{"scope" => "draft", "source" => source} = report} = Export.get(ctx.parent, id)
    assert source == ctx.id
    assert report["file"] == nil
    assert {:ok, bytes} = Export.package_file(ctx.parent, id, "recovery/lid.stl")
    assert byte_size(bytes) > 0
    assert Export.last(ctx.parent) == nil
  end

  @tag spec: ["clay.print_flow.source", "clay.print_flow.scope"]
  test "contenders require an explicit parent-owned choice", ctx do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, Path.join(ctx.parent.dir, "contenders"))
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)
    {:ok, parent} = Clay.Projects.create("Contender parent")
    round = Clay.ProposalFixtures.round!(parent, "Compare")
    [proposal | _] = round.proposals
    target = proposal.project
    {:ok, scene} = Scene.read(ctx.draft)
    Scene.save(target, scene)
    File.cp!(Path.join(ctx.draft.dir, "lid.scad"), Path.join(target.dir, "lid.scad"))

    source = "proposal-#{proposal.id}"
    assert {:ok, ^parent, "Main"} = Export.source(parent, nil)
    assert {:ok, ^target, _} = Export.source(parent, source)

    assert {:error, "That contender is no longer available in this project."} =
             Export.source(%{parent | id: Ecto.UUID.generate()}, source)

    before = History.fingerprint(parent)
    source_before = hashes(target)
    assert {:ok, report} = Export.run(parent, source: source, slice: false)
    assert report["scope"] == "draft"
    assert report["source"] == source
    assert History.fingerprint(parent) == before
    assert hashes(target) == source_before
    assert Export.last_source(parent, source)["export_id"] == report["export_id"]
  end

  defp hashes(project) do
    for file <- Path.wildcard(Path.join(project.dir, "**/*"), match_dot: true),
        File.regular?(file),
        into: %{},
        do: {Path.relative_to(file, project.dir), :crypto.hash(:sha256, File.read!(file))}
  end
end
