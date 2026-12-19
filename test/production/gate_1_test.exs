defmodule Clay.Gates.Gate1Test do
  # shared: application config hosted, local_owner, mcp_hosts, mcp_origins and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  import Phoenix.LiveViewTest

  alias Clay.Accounts.Scope
  alias Clay.Gates.{Catalog, Fixtures}
  alias Clay.MCP.{Auth, Tools}
  alias Clay.Studio.Cues
  alias Clay.{Accounts, Chat, History, Jobs, Plugins, Project, Projects, Thumbnails}

  @moduletag :tmp_dir
  @moduletag gate: 1

  @independent_routes ~w(/screening /gallery /fit-coupon /founders /design /dev/sketch /users/register /users/log-in /users/log-in/:token /users/log-out /templates)

  @billing_routes ~w(/usage /billing/checkout /billing/trial /billing/portal /billing/return /webhooks/stripe)
  @account_data_routes ~w(/users/export /users/account)
  @byo_routes ~w(/byo/openrouter /byo/openrouter/callback)
  @chatgpt_routes ~w(/chatgpt/sign-in /auth/callback)
  @kill_switch_routes ~w(/admin/kill-switch /admin/kill-switch/resume)
  @open_pages_routes ~w(/open-pages /page-loads)
  @local_settings_routes ~w(/settings/antigravity)

  @unknown_project "Unknown project. Pass `project` (see list_projects)."
  @capability_mismatch "The project URL must match the session capability."
  @argument_mismatch "The project argument must match the bound project."

  @tool_args %{
    "open_draft" => %{"name" => "Lid draft"},
    "list_drafts" => %{},
    "copy_objects" => %{"from" => "main", "to" => "missing", "objects" => ["main"]},
    "discard_draft" => %{"draft" => "missing"},
    "list_projects" => %{},
    "list_comparisons" => %{},
    "take_proposal" => %{"proposal" => "A"},
    "project_status" => %{},
    "scene" => %{},
    "post_note" => %{"kind" => "decision", "text" => "The case opens flat."},
    "draw_sheet" => %{
      "title" => "Base",
      "views" => [
        %{
          "name" => "Plan",
          "shapes" => [%{"type" => "rect", "at" => [0, 0], "size" => [20, 10]}],
          "dims" => [%{"from" => [0, 0], "to" => [20, 0], "offset" => -3}]
        }
      ]
    },
    "add_object" => %{"id" => "added", "code" => "cube(10);", "render" => false},
    "update_object" => %{"id" => "main", "name" => "Changed", "render" => false},
    "remove_object" => %{"id" => "main", "render" => false},
    "pin" => %{"id" => "main", "to" => "", "render" => false},
    "set_motion" => %{"id" => "main", "preset" => "lift", "distance" => 10, "render" => false},
    "look" => %{"views" => ["front"]},
    "render" => %{},
    "check_fit" => %{},
    "printability" => %{"id" => "main"},
    "measure" => %{"objects" => ["main"]},
    "set_params" => %{"object" => "main", "values" => %{"size" => [12, 12, 12]}},
    "library" => %{},
    "templates" => %{},
    "new_part" => %{"id" => "holder", "template" => "cleat_holder"},
    "mat" => %{},
    "trace" => %{"photo" => ".clay/media/photo.png", "paper" => "letter"},
    "add_traced" => %{"picks" => [%{"id" => "t1", "thickness" => 10}], "render" => false},
    "get_reference" => %{},
    "compare_to_reference" => %{},
    "rescale_reference" => %{"axis" => "x", "mm" => 20},
    "build_reference" => %{"paths" => [".clay/media/photo.png"]},
    "variants" => %{
      "object" => "main",
      "options" => [%{"label" => "Larger", "params" => %{"size" => [12, 12, 12]}}]
    },
    "ask_user" => %{
      "question" => "Which size?",
      "options" => [%{"label" => "Small"}, %{"label" => "Large"}]
    },
    "show_image" => %{"path" => ".clay/media/photo.png"},
    "history" => %{},
    "print_orientation" => %{"object" => "main", "rotate" => [0, 0, 0]},
    "export_print" => %{"objects" => ["main"], "slice" => false, "open" => false},
    "reprint_connector" => %{"connector" => "main", "slice" => false, "open" => false},
    "laser_materials" => %{},
    "laser_check" => %{"id" => "main"},
    "export_laser" => %{},
    "hardware_catalog" => %{"kind" => "screw", "size" => "M3"},
    "add_hardware" => %{
      "id" => "screw",
      "item" => "m3_shcs",
      "length" => 10,
      "parent" => "main",
      "render" => false
    },
    "bom" => %{},
    "guide" => %{},
    "edit_guide" => %{"step" => 1, "title" => "Changed step"},
    "export_guide" => %{"formats" => ["html"]},
    "joint" => %{
      "id" => "support",
      "type" => "rests",
      "a" => "main",
      "b" => "base",
      "render" => false
    },
    "check_assembly" => %{"sequence" => false},
    "show_user" => %{"tab" => "chat"},
    "plugins_search" => %{"query" => "surface texture"},
    "plugin_describe" => %{"plugin" => "texture"},
    "plugin_run" => %{"plugin" => "texture", "inputs" => %{"object" => "main"}, "params" => %{}}
  }

  setup %{tmp_dir: tmp, conn: conn} = context do
    keys = [
      :workspace,
      :plugins_dir,
      :hosted,
      :local_owner,
      :session_signing_key,
      :mcp_hosts,
      :mcp_origins
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:clay, &1)})
    Application.put_env(:clay, :workspace, Path.join(tmp, "workspace"))
    Application.put_env(:clay, :plugins_dir, Path.join(tmp, "plugins"))
    Application.put_env(:clay, :hosted, false)
    Application.put_env(:clay, :local_owner, false)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))
    Application.delete_env(:clay, :mcp_hosts)
    Application.delete_env(:clay, :mcp_origins)

    on_exit(fn ->
      History.settle()

      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      Plugins.reload()
    end)

    plugin_dir = Path.join([tmp, "plugins", "texture"])
    File.mkdir_p!(Path.dirname(plugin_dir))
    File.cp_r!("test/support/plugins/texture", plugin_dir)
    Plugins.reload()
    assert %{"dir" => ^plugin_dir} = Plugins.get("texture")

    a = Scope.for_user(Accounts.local_owner!())
    b = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    canary = Fixtures.canary()
    {:ok, victim} = Projects.create(a, canary)
    {:ok, own} = Projects.create(b, "Attacker's project")

    File.write!(Project.main_path(victim), "// #{canary}\ncube(11);\n")
    {:ok, revision} = History.checkpoint(victim, canary, "user")
    File.write!(Project.main_path(victim), "// #{canary}\ncube(22);\n")
    {:ok, entry} = Chat.append_private(victim, text: canary)
    Chat.append(victim, :assistant, text: canary)

    for project <- [victim, own] do
      File.mkdir_p!(Project.path(project, "out"))

      File.write!(
        Project.path(project, "out/scene.json"),
        Jason.encode!(%{version: 1, objects: []})
      )

      File.write!(Project.path(project, "out/card.png"), "fixture")
    end

    for path <- ["out/model.glb", "out/objects/part.stl", "export/print.3mf", "media/photo.png"] do
      file = Project.path(victim, path)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, canary)
    end

    reel = reel_fixture(conn, a, victim, canary)

    # The owner's connected mount refreshes the project card. Finish that
    # authorized write before measuring changes caused by the other account.
    owner_view =
      if context[:gate_check] == "G1.pubsub" do
        {:ok, view, _} = live(log_in_user(build_conn(), a.user), "/p/#{victim.id}")
        render_async(view, to_timeout(second: 30))
        view
      end

    %{
      a: a,
      b: b,
      owner_view: owner_view,
      victim: victim,
      own: own,
      plugin_dir: plugin_dir,
      canary: canary,
      revision: revision,
      entry: entry,
      reel: reel,
      conn: log_in_user(conn, b.user),
      before: snapshot(victim)
    }
  end

  for check <- Catalog.for_gate(1) do
    @check check
    if check.probe["entrypoint"] == "mcp" do
      @tag spec: "clay.drafting_notes.local_turn_only"
    end

    @tag gate_check: check.id,
         gate_environment: check.environment,
         plan_items: check.items,
         skip: check.pending
    test "#{check.id} #{check.title}", context do
      deny(@check.probe["entrypoint"], context)
      assert snapshot(context.victim) == context.before
    end
  end

  @tag spec: "clay.drafting_notes.local_turn_only"
  test "an admin account has the same project denials", context do
    {:ok, admin} = Accounts.set_user_role(context.b.user, :admin)
    context = %{context | b: Scope.for_user(admin), conn: log_in_user(build_conn(), admin)}

    for entrypoint <- ~w(routes liveview_events mcp forged_project download) do
      deny(entrypoint, context)
    end

    assert snapshot(context.victim) == context.before
  end

  test "the owner's files, history and MCP scene remain accessible", context do
    %{a: a, victim: victim, revision: revision, canary: canary} = context
    conn = log_in_user(build_conn(), a.user)
    assert response(get(conn, "/files/#{victim.id}/#{victim.main}"), 200) =~ canary
    assert {:ok, ^victim} = Projects.get(a, victim.id)
    assert {:ok, ^victim} = Projects.get(a, victim.slug)
    assert [%{"n" => n}] = History.list(victim)
    assert n == revision["n"]
    assert %{isError: false} = Tools.call("scene", %{}, victim.id, a)
    assert %{"result" => %{"isError" => false}} = rpc(Auth.token!(victim), victim.id, "scene")
  end

  test "valid ask_user arguments write only to the caller's own project", context do
    args = tool_args("ask_user", context)
    assert %{isError: false} = Tools.call("ask_user", args, context.own.id, context.b)
    assert Enum.any?(Chat.history(context.own), &(&1["text"] == args["question"]))

    assert_tool_denied(
      Tools.call("ask_user", args, context.victim.id, context.b),
      @unknown_project
    )

    assert snapshot(context.victim) == context.before
  end

  for event <- ~w(render history_restore undo export_open scene_reset backend) do
    @event event
    test "a connected account B cannot #{@event} after account A takes ownership", context do
      %{conn: conn, own: project, a: a} = context
      {:ok, view, _} = live(conn, "/p/#{project.id}")
      render_async(view, to_timeout(second: 30))

      Clay.Repo.get!(Clay.Projects.Record, project.id)
      |> Ecto.Changeset.change(tenant_id: a.tenant_id)
      |> Clay.Repo.update!()

      before = snapshot(project)

      params = %{
        "n" => context.revision["n"],
        "backend" => "codex",
        "project" => context.victim.id
      }

      # A client can send events that its current DOM does not expose.
      assert {:error, {:redirect, %{to: "/"}}} = render_click(view, @event, params)
      assert snapshot(project) == before
      assert snapshot(context.victim) == context.before
    end
  end

  defp deny("routes", %{conn: conn, b: b, victim: victim, own: own, canary: canary} = context) do
    deny_billing(context)
    deny_byo(context)
    deny_chatgpt(context)
    deny_antigravity(context)
    deny_account_data(context)
    deny_kill_switch(context)
    deny_open_pages(context)
    deny_reel(context)
    assert Enum.map(Projects.list(b), & &1.id) == [own.id]
    {:ok, view, _} = live(conn, "/")
    assert has_element?(view, "#project-#{own.id}")
    refute has_element?(view, "#project-#{victim.id}")
    refute has_element?(view, "[data-title]", canary)

    assert %{isError: false, content: content} = Tools.call("list_projects", %{}, nil, b)
    assert inspect(content) =~ own.id
    refute inspect(content) =~ victim.id
    refute inspect(content) =~ canary

    # Seed a foreign comparison for visibility checks without starting agents or copying files.
    Clay.Repo.insert!(%Clay.Proposals.Round{project_id: victim.id, request: canary})
    {:ok, comparisons, _} = live(conn, "/comparisons")
    assert has_element?(comparisons, "#comparisons-empty")
    refute has_element?(comparisons, "#comparisons", canary)
    GenServer.stop(comparisons.pid)

    routes = Phoenix.Router.routes(ClayWeb.Router)

    for route <- routes do
      assert route.path in @independent_routes or route.path in @billing_routes or
               route.path in @account_data_routes or
               route.path in @byo_routes or
               route.path in @chatgpt_routes or
               route.path in @kill_switch_routes or
               route.path in @open_pages_routes or
               route.path in @local_settings_routes or
               route.path in ["/", "/fit", "/comparisons", "/mcp", "/plugin-files/:plugin/*path"] or
               String.contains?(route.path, ":slug"),
             "Classify and test the new route #{route.path} for cross-tenant access"
    end

    routes = Enum.filter(routes, &String.contains?(&1.path, ":slug"))

    assert routes != []

    for identifier <- [victim.id, victim.slug], route <- routes do
      assert {:error, :not_found} = Projects.get(b, identifier)

      path =
        route.path
        |> String.replace(":slug", identifier)
        |> String.replace("*path", victim.main)
        |> String.replace(":turn", "gate-owner-turn")
        |> String.replace(":seq", "1")

      case {route.plug, route.verb} do
        {Phoenix.LiveView.Plug, :get} ->
          assert {:error, {:redirect, %{to: "/"}}} = live(conn, path)

        {ClayWeb.FileController, :get} ->
          assert response(get(conn, path), 404) == "not found"

        {ClayWeb.ReelController, :get} ->
          assert response(get(conn, path), 404) == "not found"

        {ClayWeb.GalleryController, :get} ->
          assert get(conn, path).status == 404

        {ClayWeb.MCPController, :post} ->
          assert_tool_denied(rpc(Auth.token!(own), identifier, "scene"), @capability_mismatch)

        {ClayWeb.MCPController, verb} when verb in [:get, :delete] ->
          reply =
            dispatch(mcp_conn(Auth.token!(own)), ClayWeb.Endpoint, verb, mcp_url(identifier), nil)

          assert response(reply, 405) == ""

        entrypoint ->
          flunk("Add a cross-tenant denial for #{inspect(entrypoint)} at #{path}")
      end
    end
  end

  defp deny("liveview_events", context) do
    %{b: b, victim: victim, own: own, revision: revision} = context

    socket = %Phoenix.LiveView.Socket{
      endpoint: ClayWeb.Endpoint,
      assigns: %{__changed__: %{}, current_scope: b, project: victim}
    }

    modules =
      Application.spec(:clay, :modules)
      |> Enum.filter(fn module ->
        Code.ensure_loaded!(module)

        function_exported?(module, :__live__, 0) and function_exported?(module, :handle_event, 3) and
          (module == ClayWeb.ProjectLive or module.__live__().kind == :component)
      end)

    assert ClayWeb.ProjectLive in modules
    assert ClayWeb.ExportComponents in modules
    project_events = events(ClayWeb.ProjectLive)

    assert Enum.all?(
             ~w(render history_restore undo export_open scene_reset),
             &(&1 in project_events)
           )

    params = %{
      "project" => victim.id,
      "slug" => victim.slug,
      "n" => revision["n"],
      "page" => "parts"
    }

    for module <- modules, event <- events(module) ++ ["forged_event"] do
      assert {:noreply, denied} = module.handle_event(event, params, socket)
      assert {:redirect, %{to: "/"}} = denied.redirected
      assert denied.assigns == socket.assigns
    end

    mounted = %Phoenix.LiveView.Socket{
      socket
      | view: ClayWeb.ProjectLive,
        router: ClayWeb.Router,
        private: %{lifecycle: ClayWeb.ProjectLive.__live__().lifecycle}
    }

    assert {:cont, mounted} =
             ClayWeb.Authorization.on_mount(:live, %{"slug" => own.id}, %{}, mounted)

    mounted = Phoenix.Component.assign(mounted, :authorized_resource, victim)

    for hook <- mounted.private.lifecycle.handle_event, event <- project_events do
      assert {:halt, denied} = hook.function.(event, params, mounted)
      assert {:redirect, %{to: "/"}} = denied.redirected
    end
  end

  defp deny("pubsub", %{
         a: a,
         owner_view: owner_view,
         conn: conn,
         victim: victim,
         own: own,
         canary: canary,
         entry: private
       }) do
    {:ok, attacker_view, _} = live(conn, "/p/#{own.id}")
    {:ok, list_view, _} = live(conn, "/")
    render_async(attacker_view, to_timeout(second: 30))

    assert Enum.any?(
             Registry.lookup(Clay.PubSub, Chat.topic(victim.id)),
             &(elem(&1, 0) == owner_view.pid)
           )

    refute Enum.any?(
             Registry.lookup(Clay.PubSub, Chat.topic(victim.id)),
             &(elem(&1, 0) == attacker_view.pid)
           )

    refute Enum.any?(
             Registry.lookup(Clay.PubSub, Thumbnails.topic(a.tenant_id)),
             &(elem(&1, 0) == list_view.pid)
           )

    assert {:error, {:redirect, %{to: "/"}}} = live(conn, "/p/#{victim.id}")
    :erlang.trace(owner_view.pid, true, [:receive, {:tracer, self()}])
    Chat.broadcast(victim.id, {:chat, private})
    assert has_element?(owner_view, "#chat-#{private["id"]}", canary)
    owner_pid = owner_view.pid
    assert_receive {:trace, ^owner_pid, :receive, {:chat, ^private}}, to_timeout(second: 2)
    refute has_element?(attacker_view, "#chat-#{private["id"]}")
    refute has_element?(list_view, "#project-#{victim.id}")

    {:ok, own_entry} = Chat.append_private(own, text: "Own private update")
    assert has_element?(attacker_view, "#chat-#{own_entry["id"]}")
    refute has_element?(attacker_view, "#project", canary)
  end

  defp deny("download", %{conn: conn, victim: victim, canary: canary} = context) do
    files =
      Path.wildcard(Path.join(victim.dir, "**/*"), match_dot: true)
      |> Enum.filter(&File.regular?/1)

    assert Enum.any?(files, &(Path.extname(&1) == ".3mf"))

    for file <- files,
        identifier <- [victim.id, victim.slug],
        suffix <- ["", "?download=1", "?download=stolen.3mf"] do
      relative = Path.relative_to(file, victim.dir)
      assert_download_denied(conn, "/files/#{identifier}/#{relative}#{suffix}", canary)
    end

    secret = Project.path(victim, "media/photo.png")
    assert File.read!(secret) == canary

    for {root, prefix} <- [
          {context.own.dir, "/files/#{context.own.id}"},
          {context.plugin_dir, "/plugin-files/texture"}
        ] do
      File.write!(Path.join(root, "regular.json"), ~s({"visible":"own asset"}))
      assert response(get(conn, "#{prefix}/regular.json"), 200) == ~s({"visible":"own asset"})

      File.ln_s!(secret, Path.join(root, "stolen.png"))
      File.ln_s!(victim.dir, Path.join(root, "foreign"))

      parents = List.duplicate("..", length(Path.split(Path.relative_to(root, context.tmp_dir))))
      traversal = Path.join(parents ++ [Path.relative_to(secret, context.tmp_dir)])

      for path <- [
            "stolen.png",
            "foreign/.clay/media/photo.png",
            traversal,
            String.replace(traversal, "..", "%2e%2e")
          ],
          suffix <- ["", "?download=1", "?download=stolen.png"] do
        assert_download_denied(conn, "#{prefix}/#{path}#{suffix}", canary)
      end
    end
  end

  defp deny("mcp", context) do
    %{b: b, victim: victim, own: own} = context

    project_tools =
      Enum.reject(Tools.definitions(), &(&1.name in ~w(list_projects library templates mat)))

    assert Enum.all?(~w(scene render restore export_print history project_status), fn name ->
             Enum.any?(project_tools, &(&1.name == name))
           end)

    for tool <- project_tools do
      args = tool_args(tool.name, context)
      assert_tool_denied(Tools.call(tool.name, args, victim.id, b), @unknown_project)

      assert_tool_denied(
        Tools.call(tool.name, Map.put(args, "project", victim.id), nil, b),
        @unknown_project
      )

      assert_tool_denied(rpc(Auth.token!(own), victim.id, tool.name, args), @capability_mismatch)
    end

    hosted_token = hosted_token(own)
    Application.put_env(:clay, :hosted, true)

    try do
      assert %{"result" => %{"isError" => false}} = rpc(hosted_token, own.id, "scene")

      # Hidden in hosted discovery, but a direct call must authorize before refusing the tool.
      for name <- ~w(post_note draw_sheet) do
        assert_tool_denied(
          Tools.call(name, tool_args(name, context), victim.id, b),
          @unknown_project
        )

        assert_tool_denied(
          rpc(hosted_token, victim.id, name, tool_args(name, context)),
          @capability_mismatch
        )
      end

      for tool <- Tools.definitions() do
        assert_tool_denied(
          rpc(hosted_token, victim.id, tool.name, tool_args(tool.name, context)),
          @capability_mismatch
        )
      end
    after
      Application.put_env(:clay, :hosted, false)
    end
  end

  defp deny("forged_project", context) do
    %{b: b, victim: victim, own: own} = context

    for tool <- Tools.definitions(), target <- [victim.id, victim.slug] do
      args = Map.put(tool_args(tool.name, context), "project", target)
      assert_tool_denied(Tools.call(tool.name, args, own.id, b), @argument_mismatch)
      assert_tool_denied(rpc(Auth.token!(own), own.id, tool.name, args), @argument_mismatch)
      assert_tool_denied(rpc(Auth.token!(own), nil, tool.name, args), @capability_mismatch)
    end

    token = hosted_token(own)
    Application.put_env(:clay, :hosted, true)

    try do
      for tool <- Tools.definitions() do
        args = Map.put(tool_args(tool.name, context), "project", victim.id)
        assert_tool_denied(rpc(token, own.id, tool.name, args), @argument_mismatch)
        assert_tool_denied(rpc(token, nil, tool.name, args), @capability_mismatch)
      end
    after
      Application.put_env(:clay, :hosted, false)
    end
  end

  defp reel_fixture(conn, scope, project, canary) do
    server = start_supervised!({Cues, name: nil})

    attrs = %{
      turn_id: "gate-owner-turn",
      feed_id: "main",
      generation: 1,
      kind: :part_completed,
      targets: ["part"],
      result: %{
        "id" => "part",
        "url" => Project.url(project, Project.path(project, "out/objects/part.stl"))
      }
    }

    assert {:ok, _} = Cues.publish(scope, project.id, attrs, server)

    assert {:ok, _} =
             Cues.publish(
               scope,
               project.id,
               %{attrs | kind: :turn_completed, result: %{}},
               server
             )

    owner = log_in_user(conn, scope.user)
    base = "/reels/#{project.id}"

    assert %{"turns" => [%{"turn_id" => "gate-owner-turn"}]} =
             json_response(get(owner, base), 200)

    assert %{"cues" => [%{"seq" => 1}, %{"seq" => 2}]} =
             json_response(get(owner, base <> "/gate-owner-turn"), 200)

    assert %{"objects" => [%{"available" => true, "url" => url}]} =
             json_response(get(owner, base <> "/gate-owner-turn/1"), 200)

    assert response(get(owner, url), 200) == canary
    %{bytes: url}
  end

  defp deny_reel(%{conn: conn, victim: victim, reel: reel}) do
    assert response(get(conn, reel.bytes), 404) == "not found"

    for identifier <- [victim.id, victim.slug],
        suffix <- ["", "/gate-owner-turn", "/gate-owner-turn/1"] do
      assert redirected_to(get(build_conn(), "/reels/#{identifier}" <> suffix)) ==
               "/users/log-in"
    end

    assert redirected_to(get(build_conn(), reel.bytes)) == "/users/log-in"
  end

  defp deny_kill_switch(%{conn: conn, a: a, b: b, victim: victim}) do
    forged = %{role: "admin", activated_by: a.user.id, tenant_id: victim.tenant_id}

    if b.user.role == :admin do
      report = conn |> post("/admin/kill-switch", forged) |> json_response(200)
      assert report["admission_disabled"]
      assert report["activated_by"] == b.user.id
      assert report["pending_attempts"] == []
      assert conn |> get("/admin/kill-switch", forged) |> json_response(200) == report
      resumed = conn |> post("/admin/kill-switch/resume", forged) |> json_response(200)
      refute resumed["admission_disabled"]
    else
      assert conn |> post("/admin/kill-switch", forged) |> response(404) == "not found"
      assert conn |> post("/admin/kill-switch/resume", forged) |> response(404) == "not found"
      assert conn |> get("/admin/kill-switch", forged) |> response(404) == "not found"
      assert {:ok, %{admission_disabled: false}} = Clay.KillSwitch.status(a)
    end
  end

  # Account A's pages fill its count; B making room, even naming A's tenant,
  # closes none of them.
  defp deny_open_pages(%{conn: conn, a: a}) do
    for _ <- 1..ClayWeb.OpenPages.max(), do: open_page(a.tenant_id)
    forged = %{"tenant_id" => a.tenant_id, "return_to" => "/"}

    assert conn |> post("/open-pages", forged) |> redirected_to() == "/"
    assert ClayWeb.OpenPages.count(a.tenant_id) == ClayWeb.OpenPages.max()
    refute_receive {:page, _pid, _message}
  end

  defp open_page(tenant_id) do
    test = self()

    pid =
      spawn_link(fn ->
        :ok = ClayWeb.OpenPages.join(tenant_id, self(), "phx-#{inspect(self())}")
        send(test, {:joined, self()})

        receive do
          message -> send(test, {:page, self(), message})
        end
      end)

    assert_receive {:joined, ^pid}
  end

  defp deny_account_data(%{conn: conn, a: a, b: b, victim: victim, own: own, canary: canary}) do
    forged = %{tenant_id: victim.tenant_id, user_id: a.user.id}
    assert response(get(conn, "/users/export", forged), 202)
    assert %{success: 1} = Oban.drain_queue(queue: :exports)
    exported = get(conn, "/users/export", forged)
    assert {:ok, files} = :zip.extract(response(exported, 200), [:memory])
    files = Map.new(files)
    account = Jason.decode!(files[~c"account.json"])
    assert account["user"]["id"] == b.user.id
    assert Enum.map(account["projects"], & &1["id"]) == [own.id]
    refute Enum.any?(Map.values(files), &String.contains?(&1, canary))

    attacker = Clay.AccountsFixtures.user_fixture()
    if b.user.role == :admin, do: Accounts.set_user_role(attacker, :admin)
    request = build_conn() |> log_in_user(attacker)

    assert redirected_to(delete(request, "/users/account", %{tenant_id: victim.tenant_id})) ==
             "/users/log-in"

    assert Clay.Repo.get!(Clay.Accounts.Tenant, attacker.tenant_id).deletion_requested_at
    assert Clay.Repo.get!(Clay.Accounts.Tenant, victim.tenant_id).deletion_requested_at == nil
    assert Clay.Repo.get!(Clay.Projects.Record, victim.id)
  end

  defp deny_billing(%{a: a, conn: conn}) do
    # Seed the victim's Stripe identity without Billing.customer/1 making an external request.
    customer =
      Clay.Repo.insert!(%Clay.Billing.Customer{
        tenant_id: a.tenant_id,
        stripe_id: "cus_gate_" <> a.tenant_id
      })

    original = Clay.Billing.Stripe.config()
    parent = self()

    Req.Test.stub(__MODULE__, fn request ->
      send(parent, :unexpected_billing_request)
      Req.Test.json(request, %{"url" => "https://billing.stripe.com/p/session/victim"})
    end)

    Application.put_env(
      :clay,
      :stripe,
      Keyword.merge(original, secret_key: "sk_test_gate_fixture", plug: {Req.Test, __MODULE__})
    )

    try do
      forged = %{
        "tenant_id" => a.tenant_id,
        "customer" => customer.stripe_id,
        "offer" => "starter"
      }

      assert json_response(post(conn, "/billing/portal", forged), 422)["error"]
      assert json_response(post(conn, "/billing/checkout", forged), 422)["error"]
      assert json_response(post(conn, "/billing/trial", forged), 422)["error"]
      assert Clay.Repo.get_by(Clay.Billing.Trial, tenant_id: a.tenant_id) == nil

      assert json_response(get(conn, "/billing/return", forged), 200)["message"] =~
               "verified webhooks"

      assert json_response(post(conn, "/webhooks/stripe", forged), 400)["error"]
      refute_received :unexpected_billing_request
      assert Decimal.equal?(Clay.Usage.balance(a.tenant_id), 0)
    after
      Application.put_env(:clay, :stripe, original)
    end
  end

  defp deny_byo(%{a: a, conn: conn}) do
    Req.Test.stub(
      Clay.Byo.OpenRouter,
      &Req.Test.json(&1, %{key: "sk-or-v1-" <> String.duplicate("a1", 32)})
    )

    {:ok, _} = Clay.Byo.connect(a, "code", "verifier")
    forged = %{"tenant_id" => a.tenant_id, "code" => "code", "state" => "forged"}

    {:ok, view, _} = live(conn, "/usage")
    render_click(view, "byo_disconnect", forged)
    assert redirected_to(get(conn, "/byo/openrouter/callback", forged)) == "/usage"
    assert redirected_to(post(conn, "/byo/openrouter", forged), 302) =~ "openrouter.ai"
    assert Clay.Byo.status(a).provider == :openrouter
  after
    Clay.Byo.forget(a.tenant_id)
  end

  # Hosted Clay has no ChatGPT sign-in: every entry point refuses without state.
  defp deny_chatgpt(%{conn: conn}) do
    refute Clay.ChatGPT.available?()
    forged = %{"state" => "forged", "code" => "code", "client_id" => "app_forged"}
    assert redirected_to(post(conn, "/chatgpt/sign-in", forged)) == "/usage"
    assert redirected_to(get(conn, "/auth/callback", forged)) == "/usage"

    {:ok, view, _} = live(conn, "/usage")
    render_click(view, "chatgpt_sign_out", forged)
    refute has_element?(view, "#chatgpt-plan")
    assert Clay.ChatGPT.status() == %{available?: false, signed_in?: false, account: nil}
  end

  defp assert_download_denied(conn, path, canary) do
    reply = get(conn, path)
    assert response(reply, 404) == "not found"
    refute reply.resp_body =~ canary
    assert get_resp_header(reply, "content-disposition") == []
  end

  defp deny_antigravity(%{conn: conn}) do
    refute Clay.Agent.Antigravity.Setup.available?()
    assert {:error, {kind, %{to: "/"}}} = live(conn, "/settings/antigravity")
    assert kind in [:redirect, :live_redirect]
  end

  defp tool_args(name, %{revision: revision}) when name in ["restore", "diff"] do
    %{"n" => revision["n"]}
  end

  defp tool_args(name, _context), do: Map.fetch!(@tool_args, name)

  defp assert_tool_denied(%{"result" => result}, reason) do
    assert %{"isError" => true, "content" => [%{"text" => ^reason}]} = result
  end

  defp assert_tool_denied(result, reason) do
    assert %{isError: true, content: [%{text: ^reason}]} = result
  end

  defp rpc(token, id, name, args \\ %{}) do
    post(mcp_conn(token), mcp_url(id), %{
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: %{name: name, arguments: args}
    })
    |> json_response(200)
  end

  defp mcp_conn(token),
    do:
      build_conn()
      |> Map.put(:remote_ip, {127, 0, 0, 1})
      |> put_req_header("authorization", "Bearer " <> token)

  defp mcp_url(nil), do: "http://localhost:#{ClayWeb.Endpoint.config(:http)[:port]}/mcp"
  defp mcp_url(id), do: "#{mcp_url(nil)}/#{id}"

  defp hosted_token(project) do
    {:ok, session} =
      Clay.Sessions.create(%{
        tenant_id: project.tenant_id,
        project_id: project.id,
        reservation_id: Ecto.UUID.generate(),
        task_arn: "denial-fixture-#{Ecto.UUID.generate()}",
        source_ip: "127.0.0.1",
        image_digest: "sha256:" <> String.duplicate("a", 64),
        tool_profile: "design",
        lease_expires_at: DateTime.add(DateTime.utc_now(:second), 300)
      })

    {:ok, token} = Clay.Sessions.mint(session.id)
    token
  end

  defp snapshot(project) do
    files =
      for file <- Path.wildcard(Path.join(project.dir, "**/*"), match_dot: true),
          File.regular?(file),
          into: %{},
          do: {Path.relative_to(file, project.dir), File.read!(file)}

    %{
      files: files,
      jobs: Jobs.list(project.id),
      agent: Clay.Agent.status(project.id),
      chat: Chat.conversation(project),
      record: Clay.Repo.get!(Clay.Projects.Record, project.id)
    }
  end

  defp events(module) do
    source =
      module.module_info(:compile)
      |> Keyword.fetch!(:source)
      |> List.to_string()
      |> File.read!()
      |> Code.string_to_quoted!()

    {_, events} =
      Macro.prewalk(source, [], fn
        {kind, _, [head | _]} = node, found when kind in [:def, :defp] ->
          head =
            case head do
              {:when, _, [head | _]} -> head
              head -> head
            end

          case head do
            {name, _, [event | _]} when is_binary(event) ->
              if String.ends_with?(Atom.to_string(name), "event"),
                do: {node, [event | found]},
                else: {node, found}

            _ ->
              {node, found}
          end

        node, found ->
          {node, found}
      end)

    Enum.uniq(events)
  end
end
