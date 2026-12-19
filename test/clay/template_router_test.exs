defmodule Clay.TemplateRouterTest do
  # shared: application config hosted, template_router, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :agent

  alias Clay.{Chat, History, Projects, Templates, TemplateRouter}
  alias Clay.ScreeningFakes, as: Fake

  setup do
    workspace = Application.fetch_env!(:clay, :workspace)
    router = Application.fetch_env(:clay, :template_router)
    tmp = Path.join(System.tmp_dir!(), "clay-router-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :template_router, enabled: true)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, workspace)

      case router do
        {:ok, value} -> Application.put_env(:clay, :template_router, value)
        :error -> Application.delete_env(:clay, :template_router)
      end

      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    :ok
  end

  test "asks one fixed question per template with the message only as state" do
    parent = self()

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:request, Jason.decode!(body)})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(Fake.jev_templates()))
    end

    text = "A 2x1 gridfinity bin for my calipers"
    TemplateRouter.route(text, jev: [api_key: "fake-key", plug: plug])

    assert_receive {:request, body}
    assert body["state"] == %{"message" => text}
    names = Enum.map(Templates.list(), & &1["name"])
    assert Enum.sort(Map.keys(body["questions"])) == Enum.sort(names)
    refute Jason.encode!(body["questions"]) =~ "calipers"
  end

  test "offers the best template at or above the threshold, else the agent" do
    jev = Fake.endpoint(Fake.jev_templates(%{"gridfinity_bin" => 0.93, "drawer_insert" => 0.85}))

    assert {:template, %{"name" => "gridfinity_bin", "title" => "Gridfinity bin"}, 0.93} =
             TemplateRouter.route("a gridfinity bin", jev: jev)

    assert :agent = TemplateRouter.route("a gridfinity bin", jev: jev, threshold: 0.95)

    assert :agent =
             TemplateRouter.route("a lamp shade", jev: Fake.endpoint(Fake.jev_templates()))
  end

  test "any failure goes to the agent and is measured as an error" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:clay, :template_router, :route]])
    on_exit(fn -> :telemetry.detach(ref) end)

    for jev <- [
          Fake.endpoint(%{}, 500),
          Fake.endpoint(Fake.jev()),
          [api_key: nil]
        ] do
      assert :agent = TemplateRouter.route("a gridfinity bin", jev: jev)

      assert_received {[:clay, :template_router, :route], ^ref, %{score: nil},
                       %{outcome: :error, template: nil}}
    end

    jev = Fake.endpoint(Fake.jev_templates(%{"hook" => 0.9}))
    TemplateRouter.route("a hook for my cleat wall", jev: jev)

    assert_received {[:clay, :template_router, :route], ^ref, %{score: 0.9},
                     %{outcome: :template, template: "hook"}}
  end

  test "routes only the first text message of a project's chat" do
    {:ok, project} = Projects.create("Router")
    Chat.append(project, :user, text: "a hook")
    assert TemplateRouter.route?(project, [])
    refute TemplateRouter.route?(project, ["photo.jpg"])
    refute TemplateRouter.route?(%{project | agent_sessions: %{"claude" => "s1"}}, [])

    Application.put_env(:clay, :template_router, enabled: false)
    refute TemplateRouter.route?(project, [])

    Application.put_env(:clay, :template_router, enabled: true)
    Chat.notify(project, text: "Started a new claude conversation.", level: "info")
    assert TemplateRouter.route?(project, [])

    # Hosted control can't make the template it would offer; the agent can.
    hosted = Application.fetch_env(:clay, :hosted)
    Application.put_env(:clay, :hosted, true)

    try do
      refute TemplateRouter.route?(project, [])
    after
      with {:ok, value} <- hosted, do: Application.put_env(:clay, :hosted, value)
      if hosted == :error, do: Application.delete_env(:clay, :hosted)
    end

    {:ok, made} = Projects.create("Router made")
    Chat.append(made, :user, text: "a bin next to it")
    assert TemplateRouter.route?(made, [])
    {:ok, _} = History.checkpoint(made, "Added Gridfinity bin", "user")
    refute TemplateRouter.route?(made, []), "routed with a design already made"

    for kind <- [:assistant, :tool, :template, :user] do
      {:ok, project} = Projects.create("Router #{kind}")
      Chat.append(project, :user, text: "a hook")
      Chat.append(project, kind, text: "earlier")
      refute TemplateRouter.route?(project, []), "routed after a #{kind} entry"
    end
  end

  test "an offer stays open until a message, reply or tool call follows it" do
    offer = %{"id" => "o", "kind" => "template"}
    status = %{"id" => "s", "kind" => "status"}

    assert TemplateRouter.open_offer?([%{"id" => "u", "kind" => "user"}, offer, status], "o")
    refute TemplateRouter.open_offer?([status], "o")
    refute TemplateRouter.open_offer?([%{"id" => "o", "kind" => "user"}], "o")

    for kind <- ~w(user assistant tool) do
      refute TemplateRouter.open_offer?([offer, status, %{"id" => "x", "kind" => kind}], "o")
    end
  end

  test "no templates falls back to the agent and records the routing error" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:clay, :template_router, :route]])
    on_exit(fn -> :telemetry.detach(ref) end)

    assert :agent =
             TemplateRouter.route("a hook",
               templates: [],
               jev: [plug: fn _ -> flunk("no templates must not call Jev") end]
             )

    assert_received {[:clay, :template_router, :route], ^ref, %{score: nil},
                     %{outcome: :error, template: nil}}
  end
end
