defmodule Clay.MCP.Tools.ExportTest do
  # The export tools through their real callers: packages on disk, the chat entry, the
  # authenticated download route and Bambu Studio's launcher, the one stand-in.
  # shared: application config bambu_cli, bambu_open, hosted, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :mcp
  require Phoenix.LiveViewTest

  alias Clay.{Chat, CutConnections, Export, Projects, Scene}
  alias Clay.MCP.Tools

  @moduletag :tmp_dir
  @moduletag :clay_py
  @moduletag timeout: to_timeout(minute: 3)

  setup :register_and_log_in_local_owner

  setup %{tmp_dir: tmp} do
    env =
      for key <- ~w(workspace bambu_cli bambu_open hosted)a,
          do: {key, Application.fetch_env(:clay, key)}

    workspace = Path.join(tmp, "workspace")
    File.mkdir_p!(workspace)
    Application.put_env(:clay, :workspace, workspace)
    Application.put_env(:clay, :bambu_cli, nil)

    log = Path.join(tmp, "opened.log")
    launcher = Path.join(tmp, "launcher.sh")
    File.write!(launcher, "#!/bin/sh\necho \"$@\" >> #{log}\n")
    File.chmod!(launcher, 0o755)
    Application.put_env(:clay, :bambu_open, [launcher])

    on_exit(fn ->
      for {key, value} <- env do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      Clay.History.settle()
    end)

    {:ok, project} = Projects.create("Boxes")
    File.write!(Path.join(project.dir, "box.stl"), cube_stl(20))

    :ok =
      Scene.save(project, %Scene{
        objects: [
          Clay.Scene.Object.from_map(%{
            "id" => "box",
            "name" => "Box",
            "role" => "part",
            "source" => %{"type" => "mesh", "file" => "box.stl"},
            "print" => %{"rotate" => [0, 0, 0]}
          })
        ]
      })

    %{project: project, log: log}
  end

  @tag spec: "clay.connector_printing.explicit_scope"
  test "export_print announces its own package, opens a working copy of it, and its links outlive the next export",
       %{conn: conn, project: project, log: log} do
    assert %{isError: false, content: [%{text: text} | _]} =
             Clay.ExportFixtures.run_export(project, fn ->
               Tools.call("export_print", %{"slice" => false, "open" => true}, project.id)
             end)

    assert [%{"export_id" => id, "scope" => "full", "open" => "export"} = entry] = files(project)
    assert {:ok, report} = Export.get(project, id)
    assert [%{id: job_id, kind: "export", status: :done}] = Clay.Jobs.list(project.id)
    assert report["job_id"] == job_id
    refute report["sliced"]
    assert entry["manifest_sha256"] == report["manifest_sha256"]
    assert Enum.all?(entry["files"], &String.starts_with?(&1["path"], "export/#{id}/"))
    assert text =~ "Also wrote export/#{id}/stl/*.stl" and text =~ "Opened it in Bambu Studio."
    opened = Path.join([project.dir, "export/open", id, Path.basename(report["file"])])
    assert File.read!(log) == opened <> "\n"

    assert %{isError: false} =
             Clay.ExportFixtures.run_export(project, fn ->
               Tools.call("export_print", %{"slice" => false}, project.id)
             end)

    assert [_, %{"export_id" => later}] = files(project)
    assert later != id and Export.last(project)["export_id"] == later

    for %{"path" => path} <- entry["files"] do
      response = get(conn, "/files/#{project.id}/#{path}")
      assert response.status == 200, path
      assert response.resp_body == File.read!(Path.join(project.dir, path))
    end
  end

  @tag spec: ["clay.connector_printing.immutable_export", "clay.print_export.verified_download"]
  test "download sends a package file's checked bytes and refuses one that changed", %{
    conn: conn,
    project: project
  } do
    assert {:ok, report} = Export.run(project, slice: false)
    id = report["export_id"]
    url = "/files/#{project.id}/#{report["file"]}"
    bytes = File.read!(Path.join(project.dir, report["file"]))

    response = get(conn, url)
    assert response.status == 200 and response.resp_body == bytes
    assert get_resp_header(response, "cache-control") == ["private, max-age=31536000, immutable"]

    File.write!(Path.join([project.dir, "export", id, "extra.txt"]), "not listed")
    assert get(conn, "/files/#{project.id}/export/#{id}/extra.txt").status == 404

    assert get(conn, "/files/#{project.id}/export/20990101-000000-full-00000000/a.3mf").status ==
             404

    # A file outside any package is served as before.
    File.write!(Path.join(project.dir, "export/old.3mf"), "older")
    assert get(conn, "/files/#{project.id}/export/old.3mf").resp_body == "older"

    # Print mode's parts list names the package's own, not a file an older export left:
    # its PDF when it made one, else its Markdown.
    File.write!(Path.join(project.dir, "export/#{project.slug}_bom.pdf"), "older")
    pdf = "export/#{id}/boxes_bom.pdf"

    bom_href = fn report ->
      Phoenix.LiveViewTest.render_component(ClayWeb.ExportComponents,
        id: "print",
        report: report,
        project: project,
        jobs: []
      )
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#print-bom")
      |> LazyHTML.attribute("href")
    end

    assert [with_pdf] = bom_href.(Map.put(Export.last(project), "bom_pdf", pdf))
    assert with_pdf =~ pdf

    assert [href] = bom_href.(Export.last(project))
    assert href =~ "export/#{id}/bom.md"

    File.write!(Path.join(project.dir, report["file"]), bytes <> " ")
    # Manifest verification detects the change, while owner-mode HTTP download still serves
    # the on-disk file with no-store so local print files stay downloadable.
    assert {:error, :changed} = Export.package_file(project, id, Path.basename(report["file"]))

    response = get(conn, url)
    assert response.status == 200
    assert response.resp_body == bytes <> " "
    assert get_resp_header(response, "cache-control") == ["private, no-store"]

    # No other spelling of the path skips package handling, and none reaches a running export.
    name = Path.basename(report["file"])
    File.mkdir_p!(Path.join(project.dir, "export/.tmp-#{id}"))
    File.write!(Path.join(project.dir, "export/.tmp-#{id}/report.json"), "{}")

    for path <- [
          "export%2F#{id}%2F#{name}",
          "export/x/../#{id}/#{name}",
          "x/../export/#{id}/#{name}"
        ] do
      resp = get(conn, "/files/#{project.id}/#{path}")
      assert resp.status == 200, path
      assert get_resp_header(resp, "cache-control") == ["private, no-store"], path
    end

    for path <- [
          "export%2F.tmp-#{id}%2Freport.json",
          "export/x/../.tmp-#{id}/report.json",
          "EXPORT/.tmp-#{id}/report.json"
        ],
        do: assert(get(conn, "/files/#{project.id}/#{path}").status == 404, path)

    # A case-blind disk (APFS) serves the on-disk file with no-store; a case-keeping one returns 404.
    for path <- [
          "EXPORT/#{id}/#{name}",
          "export/#{String.upcase(id)}/#{name}"
        ],
        do: assert(get(conn, "/files/#{project.id}/#{path}").status in [200, 404], path)
  end

  test "reprint_connector refuses a part that isn't a cut connector, and writes nothing", %{
    project: project
  } do
    assert %{isError: true, content: [%{text: text}]} =
             Tools.call("reprint_connector", %{"connector" => "box"}, project.id)

    assert text =~ "box isn't a cut connector, so there is no saved one to reprint."
    refute File.exists?(Export.dir(project))
    assert files(project) == []
  end

  @tag spec: "clay.cut_connector_workflow.local_only_guard"
  test "hosted control refuses reprint_connector before any job or file", %{project: project} do
    Application.put_env(:clay, :hosted, true)

    session = %Clay.Sessions.Session{
      tenant_id: project.tenant_id,
      project_id: project.id,
      state: :active
    }

    # The whole call refuses before the adapter, and the adapter refuses on its own.
    assert %{isError: true} =
             Tools.call("reprint_connector", %{"connector" => "box"}, project.id, session)

    assert %{isError: true, content: [%{text: "not available in hosted Clay"}]} =
             Tools.Export.run("reprint_connector", %{"connector" => "box"}, project)

    assert {:error, "not available in hosted Clay"} = CutConnections.reprint(project, "box")
    assert Clay.Jobs.list(Clay.Project.key(project)) == []
    refute File.exists?(Export.dir(project))
  end

  defp files(project), do: for(%{"kind" => "files"} = e <- Chat.history(project), do: e)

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
end
