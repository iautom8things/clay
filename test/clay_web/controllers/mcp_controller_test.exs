defmodule ClayWeb.MCPControllerTest do
  # The transport config and workspace are global application settings.
  # shared: application config hosted, mcp_hosts, mcp_origins, mcp_token and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :mcp

  alias Clay.Agent.{Claude, Codex}
  alias Clay.Eval.MCP
  alias Clay.MCP.{Auth, Tools}
  alias Clay.{Projects, Scene}

  setup do
    keys = [:workspace, :mcp_token, :mcp_hosts, :mcp_origins, :hosted, :session_signing_key]
    previous = Map.new(keys, &{&1, Application.fetch_env(:clay, &1)})
    workspace = Path.expand("tmp/mcp-#{System.unique_integer([:positive])}")
    Application.put_env(:clay, :workspace, workspace)
    Application.put_env(:clay, :mcp_token, "local-mcp-test-token")
    Application.put_env(:clay, :hosted, false)
    Application.delete_env(:clay, :mcp_hosts)
    Application.delete_env(:clay, :mcp_origins)

    for slug <- ["bound", "other"] do
      File.mkdir_p!(Path.join(workspace, "#{slug}/.clay"))
      File.write!(Path.join(workspace, "#{slug}/holder.scad"), "cube(10);\n")
    end

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      Clay.History.settle()
      File.rm_rf!(workspace)
    end)

    %{project: Projects.get!("bound"), other: Projects.get!("other")}
  end

  test "tools/list rejects a hostile, malformed or duplicated Origin" do
    for origins <- [
          ["https://attacker.example"],
          ["null"],
          ["http://localhost:#{port()}.attacker.example"],
          ["http://localhost:#{port()}/path"],
          ["http://localhost:#{port()}", "https://attacker.example"]
        ] do
      conn = authorized_conn()
      conn = %{conn | req_headers: Enum.map(origins, &{"origin", &1}) ++ conn.req_headers}
      assert response(post(conn, mcp_url(), message("tools/list")), 403) == "Forbidden Origin"
    end
  end

  test "tools/list accepts native clients without Origin and allowed browser Origins" do
    for origin <- [nil, "http://localhost:#{port()}", "http://127.0.0.1:#{port()}"] do
      conn = authorized_conn()
      conn = if origin, do: put_req_header(conn, "origin", origin), else: conn

      assert %{"result" => %{"tools" => tools}} =
               json_response(post(conn, mcp_url(), message("tools/list")), 200)

      assert length(tools) == 56
      assert Enum.any?(tools, &(&1["name"] == "post_note"))
      assert Enum.any?(tools, &(&1["name"] == "draw_sheet"))
    end

    assert %{"result" => %{"tools" => [_ | _]}} =
             json_response(post(authorized_conn(), mcp_url("[::1]"), message("tools/list")), 200)
  end

  test "rejects hostile Hosts and ignores forwarded headers as authorization" do
    conn = authorized_conn() |> put_req_header("x-forwarded-host", "localhost:#{port()}")

    assert response(post(conn, mcp_url("attacker.example"), message("tools/list")), 403) ==
             "Forbidden Host"

    for host <- ["attacker.example", "localhost:#{port()}.attacker.example", "localhost:1"] do
      conn = authorized_conn()
      conn = %{conn | req_headers: [{"host", host} | conn.req_headers]}
      assert response(post(conn, mcp_url(), message("tools/list")), 403) == "Forbidden Host"
    end
  end

  test "rejects duplicate Host and Authorization headers" do
    for header <- ["host", "authorization"] do
      conn = authorized_conn()
      conn = %{conn | req_headers: [{"host", "localhost:#{port()}"} | conn.req_headers]}
      conn = %{conn | req_headers: [{header, "attacker"} | conn.req_headers]}
      status = if header == "host", do: 403, else: 401
      assert post(conn, mcp_url(), message("tools/list")).status == status
    end
  end

  test "all MCP methods require a valid bearer token" do
    for authorization <- [nil, "Bearer wrong", "Bearer ", "Basic local-mcp-test-token"] do
      conn = build_conn()

      conn =
        if authorization, do: put_req_header(conn, "authorization", authorization), else: conn

      reply = post(conn, mcp_url(), message("initialize"))
      assert response(reply, 401) == "Bearer token required"
      assert get_resp_header(reply, "www-authenticate") == ["Bearer"]
      assert get(conn, mcp_url()).status == 401
      assert delete(conn, mcp_url()).status == 401
    end

    assert get(authorized_conn(), mcp_url()).status == 405
    assert delete(authorized_conn(), mcp_url()).status == 405
  end

  test "MCP rejects malformed JSON before parsing an unauthenticated body" do
    for path <- ["/mcp", "/mcp/bound", "/mcp/bound/unknown", "/%6dcp/bound", "/m%63p/bound"] do
      conn = build_conn() |> put_req_header("content-type", "application/json")
      assert response(post(conn, mcp_url("localhost", path), "{"), 401) == "Bearer token required"
    end

    assert post(build_conn(), mcp_url("localhost", "/%6dcp/bound"), message("tools/list")).status ==
             401

    assert_error_sent 400, fn ->
      conn = authorized_conn() |> put_req_header("content-type", "application/json")
      post(conn, mcp_url(), "{")
    end
  end

  test "unauthenticated multipart bodies remain unread" do
    boundary = "mcp-security-test"

    body =
      "--#{boundary}\r\n" <>
        "Content-Disposition: form-data; name=\"file\"; filename=\"upload.txt\"\r\n" <>
        "Content-Type: text/plain\r\n\r\n" <>
        String.duplicate("X", 4096) <> "\r\n--#{boundary}--\r\n"

    conn =
      Plug.Test.conn(:post, mcp_url(), body)
      |> put_req_header("content-type", "multipart/form-data; boundary=#{boundary}")
      |> ClayWeb.Endpoint.call(ClayWeb.Endpoint.init([]))

    assert response(conn, 401) == "Bearer token required"
    assert %Plug.Conn.Unfetched{aspect: :body_params} = conn.body_params
  end

  test "MCP rejects incomplete network bodies as soon as headers arrive" do
    listener_port = start_listener()
    authorization = Auth.headers()["Authorization"]

    for {host, headers, status} <- [
          {"127.0.0.1:#{listener_port}", "", 401},
          {"attacker.example", "Authorization: #{authorization}\r\n", 403},
          {"127.0.0.1:#{listener_port}",
           "Authorization: #{authorization}\r\nOrigin: https://attacker.example\r\n", 403}
        ] do
      {:ok, socket} =
        :gen_tcp.connect(
          {127, 0, 0, 1},
          listener_port,
          [:binary, active: false],
          to_timeout(second: 2)
        )

      try do
        assert :ok =
                 :gen_tcp.send(
                   socket,
                   "POST /mcp/bound HTTP/1.1\r\nHost: #{host}\r\n" <>
                     headers <> "Content-Type: application/json\r\nContent-Length: 100000\r\n\r\n"
                 )

        assert {:ok, reply} = :gen_tcp.recv(socket, 0, to_timeout(second: 2))
        assert String.starts_with?(reply, "HTTP/1.1 #{status} ")
      after
        :gen_tcp.close(socket)
      end
    end
  end

  test "the early guard leaves non-MCP routes accessible without bearer credentials" do
    assert html_response(get(build_conn(), "/users/log-in"), 200)
  end

  test "an unset or empty server token never permits access" do
    for token <- [nil, ""] do
      Application.put_env(:clay, :mcp_token, token)
      assert post(build_conn(), mcp_url(), message("tools/list")).status == 401
      assert_raise RuntimeError, ~r/CLAY_MCP_TOKEN/, &Auth.token!/0
    end
  end

  test "explicit proxy Host and Origin allowlists accept only configured values" do
    Application.put_env(:clay, :mcp_hosts, ["clay.example"])
    Application.put_env(:clay, :mcp_origins, ["https://clay.example"])
    conn = authorized_conn() |> put_req_header("origin", "https://clay.example")

    assert %{"result" => %{"tools" => [_ | _]}} =
             json_response(
               post(conn, "https://clay.example/mcp/bound", message("tools/list")),
               200
             )

    conn = authorized_conn() |> put_req_header("origin", "https://other.example")
    assert post(conn, "https://clay.example/mcp/bound", message("tools/list")).status == 403
    assert post(authorized_conn(), mcp_url(), message("tools/list")).status == 403
  end

  test "Host authorities normalize standard ports and hostname case" do
    for {scheme, standard_port} <- [{"http", 80}, {"https", 443}],
        configured <- ["localhost", "localhost:#{standard_port}"],
        received <- ["localhost", "LOCALHOST:#{standard_port}"] do
      Application.put_env(:clay, :mcp_hosts, [configured])
      conn = authorized_conn()
      conn = %{conn | req_headers: [{"host", received} | conn.req_headers]}

      assert %{"result" => %{"tools" => [_ | _]}} =
               json_response(
                 post(
                   conn,
                   "#{scheme}://localhost:#{standard_port}/mcp/bound",
                   message("tools/list")
                 ),
                 200
               )

      assert post(authorized_conn(), "#{scheme}://localhost:444/mcp/bound", message("tools/list")).status ==
               403

      assert post(
               authorized_conn(),
               "#{scheme}://attacker.example/mcp/bound",
               message("tools/list")
             ).status == 403
    end
  end

  test "forged project arguments fail before any mutation", %{project: project, other: other} do
    args = %{
      "project" => "other",
      "id" => "injected",
      "source" => %{"type" => "primitive", "shape" => "box", "size" => [1, 1, 1]},
      "render" => false
    }

    assert %{isError: true} = Tools.call("add_object", args, project.slug)

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             rpc("tools/call", %{name: "add_object", arguments: args})

    assert text =~ "must match the bound project"
    refute Scene.get(Scene.load(project), "injected")
    refute Scene.get(Scene.load(other), "injected")

    for name <- ["library", "templates", "list_projects", "plugin_describe"] do
      assert %{isError: true} = Tools.call(name, %{"project" => "other"}, project.slug)
    end

    assert %{isError: true} = Tools.call("scene", %{"project" => nil}, project.slug)
    assert %{isError: true} = Tools.call("scene", %{"project" => 123}, project.slug)
  end

  test "project selection remains available locally and cannot override the URL" do
    for args <- [%{}, %{"project" => "bound"}] do
      assert %{"result" => %{"isError" => false}} =
               rpc("tools/call", %{name: "scene", arguments: args})
    end

    assert %{"result" => %{"isError" => false}} =
             rpc("tools/call", %{name: "scene", arguments: %{project: "other"}}, "/mcp")

    body = message("tools/call", %{name: "scene", arguments: %{project: "other"}})
    body = Map.put(body, :slug, "other")

    assert %{"result" => %{"isError" => true}} =
             json_response(post(authorized_conn(), mcp_url() <> "?slug=other", body), 200)
  end

  @tag spec: "clay.drafting_notes.local_turn_only"
  test "post_note over HTTP accepts a project token, allows global token in owner mode, and refuses global token when hosted",
       %{
         project: project
       } do
    note = %{"kind" => "decision", "text" => "Opens flat"}
    body = message("tools/call", %{name: "post_note", arguments: note})
    conn = build_conn() |> put_req_header("authorization", "Bearer " <> Auth.token!(project))

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => "Posted."}]}} =
             json_response(post(conn, mcp_url("localhost", "/mcp/#{project.id}"), body), 200)

    assert %{"result" => %{"isError" => false, "content" => [%{"text" => "Posted."}]}} =
             json_response(
               post(authorized_conn(), mcp_url("localhost", "/mcp/#{project.id}"), body),
               200
             )

    Application.put_env(:clay, :hosted, true)

    assert post(authorized_conn(), mcp_url("localhost", "/mcp/#{project.id}"), body).status ==
             401

    Application.put_env(:clay, :hosted, false)

    assert [
             %{"kind" => "pad_item", "note" => "decision", "text" => "Opens flat"},
             %{"kind" => "pad_item", "note" => "decision", "text" => "Opens flat"}
           ] = Clay.Chat.history(project)
  end

  @tag :openscad
  @tag spec: "clay.drafting_areas.copy_into_main_is_a_normal_edit"
  test "a project token opens, builds, checks and copies a draft over HTTP", %{project: project} do
    token = Auth.token!(project)

    call = fn name, args ->
      conn = build_conn() |> put_req_header("authorization", "Bearer " <> token)

      response =
        json_response(
          post(
            conn,
            mcp_url("localhost", "/mcp/#{project.id}"),
            message("tools/call", %{name: name, arguments: args})
          ),
          200
        )

      result = response["result"]
      assert result["isError"] == false, inspect(result)
      result
    end

    before = Clay.History.fingerprint(project)
    call.("open_draft", %{"name" => "HTTP hook"})
    [%{"id" => id}] = Clay.Workpad.Drafts.list(project)
    call.("new_part", %{"draft" => id, "id" => "clip", "template" => "hook", "render" => false})
    call.("check_fit", %{"draft" => id})
    assert Clay.History.fingerprint(project) == before
    result = call.("copy_objects", %{"from" => id, "to" => "main", "objects" => ["clip"]})
    assert Enum.any?(result["content"], &(&1["type"] == "image"))
    assert Scene.get(Scene.load(project), "clip")
    assert File.regular?(Path.join(project.dir, "clip.scad"))

    assert Enum.any?(
             Clay.Chat.history(project),
             &(&1["kind"] == "pad_item" and is_nil(&1["area_id"]))
           )
  end

  @tag spec: "clay.drafting_notes.local_turn_only"
  test "hosted schemas omit project, require capabilities, and reject unbound calls", %{
    project: project
  } do
    for tool <- Tools.definitions(),
        do: assert(Map.has_key?(tool.inputSchema.properties, :project))

    token = hosted_token(project)
    Application.put_env(:clay, :hosted, true)

    assert response(post(authorized_conn(), mcp_url(), message("tools/list")), 401) ==
             "Bearer token required"

    conn = authorized_conn() |> put_req_header("authorization", "Bearer " <> token)

    assert %{"result" => %{"tools" => tools}} =
             json_response(post(conn, mcp_url(), message("tools/list")), 200)

    assert length(tools) == 48
    refute Enum.any?(tools, &(&1["name"] == "post_note"))
    refute Enum.any?(tools, &(&1["name"] == "draw_sheet"))
    for tool <- tools, do: refute(Map.has_key?(tool["inputSchema"]["properties"], "project"))
    body = message("tools/call", %{name: "scene", arguments: %{}})

    assert %{"result" => %{"isError" => true}} =
             json_response(post(conn, mcp_url("localhost", "/mcp"), body), 200)

    assert %{"result" => %{"isError" => false}} =
             json_response(post(conn, mcp_url("localhost", "/mcp/#{project.id}"), body), 200)

    note = %{"kind" => "decision", "text" => "Opens flat"}

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => refusal}]}} =
             conn
             |> post(
               mcp_url("localhost", "/mcp/#{project.id}"),
               message("tools/call", %{name: "post_note", arguments: note})
             )
             |> json_response(200)

    assert refusal == Clay.Hosted.message()
    assert Clay.Chat.history(project) == []
  end

  test "authenticated initialization, notifications and batches retain MCP behavior" do
    assert %{"result" => %{"protocolVersion" => "2025-06-18", "capabilities" => %{"tools" => _}}} =
             rpc("initialize", %{protocolVersion: "2025-06-18"})

    conn =
      post(authorized_conn(), mcp_url(), %{jsonrpc: "2.0", method: "notifications/initialized"})

    assert response(conn, 202) == ""

    batch =
      Jason.encode!([message("ping"), %{jsonrpc: "2.0", method: "notifications/initialized"}])

    conn = authorized_conn() |> put_req_header("content-type", "application/json")
    assert [%{"result" => %{}}] = json_response(post(conn, mcp_url(), batch), 200)
  end

  test "Claude, Codex and eval credentials work over the local HTTP transport", %{
    project: project
  } do
    start_listener()

    for session <- [nil, "existing-session"] do
      {:ok, {_, claude_args, claude_env}} =
        Claude.command(project, "Inspect the scene", session, [])

      config =
        claude_args |> Enum.drop_while(&(&1 != "--mcp-config")) |> Enum.at(1) |> Jason.decode!()

      claude = config["mcpServers"]["clay"]
      assert claude["headers"] == %{"Authorization" => "Bearer ${CLAY_MCP_TOKEN}"}
      claude_token = Map.new(claude_env)["CLAY_MCP_TOKEN"]
      refute Enum.any?(claude_args, &String.contains?(&1, claude_token))
      claude_headers = %{"Authorization" => "Bearer " <> claude_token}

      {:ok, {_, codex_args, codex_env}} = Codex.command(project, "Inspect the scene", session, [])
      assert ~s(mcp_servers.clay.bearer_token_env_var="CLAY_MCP_TOKEN") in codex_args
      assert ~s(mcp_servers.clay.url="#{claude["url"]}") in codex_args
      codex_headers = %{"Authorization" => "Bearer " <> Map.new(codex_env)["CLAY_MCP_TOKEN"]}

      for headers <- [claude_headers, codex_headers] do
        assert {:ok, %Req.Response{status: 200, body: %{"result" => %{"tools" => [_ | _]}}}} =
                 Req.post(claude["url"], headers: headers, json: message("tools/list"))

        assert {:ok, %Req.Response{status: 200, body: %{"result" => %{"isError" => false}}}} =
                 Req.post(claude["url"],
                   headers: headers,
                   json: message("tools/call", %{name: "scene", arguments: %{}})
                 )
      end
    end

    assert :ok = MCP.ping()
    assert {:ok, text} = MCP.call(project, "scene")
    assert text =~ "holder"
    assert {:error, text} = MCP.call(project, "scene", %{"project" => "other"})
    assert text =~ "must match the bound project"
  end

  test "both local backend credentials carry their project's tenant and deny other projects" do
    start_listener()
    user = Clay.AccountsFixtures.user_fixture()
    scope = Clay.Accounts.Scope.for_user(user)
    {:ok, project} = Projects.create(scope, "Tenant agent")
    {:ok, other} = Projects.create(scope, "Other project")

    for backend <- [Claude, Codex] do
      {:ok, {_, _, env}} = backend.command(project, "Inspect the scene", nil, [])
      token = Map.new(env)["CLAY_MCP_TOKEN"]
      refute token == Auth.token!()
      assert {:ok, %{project_id: id, tenant_id: tenant} = actor} = Auth.verify_project(token)
      assert id == project.id
      assert tenant == user.tenant_id
      assert {:ok, ^project} = Projects.get(actor, id)
      headers = %{"Authorization" => "Bearer " <> token}
      body = message("tools/call", %{name: "scene", arguments: %{}})

      assert {:ok, %Req.Response{status: 200, body: %{"result" => %{"isError" => false}}}} =
               Req.post(mcp_url("localhost", "/mcp/#{project.id}"), headers: headers, json: body)

      assert {:ok, %Req.Response{status: 200, body: %{"result" => %{"isError" => true}}}} =
               Req.post(mcp_url("localhost", "/mcp/#{other.id}"), headers: headers, json: body)

      assert {:ok, %Req.Response{status: 401}} =
               Req.post(mcp_url("localhost", "/mcp/#{project.id}"),
                 headers: %{"Authorization" => "Bearer " <> token <> "altered"},
                 json: body
               )

      record = Clay.Repo.get!(Clay.Projects.Record, project.id)
      owner = Clay.Accounts.local_owner!()
      record |> Ecto.Changeset.change(tenant_id: owner.tenant_id) |> Clay.Repo.update!()

      assert {:ok, %Req.Response{status: 200, body: %{"result" => %{"isError" => true}}}} =
               Req.post(mcp_url("localhost", "/mcp/#{project.id}"), headers: headers, json: body)

      Clay.Repo.get!(Clay.Projects.Record, project.id)
      |> Ecto.Changeset.change(tenant_id: user.tenant_id)
      |> Clay.Repo.update!()

      Application.put_env(:clay, :hosted, true)

      assert {:ok, %Req.Response{status: 401}} =
               Req.post(mcp_url("localhost", "/mcp/#{project.id}"), headers: headers, json: body)

      Application.put_env(:clay, :hosted, false)
    end
  end

  @tag spec: "clay.agent_runtime.mcp_timeout"
  test "tools/call streams SSE progress notifications and heartbeats when the client accepts SSE and sends a progressToken" do
    previous = Application.fetch_env(:clay, :mcp_progress_heartbeat_ms)
    Application.put_env(:clay, :mcp_progress_heartbeat_ms, 25)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :mcp_progress_heartbeat_ms, value)
        :error -> Application.delete_env(:clay, :mcp_progress_heartbeat_ms)
      end
    end)

    req =
      message("tools/call", %{
        "name" => "slow_tool",
        "arguments" => %{},
        "_meta" => %{"progressToken" => "tok-42"}
      })
      |> Jason.encode!()
      |> Jason.decode!()

    slow_call = fn "slow_tool", %{} ->
      Clay.MCP.Progress.report("Rendering plates", 0.25)
      # sleep-ok: hold the tool call past one 25 ms SSE heartbeat interval
      Process.sleep(65)
      Clay.MCP.Progress.report("Slicing", 0.8)
      %{content: [%{type: "text", text: "Export ready"}], isError: false}
    end

    conn =
      build_conn()
      |> put_req_header("accept", "application/json, text/event-stream")
      |> ClayWeb.MCPController.dispatch(req, slow_call)

    assert conn.status == 200
    assert hd(get_resp_header(conn, "content-type")) =~ "text/event-stream"

    events = parse_sse(conn.resp_body)
    progress_events = Enum.filter(events, &(&1["method"] == "notifications/progress"))
    assert length(progress_events) >= 3

    tokens = Enum.map(progress_events, & &1["params"]["progressToken"])
    assert Enum.all?(tokens, &(&1 == "tok-42"))

    steps = Enum.map(progress_events, & &1["params"]["progress"])
    assert steps == Enum.uniq(steps)
    assert steps == Enum.sort(steps)

    messages = Enum.map(progress_events, & &1["params"]["message"])
    assert "Rendering plates (25%)" in messages
    assert "Slicing (80%)" in messages

    assert %{
             "id" => 1,
             "result" => %{"isError" => false, "content" => [%{"text" => "Export ready"}]}
           } =
             List.last(events)

    # Without Accept: text/event-stream, the same request gets a plain JSON response.
    plain_conn =
      build_conn()
      |> put_req_header("accept", "application/json")
      |> ClayWeb.MCPController.dispatch(req, slow_call)

    assert plain_conn.status == 200
    assert hd(get_resp_header(plain_conn, "content-type")) =~ "application/json"

    assert %{"id" => 1, "result" => %{"isError" => false}} = Jason.decode!(plain_conn.resp_body)

    # plugin_run reads the active MCP progress callback without raising.
    parent = self()

    assert %{isError: true} =
             Clay.MCP.Progress.with_progress(
               fn stage, fraction -> send(parent, {:progress, stage, fraction}) end,
               fn ->
                 Clay.MCP.Tools.Plugins.run(
                   "plugin_run",
                   %{"plugin" => "no_such_plugin"},
                   %Clay.Project{slug: "p", dir: System.tmp_dir!()}
                 )
               end
             )
  end

  @tag spec: "clay.agent_runtime.mcp_timeout"
  test "HTTP tools/call over Bandit streams SSE when Accept includes text/event-stream and progressToken is set",
       %{project: project} do
    start_listener()
    token = Auth.token!(project)

    body = %{
      jsonrpc: "2.0",
      id: 7,
      method: "tools/call",
      params: %{
        name: "scene",
        arguments: %{},
        _meta: %{progressToken: "http-tok"}
      }
    }

    assert {:ok, %Req.Response{status: 200, headers: headers, body: raw}} =
             Req.post(mcp_url("localhost", "/mcp/#{project.id}"),
               headers: %{
                 "authorization" => "Bearer " <> token,
                 "accept" => "application/json, text/event-stream"
               },
               json: body,
               decode_body: false
             )

    assert Enum.any?(headers["content-type"] || [], &String.contains?(&1, "text/event-stream"))
    events = parse_sse(raw)
    assert %{"id" => 7, "result" => %{"isError" => false}} = List.last(events)
  end

  defp parse_sse(body) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.map(fn block ->
      block
      |> String.split("\n", trim: true)
      |> Enum.find_value(fn
        "data: " <> json -> Jason.decode!(json)
        _ -> nil
      end)
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp hosted_token(project) do
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    {:ok, session} =
      Clay.Sessions.create(%{
        tenant_id: project.tenant_id,
        project_id: project.id,
        reservation_id: Ecto.UUID.generate(),
        task_arn: "test-task",
        source_ip: "127.0.0.1",
        image_digest: "sha256:" <> String.duplicate("a", 64),
        tool_profile: "design",
        lease_expires_at: DateTime.add(DateTime.utc_now(:second), 300)
      })

    {:ok, token} = Clay.Sessions.mint(session.id)
    token
  end

  defp start_listener do
    listener = start_supervised!({Bandit, plug: ClayWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {{127, 0, 0, 1}, listener_port}} = ThousandIsland.listener_info(listener)
    previous_config = Application.fetch_env!(:clay, ClayWeb.Endpoint)
    previous_http = ClayWeb.Endpoint.config(:http)

    ClayWeb.Endpoint.config_change(
      [
        {ClayWeb.Endpoint,
         Keyword.put(previous_config, :http, ip: {127, 0, 0, 1}, port: listener_port)}
      ],
      []
    )

    assert ClayWeb.Endpoint.config(:http)[:port] == listener_port

    on_exit(fn ->
      ClayWeb.Endpoint.config_change(
        [{ClayWeb.Endpoint, Keyword.put(previous_config, :http, previous_http)}],
        []
      )
    end)

    listener_port
  end

  defp port, do: ClayWeb.Endpoint.config(:http)[:port]
  defp mcp_url(host \\ "localhost", path \\ "/mcp/bound"), do: "http://#{host}:#{port()}#{path}"

  defp authorized_conn,
    do: put_req_header(build_conn(), "authorization", Auth.headers()["Authorization"])

  defp message(method, params \\ %{}),
    do: %{jsonrpc: "2.0", id: 1, method: method, params: params}

  defp rpc(method, params, path \\ "/mcp/bound") do
    authorized_conn()
    |> post(mcp_url("localhost", path), message(method, params))
    |> json_response(200)
  end
end
