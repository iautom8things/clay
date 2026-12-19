defmodule Clay.ExportConfigurationTest do
  # shared: application config bambu_cli, bambu_profiles_root, bambu_version is global
  use Clay.TestCase, async: false
  @moduletag area: :print
  @moduletag :integration

  alias Clay.{Export, Project, Scene}
  require Phoenix.LiveViewTest

  @keys ~w(bambu_cli bambu_profiles_root bambu_version)a
  @cli Export.cli()
  @profiles Application.compile_env(:clay, :bambu_profiles_root)

  setup do
    config = Enum.map(@keys, &{&1, Application.fetch_env(:clay, &1)})
    dir = Path.join(System.tmp_dir!(), "clay-export-config-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "main.scad"), "cube([40, 30, 10]);")
    project = %Project{slug: "export_config", dir: dir, title: "Export config", main: "main.scad"}

    Scene.save(project, %Scene{
      objects: [
        Clay.Scene.Object.from_map(%{
          "id" => "box",
          "name" => "Box",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "main.scad"},
          "print" => %{"rotate" => [0, 0, 0]}
        })
      ]
    })

    on_exit(fn ->
      for {key, value} <- config do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      Clay.History.settle()
      File.rm_rf!(dir)
    end)

    %{project: project, dir: dir}
  end

  @tag :openscad
  @tag timeout: to_timeout(minute: 2)
  @tag spec: ["clay.print_export.plain_without_slicer"]
  test "unset CLI exports a plain 3MF and STL through the production exporter", %{
    project: project
  } do
    Application.put_env(:clay, :bambu_cli, nil)
    Application.put_env(:clay, :bambu_profiles_root, "/missing/profiles")
    Application.put_env(:clay, :bambu_version, "unused")

    Scene.save(project, %Scene{
      objects:
        for {id, color} <- [{"box", "#10b981"}, {"cap", "#ec4899"}] do
          Clay.Scene.Object.from_map(%{
            "id" => id,
            "name" => String.capitalize(id),
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "main.scad"},
            "color" => color,
            "print" => %{"rotate" => [30, 0, 0], "plate" => "Boxes"}
          })
        end
    })

    assert {:ok, report} = Export.run(project, printer: "a1mini")
    assert report["sliced"] == false
    assert report["bambu_version"] == nil
    assert report["process"] == nil
    assert report["process_settings"] == %{}
    assert report["total_time_s"] == nil
    assert Enum.any?(report["issues"], &(&1["code"] == "plain_3mf"))
    assert [plate] = report["plates"]
    assert length(plate["objects"]) == 2
    assert plate["support_required"]
    assert plate["support"] == false
    assert plate["filament_changes"] == nil

    for object <- plate["objects"],
        do: assert(File.regular?(Path.join(project.dir, object["stl"])))

    text = Clay.MCP.Tools.Export.export_text(report)
    assert text =~ "Requires supports. Enable them in your slicer."
    refute text =~ "turned on"
    refute text =~ "filament changes"

    html =
      Phoenix.LiveViewTest.render_component(ClayWeb.ExportComponents,
        id: "plain-print",
        report: report,
        project: project,
        jobs: []
      )

    document = LazyHTML.from_fragment(html)

    assert LazyHTML.query(document, "#export-body") |> LazyHTML.text() =~
             "Enable supports in your slicer"

    refute LazyHTML.query(document, "#export-body") |> LazyHTML.text() =~ "Prints with supports"
    refute LazyHTML.query(document, "#export-body") |> LazyHTML.text() =~ "swaps"
    assert File.regular?(Path.join(project.dir, report["makerworld"]))
    sheet = File.read!(Path.join(project.dir, report["makerworld"]))
    assert sheet =~ "plain 3MF, configure and slice before printing"
    refute sheet =~ "the 3MF keeps the exact one"
    assert %{"stale" => false, "sliced" => false} = Export.last(project)

    {:ok, entries} = :zip.extract(String.to_charlist(Export.file(project)), [:memory])
    files = Map.new(entries, fn {name, contents} -> {List.to_string(name), contents} end)

    assert Map.keys(files) |> Enum.sort() == [
             "3D/3dmodel.model",
             "[Content_Types].xml",
             "_rels/.rels"
           ]

    assert files["3D/3dmodel.model"] =~ ~s(<metadata name="Application">Clay</metadata>)
    refute files["3D/3dmodel.model"] =~ "BambuStudio"
  end

  @tag :openscad
  @tag timeout: to_timeout(minute: 2)
  unless @cli && File.regular?(@cli) && @profiles && File.dir?(@profiles),
    do: @tag(skip: "Bambu CLI and profiles aren't configured or installed")

  @tag :integration
  test "explicit standalone paths and version reach Bambu and invalidate cached exports", %{
    project: project,
    dir: dir
  } do
    cli = Path.join(dir, "bambu-studio")
    profiles = Path.join(dir, "profiles")
    File.ln_s!(@cli, cli)
    File.ln_s!(@profiles, profiles)
    version = Application.get_env(:clay, :bambu_version) || "02.08.02.61"
    Application.put_env(:clay, :bambu_cli, cli)
    Application.put_env(:clay, :bambu_profiles_root, profiles)
    Application.put_env(:clay, :bambu_version, version)

    assert {:ok, report} = Export.run(project)
    assert report["sliced"], inspect(report["issues"])
    assert report["total_time_s"] > 0
    assert report["total_grams"] > 0
    assert report["bambu_version"] == version
    assert %{"stale" => false} = Export.last(project)

    changed_version = version <> "-cache-check"
    Application.put_env(:clay, :bambu_version, changed_version)
    assert %{"stale" => true} = Export.last(project)
    assert {:ok, report} = Export.run(project, slice: false)
    assert report["bambu_version"] == changed_version
    {:ok, entries} = :zip.extract(String.to_charlist(Export.file(project)), [:memory])
    assert {_, model} = List.keyfind(entries, ~c"3D/3dmodel.model", 0)
    assert model =~ ~s(<metadata name="Application">BambuStudio-#{changed_version}</metadata>)

    Application.put_env(:clay, :bambu_profiles_root, Path.join(dir, "missing"))
    assert %{"stale" => true} = Export.last(project)
    assert {:error, error} = Export.run(project, slice: false)
    assert error =~ "set config :clay, :bambu_profiles_root"
  end

  @tag :clay_py
  @tag timeout: to_timeout(minute: 3)
  @tag spec: ["clay.connector_printing.immutable_export", "clay.print_export.package_identity"]
  test "each export is a package of its own, hashed whole, and latest names the last full one", %{
    project: project,
    dir: dir
  } do
    Application.put_env(:clay, :bambu_cli, nil)
    File.write!(Path.join(dir, "box.stl"), cube_stl(20))
    mesh_scene(project)

    assert {:ok, a} = Export.run(project, slice: false)
    a_bytes = package_bytes(dir, a["export_id"])
    assert {:ok, b} = Export.run(project, slice: false)

    assert %{"export_id" => a_id, "scope" => "full", "predecessor" => nil} = a
    assert b["export_id"] != a_id
    refute Enum.any?(File.ls!(Export.dir(project)), &String.starts_with?(&1, ".tmp-"))

    # The manifest lists every other file of its package, the report's included.
    for report <- [a, b] do
      id = report["export_id"]
      body = File.read!(Path.join([dir, "export", id, "manifest.json"]))
      assert sha256(body) == report["manifest_sha256"]
      manifest = Jason.decode!(body)
      assert %{"export_id" => ^id, "scope" => "full", "files" => files} = manifest
      bytes = package_bytes(dir, id)

      assert Map.keys(files) |> Enum.sort() ==
               Map.keys(Map.delete(bytes, "manifest.json")) |> Enum.sort()

      for {rel, %{"sha256" => sha, "size" => size}} <- files,
          do: assert({sha, size} == {sha256(bytes[rel]), byte_size(bytes[rel])}, rel)

      assert Jason.decode!(bytes["report.json"]) == Map.drop(report, ["stale", "manifest_sha256"])
      assert report["file"] == "export/#{id}/export_config.3mf"
      assert {:ok, _} = Export.package_file(project, id, "stl/box.stl")
    end

    # The later full export is the latest one; the earlier keeps its bytes.
    assert Jason.decode!(File.read!(Path.join(dir, "export/latest.json"))) ==
             %{"id" => b["export_id"], "manifest_sha256" => b["manifest_sha256"]}

    assert %{"stale" => false} = last = Export.last(project)
    assert last["export_id"] == b["export_id"]
    assert Export.file(project) == Path.join(dir, b["file"])
    assert package_bytes(dir, a_id) == a_bytes
    assert {:ok, %{"stale" => false, "export_id" => ^a_id}} = Export.get(project, a_id)

    # Export again follows A in its own scope, and is the latest now.
    assert {:ok, c} = Export.again(project, a_id, slice: false)
    assert %{"scope" => "full", "predecessor" => ^a_id} = c
    assert Export.last(project)["export_id"] == c["export_id"]

    # latest.json pins the manifest's bytes: a rewritten manifest, even one that still
    # checks, isn't the latest export any more.
    c_manifest = Path.join([dir, "export", c["export_id"], "manifest.json"])
    pinned = File.read!(c_manifest)
    File.write!(c_manifest, pinned |> Jason.decode!() |> Jason.encode!())
    assert {:ok, %{"manifest_sha256" => other}} = Export.get(project, c["export_id"])
    assert other != c["manifest_sha256"]
    assert Export.last(project) == nil
    File.write!(c_manifest, pinned)
    assert Export.last(project)["export_id"] == c["export_id"]

    # A package copied under another id is no package: its manifest names the first.
    copy = "20990101-000000-full-0123abcd"
    File.cp_r!(Path.join(dir, "export/#{a_id}"), Path.join(dir, "export/#{copy}"))
    assert {:error, :changed} = Export.get(project, copy)
    assert {:error, :changed} = Export.package_file(project, copy, "stl/box.stl")

    # A changed file refuses; a changed report takes the package away, and no earlier
    # package stands in for it.
    c_3mf = Path.join(dir, c["file"])
    File.write!(c_3mf, File.read!(c_3mf) <> " ")
    assert {:error, :changed} = Export.package_file(project, c["export_id"], "export_config.3mf")
    assert Export.last(project)["export_id"] == c["export_id"]
    c_report = Path.join([dir, "export", c["export_id"], "report.json"])
    File.write!(c_report, String.replace(File.read!(c_report), "export_config", "export_confix"))
    assert {:error, :changed} = Export.get(project, c["export_id"])
    assert Export.last(project) == nil
    assert {:error, msg} = Export.again(project, c["export_id"])
    assert msg =~ "won't use it or put another export in its place"

    File.rm!(Path.join([dir, "export", a_id, "stl/box.stl"]))
    assert {:error, :missing} = Export.package_file(project, a_id, "stl/box.stl")
    assert {:error, :unknown} = Export.package_file(project, a_id, "stl/other.stl")
    assert {:error, :unknown} = Export.get(project, "20990101-000000-full-00000000")
    refute Export.id?(".tmp-" <> a_id)

    # An oversized part still writes a downloadable package with a bed-size warning.
    File.write!(Path.join(dir, "box.stl"), cube_stl(400))
    assert {:ok, oversized} = Export.run(project, slice: false)
    assert File.regular?(Path.join(dir, oversized["file"]))

    assert Enum.any?(
             oversized["issues"],
             &(&1["severity"] == "warning" && &1["message"] =~ "400 mm tall")
           )

    # A failed export (e.g. an unknown printer) leaves no package and no temporary folder.
    before = File.ls!(Export.dir(project)) |> Enum.sort()
    assert {:error, msg} = Export.run(project, printer: "k1", slice: false)
    assert msg =~ "no printer"
    assert File.ls!(Export.dir(project)) |> Enum.sort() == before

    # Without a pointer, a pre-package report still reads, marked legacy.
    File.rm!(Path.join(dir, "export/latest.json"))

    File.write!(
      Path.join(dir, "export/report.json"),
      Jason.encode!(%{"input_hash" => "old", "file" => "export/export_config.3mf"})
    )

    assert %{"legacy" => true, "stale" => true} = Export.last(project)
    assert Export.file(project) == Path.join(dir, "export/export_config.3mf")
  end

  @tag :clay_py
  @tag timeout: to_timeout(minute: 3)
  @tag spec: ["clay.print_export.package_identity"]
  test "an export of some parts never becomes latest, and Export again on it exports every part",
       %{project: project, dir: dir} do
    Application.put_env(:clay, :bambu_cli, nil)
    File.write!(Path.join(dir, "box.stl"), cube_stl(20))
    File.write!(Path.join(dir, "lid.stl"), cube_stl(10))
    mesh_scene(project, %{"rotate" => [0, 0, 0]}, [%{"id" => "lid", "file" => "lid.stl"}])
    latest = Path.join(dir, "export/latest.json")

    assert {:ok, full} = Export.run(project, slice: false)
    assert {:ok, lid} = Export.run(project, objects: ["lid"], slice: false)
    assert %{"scope" => "full", "objects" => ["lid"], "file" => file} = lid
    assert is_binary(file) and printed(lid) == ["lid"]

    # The lid-only package reads back intact, and latest still names every part's.
    assert {:ok, %{"export_id" => lid_id}} = Export.get(project, lid["export_id"])
    lid_bytes = package_bytes(dir, lid_id)

    assert Jason.decode!(File.read!(latest)) ==
             %{"id" => full["export_id"], "manifest_sha256" => full["manifest_sha256"]}

    assert %{"stale" => false} = last = Export.last(project)
    assert last["export_id"] == full["export_id"]

    # Export again follows the lid-only package with every part, and that one is latest.
    assert {:ok, again} = Export.again(project, lid_id, slice: false)
    assert %{"scope" => "full", "objects" => nil, "predecessor" => ^lid_id} = again
    assert printed(again) == ["box", "lid"]
    assert package_bytes(dir, lid_id) == lid_bytes
    assert %{"stale" => false} = last = Export.last(project)
    assert last["export_id"] == again["export_id"]

    # A lid-only package an earlier Clay made latest reads stale, so Print offers a new export.
    File.write!(
      latest,
      Jason.encode!(%{"id" => lid_id, "manifest_sha256" => lid["manifest_sha256"]})
    )

    assert %{"export_id" => ^lid_id, "stale" => true} = Export.last(project)
  end

  @tag :clay_py
  @tag spec: "clay.connector_printing.four_build_items"
  @tag timeout: to_timeout(minute: 3)
  unless @cli && File.regular?(@cli) && @profiles && File.dir?(@profiles),
    do: @tag(skip: "Bambu CLI and profiles aren't configured or installed")

  test "a spare prints in a Bambu project as its own object from its part's filament slot", %{
    project: project,
    dir: dir
  } do
    File.write!(Path.join(dir, "box.stl"), cube_stl(20))
    File.write!(Path.join(dir, "cap.stl"), cube_stl(10))
    # Another part in another material, on a slot of its own.
    mesh_scene(project, %{"rotate" => [0, 0, 0], "material" => "petg", "spares" => 1}, [
      %{"id" => "cap", "file" => "cap.stl", "material" => "pla"}
    ])

    assert {:ok, report} = Export.run(project, slice: false)

    assert %{"objects" => ["box", "box-spare-1"]} =
             Enum.find(report["filaments"], &(&1["material"] == "petg"))

    items = for p <- report["plates"], o <- p["objects"], into: %{}, do: {o["id"], o}
    assert %{"copy_role" => "spare", "source_object_id" => "box"} = items["box-spare-1"]

    {:ok, files} = :zip.extract(String.to_charlist(Path.join(dir, report["file"])), [:memory])
    files = Map.new(files, fn {name, body} -> {List.to_string(name), body} end)

    extruders =
      for [_, id, slot] <-
            Regex.scan(
              ~r/<object id="(\d+)">.*?<metadata key="extruder" value="(\d+)"\/>/s,
              files["Metadata/model_settings.config"]
            ),
          into: %{},
          do: {String.to_integer(id), slot}

    assert length(Regex.scan(~r/<item objectid=/, files["3D/3dmodel.model"])) == 3
    box = extruders[items["box"]["object_id"]]
    assert box != nil and extruders[items["box-spare-1"]["object_id"]] == box
    assert extruders[items["cap"]["object_id"]] not in [nil, box]
  end

  defp mesh_scene(project, print \\ %{"rotate" => [0, 0, 0]}, others \\ []) do
    parts =
      [%{"id" => "box", "file" => "box.stl", "print" => print}] ++
        for o <- others,
            do: Map.put(o, "print", %{"rotate" => [0, 0, 0], "material" => o["material"]})

    Scene.save(project, %Scene{
      objects:
        for p <- parts do
          Clay.Scene.Object.from_map(%{
            "id" => p["id"],
            "name" => String.capitalize(p["id"]),
            "role" => "part",
            "source" => %{"type" => "mesh", "file" => p["file"]},
            "print" => p["print"]
          })
        end
    })
  end

  defp printed(report),
    do: for(p <- report["plates"], o <- p["objects"], do: o["id"]) |> Enum.sort()

  defp package_bytes(dir, id) do
    root = Path.join([dir, "export", id])

    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, root), File.read!(path)}
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  # An ASCII STL cube with sides `s` mm, its corner at the origin.
  defp cube_stl(s) do
    v = fn i -> for bit <- [1, 2, 4], do: if(Bitwise.band(i, bit) > 0, do: s, else: 0) end

    faces =
      for [a, b, c, d] <- [
            [0, 2, 3, 1],
            [4, 5, 7, 6],
            [0, 1, 5, 4],
            [2, 6, 7, 3],
            [0, 4, 6, 2],
            [1, 3, 7, 5]
          ],
          tri <- [[a, b, c], [a, c, d]] do
        corners = Enum.map_join(tri, "\n", fn i -> "vertex " <> Enum.join(v.(i), " ") end)
        "facet normal 0 0 0\nouter loop\n#{corners}\nendloop\nendfacet"
      end

    "solid cube\n" <> Enum.join(faces, "\n") <> "\nendsolid cube\n"
  end

  test "runtime environment config accepts standalone paths and an empty CLI disables Bambu" do
    script = """
    config = Config.Reader.read!("config/runtime.exs", env: :test, target: :host)
    clay = Keyword.fetch!(config, :clay)
    IO.inspect(Keyword.take(clay, [:chrome, :bambu_cli, :bambu_profiles_root, :bambu_version]))
    """

    env = [
      {"CLAY_CHROME", "/usr/local/bin/clay-chromium"},
      {"CLAY_BAMBU_CLI", "/opt/bambu/bin/bambu-studio"},
      {"CLAY_BAMBU_PROFILES_ROOT", "/opt/bambu/profiles/BBL"},
      {"CLAY_BAMBU_VERSION", "02.08.02.61"}
    ]

    assert {output, 0} = System.cmd("elixir", ["-e", script], env: env)
    assert output =~ ~s(chrome: "/usr/local/bin/clay-chromium")
    assert output =~ ~s(bambu_cli: "/opt/bambu/bin/bambu-studio")
    assert output =~ ~s(bambu_profiles_root: "/opt/bambu/profiles/BBL")
    assert output =~ ~s(bambu_version: "02.08.02.61")

    assert {output, 0} =
             System.cmd("elixir", ["-e", ~s|System.put_env("CLAY_BAMBU_CLI", "");\n| <> script],
               env: env
             )

    assert output =~ "bambu_cli: nil"
  end
end
