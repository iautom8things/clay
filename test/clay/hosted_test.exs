defmodule Clay.HostedTest do
  # shared: application config bambu_open, bundled_plugins_dir, capture_bin, hosted and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  @moduletag :integration

  setup_all :bake_python_environment
  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  alias Clay.{Cli, Export, Hosted, Local3D, Pipeline, Plugins, Project, Studio}
  alias Clay.Plugins.{Manifest, Registry, Run, Runner}

  @message "not available in hosted Clay"

  setup do
    config = Application.get_all_env(:clay)

    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay-hosted-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    Application.put_env(:clay, :hosted, true)
    Application.put_env(:clay, :role, :worker)

    Application.put_env(:clay, :upload_s3, %{
      bucket: "clay-upload-test",
      region: "us-east-1",
      access_key_id: "test-access",
      secret_access_key: "test-secret"
    })

    on_exit(fn ->
      for key <- [:role, :upload_s3, :bundled_plugins_dir, :local],
          not Keyword.has_key?(config, key),
          do: Application.delete_env(:clay, key)

      Application.put_all_env(clay: config)
      Registry.reload()
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    %{tmp: tmp, project: %Project{slug: "hosted", dir: tmp}}
  end

  test "capture reconstruction and USD conversion fail before launching the helper" do
    Application.put_env(:clay, :capture_bin, "/does-not-exist")

    for command <- ~w(reconstruct convert) do
      assert {:error, @message} = Cli.capture([command])
    end
  end

  test "local Hunyuan is unavailable even when its vendor folder exists", %{tmp: tmp} do
    File.mkdir_p!(Path.join(tmp, "vendor/Hunyuan3D-2"))
    Application.put_env(:clay, :local3d_project, tmp)

    refute Local3D.available?()
    assert {:error, @message} = Local3D.generate("missing.png", "missing.glb")

    assert {:error, @message} =
             GenServer.call(
               Local3D,
               {:generate, "missing.png", "missing.glb", fn _ -> flunk("worker ran") end}
             )
  end

  test "photo, video, and USD reference jobs fail before creating any artifacts", %{
    project: project
  } do
    for paths <- [
          ["scan.usdz"],
          ["scan.USD"],
          ["scan.mp4"],
          ["photo.png"],
          List.duplicate("photo.jpg", 8)
        ] do
      assert {:error, @message} = Pipeline.build_reference(project, paths)
    end

    refute File.exists?(Project.clay_dir(project))
  end

  test "Clay Local models photos without Apple's photogrammetry and refuses USD scans up front",
       %{tmp: tmp} do
    Application.put_env(:clay, :hosted, false)
    photos = List.duplicate("photo.jpg", 8)

    for {local, kind} <- [{true, "photo to 3D"}, {false, "photogrammetry"}] do
      Application.put_env(:clay, :local, local)
      project = %Project{slug: "photos", dir: Path.join(tmp, "photos-#{local}")}
      assert is_binary(Pipeline.build_reference(project, photos))
      assert [%{kind: ^kind}] = Clay.Jobs.list(Project.key(project))
    end

    Application.put_env(:clay, :local, true)
    project = %Project{slug: "scan", dir: Path.join(tmp, "scan")}

    for scan <- ["scan.usdz", "scan.USD"] do
      assert {:error, "needs Clay running on a Mac"} = Pipeline.build_reference(project, [scan])
    end

    assert Clay.Jobs.list(Project.key(project)) == []
    refute File.exists?(Project.clay_dir(project))
  end

  test "HF Spaces fallback is blocked before uv or Python runs" do
    Application.put_env(:clay, :py_project, "/does-not-exist")

    assert {:error, @message} =
             Cli.py(["image3d", "--image", "private.png", "--out", "model.glb"])
  end

  test "export refuses Main and draft packages before writing files", %{project: project} do
    for opts <- [[slice: false], [source: "draft-one", slice: false]] do
      assert {:error, @message} = Export.run(project, opts)
      refute File.exists?(Path.join(project.dir, "export"))
      refute File.exists?(Project.clay_dir(project))
    end
  end

  test "GUI opening fails before export or executable lookup", %{project: project} do
    Application.put_env(:clay, :bambu_open, ["/does-not-exist"])
    assert {:error, @message} = Export.open(project)
    assert {:error, @message} = Export.open_path("missing.3mf")
    refute File.exists?(Project.clay_dir(project))

    assert %{isError: true, content: [%{text: @message}]} =
             Clay.MCP.Tools.Export.run("export_print", %{"open" => true}, project)
  end

  test "user plugins cannot be activated, described, planned, or run", %{
    project: project,
    tmp: tmp
  } do
    Application.put_env(:clay, :hosted, false)
    m = Plugins.get("grow")
    assert m
    Application.put_env(:clay, :hosted, true)

    assert {:error, @message} = Plugins.reload()
    assert {:error, @message} = GenServer.call(Registry, :reload)
    assert Plugins.get("grow") == nil
    assert Plugins.search("grow") == []
    assert {:error, @message} = Plugins.describe("grow")
    assert {:error, @message} = Run.plan(project, %{"plugin" => "grow"})
    assert {:error, :error, @message, %{exit: nil}} = Runner.run(m, %{}, tmp)
    refute File.exists?(Path.join(tmp, "events.jsonl"))
  end

  test "hosted startup loads bundled plugins and ignores the configured user folder", %{tmp: tmp} do
    Application.put_env(:clay, :plugins_dir, tmp)
    assert {:ok, %{}} = Registry.init([])
    assert Plugins.get("mirror")
    assert Plugins.get("bosl2")
    assert Enum.all?(Plugins.list(), &Registry.bundled?/1)
    refute Plugins.get("grow")
    assert Path.basename(Registry.dir()) == "plugins"
  end

  test "explicit runtime uv sync returns the hosted error before opening a port" do
    assert {:error, :error, @message} = Runner.install(%{"dir" => "/does-not-exist"})
  end

  test "implicit dependency installs fail when environments were not baked", %{tmp: tmp} do
    Application.put_env(:clay, :py_project, tmp)
    assert {:error, @message} = Cli.py(["mat", "--out", Path.join(tmp, "mat.pdf")])

    root = Path.expand("../..", __DIR__)
    bundled = Path.join(tmp, "plugins")
    Application.put_env(:clay, :bundled_plugins_dir, bundled)

    for name <- ~w(mirror step_import) do
      assert {:ok, m} = Manifest.load(Path.join(root, "plugins/#{name}"))
      dir = Path.join(bundled, name)
      File.mkdir_p!(dir)
      m = Map.put(m, "dir", dir)
      assert Registry.bundled?(m)
      refute File.dir?(Path.join(dir, ".venv"))
      assert {:error, :error, @message, _} = Runner.run(m, %{}, tmp)
    end

    refute File.exists?(Path.join(tmp, "events.jsonl"))
  end

  test "plugin and export-hook commands cannot sync dependencies" do
    for runtime <- ~w(clay-py own) do
      m = %{"dir" => "/plugins/example", "runtime" => %{"env" => runtime, "entry" => "main.py"}}
      assert "--no-sync" in Runner.command(m)
      assert "--no-sync" in Runner.command(m, "hook.py")
    end

    assert {"CLAY_HOSTED", "true"} in Runner.env()
  end

  test "ordinary Python commands run with the hosted environment and sync disabled", %{tmp: tmp} do
    output = Path.join(tmp, "mat.pdf")
    assert {:ok, %{"event" => "done"}} = Cli.py(["mat", "--out", output])
    assert File.exists?(output)
  end

  test "a bundled plugin still runs against the baked Python environment", %{tmp: tmp} do
    assert {:ok, m} = Manifest.load(Path.expand("../../plugins/mirror", __DIR__))
    File.mkdir_p!(Path.join(tmp, "work"))
    mesh = Path.join(tmp, "triangle.stl")

    File.write!(mesh, """
    solid triangle
    facet normal 0 0 1
      outer loop
        vertex 0 0 0
        vertex 1 0 0
        vertex 0 1 0
      endloop
    endfacet
    endsolid triangle
    """)

    request = %{
      "api_version" => 1,
      "inputs" => %{"object" => %{"id" => "triangle", "stl" => mesh, "hardware" => []}},
      "params" => %{"axis" => "x"},
      "out_dir" => Path.join(tmp, "work")
    }

    assert {:ok, %{"outputs" => [%{"file" => "triangle.stl"}]}, %{exit: 0}} =
             Runner.run(m, request, tmp)

    assert File.exists?(Path.join(tmp, "work/triangle.stl"))
  end

  test "Open in Bambu Studio is left out and fails before rendering", %{tmp: tmp} do
    project = browser_project(tmp)

    report = %{
      "file" => "export/print.3mf",
      "plates" => [],
      "filaments" => [],
      "issues" => [],
      "seams" => []
    }

    # Opening needs both a Mac browser and a server that can launch Bambu Studio.
    for {hosted, local} <- [{true, false}, {false, true}, {false, false}],
        client_mac <- [nil, false, true] do
      Application.put_env(:clay, :hosted, hosted)
      Application.put_env(:clay, :local, local)
      mac? = not hosted and not local

      header =
        render_component(&ClayWeb.Project.Header.header/1,
          project: project,
          objects: [],
          agent: :idle,
          model_url: "/model.stl"
        )

      sheet =
        render_component(&ClayWeb.ExportComponents.render/1,
          id: "print",
          project: project,
          job: nil,
          page: nil,
          names: %{},
          guide: false,
          refused: false,
          laying_out: false,
          myself: nil,
          client_mac: client_mac,
          report: report
        )

      assert slicer?(header, "#menu-slicer") == mac?
      assert slicer?(sheet, "#print-open") == (mac? and client_mac == true)
      assert slicer?(sheet, "#print-download")
    end

    for {hosted, local, message} <- [
          {true, false, @message},
          {false, true, "needs Clay running on a Mac"}
        ] do
      Application.put_env(:clay, :hosted, hosted)
      Application.put_env(:clay, :local, local)
      File.rm_rf!(Project.clay_dir(project))
      assert {:error, ^message} = Studio.open_in_slicer(project)
      assert {:error, ^message} = Export.open_path(Path.join(tmp, "print.3mf"))
      assert {:error, ^message} = Cli.capture(["reconstruct"])
      refute File.exists?(Project.clay_dir(project))
    end
  end

  test "the projects Settings menu leaves out the server's workspace path", %{
    conn: conn,
    tmp: tmp
  } do
    Application.put_env(:clay, :workspace, tmp)
    {:ok, view, html} = live(conn, "/")

    assert has_element?(view, "#signed-in-email")
    refute has_element?(view, "#settings-workspace")
    refute html =~ tmp
  end

  defp slicer?(html, selector),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> Enum.any?()

  test "dev routes return the hosted error through the endpoint", %{conn: conn} do
    for path <-
          ~w(/design /%64esign /design/extra /dev/dashboard /dev/sketch /%64ev/mailbox /dev/mailbox /phoenix/live_reload/socket/websocket /phoenix/%6cive_reload/socket) do
      assert conn |> get(path) |> response(404) == @message
    end

    assert conn |> get("/") |> html_response(200)
  end

  test "hosted live navigation cannot mount the design catalog", %{conn: conn, tmp: tmp} do
    Application.put_env(:clay, :workspace, tmp)
    {:ok, view, _html} = live(conn, "/")

    assert {:error, {:redirect, %{to: destination}}} = live_redirect(view, to: "/design")
    assert URI.parse(destination).path == "/design"
    assert conn |> get("/design") |> response(404) == @message

    socket = %Phoenix.LiveView.Socket{
      endpoint: ClayWeb.Endpoint,
      assigns: %{__changed__: %{}, flash: %{}}
    }

    assert {:halt, socket} = ClayWeb.Plugs.HostedRoutes.on_mount(:default, %{}, %{}, socket)
    assert {:redirect, %{to: "/"}} = socket.redirected
    assert socket.assigns.flash["error"] == @message
  end

  test "MCP preserves the hosted reconstruction error", %{tmp: tmp} do
    project = browser_project(tmp)
    File.write!(Path.join(project.dir, "scan.usdz"), "fixture")

    assert %{isError: true, content: [%{text: @message}]} =
             Clay.MCP.Tools.call(
               "build_reference",
               %{"paths" => ["scan.usdz"]},
               project.id,
               Clay.Projects.local_scope()
             )
  end

  test "hosted media uploads record staging metadata without reconstructing", %{
    conn: conn,
    tmp: tmp
  } do
    Application.put_env(:clay, :role, :control)
    project = browser_project(tmp)
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    view |> element("#tab-objects") |> render_click()
    view |> element("#tab-media") |> render_click()
    upload = file_input(view, "#media-upload", :media, [scan_upload()])
    assert render_upload(upload, "scan.usdz")
    view |> form("#media-upload", %{"build" => "true"}) |> render_submit()
    assert has_element?(view, "#flash-info", "Waiting for file processing")
    assert Enum.any?(Clay.Chat.history(project), &Map.has_key?(&1, "staged_upload"))
    assert File.ls!(Project.media_dir(project)) == []
  end

  test "hosted composer attachments record staging metadata without parsing", %{
    conn: conn,
    tmp: tmp
  } do
    Application.put_env(:clay, :role, :control)
    project = browser_project(tmp)
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    upload = file_input(view, "#composer-form", :attach, [scan_upload()])
    assert render_upload(upload, "scan.usdz")
    view |> form("#composer-form", %{"text" => ""}) |> render_submit()
    assert has_element?(view, "#flash-info", "Waiting for file processing")
    assert Enum.any?(Clay.Chat.history(project), &Map.has_key?(&1, "staged_upload"))
    assert File.ls!(Project.media_dir(project)) == []
  end

  defp browser_project(tmp) do
    Application.put_env(:clay, :workspace, tmp)
    tenant_id = Clay.Accounts.local_owner!().tenant_id
    now = DateTime.add(DateTime.utc_now(), -10, :second)

    {:ok, _} =
      Clay.Usage.configure_account(tenant_id, :credits, now, DateTime.shift(now, month: 1))

    {:ok, _} = Clay.Usage.top_up(tenant_id, :starter, "hosted-browser-fixture")
    scope = Clay.Accounts.Scope.for_user(Clay.Accounts.local_owner!())
    {:ok, project} = Clay.Projects.create(scope, "Browser", workspace: tmp)
    File.mkdir_p!(Path.join(project.dir, ".clay/out"))
    File.write!(Path.join(project.dir, "browser.scad"), "cube(10);")

    File.write!(
      Path.join(project.dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1, objects: []})
    )

    project
  end

  defp scan_upload do
    %{name: "scan.usdz", content: "fixture", type: "model/vnd.usdz+zip", last_modified: 0}
  end

  test "Codex disables web search and sub-agents for new and resumed turns", %{project: project} do
    for session <- [nil, "previous-thread"] do
      {_exe, args, _env} =
        Clay.Agent.Codex.build(project, "hello", session, [],
          gateway_url: "https://gateway.clay.internal:444/v1",
          capability: "hosted-test-capability"
        )

      assert ~s(web_search="disabled") in args
      assert "features.multi_agent=false" in args
      assert "features.multi_agent_v2=false" in args
      assert "agents.enabled=false" in args
      instructions = Enum.find(args, &String.starts_with?(&1, "developer_instructions="))
      assert instructions =~ @message
    end
  end

  test "hosted Clay Seen writes and reads nothing", %{project: project} do
    File.rm(Clay.Agent.Seen.path(project))
    assert Clay.Agent.Seen.note(project) == nil
    assert Clay.Agent.Seen.commit(project, %{text: nil, snapshot: %{}}) == :ok
    assert Clay.Agent.Seen.saw_scene(project) == :ok
    assert Clay.Agent.Seen.port_closed(project) == :ok
    refute File.exists?(Clay.Agent.Seen.path(project))
  end

  test "local mode retains capture, plugin discovery, GUI policy, and Codex settings", %{
    project: project,
    tmp: tmp
  } do
    Application.put_env(:clay, :hosted, false)
    File.mkdir_p!(Path.join(tmp, "vendor/Hunyuan3D-2"))
    Application.put_env(:clay, :local3d_project, tmp)
    assert Hosted.local_only() == :ok
    assert Local3D.available?()
    assert Plugins.reload().plugins["grow"]
    assert Plugins.get("grow")
    refute "--no-sync" in Runner.command(Plugins.get("grow"))
    {:ok, {_exe, args, _env}} = Clay.Agent.Codex.command(project, "hello", nil, [])
    refute ~s(web_search="disabled") in args
    refute "features.multi_agent=false" in args
    refute Enum.any?(args, &String.contains?(&1, @message))
  end

  # Hosted images bake py/.venv; a fresh checkout has none until something syncs it.
  defp bake_python_environment(_context) do
    uv = System.find_executable("uv") || Path.expand("~/.local/bin/uv")
    assert File.exists?(uv), "uv is required to bake py/.venv for these tests"
    project = Application.fetch_env!(:clay, :py_project)
    args = ["sync", "--frozen", "--quiet", "--project", project]
    assert {_, 0} = System.cmd(uv, args, stderr_to_stdout: true)
    :ok
  end
end
