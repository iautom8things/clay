defmodule ClayWeb.ProjectModelTest do
  # shared: application config codex_app_server_binary, codex_app_server_probe, hosted, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration

  import Phoenix.LiveViewTest
  import Clay.FakeAgentCLI
  alias Clay.{Agent, Chat, Project, Projects}

  @moduletag :tmp_dir
  @moduletag spec: "clay.model_choice.project"
  setup :register_and_log_in_local_owner

  setup %{tmp_dir: tmp} do
    originals =
      for key <- [:workspace, :claude, :codex, :hosted],
          do: {key, Application.fetch_env(:clay, key)}

    Application.put_env(:clay, :workspace, tmp)
    env = for key <- ~w(CODEX_HOME CLAUDE_CONFIG_DIR), do: {key, System.get_env(key)}

    for {key, folder} <- [{"CODEX_HOME", ".codex"}, {"CLAUDE_CONFIG_DIR", ".claude"}] do
      dir = Path.join(tmp, folder)
      File.mkdir_p!(dir)
      System.put_env(key, dir)
    end

    File.write!(
      Path.join(tmp, ".codex/config.toml"),
      "model = \"gpt-6-astra\"\nmodel_reasoning_effort = \"medium\"\n"
    )

    File.write!(
      Path.join(tmp, ".claude/settings.json"),
      Jason.encode!(%{"modelSettings" => %{"claude-opus-5-5" => %{"effortLevel" => "xhigh"}}})
    )

    on_exit(fn ->
      for {key, value} <- env do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end

      restore_env(originals)
      Clay.History.settle()
    end)

    for slug <- ~w(model_one model_two) do
      File.mkdir_p!(Path.join(tmp, "#{slug}/.clay/out"))
      File.write!(Path.join(tmp, "#{slug}/main.scad"), "cube(10);\n")

      File.write!(
        Path.join(tmp, "#{slug}/.clay/out/scene.json"),
        ~s({"version":1,"objects":[],"negatives":[],"collisions":[]})
      )
    end

    %{project: Projects.get!("model_one"), other: Projects.get!("model_two")}
  end

  test "Codex picker shows models returned by app-server", %{conn: conn} do
    original = Application.fetch_env(:clay, :codex_app_server_binary)

    Application.put_env(
      :clay,
      :codex_app_server_binary,
      Path.expand("../../fixtures/codex/app_server.py", __DIR__)
    )

    on_exit(fn -> restore_env([{:codex_app_server_binary, original}]) end)

    Clay.CodexProbeTestHelper.warm()
    {:ok, view, _} = live(conn, ~p"/p/model_one")
    view |> element("#menu-agent-codex") |> render_click()
    assert has_element?(view, "#agent-model option[value='test-model']", "Test Model")
  end

  test "Codex picker loads immediately and updates when the probe returns", %{conn: conn} do
    original = Application.fetch_env(:clay, :codex_app_server_probe)
    home = System.fetch_env!("CODEX_HOME")
    caller = self()

    Application.put_env(:clay, :codex_app_server_probe, fn opts ->
      send(caller, {:picker_probe, self()})

      receive do
        :release ->
          Clay.Agent.Codex.AppServer.probe(
            Keyword.put(opts, :binary, Path.expand("../../fixtures/codex/app_server.py", __DIR__))
          )
      end
    end)

    Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")
    on_exit(fn -> restore_env([{:codex_app_server_probe, original}]) end)
    {:ok, view, _} = live(conn, ~p"/p/model_one")
    view |> element("#menu-agent-codex") |> render_click()
    assert has_element?(view, "#agent-model option[value='gpt-6.1-sol']")
    assert_receive {:picker_probe, task}
    send(task, :release)
    assert_receive {:codex_probe, ^home}, 5_000
    send(view.pid, {:codex_probe, home})
    assert has_element?(view, "#agent-model option[value='test-model']")
  end

  for {backend, label} <- [
        {"codex", "Default (GPT-6 Astra · Medium)"},
        {"claude", "Default (Opus 5.5 · Medium)"}
      ] do
    test "#{backend} Default names the effective CLI configuration", %{
      conn: conn,
      project: project
    } do
      {:ok, view, _} = live(conn, ~p"/p/model_one")
      view |> element("#menu-agent-#{unquote(backend)}") |> render_click()
      assert has_element?(view, "#agent-model option[value='']", unquote(label))
      assert Projects.get!(project.id).agent_settings == %{}
    end
  end

  @tag spec: "clay.agent_runtime.isolation"
  test "claude Default names the model its last Default turn ran", %{conn: conn, project: p} do
    Projects.update(p,
      agent_usage: [%{"backend" => "claude", "model" => "claude-haiku-5-5", "default" => true}]
    )

    {:ok, view, _} = live(conn, ~p"/p/model_one")
    view |> element("#menu-agent-claude") |> render_click()
    assert has_element?(view, "#agent-model option[value='']", "Default (Haiku 5.5 · Medium)")
  end

  for {backend, model} <- [{"claude", "claude-haiku-5-5"}, {"codex", "gpt-6-luna"}] do
    test "#{backend} keeps its choice after reload and sends it on new and resumed turns", %{
      conn: conn,
      tmp_dir: tmp,
      project: project,
      other: other
    } do
      backend = unquote(backend)
      model = unquote(model)
      start_supervised!({Agent, project.id})
      Chat.subscribe(Project.key(project))
      comments_cli(tmp, backend)
      {:ok, view, _} = live(conn, ~p"/p/model_one")
      view |> element("#menu-agent-#{backend}") |> render_click()

      if backend == "codex" do
        view |> form("#agent-model-form", %{"model" => "gpt-6.1-sol"}) |> render_change()
        view |> element("#agent-effort-ultra") |> render_click()
        assert has_element?(view, "#agent-effort-ultra[aria-pressed=true]")
      end

      view |> form("#agent-model-form", %{"model" => model}) |> render_change()
      view |> element("#agent-effort-low") |> render_click()
      assert has_element?(view, "#agent-settings-fields.space-y-4 > #agent-model-form")
      assert has_element?(view, "#agent-settings-fields.space-y-4 > #agent-effort-field")
      assert has_element?(view, "#agent-choice", "Low")
      assert has_element?(view, "#chat-entries .kc-status", "Switched the agent to")

      assert Projects.get!(other.id).agent_settings == %{}

      assert Projects.get!(project.id).agent_settings == %{
               backend => %{"model" => model, "effort" => "low"}
             }

      alternate = if backend == "claude", do: "codex", else: "claude"
      view |> element("#menu-agent-#{alternate}") |> render_click()
      assert has_element?(view, "#chat-panel .kc-dock #agent-choice")
      view |> element("#menu-agent-#{backend}") |> render_click()
      assert has_element?(view, "#agent-effort-low[aria-pressed=true]")

      meta = project |> Project.path("project.json") |> File.read!() |> Jason.decode!()
      refute Map.has_key?(meta, "agent_settings")

      File.write!(
        Project.path(project, "project.json"),
        Jason.encode!(Map.put(meta, "agent_settings", %{backend => %{"model" => "forged"}}))
      )

      {:ok, reloaded, _} = live(conn, ~p"/p/model_one")
      assert has_element?(reloaded, "#agent-model option[value='#{model}'][selected]")
      assert has_element?(reloaded, "#agent-effort-low[aria-pressed=true]")

      for turn <- 1..2 do
        assert :ok = Agent.send_message(project.id, "Reply ok without tools.")
        comment_ready()
        args = File.read!(Path.join(tmp, "comment_prompt_#{turn}")) |> String.split("\n")
        assert model in args

        assert if(backend == "claude",
                 do: "low" in args,
                 else: ~s(model_reasoning_effort="low") in args
               )

        if turn == 2 do
          assert if(backend == "claude", do: "--resume" in args, else: "resume" in args)
        end

        # A setting changed in flight must not relabel this turn's usage.
        if turn == 2, do: reloaded |> element("#agent-effort-high") |> render_click()
        events = agent_turn(backend, [], "Ok.")

        events =
          if backend == "claude",
            do:
              List.replace_at(
                events,
                -1,
                Map.put(done(backend), "usage", %{"input_tokens" => 100, "output_tokens" => 10})
              ),
            else: Enum.reject(events, &(&1["type"] == "thread.started"))

        comment_end(tmp, turn, backend, events)
        assert_receive {:agent, :idle}, 60_000
        [usage | _] = Projects.get!(project.id).agent_usage |> Enum.reverse()
        assert usage["model"] == model
        assert usage["effort"] == "low"
        assert has_element?(reloaded, "#chat-entries .kc-usage-estimate p", "Low.")
        assert has_element?(reloaded, "#chat-entries .kc-usage-estimate p", "Tokens:")
      end

      assert has_element?(
               reloaded,
               "#chat-entries .kc-status",
               "It takes effect on the next turn."
             )

      reloaded |> form("#agent-model-form", %{"model" => ""}) |> render_change()
      assert Projects.get!(project.id).agent_settings == %{}
    end
  end

  test "the model form does not recover old values on rejoin", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/p/model_one")
    assert has_element?(view, "#agent-model-form[phx-auto-recover=ignore]")
  end

  test "Codex Default records and prices the built command across resumes and a config change",
       %{conn: conn, project: project, tmp_dir: tmp} do
    start_supervised!({Agent, project.id})
    Chat.subscribe(Project.key(project))
    comments_cli(tmp, "codex")
    {:ok, view, _} = live(conn, ~p"/p/model_one")
    view |> element("#menu-agent-codex") |> render_click()

    for {turn, model, effort, cost} <- [
          {1, "gpt-6-astra", "medium", 0.0015},
          {2, "gpt-6-astra", "medium", 0.0015},
          {3, "gpt-6.1-terra", "high", 0.00015}
        ] do
      assert :ok = Agent.send_message(project.id, "Reply ok without tools.")
      comment_ready()
      args = File.read!(Path.join(tmp, "comment_prompt_#{turn}")) |> String.split("\n")
      assert model in args
      assert ("model_reasoning_effort=" <> Jason.encode!(effort)) in args
      if turn > 1, do: assert("resume" in args)

      if turn == 2,
        do:
          File.write!(
            Path.join(tmp, ".codex/config.toml"),
            "model = \"gpt-6.1-terra\"\nmodel_reasoning_effort = \"high\"\n"
          )

      comment_end(tmp, turn, "codex", [
        %{"type" => "item.completed", "item" => %{"type" => "agent_message", "text" => "Ok."}},
        %{
          "type" => "turn.completed",
          "usage" => %{"input_tokens" => turn * 100, "output_tokens" => turn * 10}
        }
      ])

      assert_receive {:agent, :idle}, 60_000
      usage = Projects.get!(project.id).agent_usage |> List.last()
      assert usage["model"] == model
      assert usage["effort"] == effort
      assert_in_delta usage["estimated_cost_usd"], cost, 1.0e-10

      # Codex doesn't say who pays yet, so its dollars stay an unbilled estimate.
      assert has_element?(
               view,
               "#chat-entries .kc-usage-estimate p",
               Clay.Agent.Usage.format_cost(cost)
             )

      assert Projects.get!(project.id).agent_settings == %{}
    end
  end

  test "replaying current choices preserves effort without writing or posting a status", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/model_one")
    view |> form("#agent-model-form", %{"model" => "claude-haiku-5-5"}) |> render_change()
    view |> element("#agent-effort-high") |> render_click()
    render_async(view)
    history = Chat.history(project)
    settings = Projects.get!(project.id).agent_settings
    handler = "model-noop-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:clay, :repo, :query],
        &__MODULE__.record_project_write/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    for event <- [:model, :effort, :default] do
      case event do
        :model ->
          view |> form("#agent-model-form", %{"model" => "claude-haiku-5-5"}) |> render_change()

        :effort ->
          view |> element("#agent-effort-high") |> render_click()

        :default ->
          view |> form("#agent-model-form", %{"model" => ""}) |> render_change()
          assert_received {:project_write, :choice}
          assert_received {:project_write, :card}
          history = Chat.history(project)
          view |> form("#agent-model-form", %{"model" => ""}) |> render_change()
          assert Chat.history(project) == history
      end

      refute_received {:project_write, _}

      if event != :default do
        assert Projects.get!(project.id).agent_settings == settings
        assert Chat.history(project) == history
      end
    end
  end

  test "a change in either tab refreshes the backend, model and effort in the other", %{
    conn: conn
  } do
    {:ok, first, _} = live(conn, ~p"/p/model_one")
    {:ok, second, _} = live(conn, ~p"/p/model_one")
    first |> element("#menu-agent-codex") |> render_click()
    assert has_element?(second, "#menu-agent-codex[aria-checked=true]")
    first |> form("#agent-model-form", %{"model" => "gpt-6-luna"}) |> render_change()
    first |> element("#agent-effort-low") |> render_click()
    assert has_element?(second, "#agent-model option[value='gpt-6-luna'][selected]")
    assert has_element?(second, "#agent-effort-low[aria-pressed=true]")
    second |> element("#menu-agent-claude") |> render_click()
    second |> form("#agent-model-form", %{"model" => "claude-haiku-5-5"}) |> render_change()
    second |> element("#agent-effort-high") |> render_click()
    assert has_element?(first, "#menu-agent-claude[aria-checked=true]")
    assert has_element?(first, "#agent-model option[value='claude-haiku-5-5'][selected]")
    assert has_element?(first, "#agent-effort-high[aria-pressed=true]")
  end

  def record_project_write(_event, _measurements, %{query: query}, owner) do
    if String.starts_with?(query, ~s(UPDATE "projects")) do
      kind = if String.contains?(query, ~s("card_read_at")), do: :card, else: :choice
      send(owner, {:project_write, kind})
    end
  end

  test "invalid settings get a plain error and hosted hides and refuses choices", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/model_one")
    # Fake a model the select does not offer to prove refusal.
    render_click(view, "agent_model", %{"model" => "--bad"})
    assert has_element?(view, "[role=status]", "Choose a model from the list.")
    assert Projects.get!(project.id).agent_settings == %{}
    # Fake a list where the effort button can only send a string.
    render_click(view, "agent_effort", %{"effort" => ["high"]})
    assert Projects.get!(project.id).agent_settings == %{}

    Application.put_env(:clay, :hosted, true)

    html =
      Phoenix.LiveViewTest.render_component(&ClayWeb.Project.Header.header/1,
        project: project,
        objects: [],
        agent: :idle
      )

    doc = LazyHTML.from_fragment(html)

    assert LazyHTML.filter(doc, "#agent-settings-sheet, #agent-choice, #menu-agent-settings")
           |> LazyHTML.to_tree() == []

    # A page opened before hosted mode still has its picker. The server refuses its change.
    view |> form("#agent-model-form", model: "claude-haiku-5-5") |> render_change()
    assert Projects.get!(project.id).agent_settings == %{}
  end

  test "effort selector stays visible on Default, unified sheet switches harness, and live catalog refreshes open picker",
       %{conn: conn, project: project} do
    {:ok, view, _} = live(conn, ~p"/p/model_one")

    # Effort is visible even when Model is Default ("").
    assert has_element?(view, "#agent-effort-field")
    assert has_element?(view, "#agent-effort-high")
    view |> element("#agent-effort-high") |> render_click()
    assert Projects.get!(project.id).agent_settings == %{"claude" => %{"effort" => "high"}}

    assert has_element?(
             view,
             "#chat-entries .kc-switch-divider .kc-status",
             "Switched the agent to"
           )

    # Unified picker inside #agent-settings-sheet switches harness without touching the menu.
    assert has_element?(view, "#agent-backend-codex")
    view |> element("#agent-backend-codex") |> render_click()
    assert Projects.get!(project.id).agent_backend == "codex"
    assert has_element?(view, "#agent-choice", "Codex")

    # Live catalog update notifications refresh the open picker immediately.
    send(view.pid, {:catalog_updated, "antigravity"})
    assert has_element?(view, "#agent-choice")
  end

  test "switching mid-turn shows Running vs Next turn and supports Use next turn and Interrupt and switch",
       %{conn: conn, project: project, tmp_dir: tmp} do
    start_supervised!({Agent, project.id})
    Chat.subscribe(Project.key(project))
    comments_cli(tmp, "claude")

    {:ok, view, _} = live(conn, ~p"/p/model_one")
    assert :ok = Agent.send_message(project.id, "Start a slow turn")
    comment_ready()

    view |> element("#agent-backend-codex") |> render_click()
    assert has_element?(view, "#agent-running-vs-next", "Running:")
    assert has_element?(view, "#agent-running-vs-next", "Next turn:")
    assert has_element?(view, "#composer-switch-prompt")
    assert has_element?(view, "#composer-switch-next", "Use next turn")
    assert has_element?(view, "#composer-switch-interrupt", "Interrupt and switch")

    view |> element("#composer-switch-next") |> render_click()
    refute has_element?(view, "#composer-switch-prompt")
    assert Projects.get!(project.id).agent_backend == "codex"

    # Switch again mid-turn and choose Interrupt and switch.
    view |> element("#agent-effort-high") |> render_click()
    assert has_element?(view, "#composer-switch-interrupt")
    view |> element("#composer-switch-interrupt") |> render_click()
    assert_receive {:agent, :idle}, 30_000
    assert Projects.get!(project.id).agent_backend == "codex"
    assert Projects.get!(project.id).agent_settings == %{"codex" => %{"effort" => "high"}}
  end
end
