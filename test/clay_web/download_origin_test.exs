defmodule ClayWeb.DownloadOriginTest do
  # shared: application config download_origin, hosted, project_storage, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :storage
  @moduletag :integration

  require Phoenix.LiveViewTest

  import Clay.StorageFixtures
  import Clay.RunnerFixtures
  alias Clay.{Accounts, Downloads, Projects, Storage}

  @moduletag :tmp_dir
  @moduletag :minio
  @svg ~s|<svg xmlns="http://www.w3.org/2000/svg"><script>window.scriptExecuted=true;alert('executed')</script></svg>|

  setup %{tmp_dir: tmp, conn: conn} do
    previous =
      Map.new(
        [:workspace, :hosted, :download_origin, :project_storage],
        &{&1, Application.fetch_env(:clay, &1)}
      )

    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)
    Application.put_env(:clay, :workspace, tmp)
    user = Clay.AccountsFixtures.user_fixture()
    actor = Clay.Accounts.Scope.for_user(user)
    {:ok, project} = Projects.create(actor, "Downloads")
    session = session_fixture(%{tenant_id: actor.tenant_id, project_id: project.id})
    key = "staging/#{session.id}/#{project.id}/#{Ecto.UUID.generate()}/#{Ecto.UUID.generate()}"
    assert :ok = Storage.S3.put(config, key, @svg)
    Application.put_env(:clay, :project_storage, {Storage.S3, config})
    Application.put_env(:clay, :hosted, true)
    Application.put_env(:clay, :download_origin, "https://download.clay.test")

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      delete_bucket(config)
    end)

    %{conn: log_in_user(conn, user), project: project, key: key, actor: actor, config: config}
  end

  for replacement <- [:file, :ancestor, :regular], mode <- [:download, :fetch] do
    test "#{mode} preparation denies a #{replacement} replacement after validation", context do
      %{conn: conn, project: project, tmp_dir: tmp, config: config} = context
      replacement = unquote(replacement)
      mode = unquote(mode)
      directory = Path.join(project.dir, "race")
      File.mkdir_p!(directory)
      path = Path.join(directory, "model.stl")
      File.write!(path, "PUBLIC-DATA")
      outside = Path.join(tmp, "outside")
      File.mkdir_p!(outside)
      canary = Path.join(outside, "model.stl")
      File.write!(canary, "SECRET-DATA")

      supervisor = start_supervised!({Task.Supervisor, name: nil})
      trace = :trace.session_create(:download_swap, self(), [])
      :trace.function(trace, {Clay.Downloads.Preparation, :run, 5}, true, [])
      :ok = :sys.suspend(Clay.Downloads.Preparation)

      try do
        request =
          Task.Supervisor.async_nolink(supervisor, fn ->
            receive do
              :go ->
                get(conn, preparation_url(mode, project, "race/model.stl"))
            end
          end)

        :trace.process(trace, request.pid, true, [:call])
        send(request.pid, :go)
        pid = request.pid

        assert_receive {:trace, ^pid, :call, {Clay.Downloads.Preparation, :run, _}},
                       to_timeout(second: 5)

        swap(replacement, path, directory, canary, outside)

        :ok = :sys.resume(Clay.Downloads.Preparation)
        assert Task.await(request, to_timeout(second: 5)).status == 404
        key = "downloads/#{project.id}/#{Storage.sha256("SECRET-DATA")}"
        assert {:error, :not_found} = Storage.S3.head(config, key)
        assert File.read!(canary) == "SECRET-DATA"
      after
        :sys.resume(Clay.Downloads.Preparation)
        :trace.session_destroy(trace)
      end
    end
  end

  defp preparation_url(:fetch, project, path), do: Downloads.fetch_url(project, path, 1)
  defp preparation_url(:download, project, path), do: Downloads.file_url(project, path)

  test "a scene's concurrent assets all reach the isolated host without retrying", %{
    conn: conn,
    project: project
  } do
    assets =
      for n <- 1..12 do
        path = Path.join(project.dir, ".clay/out/objects/object-#{n}.stl")
        File.mkdir_p!(Path.dirname(path))
        data = "solid #{n}\nendsolid #{n}\n"
        File.write!(path, data)
        {Clay.Project.url(project, path), data}
      end

    requests = start_supervised!({Task.Supervisor, name: nil})
    trace = :trace.session_create(:parallel_viewer_assets, self(), [])
    :trace.function(trace, {Clay.Downloads.Preparation, :run, 5}, true, [])
    :ok = :sys.suspend(Clay.Downloads.Preparation)

    try do
      tasks =
        for {url, data} <- assets do
          request =
            Task.Supervisor.async_nolink(requests, fn ->
              receive do
                :go -> get(conn, url)
              end
            end)

          :trace.process(trace, request.pid, true, [:call])
          send(request.pid, :go)
          {request, data}
        end

      for {request, _data} <- tasks do
        pid = request.pid

        assert_receive {:trace, ^pid, :call, {Clay.Downloads.Preparation, :run, _}},
                       to_timeout(second: 5)
      end

      :ok = :sys.resume(Clay.Downloads.Preparation)

      for {request, data} <- tasks do
        result = Task.await(request, to_timeout(second: 10))
        assert result.status == 302
        fetched = get(build_conn(), redirected_to(result))
        assert fetched.status == 200
        assert fetched.resp_body == data
      end
    after
      :sys.resume(Clay.Downloads.Preparation)
      :trace.session_destroy(trace)
    end
  end

  test "rendered chat downloads and viewer model URLs use authorized isolated routes", %{
    conn: conn,
    project: project
  } do
    File.mkdir_p!(Path.join(project.dir, "export"))
    File.write!(Path.join(project.dir, "export/print.3mf"), "PRINT-FILE")
    model = Clay.Project.model_stl(project)
    File.mkdir_p!(Path.dirname(model))
    File.write!(model, "solid model\nendsolid model\n")

    html =
      Phoenix.LiveViewTest.render_component(&ClayWeb.Chat.Cards.files_card/1,
        project: project,
        entry: %{
          "title" => "Print files",
          "files" => [%{"label" => "Print", "path" => "export/print.3mf"}]
        }
      )

    link = html |> LazyHTML.from_fragment() |> LazyHTML.query("a[download]")
    url = LazyHTML.attribute(link, "href") |> List.first()
    assert URI.parse(url).path == "/downloads/#{project.id}/export/print.3mf"
    destination = conn |> get(url) |> redirected_to()
    signed = build_conn() |> get(destination) |> redirected_to()
    assert Req.get!(signed, decode_body: false).body == "PRINT-FILE"

    page = get(conn, "/p/#{project.id}")
    viewer = page.resp_body |> LazyHTML.from_fragment() |> LazyHTML.query("#viewer")
    model_url = LazyHTML.attribute(viewer, "data-model-url") |> List.first()
    assert URI.parse(model_url).path == "/project-assets/#{project.id}/.clay/out/model.stl"
    handoff = conn |> get(model_url) |> redirected_to()
    result = build_conn() |> put_req_header("origin", ClayWeb.Endpoint.url()) |> get(handoff)
    assert result.status == 200
    assert result.resp_body == File.read!(model)
    assert get_resp_header(result, "access-control-allow-origin") == [ClayWeb.Endpoint.url()]
    assert get_resp_header(result, "access-control-allow-credentials") == []
    assert get_resp_header(result, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(result, "content-disposition") != []

    assert get(build_conn(), model_url).status == 404
    stranger = log_in_user(build_conn(), Clay.AccountsFixtures.user_fixture())
    assert get(stranger, model_url).status == 404
    assert get(build_conn(), handoff |> String.replace("/fetch/", "/download/")).status == 404
    assert get(build_conn(), destination |> String.replace("/download/", "/fetch/")).status == 404

    assert build_conn()
           |> put_req_header("origin", "https://evil.test")
           |> get(handoff)
           |> Map.fetch!(:status) == 404

    assert get(build_conn(), URI.parse(handoff).path).status == 404

    preflight =
      build_conn()
      |> put_req_header("origin", ClayWeb.Endpoint.url())
      |> put_req_header("access-control-request-method", "GET")
      |> options(handoff)

    assert preflight.status == 204
    Accounts.delete_user_session_token(get_session(conn, :user_token))
    assert get(build_conn(), handoff).status == 404
  end

  defp swap(:file, path, _directory, canary, _outside) do
    File.rm!(path)
    File.ln_s!(canary, path)
  end

  defp swap(:ancestor, _path, directory, _canary, outside) do
    File.rename!(directory, directory <> "-old")
    File.ln_s!(outside, directory)
  end

  defp swap(:regular, path, _directory, canary, _outside) do
    File.rename!(path, path <> "-old")
    File.cp!(canary, path)
  end

  @tag skip: System.get_env("CLAY_DOWNLOAD_BROWSER") != "true"
  test "Chromium can fetch exact viewer bytes across the isolated host", %{
    conn: conn,
    project: project
  } do
    model = Clay.Project.model_stl(project)
    File.mkdir_p!(Path.dirname(model))
    data = "solid browser\nendsolid browser\n"
    File.write!(model, data)

    page_server =
      start_supervised!(
        {Bandit,
         plug: {Clay.DownloadBrowserPage, get_session(conn, :user_token)},
         ip: {127, 0, 0, 1},
         port: 0},
        id: :fetch_page
      )

    {:ok, {_ip, page_port}} = ThousandIsland.listener_info(page_server)
    endpoint_config = Application.fetch_env!(:clay, ClayWeb.Endpoint)

    config =
      Keyword.put(endpoint_config, :url, host: "localhost", port: page_port, scheme: "http")

    :ok = ClayWeb.Endpoint.config_change([{ClayWeb.Endpoint, config}], [])
    on_exit(fn -> ClayWeb.Endpoint.config_change([{ClayWeb.Endpoint, endpoint_config}], []) end)

    server =
      start_supervised!({Bandit, plug: ClayWeb.DownloadEndpoint, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    Application.put_env(:clay, :download_origin, "http://127.0.0.1:#{port}")
    url = Clay.Project.url(project, model)
    image = Path.join(project.dir, "proof.png")
    File.cp!("priv/static/images/library/utility_knife.png", image)
    image_url = Clay.Project.url(project, image)
    page_url = ClayWeb.Endpoint.url() <> "/browser-fetch-proof"
    session = "-s=download-fetch"
    evidence = "/tmp/evidence/download-origin"
    File.mkdir_p!(evidence)
    {_, 0} = System.cmd("playwright-cli", ["list"])

    try do
      {_, 0} = System.cmd("playwright-cli", [session, "open", "about:blank"])

      code = """
      async page => {
        const errors = [];
        page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
        await page.goto(#{Jason.encode!(page_url)});
        try {
          const result = await page.evaluate(async ({url, imageUrl}) => {
            const image = new Image();
            image.src = imageUrl;
            const [response] = await Promise.all([fetch(url), image.decode()]);
            document.body.append(image);
            const body = await response.text();
            document.getElementById('viewer').textContent = body;
            return {status: response.status, body, type: response.type, image: image.naturalWidth > 0, host: new URL(response.url).hostname};
          }, #{Jason.encode!(%{url: url, imageUrl: image_url})});
          await page.screenshot({path: #{Jason.encode!(Path.join(evidence, "viewer-assets-fetched.png"))}});
          return {...result, errors};
        } catch (error) {
          return {error: error.message, errors};
        }
      }
      """

      {output, status} =
        System.cmd("playwright-cli", [session, "run-code", code], stderr_to_stdout: true)

      assert status == 0, output
      [_, result] = Regex.run(~r/### Result\n([^\n]+)/, output) || flunk(output)

      assert Jason.decode!(result) == %{
               "status" => 200,
               "body" => data,
               "type" => "cors",
               "image" => true,
               "host" => "127.0.0.1",
               "errors" => []
             }
    after
      System.cmd("playwright-cli", [session, "close"])
    end
  end

  test "authorized SVG redirects through the download host to a signed attachment", %{
    conn: conn,
    project: project,
    key: key
  } do
    result = get(conn, "/files/#{project.id}/#{key}?download=script.svg")
    url = redirected_to(result)
    assert URI.parse(url).host == "download.clay.test"
    refute result.resp_body =~ "scriptExecuted"
    assert get_resp_header(result, "cache-control") == ["private, no-store"]

    download = get(build_conn(), url)
    assert download.status == 302
    assert download.resp_body == ""
    assert get_resp_header(download, "x-content-type-options") == ["nosniff"]

    assert get_resp_header(download, "content-security-policy") == [
             "sandbox; default-src 'none'; frame-ancestors 'none'"
           ]

    assert get_resp_header(download, "set-cookie") == []
    assert get_resp_header(download, "referrer-policy") == ["no-referrer"]
    assert get_resp_header(download, "cache-control") == ["private, no-store"]
    s3_url = redirected_to(download)
    assert URI.parse(s3_url).host != conn.host
    response = Req.get!(s3_url, decode_body: false)
    assert response.status == 200
    assert response.body == @svg

    assert Req.Response.get_header(response, "content-disposition") == [
             "attachment; filename*=UTF-8''script.svg"
           ]

    assert Req.Response.get_header(response, "content-type") == ["application/octet-stream"]

    uri = URI.parse(s3_url)

    query =
      URI.decode_query(uri.query)
      |> Map.put("response-content-disposition", "inline")
      |> URI.encode_query()

    assert Req.get!(URI.to_string(%{uri | query: query}), retry: false).status == 403
  end

  test "guests, other tenants, foreign objects and scratch files receive 404", %{
    conn: conn,
    project: project,
    key: key
  } do
    route = "/files/#{project.id}/#{key}"
    assert response(get(build_conn(), route), 404) == "not found"
    stranger = log_in_user(build_conn(), Clay.AccountsFixtures.user_fixture())
    assert response(get(stranger, route), 404) == "not found"
    foreign = String.replace(key, project.id, Ecto.UUID.generate())
    assert response(get(conn, "/files/#{project.id}/#{foreign}"), 404) == "not found"
    assert response(get(conn, "/files/#{project.id}/#{project.main}"), 404) == "not found"
    assert response(get(conn, "/plugin-files/texture/preview.svg"), 404) == "not found"
  end

  test "handoffs reject expiry, tampering and revoked sessions; the host serves no app routes", %{
    conn: conn,
    project: project,
    key: key
  } do
    url = conn |> get("/files/#{project.id}/#{key}") |> redirected_to()
    token = get_session(conn, :user_token)

    expired =
      Phoenix.Token.encrypt(
        ClayWeb.Endpoint,
        "download-handoff-v1",
        {token, project.id, key, "script.svg"},
        signed_at: System.system_time(:second) - 120
      )

    for path <- [
          "/",
          "/users/log-in",
          "/assets/app.js",
          "/files/#{project.id}/#{key}",
          "/download/#{expired}",
          URI.parse(url).path <> "x"
        ] do
      result = get(build_conn(), "https://download.clay.test" <> path)
      assert response(result, 404) == "not found"
      assert get_resp_header(result, "set-cookie") == []
    end

    assert response(get(build_conn(), "http://www.example.com" <> URI.parse(url).path), 404)
    Accounts.delete_user_session_token(token)
    assert response(get(build_conn(), url), 404) == "not found"
  end

  test "missing origin or object fails closed", %{conn: conn, project: project, key: key} do
    missing = Path.dirname(key) <> "/" <> Ecto.UUID.generate()
    assert response(get(conn, "/files/#{project.id}/#{missing}"), 404) == "not found"
    Application.delete_env(:clay, :download_origin)
    assert response(get(conn, "/files/#{project.id}/#{key}"), 404) == "not found"
  end

  test "project ownership changes invalidate an issued handoff", %{
    conn: conn,
    project: project,
    key: key
  } do
    url = conn |> get("/files/#{project.id}/#{key}") |> redirected_to()
    other = Clay.AccountsFixtures.user_fixture()

    Clay.Repo.get!(Clay.Projects.Record, project.id)
    |> Ecto.Changeset.change(tenant_id: other.tenant_id)
    |> Clay.Repo.update!()

    assert response(get(build_conn(), url), 404) == "not found"
  end

  test "hosted downloads require no local project directory", %{
    conn: conn,
    project: project,
    key: key
  } do
    File.rm_rf!(project.dir)
    url = conn |> get("/files/#{project.id}/#{key}") |> redirected_to()
    download = get(build_conn(), url)
    response = download |> redirected_to() |> Req.get!(decode_body: false)
    assert response.status == 200
    assert response.body == @svg
  end

  test "rendered single-part STL menu prepares its actual project-relative file", %{
    conn: conn,
    project: project
  } do
    relative = ".clay/out/parts/single.stl"
    path = Path.join(project.dir, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "single-part STL")
    part_url = Clay.Project.url(project, path)

    header =
      Phoenix.LiveViewTest.render_component(&ClayWeb.Project.Header.header/1,
        project: project,
        objects: [],
        agent: :idle,
        model_url: "/model.stl",
        part_files: [%{"role" => "part", "url" => part_url}]
      )

    links =
      header
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#project-menu a[href^='/downloads/']")
      |> LazyHTML.attribute("href")

    link =
      Enum.find(
        links,
        &(URI.decode_query(URI.parse(&1).query)["download"] == "#{project.slug}.stl")
      )

    assert URI.parse(link).path == "/downloads/#{project.id}/#{relative}"
    download = conn |> get(link) |> redirected_to() |> then(&get(build_conn(), &1))
    response = download |> redirected_to() |> Req.get!(decode_body: false)
    assert response.status == 200
    assert response.body == "single-part STL"
  end

  test "download preparation at the aggregate storage cap returns 404 without writing", %{
    conn: conn,
    project: project
  } do
    now = DateTime.utc_now()

    assert {:ok, _} =
             Clay.Usage.configure_account(
               project.tenant_id,
               :free,
               now,
               DateTime.shift(now, month: 1)
             )

    assert {:ok, _} =
             Clay.Usage.put_resource(project.tenant_id, :current_bytes, "current", 600_000_000)

    assert {:ok, _} =
             Clay.Usage.put_resource(project.tenant_id, :retained_bytes, "retained", 400_000_000)

    data = File.read!(Path.join(project.dir, project.main))
    key = "downloads/#{project.id}/#{Storage.sha256(data)}"
    assert response(get(conn, Clay.Downloads.file_url(project, project.main)), 404) == "not found"
    assert {:error, :not_found} = Storage.call(Storage.backend(), :head, [key])
  end

  test "rendered header, export and guide downloads publish authorized snapshots to S3", %{
    conn: conn,
    project: project,
    actor: actor
  } do
    guide_paths = ["export/assembly.pdf", "export/assembly.html", "export/guide/step_1.png"]

    paths =
      [".clay/out/model.stl", project.main, "export/print.3mf", "export/bom.md"] ++ guide_paths

    for path <- paths do
      absolute = Path.join(project.dir, path)
      File.mkdir_p!(Path.dirname(absolute))
      File.write!(absolute, "download fixture #{path}")
    end

    header =
      Phoenix.LiveViewTest.render_component(&ClayWeb.Project.Header.header/1,
        project: project,
        objects: [],
        agent: :idle,
        model_url: "/model.stl"
      )

    links =
      header
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#project-menu a[href^='/downloads/']")
      |> LazyHTML.attribute("href")

    assert length(links) == 2

    report = %{
      "file" => "export/print.3mf",
      "bom" => "export/bom.md",
      "plates" => [],
      "filaments" => [],
      "issues" => []
    }

    export =
      Phoenix.LiveViewTest.render_component(ClayWeb.ExportComponents,
        id: "export-downloads",
        project: project,
        current_scope: actor,
        jobs: [],
        report: report
      )

    export_links =
      export
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#print-download, #print-bom")
      |> LazyHTML.attribute("href")

    assert length(export_links) == 2

    guide_status = %{
      guide: %{"steps" => []},
      report: nil,
      state: :unchecked,
      parts: [],
      bom: [],
      tools: [],
      stale: false,
      files: %{
        pdf: Enum.at(guide_paths, 0),
        html: Enum.at(guide_paths, 1),
        pictures: [Enum.at(guide_paths, 2)]
      }
    }

    guide =
      Phoenix.LiveViewTest.render_component(&ClayWeb.GuideComponents.assemble_tab/1,
        project: project,
        status: guide_status
      )

    guide_links =
      guide
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#guide-pdf-download, #guide-html-download, #guide-picture-downloads a")
      |> LazyHTML.attribute("href")

    assert length(guide_links) == 3

    for link <- links ++ export_links ++ guide_links do
      uri = URI.parse(link)

      relative =
        uri.path |> String.replace_prefix("/downloads/#{project.id}/", "") |> URI.decode()

      data = File.read!(Path.join(project.dir, relative))
      app = get(conn, link)
      assert app.status == 302
      File.rm!(Path.join(project.dir, relative))
      download = app |> redirected_to() |> then(&get(build_conn(), &1))
      response = download |> redirected_to() |> Req.get!(decode_body: false)
      assert response.status == 200
      assert response.body == data

      assert :ok ==
               Storage.call(Storage.backend(), :delete, [
                 "downloads/#{project.id}/#{Storage.sha256(data)}"
               ])
    end
  end

  test "download preparation rejects other tenants, symlinks and missing files", %{
    conn: conn,
    project: project,
    tmp_dir: tmp
  } do
    outside = Path.join(tmp, "private.svg")
    File.write!(outside, @svg)
    File.ln_s!(outside, Path.join(project.dir, "linked.svg"))

    for path <- ["linked.svg", "missing.stl", ".clay"] do
      assert response(get(conn, "/downloads/#{project.id}/#{path}"), 404) == "not found"
    end

    url = Clay.Downloads.file_url(project, project.main)
    stranger = log_in_user(build_conn(), Clay.AccountsFixtures.user_fixture())
    assert response(get(stranger, url), 404) == "not found"
    assert response(get(build_conn(), url), 404) == "not found"
    assert File.read!(outside) == @svg
  end

  @tag skip: System.get_env("CLAY_DOWNLOAD_BROWSER") != "true"
  test "Chromium downloads the scripted SVG without executing it", %{
    conn: conn,
    project: project,
    key: key,
    tmp_dir: tmp
  } do
    server =
      start_supervised!({Bandit, plug: ClayWeb.DownloadEndpoint, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    Application.put_env(:clay, :download_origin, "http://localhost:#{port}")
    url = conn |> get("/files/#{project.id}/#{key}?download=script.svg") |> redirected_to()
    destination = Path.join(tmp, "script.svg")
    session = "-s=download-dl"
    evidence = "/tmp/evidence/download-origin"
    File.mkdir_p!(evidence)
    {_, 0} = System.cmd("playwright-cli", ["list"])

    try do
      {_, 0} = System.cmd("playwright-cli", [session, "open", "about:blank"])

      code = """
      async page => {
        let dialogs = 0;
        page.on('dialog', async dialog => { dialogs++; await dialog.dismiss(); });
        await page.setContent('<a id="download">Download SVG</a>');
        await page.locator('#download').evaluate((el, url) => { el.href = url; }, #{Jason.encode!(url)});
        const pending = page.waitForEvent('download');
        await page.locator('#download').click();
        const download = await pending;
        await download.saveAs(#{Jason.encode!(destination)});
        const executed = await page.evaluate(() => window.scriptExecuted === true);
        await page.screenshot({path: #{Jason.encode!(Path.join(evidence, "svg-downloaded.png"))}});
        return {filename: download.suggestedFilename(), failure: await download.failure(), executed, dialogs};
      }
      """

      {output, status} =
        System.cmd("playwright-cli", [session, "run-code", code], stderr_to_stdout: true)

      assert status == 0, output
      [_, result] = Regex.run(~r/### Result\n([^\n]+)/, output)

      assert Jason.decode!(result) == %{
               "filename" => "script.svg",
               "failure" => nil,
               "executed" => false,
               "dialogs" => 0
             }

      assert File.read!(destination) == @svg
    after
      System.cmd("playwright-cli", [session, "close"])
    end
  end
end
