defmodule ClayWeb.FileControllerTest do
  # shared: application config plugins_dir, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :storage

  setup :register_and_log_in_local_owner

  alias Clay.{Plugins, Projects}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    workspace = Path.join(tmp, "workspace")
    plugins = Path.join(tmp, "plugins")
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(workspace)
    File.mkdir_p!(plugins)
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.json"), ~s({"secret":true}))
    File.cp_r!("test/support/plugins/texture", Path.join(plugins, "texture"))

    old_workspace = Application.fetch_env!(:clay, :workspace)
    old_plugins = Application.fetch_env!(:clay, :plugins_dir)
    Application.put_env(:clay, :workspace, workspace)
    Application.put_env(:clay, :plugins_dir, plugins)
    Plugins.reload()

    on_exit(fn ->
      Application.put_env(:clay, :workspace, old_workspace)
      Application.put_env(:clay, :plugins_dir, old_plugins)
      Plugins.reload()
    end)

    {:ok, p} = Projects.create("Paths")
    %{project: p, project_dir: p.dir, plugin_dir: Path.join(plugins, "texture"), outside: outside}
  end

  @tag spec: [
         "clay.studio_cues.per_object",
         "clay.studio_cues.owner_bridge",
         "clay.project_access.tenant_boundary"
       ]
  test "main and draft scene responses keep one version across a render", %{
    conn: conn,
    project: project
  } do
    {:ok, meta} = Clay.Workpad.Drafts.open(project, "Lid")
    draft = Clay.Workpad.Drafts.project(project, meta)
    other = Clay.AccountsFixtures.user_fixture()
    previous = Jason.encode!(%{"objects" => [], "text" => String.duplicate("x", 150_000)})
    next = Jason.encode!(%{"objects" => []})

    for source <- [project, draft] do
      path = Clay.Assembly.manifest_path(source)
      relative = Path.relative_to(path, project.dir)
      url = "/files/#{project.id}/#{relative}"
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, previous)
      File.write!(path <> ".next", next)

      during_render =
        build_conn(:get, url)
        |> fetch_query_params()
        |> assign(:authorized_project, project)
        |> register_before_send(fn conn ->
          File.rename!(path <> ".next", path)
          conn
        end)
        |> ClayWeb.FileController.show(%{"path" => Path.split(relative)})

      assert response(during_render, 200) == previous
      assert get_resp_header(during_render, "cache-control") == ["private, no-store"]
      assert response(get(conn, url), 200) == next
      assert response(get(log_in_user(build_conn(), other), url), 404) == "not found"
    end
  end

  @tag spec: [
         "clay.studio_cues.per_object",
         "clay.studio_cues.owner_bridge",
         "clay.project_access.tenant_boundary"
       ]
  test "owned draft STLs negotiate matching gzip while downloads keep raw bytes", %{
    conn: conn,
    project: project
  } do
    {:ok, meta} = Clay.Workpad.Drafts.open(project, "Lid")
    draft = Clay.Workpad.Drafts.project(project, meta)
    path = Clay.Assembly.stl_path(draft, "lid")
    File.mkdir_p!(Path.dirname(path))
    bytes = File.read!("test/fixtures/cut_connectors/canonical/key.stl")
    File.write!(path, bytes)
    info = Clay.Assembly.Stl.publish(path, %{"key" => "legacy"})
    File.write!(Path.rootname(path) <> ".json", Jason.encode!(info))
    url = "/files/#{project.id}/.clay/drafts/#{meta["id"]}/.clay/out/objects/lid.stl"
    compressed = get(put_req_header(conn, "accept-encoding", "gzip, br"), url)
    assert get_resp_header(compressed, "content-encoding") == ["gzip"]
    assert get_resp_header(compressed, "vary") == ["accept-encoding"]
    assert :zlib.gunzip(response(compressed, 200)) == bytes
    assert response(get(conn, url), 200) == bytes
    assert response(get(put_req_header(conn, "accept-encoding", "gzip;q=0"), url), 200) == bytes

    assert response(
             get(put_req_header(conn, "accept-encoding", "gzip"), url <> "?download=1"),
             200
           ) == bytes

    other = Clay.AccountsFixtures.user_fixture()
    assert response(get(log_in_user(build_conn(), other), url), 404) == "not found"
    assert response(get(log_in_user(build_conn(), other), url <> ".gz"), 404) == "not found"

    # Stale or linked precompressed bytes cannot replace the raw asset.
    immutable = Clay.Assembly.Stl.asset(path, info["h"])
    immutable_url = String.replace(url, "lid.stl", Path.basename(immutable))
    zipped = get(put_req_header(conn, "accept-encoding", "gzip"), immutable_url)
    assert get_resp_header(zipped, "content-encoding") == ["gzip"]
    assert :zlib.gunzip(response(zipped, 200)) == bytes
    File.write!(path <> ".next", "changed raw bytes")
    File.rename!(path <> ".next", path)
    assert response(get(conn, immutable_url), 200) == bytes

    assert response(get(put_req_header(conn, "accept-encoding", "gzip"), url), 200) ==
             "changed raw bytes"

    File.write!(path, bytes)
    File.rm!(path <> ".gz")
    File.ln_s!(path, path <> ".gz")
    response = get(put_req_header(conn, "accept-encoding", "gzip"), url)
    assert get_resp_header(response, "content-encoding") == []
    assert response(response, 200) == bytes
  end

  for {route, key, prefix} <- [
        {:project, :project_dir, "/files/paths"},
        {:plugin, :plugin_dir, "/plugin-files/texture"}
      ] do
    test "#{route} serves regular files and rejects linked files and directories", context do
      root = Map.fetch!(context, unquote(key))
      prefix = unquote(prefix)
      File.write!(Path.join(root, "regular.json"), ~s({"ok":true}))
      File.ln_s!(Path.join(context.outside, "secret.json"), Path.join(root, "linked.json"))
      File.ln_s!(context.outside, Path.join(root, "linked-dir"))
      File.ln_s!(Path.join(root, "regular.json"), Path.join(root, "internal.json"))
      File.ln_s!(Path.join(context.outside, "missing"), Path.join(root, "dangling.json"))

      assert get(
               log_in_user(build_conn(), Clay.Accounts.local_owner!()),
               prefix <> "/regular.json"
             ).status == 200

      for path <- ["linked.json", "linked-dir/secret.json", "internal.json", "dangling.json"] do
        conn =
          get(
            log_in_user(build_conn(), Clay.Accounts.local_owner!()),
            prefix <> "/" <> path
          )

        assert response(conn, 404) == "not found"
      end
    end
  end

  test "project files reject a linked .clay directory", %{project: p, outside: outside} do
    File.rm_rf!(Path.join(p.dir, ".clay"))
    File.ln_s!(outside, Path.join(p.dir, ".clay"))

    assert response(
             get(
               log_in_user(build_conn(), Clay.Accounts.local_owner!()),
               "/files/paths/.clay/secret.json"
             ),
             404
           ) == "not found"
  end

  describe "agent-written files never run on the app origin" do
    setup %{project: p} do
      File.write!(Path.join(p.dir, "notes.html"), ~s|<script>fetch("/projects")</script>|)
      File.write!(Path.join(p.dir, "x.svg"), ~s|<svg onload="fetch('/projects')"></svg>|)
      File.write!(Path.join(p.dir, "render.png"), "png")
      %{conn: log_in_user(build_conn(), Clay.Accounts.local_owner!())}
    end

    test "HTML and SVG download instead of rendering", %{conn: conn} do
      for {path, type} <- [{"notes.html", "text/html"}, {"x.svg", "image/svg+xml"}] do
        resp = get(conn, "/files/paths/" <> path)

        assert resp.status == 200
        assert [^type] = get_resp_header(resp, "content-type")

        assert get_resp_header(resp, "content-disposition") == [
                 ~s(attachment; filename="#{path}")
               ]

        assert [csp] = get_resp_header(resp, "content-security-policy")
        assert csp =~ ~r/^sandbox;/
        assert csp =~ "default-src 'none'"
        assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]
      end
    end

    test "pictures stay inline, still sandboxed", %{conn: conn} do
      resp = get(conn, "/files/paths/render.png")

      assert resp.status == 200
      assert get_resp_header(resp, "content-disposition") == []
      assert [~s(sandbox;) <> _] = get_resp_header(resp, "content-security-policy")
    end

    test "plugin pictures are sandboxed too", %{conn: conn, plugin_dir: dir} do
      File.write!(Path.join(dir, "icon.svg"), ~s|<svg onload="alert(1)"></svg>|)
      resp = get(conn, "/plugin-files/texture/icon.svg")

      assert resp.status == 200
      assert [~s(sandbox;) <> _] = get_resp_header(resp, "content-security-policy")
    end
  end

  @tag :openscad
  @tag spec: ["clay.print_flow.scope", "clay.project_access.tenant_boundary"]
  test "draft packages survive discard and a project move, with owner and integrity checks", %{
    conn: conn,
    project: project
  } do
    {:ok, meta} = Clay.Workpad.Drafts.open(project, "Printable lid")
    draft = Clay.Workpad.Drafts.project(project, meta)
    File.write!(Path.join(draft.dir, "lid.scad"), "cube([17, 13, 3]);")

    Clay.Scene.save(
      draft,
      Clay.Scene.from_map(%{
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

    assert {:ok, report} = Clay.Export.run(project, source: meta["id"], slice: false)
    rel = Path.dirname(report["file"]) <> "/stl/lid.stl"
    original = File.read!(Path.join(project.dir, rel))
    route = "/files/#{project.id}/#{rel}?download=1"
    assert response(get(conn, route), 200) == original
    stranger = Clay.AccountsFixtures.user_fixture()
    assert response(get(log_in_user(build_conn(), stranger), route), 404) == "not found"
    :ok = Clay.Workpad.Drafts.discard(project, meta["id"])
    moved = %{project | title: "Moved draft packages", move_folder: true}
    {:ok, moved} = Projects.move_to_title(moved)
    assert moved.dir != project.dir
    assert response(get(conn, route), 200) == original
    File.write!(Path.join(moved.dir, rel), "tampered STL")
    # Owner mode never returns HTTP 409 on export downloads; serves the file on disk.
    resp = get(conn, route)
    assert response(resp, 200) == "tampered STL"
    assert get_resp_header(resp, "cache-control") == ["private, no-store"]
    upper = String.replace(route, ".clay/out/drafts/", ".CLAY/OUT/DRAFTS/")
    assert response(get(conn, upper), 200) == "tampered STL"

    assert response(
             get(conn, "/files/#{project.id}/.clay/out/drafts/.source-hidden/scene.json"),
             404
           ) == "not found"
  end

  @tag spec: ["clay.print_export.verified_download", "clay.project_access.tenant_boundary"]
  test "stls.zip packages all rendered STLs for the owner and refuses strangers or hosted", %{
    conn: conn,
    project: project
  } do
    bytes_a = File.read!("test/fixtures/cut_connectors/canonical/key.stl")
    bytes_b = "solid box\nendsolid box\n"
    path_a = Clay.Assembly.stl_path(project, "lid")
    path_b = Clay.Assembly.stl_path(project, "box")
    File.mkdir_p!(Path.dirname(path_a))
    File.write!(path_a, bytes_a)
    File.write!(path_b, bytes_b)
    # Hashed cache copies must not be duplicated into the zip.
    File.write!(Path.join(Path.dirname(path_a), "lid.#{String.duplicate("a", 64)}.stl"), bytes_a)

    resp = get(conn, "/files/#{project.id}/stls.zip")
    assert resp.status == 200
    assert get_resp_header(resp, "content-type") == ["application/zip"]
    assert get_resp_header(resp, "cache-control") == ["private, no-store"]
    assert [disposition] = get_resp_header(resp, "content-disposition")
    assert disposition =~ ~s(attachment; filename=")
    assert disposition =~ "-stls.zip"

    {:ok, entries} = :zip.extract(resp.resp_body, [:memory])
    files = Map.new(entries, fn {name, content} -> {List.to_string(name), content} end)
    assert files == %{"lid.stl" => bytes_a, "box.stl" => bytes_b}

    other = Clay.AccountsFixtures.user_fixture()

    assert response(get(log_in_user(build_conn(), other), "/files/#{project.id}/stls.zip"), 404) ==
             "not found"

    old_hosted = Application.get_env(:clay, :hosted, false)
    Application.put_env(:clay, :hosted, true)

    try do
      assert response(get(conn, "/files/#{project.id}/stls.zip"), 404) == "not found"
    after
      Application.put_env(:clay, :hosted, old_hosted)
    end
  end
end
