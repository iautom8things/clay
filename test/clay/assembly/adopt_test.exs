defmodule Clay.Assembly.AdoptTest do
  # shared: application config openscad is global
  use Clay.DataCase, async: false
  @moduletag area: :geometry

  alias Clay.{Assembly, Project}
  alias Clay.Assembly.Compose
  alias Clay.Workpad.Drafts
  alias Clay.Workpad.Drafts.Copy

  @moduletag :openscad
  @moduletag spec: "clay.drafting_rule.render_adoption"

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay-adopt-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    main = project(Path.join(tmp, "main"))
    {:ok, meta} = Drafts.open(main, "Lid")
    draft = Drafts.project(main, meta)
    openscad = Application.fetch_env!(:clay, :openscad)
    counter = Path.join(tmp, "renders")
    wrapper = Path.join(tmp, "openscad")

    File.write!(wrapper, """
    #!/bin/sh
    case " $* " in
      *--export-format=echo*) ;;
      *) printf '%s\\n' "$*" >> '#{counter}' ;;
    esac
    exec '#{openscad}' "$@"
    """)

    File.chmod!(wrapper, 0o755)
    Application.put_env(:clay, :openscad, wrapper)

    on_exit(fn ->
      Application.put_env(:clay, :openscad, openscad)
      Clay.History.settle()
      File.rm_rf(tmp)
    end)

    %{main: main, draft: draft, counter: counter}
  end

  test "an unchanged object adopts its render and keeps main's other objects cached", ctx do
    scene(ctx.main, [part("box")])
    scene(ctx.draft, [part("lid")])
    render(ctx.main)
    render(ctx.draft)
    source = meta(ctx.draft, "lid")
    bytes = File.read!(object(ctx.draft, "lid.stl"))
    File.rm(ctx.counter)

    assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", ["lid"], [])

    render(ctx.main)

    assert calls(ctx) == ""
    assert File.read!(object(ctx.main, "lid.stl")) == bytes

    refute File.stat!(object(ctx.main, "lid.stl")).inode ==
             File.stat!(object(ctx.draft, "lid.stl")).inode

    assert meta(ctx.main, "lid")["portable"] == source["portable"]
    refute meta(ctx.main, "lid")["key"] == source["key"]
    assert Path.wildcard(Project.path(ctx.main, "out/adopt/*")) == []
  end

  @tag spec: [
         "clay.drafting_rule.render_adoption",
         "clay.print_export.printability_results",
         "clay.studio_sheets.facet_mask"
       ]
  test "an adopted draft render keeps its check through cached copies and discard", ctx do
    scene(ctx.main, [part("box")])
    scene(ctx.draft, [part("lid")])
    render(ctx.draft)
    assert {:ok, report} = Assembly.printability(ctx.draft, "lid", [31, -17, 23])
    Clay.Chat.subscribe(Project.key(ctx.main))
    assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", ["lid"], [])
    assert_received {:area, :rendering, "lid"}
    assert_received {:area, :rendered, "lid"}
    render(ctx.main)
    cached = meta(ctx.main, "lid")
    File.write!(object(ctx.main, "lid.json"), Jason.encode!(Map.delete(cached, "printability")))
    assert Assembly.printability_results(ctx.main) == %{}
    assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", ["lid"], replace: true)
    render(ctx.main)
    assert meta(ctx.main, "lid")["key"] == cached["key"]
    assert :ok = Drafts.discard(ctx.main, "lid")
    assert {:ok, saved} = Assembly.printability_results(ctx.main)["lid"]
    assert saved["summary"] == report["summary"]
    assert saved["rotate"] == [31, -17, 23]
    assert File.regular?(saved["facet_mask"]["path"])
    assert {:ok, _} = Clay.Projects.safe_path(ctx.main, saved["facet_mask"]["path"])
    assert String.starts_with?(saved["facet_mask"]["path"], ctx.main.dir <> "/")
    mask_bytes = File.read!(saved["facet_mask"]["path"])

    assert Base.encode16(:crypto.hash(:sha256, mask_bytes), case: :lower) ==
             saved["facet_mask"]["h"]

    mask = Jason.decode!(mask_bytes)
    assert mask["rotate"] == [31, -17, 23]

    assert mask["mesh_h"] ==
             Base.encode16(:crypto.hash(:sha256, File.read!(Assembly.stl_path(ctx.main, "lid"))),
               case: :lower
             )

    assert File.regular?(saved["image"])
    assert String.starts_with?(saved["image"], ctx.main.dir <> "/")
  end

  @tag spec: ["clay.studio_sheets.facet_mask", "clay.print_export.printability_results"]
  test "a missing mask stays unknown while taking the checked report and image", ctx do
    scene(ctx.main, [part("box")])
    scene(ctx.draft, [part("lid")])
    render(ctx.draft)
    assert {:ok, report} = checked!(ctx.draft, "lid", [31, -17, 23])
    File.rm!(report["facet_mask"]["path"])
    assert {:ok, source} = Assembly.printability_results(ctx.draft)["lid"]
    assert source["facet_mask"] == nil
    assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", ["lid"], [])
    render(ctx.main)
    assert :ok = Drafts.discard(ctx.main, "lid")
    assert {:ok, saved} = Assembly.printability_results(ctx.main)["lid"]
    assert saved["facet_mask"] == nil
    assert saved["summary"] == report["summary"]
    assert saved["rotate"] == [31, -17, 23]
    assert File.regular?(saved["image"])
  end

  for cached? <- [false, true] do
    @tag cached_destination: cached?
    @tag spec: ["clay.drafting_rule.render_adoption", "clay.print_export.printability_results"]
    test "a checked carved part keeps its report in a #{if cached?, do: "cached", else: "new"} destination after discard",
         %{cached_destination: cached?} = ctx do
      scene(ctx.draft, carved_lid())
      render(ctx.draft)

      cached_key =
        if cached? do
          assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", ["lid"], [])
          render(ctx.main)
          assert Assembly.printability_results(ctx.main) == %{}
          meta(ctx.main, "lid")["key"]
        end

      assert {:ok, report} = checked!(ctx.draft, "lid")
      source_bytes = File.read!(object(ctx.draft, "lid.stl"))
      assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", ["lid"], replace: cached?)
      render(ctx.main)
      assert File.read!(object(ctx.main, "lid.stl")) == source_bytes
      assert meta(ctx.main, "lid")["body_key"]
      if cached?, do: assert(meta(ctx.main, "lid")["key"] == cached_key)

      assert :ok = Drafts.discard(ctx.main, "lid")
      assert {:ok, saved} = Assembly.printability_results(ctx.main)["lid"]
      assert saved["summary"] == report["summary"]
      assert saved["render_key"] == meta(ctx.main, "lid")["key"]
      assert File.regular?(saved["image"])
      assert String.starts_with?(saved["image"], ctx.main.dir <> "/")
      refute saved["image"] == report["image"]
      assert Path.wildcard(Project.path(ctx.main, "out/adopt/*")) == []
    end
  end

  @tag spec: ["clay.drafting_rule.adoption_never_lies", "clay.print_export.printability_results"]
  test "a changed carve invalidates a cached check and refuses the staged report", ctx do
    scene(ctx.draft, carved_lid())
    render(ctx.draft)
    assert {:ok, _} = checked!(ctx.draft, "lid")
    assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", ["lid"], [])
    render(ctx.main)
    assert {:ok, _} = checked!(ctx.main, "lid")
    previous = meta(ctx.main, "lid")

    assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", ["lid"], replace: true)

    assert {:ok, _} =
             Clay.Scene.update_object(ctx.main, "hole", %{"source" => %{"size" => [4, 2, 2]}})

    render(ctx.main)
    refute File.read!(object(ctx.main, "lid.stl")) == File.read!(object(ctx.draft, "lid.stl"))
    assert meta(ctx.main, "lid")["body_key"] == previous["body_key"]
    refute meta(ctx.main, "lid")["key"] == previous["key"]
    assert Assembly.printability_results(ctx.main) == %{}
    assert Path.wildcard(Project.path(ctx.main, "out/adopt/*")) == []
  end

  @tag spec: ["clay.drafting_rule.render_adoption", "clay.print_export.printability_results"]
  test "a final carved check keeps its pose without inheriting the body check", ctx do
    [lid, _hole] = carved_lid()
    scene(ctx.draft, [lid])
    render(ctx.draft)
    assert {:ok, _} = checked!(ctx.draft, "lid")

    scene(ctx.draft, carved_lid())
    render(ctx.draft)
    assert Assembly.printability_results(ctx.draft) == %{}
    assert {:ok, report} = checked!(ctx.draft, "lid", [90, 0, 0])
    assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", ["lid"], [])
    render(ctx.main)
    assert {:ok, saved} = Assembly.printability_results(ctx.main)["lid"]
    assert saved["rotate"] == [90, 0, 0]
    assert saved["summary"] == report["summary"]
    assert saved["render_key"] == meta(ctx.main, "lid")["key"]
    assert File.regular?(saved["image"])

    scene(ctx.draft, [lid])
    render(ctx.draft)
    assert Assembly.printability_results(ctx.draft) == %{}
    assert :ok = Drafts.discard(ctx.main, "lid")
    assert {:ok, retained} = Assembly.printability_results(ctx.main)["lid"]
    assert File.regular?(retained["image"])
  end

  @tag spec: ["clay.drafting_rule.render_adoption", "clay.print_export.printability_results"]
  test "body cache transitions preserve geometry without carrying the final check", ctx do
    [lid, _hole] = carved_lid()
    scene(ctx.draft, [lid])
    render(ctx.draft)
    assert {:ok, _} = checked!(ctx.draft, "lid")
    checked = meta(ctx.draft, "lid")
    original_bytes = File.read!(object(ctx.draft, "lid.stl"))

    assert :ok = Compose.promote(ctx.draft, "lid", checked["key"])
    assert File.read!(object(ctx.draft, "lid.body.stl")) == original_bytes
    assert meta(ctx.draft, "lid.body")["key"] == checked["key"]
    refute meta(ctx.draft, "lid.body")["printability"]

    scene(ctx.draft, carved_lid())
    render(ctx.draft)
    assert {:ok, _} = checked!(ctx.draft, "lid")
    scene(ctx.draft, [lid])

    assert :ok = Compose.demote(ctx.draft, "lid", checked["key"])
    assert File.read!(object(ctx.draft, "lid.stl")) == original_bytes
    assert meta(ctx.draft, "lid")["key"] == checked["key"]
    assert Assembly.printability_results(ctx.draft) == %{}
  end

  # Adoption compares the report with the rendered key and mask's mesh hash.
  # The earlier test keeps the real printability-to-adoption contract.
  defp checked!(project, id, rotate \\ [0, 0, 0]) do
    image = Project.path(project, "out/printability/#{id}/printability.png")
    mask = Project.path(project, "out/printability/#{id}/mask.json")
    File.mkdir_p!(Path.dirname(image))

    File.write!(
      image,
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jOe8AAAAASUVORK5CYII="
      )
    )

    mesh_h = hash(File.read!(Assembly.stl_path(project, id)))
    bytes = Jason.encode!(%{"mesh_h" => mesh_h, "rotate" => rotate, "facets" => []})
    File.write!(mask, bytes)

    report = %{
      "issues" => [],
      "summary" => "Prints as it is",
      "rotate" => rotate,
      "render_key" => meta(project, id)["key"],
      "image" => Path.relative_to(image, project.dir),
      "facet_mask" => %{
        "path" => Path.relative_to(mask, project.dir),
        "h" => hash(bytes),
        "mesh_h" => mesh_h
      }
    }

    sidecar = object(project, id <> ".json")
    File.write!(sidecar, Jason.encode!(Map.put(meta(project, id), "printability", report)))
    {:ok, saved} = Assembly.printability_results(project)[id]
    {:ok, saved}
  end

  defp hash(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  test "a pull and a look adopts in both directions", ctx do
    scene(ctx.main, [part("lid")])
    render(ctx.main)
    key = meta(ctx.main, "lid")["key"]
    File.rm(ctx.counter)
    assert {:ok, _} = Copy.copy(ctx.main, "main", "lid", ["lid"], [])
    render(ctx.draft)
    assert calls(ctx) == ""

    assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", ["lid"], replace: true)
    render(ctx.main)
    assert calls(ctx) == ""
    assert meta(ctx.main, "lid")["key"] == key
    assert Path.wildcard(Project.path(ctx.main, "out/adopt/*")) == []
  end

  test "library includes and reused uploads adopt in both directions", ctx do
    previous = System.get_env("OPENSCADPATH")

    on_exit(fn ->
      if previous,
        do: System.put_env("OPENSCADPATH", previous),
        else: System.delete_env("OPENSCADPATH")
    end)

    library = Path.join([Clay.Plugins.Registry.bundled_dir(), "compliant", "lib"])
    System.put_env("OPENSCADPATH", Enum.join(Enum.reject([previous, library], &is_nil/1), ":"))
    File.mkdir_p!(Project.media_dir(ctx.main))

    File.cp!(
      Path.expand("test/fixtures/cut_connectors/canonical/key.stl"),
      Project.path(ctx.main, "media/upload.stl")
    )

    {:ok, draft_meta} = Drafts.get(ctx.main, "lid")
    assert :ok = Drafts.refresh_links(ctx.main, draft_meta)

    for {id, code} <- [
          {"hook", "include <compliant/compliant.scad>\ncp_hook(cp_hook());\n"},
          {"upload", "import(\".clay/media/upload.stl\");\n"}
        ] do
      scene(ctx.main, [part(id)], false)
      File.write!(Path.join(ctx.main.dir, "#{id}.scad"), code)
      render(ctx.main)
      File.rm(ctx.counter)

      assert {:ok, _} = Copy.copy(ctx.main, "main", "lid", [id], [])
      render(ctx.draft)
      assert calls(ctx) == ""
      for ext <- ~w(stl json), do: File.rm!(object(ctx.main, "#{id}.#{ext}"))
      assert {:ok, _} = Copy.copy(ctx.main, "lid", "main", [id], replace: true)
      render(ctx.main)
      assert calls(ctx) == ""
    end
  end

  @tag spec: "clay.drafting_rule.adoption_never_lies"
  test "changed defines, includes and imports refuse adoption", ctx do
    for change <- [:define, :include, :import] do
      File.write!(Path.join(ctx.draft.dir, "shape.scad"), "module shape() { cube(5); }\n")

      File.cp!(
        Path.expand("test/fixtures/cut_connectors/canonical/key.stl"),
        Path.join(ctx.draft.dir, "mesh.stl")
      )

      source = "include <shape.scad>\nsize = 5;\nshape();\nimport(\"mesh.stl\");\n"
      File.write!(Path.join(ctx.draft.dir, "lid.scad"), source)
      scene(ctx.draft, [part("lid")], false)
      render(ctx.draft)
      File.cp!(Path.join(ctx.draft.dir, "shape.scad"), Path.join(ctx.main.dir, "shape.scad"))
      File.cp!(Path.join(ctx.draft.dir, "mesh.stl"), Path.join(ctx.main.dir, "mesh.stl"))
      File.cp!(Path.join(ctx.draft.dir, "lid.scad"), Path.join(ctx.main.dir, "lid.scad"))

      changed =
        case change do
          :define ->
            put_in(part("lid"), ["source", "defines"], %{"size" => 6})

          :include ->
            File.write!(Path.join(ctx.main.dir, "shape.scad"), "module shape() { cube(6); }\n")
            part("lid")

          :import ->
            File.cp!(
              Path.expand("test/fixtures/cut_connectors/canonical/cavity.stl"),
              Path.join(ctx.main.dir, "mesh.stl")
            )

            part("lid")
        end

      File.rm_rf!(Project.path(ctx.main, "out/objects"))
      stage(ctx.draft, ctx.main, "lid")
      scene(ctx.main, [changed], false)
      File.rm(ctx.counter)
      render(ctx.main)
      assert calls(ctx) =~ "lid.scad"
      refute meta(ctx.main, "lid")["portable"] == meta(ctx.draft, "lid")["portable"]
    end
  end

  @tag spec: "clay.drafting_rule.adoption_never_lies"
  test "a volume adopts its body and bakes again", ctx do
    carve = %{
      "id" => "hole",
      "role" => "volume",
      "parent" => "lid",
      "volume" => %{"kind" => "carve"},
      "source" => %{"type" => "primitive", "shape" => "box", "size" => [2, 2, 2]}
    }

    scene(ctx.draft, [part("lid"), carve])
    render(ctx.draft)
    stage(ctx.draft, ctx.main, "lid.body")
    stage(ctx.draft, ctx.main, "hole")
    scene(ctx.main, [part("lid"), carve])
    File.rm(ctx.counter)
    render(ctx.main)
    assert calls(ctx) == ""
    assert meta(ctx.main, "lid")["body_key"] == meta(ctx.main, "lid.body")["key"]

    assert File.read!(object(ctx.main, "lid.body.stl")) ==
             File.read!(object(ctx.draft, "lid.body.stl"))

    assert meta(ctx.main, "lid")["volumes"]["hole"]["removed_mm3"] > 0
  end

  @tag spec: ["clay.drafting_rule.adoption_never_lies", "clay.studio_cues.per_object"]
  test "old staged sidecars render, while old matching cache keys stay valid", ctx do
    scene(ctx.draft, [part("lid")])
    render(ctx.draft)
    sidecar = object(ctx.draft, "lid.json")
    legacy = Map.drop(meta(ctx.draft, "lid"), ["portable", "h"])
    File.write!(sidecar, Jason.encode!(legacy))
    File.rm!(object(ctx.draft, "lid.stl.gz"))
    File.rm(ctx.counter)
    render(ctx.draft)
    assert calls(ctx) == ""
    assert meta(ctx.draft, "lid")["key"] == legacy["key"]
    bytes = File.read!(object(ctx.draft, "lid.stl"))
    assert :zlib.gunzip(File.read!(object(ctx.draft, "lid.stl.gz"))) == bytes

    assert meta(ctx.draft, "lid")["h"] ==
             Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    stage(ctx.draft, ctx.main, "lid")
    scene(ctx.main, [part("lid")])
    render(ctx.main)
    assert calls(ctx) =~ "lid.scad"
  end

  @tag spec: "clay.drafting_rule.adoption_never_lies"
  test "a different fixture negative refuses adoption", ctx do
    fixture = %{part("tool") | "role" => "fixture"}
    code = "include <.clay/clay.scad>\ndifference() { cube(10); clay_negative(\"tool\"); }\n"

    for project <- [ctx.draft, ctx.main] do
      scene(project, [part("lid"), fixture])
      File.write!(Path.join(project.dir, "lid.scad"), code)
    end

    render(ctx.draft)
    stage(ctx.draft, ctx.main, "lid")
    File.write!(Path.join(ctx.main.dir, "tool.scad"), "cube(6);\n")
    File.rm(ctx.counter)
    render(ctx.main)
    assert calls(ctx) =~ "lid.scad"
    refute meta(ctx.main, "lid")["portable"] == meta(ctx.draft, "lid")["portable"]
  end

  @tag spec: "clay.drafting_rule.adoption_never_lies"
  test "a laser part renders its own layers", ctx do
    laser = Map.put(part("lid"), "laser", %{"material" => "basswood_3"})

    for project <- [ctx.draft, ctx.main] do
      scene(project, [laser])

      File.write!(
        Path.join(project.dir, "lid.scad"),
        "include <.clay/clay.scad>\nclay_cut() square(10);\n"
      )
    end

    render(ctx.draft)
    stage(ctx.draft, ctx.main, "lid")
    File.rm(ctx.counter)
    render(ctx.main)
    assert calls(ctx) =~ "lid.scad"
    assert File.regular?(Clay.Laser.layers_path(ctx.main, "lid"))
    assert Path.wildcard(Project.path(ctx.main, "out/adopt/*")) == []
  end

  @tag spec: "clay.drafting_rule.adoption_never_lies"
  test "a failed render also clears adoption files", ctx do
    File.mkdir_p!(Project.path(ctx.main, "out/adopt"))
    File.write!(Project.path(ctx.main, "out/adopt/unused"), "stale")
    File.write!(Project.path(ctx.main, "scene.json"), "broken")

    assert {:error, %{"scene" => ".clay/scene.json: unexpected byte at position 0: 0x62 (\"b\")"}} =
             Assembly.render(ctx.main, views: false)

    assert Path.wildcard(Project.path(ctx.main, "out/adopt/*")) == []
  end

  defp project(dir) do
    project = %Project{
      dir: dir,
      slug: "zt_adopt_#{System.unique_integer([:positive])}",
      main: nil
    }

    File.mkdir_p!(Project.path(project, "out"))
    project
  end

  defp part(id),
    do: %{"id" => id, "role" => "part", "source" => %{"type" => "scad", "file" => "#{id}.scad"}}

  defp carved_lid do
    [
      %{
        "id" => "lid",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 15, 10]}
      },
      %{
        "id" => "hole",
        "role" => "volume",
        "parent" => "lid",
        "volume" => %{"kind" => "carve"},
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [2, 2, 2]}
      }
    ]
  end

  defp scene(project, objects, write_source \\ true) do
    if write_source do
      for %{"source" => %{"type" => "scad", "file" => file}} <- objects,
          do: File.write!(Path.join(project.dir, file), "cube(5);\n")
    end

    File.write!(
      Project.path(project, "scene.json"),
      Jason.encode!(%{"version" => 1, "objects" => objects})
    )
  end

  defp render(project),
    do: assert({:ok, _} = Assembly.render(project, views: false, broadcast: false))

  defp object(project, file), do: Project.path(project, "out/objects/#{file}")
  defp meta(project, id), do: project |> object("#{id}.json") |> File.read!() |> Jason.decode!()

  defp calls(ctx) do
    case File.read(ctx.counter) do
      {:ok, text} -> text
      _ -> ""
    end
  end

  defp stage(from, to, id) do
    File.mkdir_p!(Project.path(to, "out/adopt"))

    for ext <- ~w(stl json) do
      target = Project.path(to, "out/adopt/#{id}.#{ext}")
      File.rm(target)
      File.ln!(object(from, "#{id}.#{ext}"), target)
    end
  end
end
