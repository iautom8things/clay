defmodule ClayWeb.AuthorizationEntryPointsTest do
  # shared: application config screening_operator_token, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  import Phoenix.LiveViewTest
  alias Clay.{Authz, Projects}
  alias Clay.Accounts.Scope
  alias Clay.Projects.Record

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp, conn: conn} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)
    user = Clay.AccountsFixtures.user_fixture()
    scope = Scope.for_user(user)
    {:ok, project} = Projects.create(scope, "Authorization")
    File.mkdir_p!(Path.join(project.dir, ".clay/out"))

    File.write!(
      Path.join(project.dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1, objects: []})
    )

    operator_token = Application.fetch_env(:clay, :screening_operator_token)
    Application.put_env(:clay, :screening_operator_token, "authz-test-operator-token")

    on_exit(fn ->
      case operator_token do
        {:ok, token} -> Application.put_env(:clay, :screening_operator_token, token)
        :error -> Application.delete_env(:clay, :screening_operator_token)
      end
    end)

    # Architecture guard: every routed action must enter the shared authorization boundary.
    tracer = start_supervised!({Clay.AuthzTracer, self()})
    :erlang.trace_pattern({Authz, :authorize, 3}, true, [:local])
    on_exit(fn -> :erlang.trace_pattern({Authz, :authorize, 3}, false, [:local]) end)
    %{scope: scope, project: project, tracer: tracer, conn: log_in_user(conn, user)}
  end

  test "every controller route calls Authz before its action", %{
    scope: scope,
    project: project,
    tracer: tracer
  } do
    :erlang.trace(self(), true, [:call, :set_on_spawn, {:tracer, tracer}])

    controllers =
      Phoenix.Router.routes(ClayWeb.Router)
      |> Enum.reject(&(&1.plug in [Phoenix.LiveView.Plug, Plug.Static]))

    assert controllers != []

    for route <- controllers do
      path =
        route.path
        |> String.replace(":slug", project.id)
        |> String.replace(":plugin", "texture")
        |> String.replace("*path", "missing.png")

      params =
        if route.plug == ClayWeb.MCPController,
          do: %{jsonrpc: "2.0", id: 1, method: "ping"},
          else: %{}

      drain_authorization(tracer)

      request =
        build_conn()
        |> log_in_user(
          if(route.plug == ClayWeb.AccountDataController and route.plug_opts == :delete,
            do: Clay.AccountsFixtures.user_fixture(),
            else: scope.user
          )
        )
        |> put_req_header("authorization", "Bearer clay-test-mcp-token")

      request = %{request | host: "localhost", port: ClayWeb.Endpoint.config(:http)[:port]}

      dispatch(
        request,
        ClayWeb.Endpoint,
        route.verb,
        "http://localhost:#{request.port}#{path}",
        params
      )

      assert_receive {:authorization, [_actor, _action, _resource]}, 1000
    end
  end

  test "the router gives every LiveView a mount and event authorization hook", %{
    scope: scope,
    project: project,
    tracer: tracer
  } do
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    routes =
      Enum.filter(Phoenix.Router.routes(ClayWeb.Router), &(&1.plug == Phoenix.LiveView.Plug))

    assert routes != []

    for route <- routes do
      {view, _action, _opts, session} = route.metadata.phoenix_live_view

      assert Enum.any?(session.extra.on_mount, &(&1.id == {ClayWeb.Authorization, :live})),
             route.path

      Code.ensure_loaded!(view)
      assert function_exported?(view, :handle_event, 3) or events(view) == []
      operator = :crypto.hash(:sha256, "authz-test-operator-token") |> Base.encode64()
      live_session = %{"screening_operator" => operator}
      drain_authorization(tracer)

      if events(view) != [] do
        socket = %Phoenix.LiveView.Socket{
          view: view,
          router: ClayWeb.Router,
          endpoint: ClayWeb.Endpoint,
          assigns: %{__changed__: %{}, current_scope: scope},
          private: %{lifecycle: view.__live__().lifecycle}
        }

        assert {:cont, socket} =
                 ClayWeb.Authorization.on_mount(
                   :live,
                   %{"slug" => project.id},
                   live_session,
                   socket
                 )

        assert_receive {:authorization, [_actor, _action, _resource]}, 1000
        [hook] = socket.private.lifecycle.handle_event

        for event <- events(view) do
          drain_authorization(tracer)
          assert {:cont, _} = hook.function.(event, %{}, socket)
          assert_receive {:authorization, [_actor, :write, _resource]}, 1000
        end
      end
    end
  end

  test "all project event clauses deny a stale owner before touching resources", %{
    scope: scope,
    project: project,
    tracer: tracer
  } do
    new_owner = Clay.AccountsFixtures.user_fixture()

    Clay.Repo.get!(Record, project.id)
    |> Ecto.Changeset.change(tenant_id: new_owner.tenant_id)
    |> Clay.Repo.update!()

    socket = %Phoenix.LiveView.Socket{
      endpoint: ClayWeb.Endpoint,
      assigns: %{__changed__: %{}, current_scope: scope, project: project}
    }

    :erlang.trace(self(), true, [:call, {:tracer, tracer}])
    before = File.read!(Clay.Project.main_path(project))
    events = events(ClayWeb.ProjectLive)
    assert length(events) > 50
    assert "backend" in events

    for event <- events do
      assert {:noreply, denied} = ClayWeb.ProjectLive.handle_event(event, %{}, socket)
      assert {:redirect, %{to: "/"}} = denied.redirected
      assert_receive {:authorization, [^scope, :write, ^project]}, 1000
    end

    assert File.read!(Clay.Project.main_path(project)) == before
  end

  @tag spec: ["clay.project_access.persisted_ownership"]
  test "connected event hook denies ownership changes before edit hooks write files", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    before = File.read!(Clay.Project.main_path(project))
    other = Clay.AccountsFixtures.user_fixture()

    Clay.Repo.get!(Record, project.id)
    |> Ecto.Changeset.change(tenant_id: other.tenant_id)
    |> Clay.Repo.update!()

    # Fake an edit on the normal scene, which has no reset button.
    assert {:error, {:redirect, %{to: "/"}}} =
             render_click(view, "scene_reset", %{})

    assert File.read!(Clay.Project.main_path(project)) == before
  end

  @tag spec: ["clay.project_access.tenant_boundary"]
  test "file and MCP requests deny another tenant's UUID", %{
    conn: conn,
    project: project,
    scope: scope
  } do
    other = Clay.AccountsFixtures.user_fixture()
    other_conn = log_in_user(conn, other)
    assert get(other_conn, "/files/#{project.id}/#{project.main}").status == 404
    assert {:error, {:redirect, %{to: "/"}}} = live(other_conn, "/p/#{project.id}")
    assert %{isError: true} = Clay.MCP.Tools.call("scene", %{}, project.id, Scope.for_user(other))
    assert %{isError: false} = Clay.MCP.Tools.call("scene", %{}, project.id, scope)
  end

  test "targeted print component events deny a stale owner before starting work", %{
    conn: conn,
    project: project,
    scope: scope,
    tracer: tracer
  } do
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    test = self()

    Clay.Jobs.start(project.id, "export", fn _ ->
      send(test, {:export_waiting, self()})

      receive do
        :finish -> {:error, "Previous export failed"}
      end
    end)

    # The drain claims and starts the job over several queries, which can
    # take longer than assert_receive's 100 ms default under CI load.
    start_supervised!({Task, fn -> Oban.drain_queue(queue: :pipeline) end})
    assert_receive {:export_waiting, job}, to_timeout(second: 15)
    on_exit(fn -> send(job, :finish) end)
    ref = Process.monitor(job)
    view |> element("#print-button") |> render_click()
    send(job, :finish)
    assert_receive {:DOWN, ^ref, :process, ^job, :normal}, to_timeout(second: 15)
    assert has_element?(view, "#export-body")
    other = Clay.AccountsFixtures.user_fixture()

    Clay.Repo.get!(Record, project.id)
    |> Ecto.Changeset.change(tenant_id: other.tenant_id)
    |> Clay.Repo.update!()

    before = Clay.Jobs.list(project.id)
    user_id = scope.user.id
    :erlang.trace(view.pid, true, [:call, {:tracer, tracer}])

    # The finished package has no Retry control. Fake a stale targeted event after revocation.
    assert {:error, {:redirect, %{to: "/"}}} =
             view |> with_target("#export-body") |> render_click("export_again", %{})

    assert_receive {:authorization, [%Scope{user: %{id: ^user_id}}, :write, ^project]}, 1000
    assert Clay.Jobs.list(project.id) == before
  end

  test "every event-bearing LiveComponent checks ownership", %{
    project: project,
    scope: scope,
    tracer: tracer
  } do
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])
    other = Clay.AccountsFixtures.user_fixture()

    Clay.Repo.get!(Record, project.id)
    |> Ecto.Changeset.change(tenant_id: other.tenant_id)
    |> Clay.Repo.update!()

    modules = Application.spec(:clay, :modules)

    components =
      Enum.filter(modules, fn module ->
        Code.ensure_loaded!(module)

        function_exported?(module, :__live__, 0) and module.__live__().kind == :component and
          function_exported?(module, :handle_event, 3)
      end)

    assert components != []

    for component <- components, event <- events(component) do
      socket = %Phoenix.LiveView.Socket{
        endpoint: ClayWeb.Endpoint,
        assigns: %{__changed__: %{}, current_scope: scope, project: project}
      }

      assert {:noreply, denied} = component.handle_event(event, %{}, socket)
      assert {:redirect, %{to: "/"}} = denied.redirected
      assert_receive {:authorization, [^scope, :write, ^project]}, 1000
    end
  end

  defp drain_authorization(tracer) do
    ref = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _, ^ref}
    :sys.get_state(tracer)

    receive do
      {:authorization, _} -> drain_authorization(tracer)
    after
      0 -> :ok
    end
  end

  defp events(view) do
    Code.ensure_loaded!(view)

    source =
      view.module_info(:compile)[:source]
      |> List.to_string()
      |> File.read!()
      |> Code.string_to_quoted!()

    {_ast, names} =
      Macro.prewalk(source, [], fn
        {kind, _, [head | _]} = ast, names when kind in [:def, :defp] ->
          case event_head(head) do
            {name, _, [event | _]}
            when name in [
                   :handle_event,
                   :handle_project_event,
                   :handle_operator_event,
                   :handle_export_event
                 ] and is_binary(event) ->
              {ast, [event | names]}

            _ ->
              {ast, names}
          end

        ast, names ->
          {ast, names}
      end)

    Enum.uniq(names)
  end

  defp event_head({:when, _, [head | _]}), do: head
  defp event_head(head), do: head
end
