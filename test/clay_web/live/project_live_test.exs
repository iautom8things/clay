defmodule ClayWeb.ProjectLiveTest do
  # The workspace is app config, so tests that swap it can't run alongside each other.
  # shared: application config codex_app_server_binary, codex_app_server_probe, hosted, sandbox and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  alias Clay.{History, Projects}

  @png <<0x89, "PNG", "\r\n", 0x1A, "\n">>

  # Its own workspace per test and per run: other checkouts run these tests at the same time.
  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_project_live_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    dir = Path.join(tmp, "zt_live")
    File.mkdir_p!(Path.join(dir, ".clay/out/variants"))
    File.write!(Path.join(dir, "zt_live.scad"), "cube(10);\n")
    # A manifest, so mounting doesn't start a render.
    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      ~s({"version": 1, "objects": [], "negatives": [], "collisions": []})
    )

    File.write!(Path.join(dir, ".clay/out/variants/1_1.png"), @png)
    File.write!(Path.join(dir, ".clay/out/views.png"), @png)
    %{project: Projects.get!("zt_live"), dir: dir}
  end

  # views.png newer than the files and the manifest: a revision takes it as its thumbnail
  # instead of rendering one in the background.
  defp views_fresh(dir) do
    old = System.os_time(:second) - 30
    for f <- ["zt_live.scad", ".clay/out/scene.json"], do: File.touch!(Path.join(dir, f), old)
  end

  defp chat(dir, entries) do
    lines =
      for {e, i} <- Enum.with_index(entries),
          do: [Jason.encode!(Map.put(e, "id", "#{i + 1}")), "\n"]

    File.write!(Path.join(dir, ".clay/chat.jsonl"), lines)
  end

  @tag spec: "clay.drafting_views.live_updates"
  test "a partial manifest left by a dead render is drawn again, not left rendering", %{
    conn: conn,
    dir: dir,
    project: project
  } do
    partial =
      ~s({"version": 2, "rendering": true, "objects": [], "negatives": [], "collisions": []})

    # While a render holds the lock, the partial is live: the page says so and
    # starts no render of its own.
    File.write!(Path.join(dir, ".clay/out/scene.json"), partial)
    owner = self()

    holder =
      start_supervised!(
        {Task,
         fn ->
           Clay.Assembly.while_idle(project, fn ->
             send(owner, :held)

             receive do
               :release -> :ok
             end
           end)
         end}
      )

    assert_receive :held
    {:ok, live_render, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(live_render, "#viewer[data-rendering=true]")
    ref = Process.monitor(holder)
    send(holder, :release)
    assert_receive {:DOWN, ^ref, :process, ^holder, _}

    # With nothing holding the lock the render died with its page, so the next
    # visit draws the scene again and then stops rendering.
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#viewer[data-rendering=true]")
    render_async(view, 60_000)
    refute match?(%{"rendering" => true}, Clay.Assembly.manifest(project))
    assert has_element?(view, "#viewer[data-rendering=false]")
  end

  @tag spec: "clay.drafting_rule.send_survives_reconnect"
  test "blank sends report that nothing went out without clearing the field", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")

    for text <- ["", " \n "] do
      view |> element("#composer-form") |> render_submit(%{"text" => text})
      assert_push_event(view, "composer:not_sent", %{})
      refute_push_event(view, "composer:sent", %{})
    end
  end

  @tag spec: "clay.drafting_rule.send_survives_reconnect"
  test "known send failures clear pending delivery but an uncertain reply does not", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    caller = self()

    for reason <- [:history_not_saved, :submission_interrupted] do
      start_supervised!(
        {Task,
         fn ->
           assert {:ok, _} = Registry.register(Clay.AgentRegistry, project.id, nil)
           send(caller, :reply_ready)

           receive do
             {:"$gen_call", from, request} ->
               assert elem(request, 0) == :message
               Registry.unregister(Clay.AgentRegistry, project.id)
               GenServer.reply(from, {:error, reason})
           end
         end},
        id: reason
      )

      assert_receive :reply_ready, 1_000
      view |> element("#composer-form") |> render_change(%{"text" => "Make the walls 2 mm"})
      view |> element("#composer-form") |> render_submit(%{"text" => "Make the walls 2 mm"})

      if reason == :history_not_saved,
        do: assert_push_event(view, "composer:not_sent", %{}),
        else: refute_push_event(view, "composer:not_sent", %{})

      refute_push_event(view, "composer:sent", %{})
      assert has_element?(view, "#composer", "Make the walls 2 mm")
    end
  end

  test "Before edits and History read the browser's clock, not the server's", %{
    conn: conn,
    project: project,
    dir: dir
  } do
    views_fresh(dir)
    conn = put_connect_params(conn, %{"tz_offset" => 345})
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")

    # Any edit from the phone saves a version first. Fake an id absent from the viewer.
    render_hook(view, "toggle_visible", %{"id" => "nope"})
    [%{"n" => n, "at" => at, "label" => label}] = History.list(project)

    {:ok, stamped, _} = DateTime.from_iso8601(at)
    nepal = stamped |> DateTime.add(345, :minute) |> DateTime.to_naive()
    # The label's clock is read just before the version is stamped.
    clocks =
      for t <- [nepal, NaiveDateTime.add(nepal, -1, :minute)], do: Calendar.strftime(t, "%H:%M")

    assert label in Enum.map(clocks, &"Before edits (#{&1})")

    view |> element("#menu-history") |> render_click()
    render_async(view, 5_000)
    view |> element("#revision-#{n} button") |> render_click()

    assert view
           |> element("#revision-detail-#{n}", Calendar.strftime(nepal, "%b %-d, %H:%M"))
           |> has_element?()
  end

  test "hosted composer keystrokes admit once and mounting admits nothing", %{
    conn: conn,
    project: project
  } do
    original = Application.get_env(:clay, :sandbox)
    hosted = Application.get_env(:clay, :hosted)
    key = Application.get_env(:clay, :session_signing_key)
    {_state, config} = Clay.SandboxAPI.start()
    Application.put_env(:clay, :sandbox, config)
    Application.put_env(:clay, :hosted, true)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    on_exit(fn ->
      if original,
        do: Application.put_env(:clay, :sandbox, original),
        else: Application.delete_env(:clay, :sandbox)

      if is_nil(hosted),
        do: Application.delete_env(:clay, :hosted),
        else: Application.put_env(:clay, :hosted, hosted)

      if key,
        do: Application.put_env(:clay, :session_signing_key, key),
        else: Application.delete_env(:clay, :session_signing_key)
    end)

    now = DateTime.utc_now()

    {:ok, account} =
      Clay.Usage.configure_account(
        project.tenant_id,
        :pro,
        DateTime.add(now, -60),
        DateTime.shift(now, month: 1)
      )

    {:ok, _} =
      Clay.Usage.grant(
        project.tenant_id,
        :allowance,
        750,
        "composer",
        account.period_start,
        account.period_end
      )

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#composer[data-speculate=true]")
    assert Clay.Repo.aggregate(Clay.Sandbox.Attempt, :count) == 0
    element(view, "#composer") |> render_hook("sandbox_keystroke", %{})
    element(view, "#composer") |> render_hook("sandbox_keystroke", %{})
    assert Clay.Repo.aggregate(Clay.Sandbox.Attempt, :count) == 1
  end

  test "usage statuses render in the transcript and a backend change keeps newly saved usage", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")

    counts =
      Clay.Agent.Usage.claude(%{
        "input_tokens" => 100,
        "cache_creation_input_tokens" => 200,
        "cache_read_input_tokens" => 300,
        "output_tokens" => 40
      })
      |> Map.put("estimated_cost_usd", 0.017)

    usage =
      Clay.Agent.Usage.record(
        project.slug,
        "claude",
        Clay.Agent.Usage.put(Clay.Agent.Usage.new(), :turn, counts)
        |> Clay.Agent.Usage.put_runtime(%{payer: :api_key})
      )

    assert has_element?(
             view,
             "#chat-entries .kc-usage-estimate p",
             "100 input, 200 cache write, 300 cache read, 40 output"
           )

    assert has_element?(view, "#chat-entries .kc-status", "API key · estimated cost $0.02")
    assert has_element?(view, "#chat-entries .kc-usage-estimate:not([open])")
    view |> element("#menu-agent-codex") |> render_click()
    assert Projects.get!(project.slug).agent_usage == [usage]

    {:ok, reloaded, _html} = live(conn, ~p"/p/zt_live")
    assert has_element?(reloaded, "#chat-entries .kc-status", "API key · estimated cost $0.02")
  end

  @tag spec: "clay.agent_runtime.usage_line"
  test "a plan turn shows an API equivalent and discloses its precise estimate and source", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")

    state =
      Clay.Agent.Usage.new()
      |> Clay.Agent.Usage.put(:turn, %{
        "ordinary_input" => 100,
        "cache_write" => 200,
        "cache_read" => 300,
        "output" => 40,
        "estimated_cost_usd" => 0.017
      })
      |> Clay.Agent.Usage.put_runtime(%{model: "claude-haiku-5-5", payer: :plan})
      |> Clay.Agent.Usage.put_plan(%{
        source: "claude",
        label: "Claude plan",
        window: "seven_day",
        used_percent: 4.0,
        resets_at: DateTime.add(DateTime.utc_now(), 3, :day)
      })

    Clay.Agent.Usage.record(project.slug, "claude", state)

    for view <- [view, elem(live(conn, ~p"/p/zt_live"), 1)] do
      assert has_element?(
               view,
               "#chat-entries .kc-usage .kc-status",
               "Claude plan · 7-day window 4% used, resets "
             )

      refute has_element?(view, "#chat-entries .kc-status", "$0.017000")
      assert has_element?(view, "#chat-entries .kc-status", "API equivalent $0.02")

      assert has_element?(
               view,
               "#chat-entries .kc-usage-estimate:not([open]) summary",
               "API-equivalent estimate, not billed"
             )

      assert has_element?(view, "#chat-entries .kc-usage-estimate p", "$0.017000")

      assert has_element?(
               view,
               "#chat-entries .kc-usage-estimate p",
               "Claude Code reported estimate"
             )
    end
  end

  @tag spec: "clay.agent_runtime.codex_probe"
  test "Codex usage records the cached plan and refreshes in the background", %{
    project: project,
    dir: dir,
    conn: conn
  } do
    originals =
      for key <- [:codex_app_server_binary, :codex_app_server_probe],
          do: {key, Application.fetch_env(:clay, key)}

    home = System.get_env("CODEX_HOME")
    scenario = System.get_env("CODEX_PROBE_SCENARIO")
    System.put_env("CODEX_HOME", dir)
    System.put_env("CODEX_PROBE_SCENARIO", "ok")

    Application.put_env(
      :clay,
      :codex_app_server_binary,
      Path.expand("../../fixtures/codex/app_server.py", __DIR__)
    )

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env(originals)
      if home, do: System.put_env("CODEX_HOME", home), else: System.delete_env("CODEX_HOME")

      if scenario,
        do: System.put_env("CODEX_PROBE_SCENARIO", scenario),
        else: System.delete_env("CODEX_PROBE_SCENARIO")
    end)

    Clay.CodexProbeTestHelper.warm()
    System.put_env("CODEX_PROBE_SCENARIO", "signed_out")
    caller = self()

    Application.put_env(:clay, :codex_app_server_probe, fn opts ->
      send(caller, {:refresh_started, self()})

      receive do
        :release -> Clay.Agent.Codex.AppServer.probe(opts)
      end
    end)

    usage = Clay.Agent.Usage.record(project.slug, "codex", Clay.Agent.Usage.new())

    assert %{
             "payer" => "plan",
             "plan" => %{
               "source" => "codex",
               "used_percent" => 76,
               "window" => "weekly",
               "resets_at" => resets_at
             }
           } = usage

    assert {:ok, _, _} = DateTime.from_iso8601(resets_at)
    assert List.last(Projects.get!(project.slug).agent_usage)["plan"] == usage["plan"]
    {:ok, view, _} = live(conn, ~p"/p/zt_live")

    assert has_element?(
             view,
             "#chat-entries .kc-usage .kc-status",
             "ChatGPT plan · weekly window 76% used, resets "
           )

    assert has_element?(
             view,
             "#chat-entries .kc-usage-estimate summary",
             "API-equivalent estimate, not billed"
           )

    assert_receive {:refresh_started, task}
    send(task, :release)
    assert_receive {:codex_probe, ^dir}, 5_000
    assert Clay.Agent.Codex.AppServer.plan() == nil
  end

  @tag spec: "clay.agent_runtime.codex_probe"
  test "Codex API-key usage keeps billed cost on the line", %{
    project: project,
    dir: dir,
    conn: conn
  } do
    original = Application.fetch_env(:clay, :codex_app_server_binary)
    home = System.get_env("CODEX_HOME")
    scenario = System.get_env("CODEX_PROBE_SCENARIO")
    System.put_env("CODEX_HOME", dir)
    System.put_env("CODEX_PROBE_SCENARIO", "api_key")

    Application.put_env(
      :clay,
      :codex_app_server_binary,
      Path.expand("../../fixtures/codex/app_server.py", __DIR__)
    )

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env([{:codex_app_server_binary, original}])
      if home, do: System.put_env("CODEX_HOME", home), else: System.delete_env("CODEX_HOME")

      if scenario,
        do: System.put_env("CODEX_PROBE_SCENARIO", scenario),
        else: System.delete_env("CODEX_PROBE_SCENARIO")
    end)

    Clay.CodexProbeTestHelper.warm()
    usage = Clay.Agent.Usage.record(project.slug, "codex", Clay.Agent.Usage.new())
    assert usage["payer"] == "api_key"
    assert usage["plan"] == nil
    {:ok, view, _} = live(conn, ~p"/p/zt_live")

    assert has_element?(
             view,
             "#chat-entries .kc-usage .kc-status",
             "API key · estimated cost unknown"
           )

    assert has_element?(view, "#chat-entries .kc-usage-estimate:not([open])")
  end

  test "an open question with picture options comes after the closing text of its turn", %{
    project: project,
    conn: conn,
    dir: dir
  } do
    chat(dir, [
      %{"kind" => "user", "text" => "a holder for my tape"},
      %{
        "kind" => "question",
        "text" => "Which lock?",
        "options" => [
          %{
            "label" => "Tongue",
            "image" => ".clay/out/variants/1_1.png",
            "detail" => "No screws."
          },
          %{"label" => "Screws", "image" => ".clay/out/variants/missing.png"},
          %{"label" => "Clip", "image" => ".clay/out/variants/1_1.png"},
          "Neither",
          %{"label" => "Magnets", "detail" => "Lift straight off."}
        ]
      },
      %{"kind" => "assistant", "text" => "Closing words about the lock."}
    ])

    {:ok, view, html} = live(conn, ~p"/p/zt_live")

    [before, question] = String.split(html, ~s(id="open-question"), parts: 2)
    assert before =~ "Closing words about the lock."
    refute question =~ "Closing words about the lock."

    # Three pictures in one row that scrolls, then the text options as rows; all live.
    assert view |> element("#open-question [data-picks]") |> has_element?()

    assert html
           |> LazyHTML.from_document()
           |> LazyHTML.query("#open-question [data-picks] button[phx-value-answer]")
           |> Enum.count() == 3

    # A phone has no hover: a text option's detail is on the button.
    assert view
           |> element(~s|#open-question button[phx-value-answer="Magnets"]|, "Lift straight off.")
           |> has_element?()

    assert view
           |> element(
             ~s|#open-question img[src^="/files/#{project.id}/.clay/out/variants/1_1.png"]|
           )
           |> has_element?()

    assert view
           |> element(~s|#open-question button[phx-value-answer="Neither"]:not([disabled])|)
           |> has_element?()

    assert view
           |> element(~s|#open-question button[phx-value-answer="Screws"]:not([disabled])|)
           |> has_element?()
  end

  test "an answered question stays in the log, disabled, with its answer marked", %{
    conn: conn,
    dir: dir
  } do
    chat(dir, [
      %{"kind" => "question", "text" => "Which lock?", "options" => ["Tongue", "Screws"]},
      %{"kind" => "assistant", "text" => "Pick one."},
      %{"kind" => "user", "text" => "Screws"}
    ])

    {:ok, view, _html} = live(conn, ~p"/p/zt_live")

    refute view |> element("#open-question") |> has_element?()
    refute view |> element("#question-1 button") |> has_element?()

    assert view
           |> element(~s|#question-1 [data-answer="Screws"][data-picked="true"]|)
           |> has_element?()

    assert view
           |> element(~s|#question-1 [data-answer="Tongue"][data-picked="false"]|)
           |> has_element?()
  end

  test "the History sheet lists versions newest first and saves one", %{
    conn: conn,
    project: project,
    dir: dir
  } do
    views_fresh(dir)
    {:ok, _} = History.checkpoint(project, "First try", "agent")
    File.write!(Path.join(dir, "zt_live.scad"), "cube(12);\n")
    views_fresh(dir)

    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    # The menu is a popover that opens in the browser; its items are in the page.
    assert has_element?(view, "button[aria-label=Menu][popovertarget=project-menu]")
    view |> element("#menu-history") |> render_click()
    render_async(view, 5_000)

    assert view |> element("#revision-1", "First try") |> has_element?()

    view |> form("[id^=history-save]", %{"label" => "Bigger cube"}) |> render_submit()
    render_async(view, 5_000)
    assert view |> element("#history-list li:first-child", "Bigger cube") |> has_element?()
    assert view |> element("#toast", "Saved as version 2") |> has_element?()

    view |> element("#revision-1 button") |> render_click()
    assert has_element?(view, "#history-restore[phx-click=history_restore][phx-value-n='1']")
    refute has_element?(view, "#history-confirm")

    # The toast floats on the sheet's edge whichever tab is open.
    assert view |> element("#toast[data-place=float]") |> has_element?()
    view |> element("#history-sheet button[aria-label=Close]") |> render_click()
    view |> element("#tab-objects") |> render_click()
    assert view |> element("#toast[data-place=float]", "Saved as version 2") |> has_element?()
  end

  test "a question that replaces the open one tells the page to reveal it", %{
    conn: conn,
    dir: dir
  } do
    chat(dir, [
      %{"kind" => "question", "text" => "Which lock?", "options" => ["Tongue", "Screws"]}
    ])

    {:ok, view, _html} = live(conn, ~p"/p/zt_live")

    # As a desktop session's ask_user arrives: no closing text or turn end follows it.
    send(
      view.pid,
      {:chat,
       %{
         "id" => "9",
         "kind" => "question",
         "text" => "Which colour?",
         "options" => ["Red", "Blue"]
       }}
    )

    assert view |> element("#open-question", "Which colour?") |> has_element?()
    assert_push_event(view, "chat:question", %{})
  end

  test "the trace card marks the tools already in the scene and adds only the others", %{
    conn: conn,
    dir: dir
  } do
    trace = Path.join(dir, ".clay/traces/1700000000000")
    File.mkdir_p!(trace)

    outline = fn id, points ->
      %{
        "id" => id,
        "points" => points,
        "centroid" => [0, 0],
        "bbox_mm" => [20, 14],
        "touches_edge" => false
      }
    end

    File.write!(
      Path.join(trace, "outlines.json"),
      Jason.encode!(%{
        "objects" => [
          outline.("t1", [[-10.0004, -5.0], [10.0, -5.0], [0.0, 8.66]]),
          outline.("t2", [[0.0, 0.0], [30.0, 0.0], [30.0, 4.0]])
        ],
        "warnings" => []
      })
    )

    # t1 went in earlier, from this card or by the agent, before a reload.
    File.write!(
      Path.join(dir, ".clay/scene.json"),
      Jason.encode!(%{
        "version" => 1,
        "objects" => [
          %{
            "id" => "main",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "zt_live.scad"}
          },
          %{
            "id" => "chisel",
            "name" => "Chisel",
            "role" => "fixture",
            "source" => %{
              "type" => "outline",
              "points" => [[-10.0, -5.0], [10.0, -5.0], [0.0, 8.66]]
            }
          }
        ]
      })
    )

    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    view |> element("#tab-objects") |> render_click()
    view |> element("#tab-media") |> render_click()
    assert view |> element("#trace-show", "1 in the scene") |> has_element?()

    view |> element("#trace-show") |> render_click()
    assert view |> element("#trace-t1", "In the scene") |> has_element?()
    refute view |> element("#trace-t1 input[type=checkbox]") |> has_element?()
    assert view |> element("#trace-t2 input[type=checkbox][checked]") |> has_element?()
    assert view |> element("#trace-add", "Add 1 fixture") |> has_element?()
  end

  test "a 0/1 parameter is a switch, and a number a slider", %{conn: conn, dir: dir} do
    File.write!(Path.join(dir, "zt_live.scad"), """
    /* [Size] */
    width = 60; // [5:0.5:300]
    lock = 1; // [0:1:1]

    cube(width);
    """)

    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    view |> element("#tab-objects") |> render_click()
    view |> element("#tab-tune") |> render_click()

    assert view |> element(~s|input[type=hidden][name=lock][value="0"]|) |> has_element?()

    assert view
           |> element(~s|input[type=checkbox][name=lock][value="1"][checked]|)
           |> has_element?()

    assert view
           |> element("#param-width[phx-hook] input[type=range][name=width]")
           |> has_element?()
  end

  # show_user (Clay.MCP.Tools.View): selects here, and hands the view and the tab to the
  # viewer hook, which keeps the tab while the user types. A tab already open isn't sent.
  test "the agent's show_user selects, and passes the view and a new tab to the viewer", %{
    conn: conn,
    project: project
  } do
    [%{id: id} | _] = Clay.Scene.load(project).objects
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    ref = make_ref()
    camera = %{"azimuth" => 30, "elevation" => 20, "distance" => 200}

    send(
      view.pid,
      {:show_user, %{"select" => id, "camera" => camera, "tab" => "tune"}, self(), ref}
    )

    assert_receive {:shown, ^ref}, 1000
    assert_push_event(view, "viewer:select", %{id: ^id}, 1000)
    assert_push_event(view, "viewer:show", %{"camera" => ^camera, "tab" => "tune"}, 1000)

    send(view.pid, {:show_user, %{"explode" => 0.5, "tab" => "chat"}, self(), ref})
    assert_push_event(view, "viewer:show", %{"explode" => 0.5, "tab" => nil}, 1000)
  end

  describe "the shell" do
    defp query(path), do: URI.decode_query(URI.parse(path).query || "")

    test "the tab, the selection and the open sheet live in the URL", %{
      conn: conn,
      project: project
    } do
      [%{id: id} | _] = Clay.Scene.load(project).objects
      {:ok, view, _html} = live(conn, ~p"/p/zt_live?tab=objects&sel=#{id}")

      assert has_element?(view, "#tab-objects[aria-selected=true]")
      assert_push_event(view, "viewer:select", %{id: ^id}, 1000)

      view |> element("#tab-objects") |> render_click()
      view |> element("#tab-tune") |> render_click()
      assert query(assert_patch(view, 1000)) == %{"tab" => "tune", "sel" => id}

      view |> element("#menu-history") |> render_click()
      render_async(view, 5_000)

      assert query(assert_patch(view, 1000)) == %{
               "tab" => "tune",
               "sel" => id,
               "sheet" => "history"
             }

      assert has_element?(view, "#history-sheet")
    end

    test "a name from the namer reaches the header and the tab", %{
      conn: conn,
      project: project
    } do
      {:ok, view, _html} = live(conn, ~p"/p/zt_live")
      Projects.update(project, title: "Halloween critters")
      send(view.pid, {:project, :renamed})
      assert has_element?(view, ".shell-title-name", "Halloween critters")
      assert page_title(view) =~ "Halloween critters"
    end

    @tag spec: "clay.studio_composition.feature_ownership"
    test "modal sheets sit beside the chat sheet, so their scrim covers the header", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/p/zt_live")
      assert has_element?(view, "#project > #chat-image-sheet")
      refute has_element?(view, "#project-sheet .k-sheet-root")
    end

    test "a reload opens the sheet in the URL, and unknown values fall back", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/p/zt_live?sheet=history&tab=nope&sel=ghost")
      render_async(view, 5_000)
      assert has_element?(view, "#history-sheet")
      assert has_element?(view, "#tab-chat[aria-selected=true]")
      assert query(assert_patch(view)) == %{"sheet" => "history"}
    end

    test "the header menu groups the rare things; New conversation starts immediately", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/p/zt_live")

      for id <-
            ~w(menu-history menu-plugins menu-render menu-agent-claude menu-new-chat project-theme),
          do: assert(has_element?(view, "#project-menu ##{id}"))

      assert has_element?(view, "#menu-agent-claude[aria-checked=true]")
      assert has_element?(view, "#menu-new-chat[phx-click*=reset_chat]")
      refute has_element?(view, "#confirm-new-chat")
      view |> element("#menu-new-chat") |> render_click()
      assert view |> element("#toast", "Started a new conversation") |> has_element?()
    end

    @tag spec: "clay.studio_shell.toasts"
    test "a toast leaves a standing error flash for the person to dismiss", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/p/zt_live")
      render_hook(view, "take_parts", %{"confirm" => "nope"})
      assert has_element?(view, "#flash-error", "Preview the draft parts again.")
      view |> element("#menu-new-chat") |> render_click()
      assert has_element?(view, "#flash-error", "Preview the draft parts again.")
      assert has_element?(view, "#toast", "Started a new conversation")
    end

    @tag spec: "clay.studio_feedback.pending"
    test "jobs show as activity pills; a failed one stays until dismissed", %{
      conn: conn,
      project: project
    } do
      {:ok, view, _html} = live(conn, ~p"/p/zt_live")
      id = Clay.Jobs.start(project.id, "export", fn _ -> {:error, "no parts"} end)
      Clay.Jobs.update(id, stage: "slicing", fraction: 0.5)

      assert view
             |> element("#job-#{id}[data-state=working]", "Making the print files")
             |> has_element?()

      assert view |> element("#job-#{id}", "50%") |> has_element?()

      [token] =
        view
        |> element("#job-#{id}")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-job-progress")

      Clay.Jobs.update(id, stage: "slicing", fraction: 0.55)
      assert has_element?(view, "#job-#{id}[data-job-progress]", "55%")
      refute has_element?(view, "#job-#{id}[data-job-progress='#{token}']")

      assert %{cancelled: 1} = Oban.drain_queue(queue: :pipeline)

      assert view
             |> element("#job-#{id}[data-state=failed]", "Making the print files failed")
             |> has_element?()

      assert view |> element("#job-#{id} button[aria-label=Dismiss]") |> has_element?()
      # The reason is one tap away (Why?), not only in a tooltip a phone never shows.
      assert view
             |> element("#job-#{id} button[aria-controls=job-#{id}-why]", "Why?")
             |> has_element?()

      assert view |> element("#job-#{id}-why[hidden]", "no parts") |> has_element?()
      view |> element("#job-#{id} button[aria-label=Dismiss]") |> render_click()
      refute has_element?(view, "#job-#{id}")
    end

    @tag spec: "clay.print_flow.errors"
    test "earlier export errors fold up and Why explains support clearance after reload", %{
      conn: conn,
      project: project
    } do
      {:ok, view, _} = live(conn, ~p"/p/zt_live")

      message =
        "lid is 214 x 236 mm. With 8 mm on each side for supports, it doesn't fit the X1C's usable 244 x 244 mm bed. Check the supports or change the print orientation."

      first = Clay.Jobs.start(project.id, "export", fn _ -> {:error, message} end)
      assert %{cancelled: 1} = Oban.drain_queue(queue: :pipeline)

      assert has_element?(
               view,
               "#job-#{first}-reason[aria-expanded=false][aria-controls=job-#{first}-why]"
             )

      assert has_element?(
               view,
               "#operation-entries > #job-#{first} .shell-why",
               "8 mm on each side for supports"
             )

      second =
        Clay.Jobs.start(project.id, "export", fn _ ->
          {:error, message <> " /private/tools.json"}
        end)

      assert %{cancelled: 1} = Oban.drain_queue(queue: :pipeline)
      assert has_element?(view, "#earlier-exports:not([open]) #job-#{first}")
      assert has_element?(view, "#operation-entries > #job-#{second}")
      refute has_element?(view, "#job-#{second}-why", "tools.json")
      assert has_element?(view, "#job-failures", "1 failed operation")

      Clay.Jobs.start(project.id, "export", fn _ -> {:ok, "7 plates"} end)
      assert %{success: 1} = Oban.drain_queue(queue: :pipeline)
      refute has_element?(view, "#job-failures")
      {:ok, reloaded, _} = live(conn, ~p"/p/zt_live")
      assert has_element?(reloaded, "#earlier-exports:not([open]) summary", "(2)")

      assert has_element?(
               reloaded,
               "#earlier-exports #job-#{first}-why",
               "8 mm on each side for supports"
             )

      reloaded |> element("#job-#{first}-dismiss") |> render_click()
      refute has_element?(reloaded, "#job-#{first}")
      assert has_element?(reloaded, "#earlier-exports #job-#{second}")
    end

    test "a failed render keeps the last good version and says so", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/p/zt_live")
      send(view.pid, {:render_error, "line 3: unknown variable"})

      assert view
             |> element("#job-failures", "1 failed operation")
             |> has_element?()

      view |> element("#render-error-card button[aria-label=Dismiss]") |> render_click()
      refute has_element?(view, "#render-error-card")
      refute has_element?(view, "#job-failures")
    end
  end

  # A test deletes its workspace once History.settle returns, so the picture
  # the page draws after its own render must be finished by then.
  @tag :openscad
  @tag spec: "clay.history.settle"
  test "History.settle waits for the picture the page draws after its render", %{
    conn: conn,
    dir: dir
  } do
    # Without a manifest, mounting renders, then draws views.png in the background.
    File.rm!(Path.join(dir, ".clay/out/scene.json"))
    File.rm!(Path.join(dir, ".clay/out/views.png"))
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    render_async(view, to_timeout(minute: 1))

    assert :ok = History.settle()
    assert File.regular?(Path.join(dir, ".clay/out/views.png"))
  end

  test "duplicate copies an object beside it, keeping its settings", %{
    conn: conn,
    project: project
  } do
    {:ok, _} =
      Clay.Scene.put_object(project, %{
        "id" => "tape",
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]},
        "clearance" => 0.8
      })

    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    view |> element("#tab-objects") |> render_click()
    view |> element("#row-tape [phx-click=select]") |> render_click()
    view |> element("#object-menu [phx-click*=duplicate]") |> render_click()

    assert %{name: "tape copy", clearance: 0.8, transform: %{"translate" => [20, 0, 0]}} =
             Clay.Scene.get(Clay.Scene.load(project), "tape_2")
  end

  test "duplicating a part copies its volumes, pinned to the copy", %{
    conn: conn,
    project: project
  } do
    box = %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]}
    hole = %{"type" => "primitive", "shape" => "cylinder", "d" => 6, "h" => 3.2}

    {:ok, _} =
      Clay.Scene.add_objects(project, [
        %{"id" => "stand", "name" => "Stand", "role" => "part", "source" => box},
        %{
          "id" => "stand_hole",
          "name" => "Hole",
          "role" => "volume",
          "volume" => %{"kind" => "carve"},
          "parent" => "stand",
          "source" => hole
        }
      ])

    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    view |> element("#tab-objects") |> render_click()
    view |> element("#row-stand [phx-click=select]") |> render_click()
    view |> element("#object-menu [phx-click*=duplicate]") |> render_click()

    scene = Clay.Scene.load(project)
    assert %{name: "Stand copy"} = Clay.Scene.get(scene, "stand_2")
    assert %{parent: "stand_2", name: "Hole"} = Clay.Scene.get(scene, "stand_2_hole")
    assert view |> element("#toast", "Duplicated Stand") |> has_element?()
  end

  test "delete acts at once and its Undo brings the object back", %{
    conn: conn,
    project: project,
    dir: dir
  } do
    {:ok, _} =
      Clay.Scene.put_object(project, %{
        "id" => "tape",
        "name" => "Tape",
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      })

    views_fresh(dir)
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    view |> element("#tab-objects") |> render_click()
    view |> element("#row-tape [phx-click=select]") |> render_click()
    view |> element("#delete-tape") |> render_click()

    refute Clay.Scene.get(Clay.Scene.load(project), "tape")
    assert view |> element("#toast", "Deleted Tape") |> has_element?()

    view |> element("#toast-undo") |> render_click()
    render_async(view, 60_000)
    assert Clay.Scene.get(Clay.Scene.load(project), "tape")
    assert has_element?(view, "#toast-undo", "Redo")
  end

  test "the trace sheet opens before anything was traced", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    view |> element("#tab-objects") |> render_click()
    view |> element("#tab-media") |> render_click()
    view |> element("#trace-show") |> render_click()

    assert view |> element("#trace-sheet", "Take a photo of the mat") |> has_element?()
    refute has_element?(view, "#trace-add")
  end

  test "the print file reads the exporter's messages in words and the objects' names", %{
    conn: conn,
    dir: dir,
    project: project
  } do
    File.mkdir_p!(Path.join(dir, "export"))
    {:ok, _} = Clay.Scene.update_object(project, "main", %{"name" => "Feeder main"})

    report = %{
      "input_hash" => Clay.Export.input_hash(project),
      "printer_id" => "x1c",
      "plates" => [],
      "file" => "export/zt_live.3mf",
      "issues" => [
        %{
          "severity" => "warning",
          "message" => "print_extras: main changed since print_extras ran: run it again."
        },
        %{
          "severity" => "warning",
          "message" => "Plate 1 (Feeder main) needs 6 filament changes."
        }
      ]
    }

    File.write!(Path.join(dir, "export/report.json"), Jason.encode!(report))
    Clay.Test.PlatesFixture.cache!(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_live?sheet=export")

    ready = view |> element("#print-ready") |> render()
    assert ready =~ "Feeder main changed since saved extras ran"
    refute ready =~ "print_extras"
    # A name already in the message stays as it is, though its id is a word in it.
    assert has_element?(view, "#export-body", "Plate 1 (Feeder main) needs")
  end

  describe "the Texture panel" do
    # A rendered STL of 12 facets for the default part, so paint can be kept.
    defp rendered(project) do
      stl = Clay.Assembly.stl_path(project, "main")
      File.mkdir_p!(Path.dirname(stl))

      File.write!(stl, [
        String.duplicate(" ", 80),
        <<12::little-32>>,
        String.duplicate(<<0>>, 600)
      ])
    end

    test "opens on the part, previews each change and keeps the paint as a selection", %{
      conn: conn,
      project: project
    } do
      rendered(project)
      {:ok, view, _html} = live(conn, ~p"/p/zt_live")

      view |> element("#quick-texture") |> render_click()
      assert has_element?(view, "#texture-panel[data-object=main]")

      assert_push_event(view, "viewer:texture", %{
        on: true,
        object: "main",
        base: "main",
        params: %{pattern: "knurl"}
      })

      view |> element("button[phx-value-category=geometric]") |> render_click()
      view |> element("#swatch-hex") |> render_click()

      assert_push_event(view, "viewer:texture", %{
        params: %{pattern: "hex", scale: 6},
        tile: %{url: url}
      })

      assert url =~ "/plugin-files/texture/textures/preview/hex.png"

      view |> form("#texture-form") |> render_change(%{"_target" => ["depth"], "depth" => "1.1"})
      assert_push_event(view, "viewer:texture", %{params: %{depth: 1.1}})

      view
      |> form("#texture-form")
      |> render_change(%{"_target" => ["direction"], "direction" => "in"})

      assert_push_event(view, "viewer:texture", %{params: %{direction: "in"}})

      assert has_element?(view, "#texture-form input[name=keep_clear]")

      view |> element("#texture-paint-start") |> render_click()
      assert_push_event(view, "viewer:texture", %{tool: "brush"})

      strokes = [%{"add" => true, "dabs" => [[1, 2, 3, 2, 0, 0, 1]]}]

      render_hook(view, "viewer:texture_paint", %{
        "object" => "main",
        "triangles" => [0, 1],
        "strokes" => strokes
      })

      [file] = Path.wildcard(Clay.Project.path(project, "selections/*.json"))
      assert %{"triangles" => [0, 1], "strokes" => ^strokes} = Jason.decode!(File.read!(file))

      view |> element("#texture-close") |> render_click()
      refute has_element?(view, "#texture-panel")
      assert_push_event(view, "viewer:texture", %{on: false})
    end

    test "the agent's show_user opens it preset", %{conn: conn, project: project} do
      rendered(project)
      {:ok, view, _html} = live(conn, ~p"/p/zt_live")
      ref = make_ref()

      preset = %{
        "pattern" => "hex",
        "depth" => 0.4,
        "region" => %{"include" => [%{"side" => "sides"}]}
      }

      send(
        view.pid,
        {:show_user, %{"texture" => %{"object" => "main", "params" => preset}}, self(), ref}
      )

      assert_receive {:shown, ^ref}

      assert_push_event(view, "viewer:texture", %{
        params: %{pattern: "hex", depth: 0.4, top: 60, bottom: 60}
      })

      assert has_element?(view, "#swatch-hex[aria-pressed=true]")
      send(view.pid, {:show_user, %{"texture" => false}, self(), ref})
      assert_receive {:shown, ^ref}
      refute has_element?(view, "#texture-panel")
    end

    test "another plugin run keeps its banner while the panel sits open; only its own run hides it",
         %{conn: conn, project: project} do
      rendered(project)
      {:ok, view, _html} = live(conn, ~p"/p/zt_live")

      id = Clay.Jobs.start(project.id, "plugin", fn _ -> {:ok, "unused"} end)
      Clay.Jobs.update(id, stage: "Surface texture: Subdividing", fraction: 0.4)
      assert has_element?(view, "#job-#{id}")

      view |> element("#quick-texture") |> render_click()
      assert has_element?(view, "#texture-panel")
      assert has_element?(view, "#job-#{id}")
    end

    @tag :openscad
    test "apply is a texture plugin_run: the chat card, Undo, and a rerun when it reopens", %{
      conn: conn,
      dir: dir
    } do
      File.rm!(Path.join(dir, ".clay/out/scene.json"))
      {:ok, view, _html} = live(conn, ~p"/p/zt_live")
      render_async(view, 60_000)

      view |> element("#quick-texture") |> render_click()

      view
      |> form("#texture-form")
      |> render_change(%{"_target" => ["keep_clear"], "keep_clear" => "false"})

      view |> form("#texture-form") |> render_submit()

      Oban.Testing.assert_enqueued(
        [repo: Clay.Repo, worker: Clay.Jobs.Worker, queue: :pipeline],
        to_timeout(second: 15)
      )

      Oban.drain_queue(queue: :pipeline)
      html = render_async(view, 60_000)
      assert html =~ "Textured"
      refute has_element?(view, "#texture-panel")

      [run] = Clay.Plugins.runs(Clay.Projects.get!("zt_live"))
      assert %{"plugin" => "texture", "status" => "ok", "source" => "user"} = run
      assert run["args"]["params"]["pattern"] == "knurl"
      assert run["args"]["params"]["keep_clear"] == false

      view |> element("#quick-texture") |> render_click()
      assert render(view) =~ "already textured: changes redo it"
      assert_push_event(view, "viewer:texture", %{base: "main_src"})
    end
  end

  @tag spec: "clay.studio_feedback.hot_path_reads"
  test "reconnect restores durable draft and live payload supplies unpersisted text", %{
    conn: conn,
    project: project
  } do
    alias Clay.Chat
    Chat.begin_turn(project)
    Chat.delta(project, "Saved draft")
    {:ok, view, _} = live(conn, ~p"/p/zt_live")
    assert has_element?(view, "#chat-draft", "Saved draft")
    send(view.pid, {:chat_draft, "Saved draft plus latest characters"})
    assert has_element?(view, "#chat-draft", "Saved draft plus latest characters")

    reply = Chat.reply(project, "Final answer")
    assert has_element?(view, "#chat-#{reply["id"]}", "Final answer")
    refute has_element?(view, "#chat-draft")
  end

  @tag spec: "clay.studio_composition.feature_ownership"
  test "reconnect rebuilds interrupted jobs, chat and an open question from Postgres", %{
    conn: conn,
    project: project
  } do
    alias Clay.{Chat, Jobs}
    user = Chat.append(project, :user, text: "Saved request")
    tool = Chat.append(project, :tool, name: "scene", summary: "Saved scene")
    Chat.begin_turn(project)
    Chat.delta(project, "Saved partial answer")
    Chat.recover_turns()
    partial = Enum.find(Chat.history(project), & &1["interrupted"])
    question = Chat.append(project, :question, text: "Which size?", options: ["Small", "Large"])
    id = Jobs.start(project.id, "export", fn _ -> {:ok, "unused"} end)
    Jobs.take_callback(id)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :pipeline)
    assert :ok = Chat.export(project)
    File.rm!(Clay.Project.path(project, "chat.jsonl"))

    for _ <- 1..2 do
      {:ok, view, _} = live(conn, ~p"/p/zt_live")
      assert has_element?(view, "#chat-#{user["id"]}")
      assert has_element?(view, "#chat-#{partial["id"]}", "Saved partial answer")
      assert has_element?(view, "#job-#{id}")
      assert has_element?(view, "#job-#{id}-why", "Start the action again")
      assert has_element?(view, "#open-question-text", question["text"])
      assert tool in Chat.history(project)
      monitor = Process.monitor(view.pid)
      GenServer.stop(view.pid)
      assert_receive {:DOWN, ^monitor, :process, _, :normal}
    end
  end
end
