defmodule ClayWeb.TurnActivityLiveTest do
  # The workspace is app config.
  # shared: application config chatgpt, claude, hosted, local and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest, except: [has_element?: 2, has_element?: 3, element: 2]
  import Clay.FakeAgentCLI

  # Flush pending batches directly; StudioTurnTest keeps the real cadence proof.
  defp await_turn(view) do
    case :sys.get_state(view.pid).socket.assigns.turn_stream_timer do
      {_, token} ->
        send(view.pid, {:turn_stream_flush, token})
        render(view)

      nil ->
        :ok
    end
  end

  defp has_element?(view, selector, text \\ nil) do
    await_turn(view)
    Phoenix.LiveViewTest.has_element?(view, selector, text)
  end

  defp element(view, selector) do
    await_turn(view)
    Phoenix.LiveViewTest.element(view, selector)
  end

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay-activity-live-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    workspace = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    dir = Path.join(tmp, "zt_activity")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "zt_activity.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      ~s({"version": 1, "objects": [], "negatives": [], "collisions": []})
    )

    user = %{
      "id" => "1",
      "kind" => "user",
      "text" => "A flexi bat",
      "at" => "2026-10-16T10:00:00Z"
    }

    File.write!(Path.join(dir, ".clay/chat.jsonl"), [Jason.encode!(user), "\n"])

    on_exit(fn ->
      Application.put_env(:clay, :workspace, workspace)
      Clay.History.settle()
      File.rm_rf(tmp)
    end)

    %{project: Clay.Projects.get!("zt_activity")}
  end

  @tag spec: "clay.studio_feedback.queued_turn"
  test "queued Send keeps the active card and its next-turn receipt survives reconnect", %{
    conn: conn,
    project: p
  } do
    held_turn(p)
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    [started] = Enum.filter(Clay.Chat.history(p), &(&1["kind"] == "turn_start"))
    card = "#chat-activity-#{started["id"]}"
    assert has_element?(view, "#{card} .kc-turn[data-state=working]")
    Clay.Chat.append(p, :tool, name: "Read", summary: "lid.scad")
    view |> form("#composer-form", text: "Make the lid easier to open") |> render_submit()
    queued = Clay.Chat.history(p) |> Enum.filter(&(&1["kind"] == "user")) |> List.last()
    assert queued["queued"]
    Clay.Chat.append(p, :assistant, text: "Checking the hinge first")
    Clay.Chat.append(p, :tool, name: "Edit", summary: "lid.scad")
    assert has_element?(view, "#chat-#{queued["id"]} .kc-user-note", "Queued for the next turn")
    assert Enum.count(LazyHTML.query(LazyHTML.from_fragment(render(view)), ".kc-turn-card")) == 1
    {:ok, connected, _} = live(conn, ~p"/p/#{p.id}")
    assert chat_ids(connected) == chat_ids(view)
    assert has_element?(connected, "#{card} .kc-rawlog-name", "Edit")

    Clay.Agent.stop_turn(p.id)
    queued_id = queued["id"]
    assert_receive {:agent, :idle}, 5_000
    assert :ok = Clay.Agent.send_queued_now(p.id, queued_id)
    assert_receive {:chat, %{"kind" => "turn_start", "requests" => [^queued_id]}}, 5_000

    for page <- [view, connected] do
      assert has_element?(page, "#{card} .kc-turn[data-state=done]")
      assert has_element?(page, "#chat-#{queued_id} .kc-user-note", "Started next turn")

      assert Enum.count(LazyHTML.query(LazyHTML.from_fragment(render(page)), ".kc-turn-card")) ==
               2
    end

    Clay.Agent.stop_turn(p.id)
    assert_receive {:agent, :idle}, 5_000
    assert :idle = Clay.Agent.status(p.id)
    {:ok, reloaded, _} = live(conn, ~p"/p/#{p.id}")
    assert has_element?(reloaded, "#chat-#{queued_id} .kc-user-note", "Started next turn")
    assert chat_ids(reloaded) == chat_ids(view)
  end

  for {reply, answer, picked?} <- [
        {:composer, "A removable lid, please", false},
        {:composer, "Hinged", true},
        {:option, "Hinged", true}
      ] do
    @tag spec: "clay.studio_feedback.queued_turn"
    test "queued #{reply} reply #{inspect(answer)} answers live before the CLI settles", %{
      conn: conn,
      project: p
    } do
      held_turn(p)
      {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
      [started] = Enum.filter(Clay.Chat.history(p), &(&1["kind"] == "turn_start"))
      card = "#chat-activity-#{started["id"]}"

      question =
        Clay.Chat.append(p, :question, text: "Which lid?", options: ["Hinged", "Sliding"])

      assert has_element?(view, "#open-question")

      case unquote(reply) do
        :composer ->
          view |> form("#composer-form", text: unquote(answer)) |> render_submit()

        :option ->
          view |> element("#open-question [phx-value-answer='Hinged']") |> render_click()
      end

      queued = Clay.Chat.history(p) |> Enum.filter(&(&1["kind"] == "user")) |> List.last()
      assert queued["queued"] == true
      assert queued["text"] == unquote(answer)
      assert :running = Clay.Agent.status(p.id)
      refute has_element?(view, "#open-question")
      state = if unquote(picked?), do: "picked", else: "typed"
      assert has_element?(view, "#question-#{question["id"]}[data-state=#{state}]")
      assert has_element?(view, "#{card} .kc-turn[data-state=working]")

      assert has_element?(
               view,
               "#chat-#{queued["id"]}:not([hidden]) .kc-user-note",
               "Queued for the next turn"
             )

      assert has_element?(view, "#chat-#{queued["id"]} .kc-bubble") == not unquote(picked?)
      refute has_element?(view, "#open-question")

      Clay.Chat.append(p, :tool, name: "Read", summary: "lid.scad")
      assert has_element?(view, "#{card} .kc-rawlog-name", "Read")
      {:ok, connected, _} = live(conn, ~p"/p/#{p.id}")
      assert reply_snapshot(connected, question, queued) == reply_snapshot(view, question, queued)
      assert has_element?(connected, "#{card} .kc-turn[data-state=working]")

      assert Enum.count(LazyHTML.query(LazyHTML.from_fragment(render(view)), ".kc-turn-card")) ==
               1

      Clay.Agent.stop_turn(p.id)
      queued_id = queued["id"]
      assert_receive {:agent, :idle}, 5_000
      assert :ok = Clay.Agent.send_queued_now(p.id, queued_id)
      assert_receive {:chat, %{"kind" => "turn_start", "requests" => [^queued_id]}}, 5_000

      for page <- [view, connected] do
        assert has_element?(page, "#{card} .kc-turn[data-state=done]")

        assert has_element?(
                 page,
                 "#chat-#{queued_id}:not([hidden]) .kc-user-note",
                 "Started next turn"
               )

        refute has_element?(page, "#open-question")
      end

      Clay.Agent.stop_turn(p.id)
      assert_receive {:agent, :idle}, 5_000
      {:ok, reloaded, _} = live(conn, ~p"/p/#{p.id}")
      assert reply_snapshot(reloaded, question, queued) == reply_snapshot(view, question, queued)
    end
  end

  @tag spec: "clay.studio_feedback.question_closes"
  test "Dismiss closes the open question in every tab and after reload, and sends nothing", %{
    conn: conn,
    project: p
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    {:ok, other, _} = live(conn, ~p"/p/#{p.id}")
    question = Clay.Chat.append(p, :question, text: "What next?", options: ["Racks", "Export"])
    assert has_element?(view, "#open-question")
    assert has_element?(other, "#open-question")

    view |> element("#open-question-dismiss") |> render_click()

    for page <- [view, other] do
      refute has_element?(page, "#open-question")
      assert has_element?(page, "#question-#{question["id"]}[data-state=dismissed]")
    end

    {:ok, reloaded, _} = live(conn, ~p"/p/#{p.id}")
    refute has_element?(reloaded, "#open-question")
    assert has_element?(reloaded, "#question-#{question["id"]}[data-state=dismissed]")

    assert [%{"text" => "A flexi bat"}] =
             Enum.filter(Clay.Chat.history(p), &(&1["kind"] == "user"))
  end

  @tag spec: "clay.studio_feedback.question_closes"
  test "the next turn closes a question nobody answered, live and after reload", %{
    conn: conn,
    project: p
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    queued = Clay.Chat.append(p, :user, text: "Make the handle flat", images: [], queued: true)
    question = Clay.Chat.append(p, :question, text: "What next?", options: ["Racks", "Export"])
    assert has_element?(view, "#open-question")

    Clay.Chat.append(p, :turn_start, requests: [queued["id"]])

    refute has_element?(view, "#open-question")
    assert has_element?(view, "#question-#{question["id"]}[data-state=passed]")
    {:ok, reloaded, _} = live(conn, ~p"/p/#{p.id}")
    refute has_element?(reloaded, "#open-question")
    assert has_element?(reloaded, "#question-#{question["id"]}[data-state=passed]")
  end

  @tag spec: "clay.studio_feedback.bounded_updates"
  test "Antigravity call_mcp_tool unwraps human tool name, suppresses MCP schema read_file, drops Worked on it, and coalesces agent switch pills",
       %{conn: conn, project: p} do
    # 1. Antigravity.decode unwraps call_mcp_tool into the real Clay tool name and args.
    mcp_frame = %{
      "method" => "session/update",
      "params" => %{
        "update" => %{
          "sessionUpdate" => "tool_call",
          "toolCallId" => "mcp-1",
          "name" => "call_mcp_tool",
          "rawInput" => %{
            "ServerName" => "clay",
            "ToolName" => "measure",
            "Arguments" => %{"object" => "clip_box"}
          }
        }
      }
    }

    assert [
             {:tool, "measure", "clip_box"},
             {:tool_open, "mcp-1"},
             {:call, "measure", %{"object" => "clip_box"}}
           ] = Clay.Agent.Antigravity.decode(mcp_frame)

    # 2. Internal MCP schema & instructions.md reads (under cli-gemini, .gemini, .antigravity,
    #    or shortened mcp/<server>/...) are suppressed from Talk and stage captions, while real
    #    project files like project.json or .clay/scene.json remain visible.
    for {id, path} <- [
          {"schema-1", "/home/maker/.gemini/antigravity-cli/mcp/clay/measure.json"},
          {"schema-2",
           "/home/maker/.clay/antigravity/profile/cli-gemini/clay-acp-60a94db5206c/mcp/clay/draw_sheet.json"},
          {"schema-3",
           "/home/maker/.clay/antigravity/profile/cli-gemini/clay-acp-60a94db5206c/mcp/clay/instructions.md"},
          {"schema-4", "/home/maker/.antigravity/mcp/clay/scene.json"},
          {"schema-5", "mcp/clay/show_user.json"}
        ] do
      assert [] =
               Clay.Agent.Antigravity.decode(%{
                 "method" => "session/update",
                 "params" => %{
                   "update" => %{
                     "sessionUpdate" => "tool_call",
                     "toolCallId" => id,
                     "name" => "read_file",
                     "rawInput" => %{"Path" => path}
                   }
                 }
               })
    end

    # Locations-only tool_call_update for MCP schema read is also suppressed.
    assert [] =
             Clay.Agent.Antigravity.decode(%{
               "method" => "session/update",
               "params" => %{
                 "update" => %{
                   "sessionUpdate" => "tool_call_update",
                   "toolCallId" => "schema-loc",
                   "kind" => "read",
                   "status" => "completed",
                   "locations" => [
                     %{
                       "path" =>
                         "/home/maker/.clay/antigravity/profile/cli-gemini/clay-acp-60a94db5206c/mcp/clay/render.json"
                     }
                   ]
                 }
               }
             })

    # Real project files stay visible.
    for {id, path, expected_base} <- [
          {"real-1", "/project/.clay/project.json", "project.json"},
          {"real-2", "/project/.clay/scene.json", "scene.json"},
          {"real-3", "/project/clip_box.scad", "clip_box.scad"}
        ] do
      assert [
               {:tool, "read_file", ^expected_base},
               {:tool_open, ^id},
               {:call, "read_file", %{"Path" => ^path}}
             ] =
               Clay.Agent.Antigravity.decode(%{
                 "method" => "session/update",
                 "params" => %{
                   "update" => %{
                     "sessionUpdate" => "tool_call",
                     "toolCallId" => id,
                     "name" => "read_file",
                     "rawInput" => %{"Path" => path}
                   }
                 }
               })
    end

    # 3. Normal read_file uses a clean read phrase instead of "Worked on it".
    assert {"Looking through the files", "Looked through the files", :read} =
             ClayWeb.Chat.Turn.phrase(%{"name" => "read_file", "summary" => "clip_box.scad"})

    assert {"Looking through the files", "Looked through the files", :read} =
             ClayWeb.Chat.Turn.phrase(%{"name" => "read_file", "summary" => ".clay/scene.json"})

    assert {"Looking through the files", "Looked through the files", :read} =
             ClayWeb.Chat.Turn.phrase(%{"name" => "read_file", "summary" => "project.json"})

    for summary <- [
          "/home/maker/.gemini/antigravity-cli/mcp/clay/project_status.json",
          "/home/maker/.clay/antigravity/profile/cli-gemini/clay-acp-60a94db5206c/mcp/clay/list_projects.json",
          "/home/maker/.clay/antigravity/profile/cli-gemini/clay-acp-60a94db5206c/mcp/clay/instructions.md",
          "mcp/clay/update_object.json"
        ] do
      assert nil == ClayWeb.Chat.Turn.phrase(%{"name" => "read_file", "summary" => summary})
    end

    # 4. Consecutive "Switched the agent to …" pills coalesce both live and on reload.
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")

    Clay.Chat.append(p, :status,
      text: "Switched the agent to Codex · GPT-6.2 Sol · Medium.",
      level: "info",
      switch: %{"backend" => "codex"}
    )

    Clay.Chat.append(p, :status,
      text: "Switched the agent to Grok · Grok 4.6 · High.",
      level: "info",
      switch: %{"backend" => "grok"}
    )

    Clay.Chat.append(p, :status,
      text: "Switched the agent to Antigravity · Gemini Neon · High.",
      level: "info",
      switch: %{"backend" => "antigravity"}
    )

    live_switches =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#chat-entries .kc-status")
      |> Enum.map(&LazyHTML.text/1)
      |> Enum.filter(&String.contains?(&1, "Switched the agent to"))

    assert length(live_switches) == 1
    assert hd(live_switches) =~ "Antigravity · Gemini Neon · High"

    {:ok, reloaded, _} = live(conn, ~p"/p/#{p.id}")

    reloaded_switches =
      reloaded
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#chat-entries .kc-status")
      |> Enum.map(&LazyHTML.text/1)
      |> Enum.filter(&String.contains?(&1, "Switched the agent to"))

    assert length(reloaded_switches) == 1
    assert hd(reloaded_switches) =~ "Antigravity · Gemini Neon · High"
  end

  @tag spec: ["clay.studio_feedback.queued_turn", "clay.drafting_rule.unfinished_turn_not_done"]
  test "draft-only work keeps named badges and Take explicitly sends a copy request", %{
    conn: conn,
    project: p
  } do
    held_turn(p)
    {:ok, meta} = Clay.Workpad.Drafts.open(p, "Hinged lid")
    draft = Clay.Workpad.Drafts.project(p, meta)
    File.write!(Path.join(draft.dir, "lid.scad"), "cube(10);\n")

    assert {:ok, _} =
             Clay.Scene.add_objects(draft, [
               %{
                 "id" => "hinged_lid",
                 "name" => "Hinged lid part",
                 "role" => "part",
                 "source" => %{"type" => "scad", "file" => "lid.scad"}
               }
             ])

    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    Clay.Agent.stop_turn(p.id)
    assert_receive {:agent, :idle}, 5_000

    assert has_element?(
             view,
             ".kc-turn-pending .k-badge",
             "Hinged lid part · Hinged lid · Not in Main"
           )

    refute has_element?(view, ".kc-status", "Not in your design yet:")
    before = Clay.History.fingerprint(p)
    {:ok, reloaded, _} = live(conn, ~p"/p/#{p.id}")
    assert has_element?(reloaded, ".kc-turn-pending .k-badge", "Hinged lid part")
    assert Clay.Agent.status(p.id) == :idle
    assert Clay.History.fingerprint(p) == before
    reloaded |> element(".kc-turn-pending button") |> render_click()
    assert_receive {:chat, %{"kind" => "user", "text" => "Copy " <> text}}, 5_000
    assert text =~ "hinged_lid from the draft Hinged lid"
    assert text =~ "into Main"
    Clay.Agent.stop_turn(p.id)
    assert_receive {:agent, :idle}, 5_000
  end

  @tag spec: "clay.studio_feedback.hot_path_reads"
  test "100 job ticks replace their payload and deltas use no draft or catalog reads", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/p/zt_activity")

    handler = trace_queries(view)

    job = %{
      id: "burst-job",
      kind: "plugin",
      status: :running,
      stage: "Working",
      fraction: 0.0,
      message: nil
    }

    for n <- 1..100 do
      send(view.pid, {:job, %{job | fraction: n / 100}})
      send(view.pid, {:chat_draft, "Latest #{n}"})
    end

    _ = render(view)
    refute_hot_path_reads(view, handler)
    assert has_element?(view, "#job-burst-job[data-status=running][data-state=working]", "100%")
    assert has_element?(view, "#cancel-job-burst-job[phx-click=plugin_cancel]")
    assert has_element?(view, "#job-burst-job", "Working")
    document = view |> render() |> LazyHTML.from_fragment()
    assert Enum.count(LazyHTML.query(document, ".shell-job")) == 1
    assert has_element?(view, "#chat-draft", "Latest 100")
  end

  @tag spec: "clay.studio_feedback.hot_path_reads"
  test "project writes refresh cached choice data in both viewing tabs", %{conn: conn, project: p} do
    {:ok, first, _} = live(conn, ~p"/p/#{p.id}")
    {:ok, second, _} = live(conn, ~p"/p/#{p.id}")

    Clay.Projects.update(p,
      agent_settings: %{"claude" => %{"model" => "claude-sonnet-5-5", "effort" => "high"}}
    )

    for view <- [first, second], do: assert(has_element?(view, "#agent-choice", "Sonnet 5.5"))
  end

  @tag spec: "clay.studio_feedback.composer_debounce"
  test "submit uses the final text even without a preceding change", %{conn: conn, project: p} do
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    assert has_element?(view, "#composer[phx-debounce='400']")
    original = Application.fetch_env(:clay, :claude)
    fake_claude(Path.dirname(p.dir), ":", [said("Received."), done("claude")])

    try do
      view |> form("#composer-form", text: "All the final characters") |> render_submit()

      assert Enum.any?(
               Clay.Chat.history(p),
               &(&1["kind"] == "user" and &1["text"] == "All the final characters")
             )
    after
      Clay.Agent.stop_turn(p.id)
      restore_env(claude: original)
    end
  end

  for ending <- [:reply, :stop] do
    @tag spec: "clay.studio_feedback.draft_persistence"
    test "two tabs retain the latest #{ending} text after reload", %{conn: conn, project: p} do
      original = Application.fetch_env(:clay, :claude)
      tmp = Path.dirname(p.dir)
      pid = start_supervised!({Clay.Agent, p.id})
      Clay.Chat.subscribe(p.id)
      comments_cli(tmp, "claude")

      try do
        {:ok, first, _} = live(conn, ~p"/p/#{p.id}")
        {:ok, second, _} = live(conn, ~p"/p/#{p.id}")
        assert :ok = Clay.Agent.send_message(p.id, "Make a case")
        comment_ready()

        delta = %{
          "type" => "stream_event",
          "event" => %{
            "type" => "content_block_delta",
            "delta" => %{"type" => "text_delta", "text" => "Last characters"}
          }
        }

        comment_print(tmp, 1, "claude", [delta], pid)

        for view <- [first, second],
            do: assert(has_element?(view, "#chat-draft", "Last characters"))

        case unquote(ending) do
          :reply -> comment_end(tmp, 1, "claude", [said("Last characters"), done("claude")])
          :stop -> Clay.Agent.stop_turn(p.id)
        end

        assert_receive {:agent, :idle}, 10_000

        entry =
          Enum.find(
            Clay.Chat.history(p),
            &(&1["kind"] == "assistant" and &1["text"] == "Last characters")
          )

        assert entry
        {:ok, reloaded, _} = live(conn, ~p"/p/#{p.id}")

        for view <- [first, second, reloaded] do
          assert has_element?(view, "#chat-#{entry["id"]}", "Last characters")
          refute has_element?(view, "#composer-stop")
          refute has_element?(view, "#chat-draft")
        end
      after
        stop_supervised(Clay.Agent)
        restore_env(claude: original)
      end
    end
  end

  test "the running turn reads the narration, with what the agent does this moment under it", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/p/zt_activity")
    send(view.pid, {:agent, :running})

    send(view.pid, {:agent_activity, %{"phase" => "waiting", "since" => 1_792_000_000_000}})
    assert has_element?(view, "#chat-thinking .k-activity-detail", "Waiting on the model")

    send(
      view.pid,
      {:chat,
       %{
         "id" => "2",
         "kind" => "narration",
         "text" => "Sketching a bat whose wings swing on pins",
         "at" => "2026-10-16T10:00:05Z"
       }}
    )

    assert has_element?(view, ".kc-turn .k-activity-what", "Sketching a bat whose wings swing")
    assert has_element?(view, ".kc-turn .k-activity-detail", "Waiting on the model")

    send(
      view.pid,
      {:agent_activity, %{"phase" => "writing", "tool" => "Write", "lines" => 40, "since" => 1}}
    )

    assert_push_event(view, "turn:activity", %{detail: ["Writing the model · 40 lines", _]})

    send(view.pid, {:agent, :idle})
    refute has_element?(view, ".kc-turn .k-activity-detail")
  end

  @tag spec: "clay.drafting_rule.thinking_progress"
  test "a long think clears stale narration and the hint ends with the phase", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/p/zt_activity")
    send(view.pid, {:agent, :running})

    send(
      view.pid,
      {:chat,
       %{
         "id" => "thinking",
         "kind" => "narration",
         "text" => "Drew the layout",
         "at" => "2026-10-16T10:00:05Z"
       }}
    )

    since = System.system_time(:millisecond) - 91_000

    send(
      view.pid,
      {:agent_activity, %{"phase" => "thinking", "since" => since, "tokens" => 32_400}}
    )

    assert_push_event(view, "turn:activity", %{
      label: "Working out the design",
      detail: ["Thinking it through · 32k tokens", _]
    })

    send(view.pid, {:agent_activity, %{"phase" => "running", "tool" => "look", "since" => since}})
    send(view.pid, {:thinking_due, since})
    refute has_element?(view, "[id$=thinking-help]")
  end

  @tag spec: "clay.drafting_pictures.appears_unprompted"
  test "first picture adds a chapter automatically, opens detail, and receives later items", %{
    conn: conn,
    project: p
  } do
    conn = put_connect_params(conn, %{"tz_offset" => 345})
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    send(view.pid, {:agent, :running})
    tool = Clay.Chat.append(p, :tool, name: "look", summary: "")
    assert has_element?(view, "#chat-#{activity_id(p, tool)}")
    refute has_element?(view, "[id^=pad-strip-]")
    bytes = File.read!("priv/static/images/kiln/t_trophy.png")

    result = %{
      isError: false,
      content: [%{type: "image", data: Base.encode64(bytes)}],
      check: %{"tone" => "warn", "label" => "1 warning"}
    }

    actor = %Clay.MCP.LocalActor{tenant_id: p.tenant_id, project_id: p.id}
    Clay.Workpad.took(result, "check_assembly", %{}, p, actor)
    item = List.last(Clay.Chat.history(p))
    assert has_element?(view, "#pad-tile-#{item["id"]}.kc-turn-chapter", "1 warning")
    view |> element("#pad-tile-#{item["id"]}") |> render_click()
    assert has_element?(view, "#pad-item-#{item["id"]}-pick img")

    assert has_element?(
             view,
             "#pad-item-#{item["id"]}-pick .k-status-text[data-tone=warn]",
             "1 warning"
           )

    [src] =
      view
      |> element("#pad-item-#{item["id"]}-pick img")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("img")
      |> LazyHTML.attribute("src")

    assert src =~ "/.clay/workpad/"
    assert conn |> get(src) |> response(200) == bytes

    assert has_element?(view, "#pad-sheet[data-show=true][role=region]:not([hidden])")
    assert has_element?(view, "#chapter-detail-close[phx-click=pad_close]")
    assert has_element?(view, "#pad-item-#{item["id"]}")
    {:ok, at, _} = DateTime.from_iso8601(item["at"])
    local = at |> DateTime.add(345 * 60) |> Calendar.strftime("%H:%M")
    assert has_element?(view, "#pad-hero .kc-pad-time", local)

    missing =
      Clay.Chat.append(p, :pad_item,
        source: "check_assembly",
        pictures: ["missing.png"],
        check: %{"tone" => "fail", "label" => "3 errors, 4 warnings"}
      )

    assert has_element?(
             view,
             "#pad-item-#{missing["id"]}-pick [aria-label='This picture is no longer kept']"
           )

    assert has_element?(
             view,
             "#pad-tile-#{missing["id"]}.kc-turn-chapter",
             "Checked how it holds together"
           )

    assert has_element?(
             view,
             "#pad-item-#{missing["id"]}-pick .k-status-text[data-tone=fail]",
             "3 errors, 4 warnings"
           )

    assert has_element?(view, "#pad-item-#{missing["id"]}")
    view |> element("#pad-item-#{missing["id"]}-pick") |> render_click()
    assert has_element?(view, "#pad-hero .k-empty", "This picture is no longer kept")
    assert has_element?(view, "#pad-hero .kc-pad-caption", "Checked how it holds together")
    assert has_element?(view, "#pad-hero .k-status-text[data-tone=fail]", "3 errors, 4 warnings")
    view |> element("#chapter-detail-close") |> render_click()
    assert has_element?(view, "#pad-sheet[data-show=false]")
  end

  describe "dimensioned sheets" do
    setup do
      originals =
        Map.new([:claude, :codex, :screen_chat, :template_router, :hosted], fn key ->
          {key, Application.fetch_env(:clay, key)}
        end)

      Application.put_env(:clay, :screen_chat, false)
      Application.put_env(:clay, :template_router, enabled: false)
      Application.put_env(:clay, :hosted, false)
      on_exit(fn -> restore_env(originals) end)
      :ok
    end

    @tag :clay_py
    @tag spec: "clay.drafting_sheets.agent_sees_it"
    test "claude: a real sheet shows its drawing phrase, picture and completed caption", %{
      conn: conn,
      project: p
    } do
      backend = "claude"
      Clay.Chat.subscribe(p.id)
      agent = start_supervised!({Clay.Agent, p.id})
      start_comment_turn(p, p.dir, backend)
      {:ok, view, _} = live(conn, ~p"/p/#{p.id}")

      args = %{
        "title" => "Hinged case",
        "views" => [
          %{
            "name" => "Plan",
            "shapes" => [%{"type" => "rect", "at" => [0, 0], "size" => [66, 44]}],
            "dims" => [%{"from" => [0, 0], "to" => [66, 0], "offset" => -6}]
          },
          %{
            "name" => "Side",
            "shapes" => [
              %{"type" => "rect", "at" => [0, 0], "size" => [44, 42]},
              %{
                "type" => "sweep",
                "pivot" => [46, 42],
                "outline" => [[0, 42], [44, 42], [44, 50], [0, 50]],
                "angle" => [0, 180],
                "label" => "Lid"
              }
            ]
          }
        ]
      }

      comment_packet(p.dir, 1, comment_open(backend, "sheet", "draw_sheet", args))
      assert_receive {:chat, %{"kind" => "tool", "name" => "draw_sheet"}}, 10_000
      _ = :sys.get_state(agent)

      assert has_element?(
               view,
               ".kc-turn[data-state=working] .k-activity-what",
               "Drawing it up"
             )

      refute has_element?(view, "[id^=pad-strip-]")

      actor = %Clay.MCP.LocalActor{tenant_id: p.tenant_id, project_id: p.id}

      assert %{isError: false, content: content} =
               result =
               Clay.MCP.Tools.call("draw_sheet", args, p.id, actor)

      assert [%{type: "text", text: text}, %{type: "image", data: encoded}] = content
      assert text =~ "66 mm"
      assert_receive {:chat, %{"kind" => "pad_item", "source" => "draw_sheet"} = item}
      tile = "#pad-tile-#{item["id"]}"
      assert has_element?(view, "#{tile}.kc-turn-chapter", "Drew it up")
      view |> element(tile) |> render_click()
      assert has_element?(view, "#pad-item-#{item["id"]}-pick img")

      [src] =
        view
        |> element("#pad-item-#{item["id"]}-pick img")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("img")
        |> LazyHTML.attribute("src")

      assert src =~ "/.clay/workpad/"
      assert conn |> get(src) |> response(200) == Base.decode64!(encoded)
      assert has_element?(view, "#pad-sheet[data-show=true][role=region]:not([hidden])")
      assert has_element?(view, "#pad-hero .kc-pad-caption", "Drew it up")
      assert has_element?(view, "#pad-hero-picture img[src='#{src}']")

      assert has_element?(view, "#pad-hero-picture[phx-click*='#chat-image-full']")

      assert has_element?(
               view,
               "#chat-image-sheet #chat-image-zoom[phx-hook$='.Zoom'][phx-update=ignore]"
             )

      assert has_element?(view, "#chat-image-zoom #chat-image-full")

      comment_end(
        p.dir,
        1,
        backend,
        [comment_result(backend, "sheet", result)] ++
          agent_turn(backend, [], "The sheet shows the lid and its sweep.")
      )

      assert_receive {:agent, :idle}, 10_000

      assert has_element?(
               view,
               ".kc-turn[data-state=done] .k-step[data-state=done]",
               "Drew it up"
             )

      refute has_element?(view, "[id^=pad-strip-]")
      {:ok, reloaded, _} = live(conn, ~p"/p/#{p.id}")
      reloaded |> element("#chat-entries [id^=pad-row-]", "1 picture") |> render_click()
      assert has_element?(reloaded, "#pad-sheet[data-show=true]")
      assert has_element?(reloaded, "#pad-hero .kc-pad-caption", "Drew it up")
      assert has_element?(reloaded, "#pad-hero-picture img[src='#{src}']")
    end
  end

  @tag spec: ["clay.drafting_pictures.one_turn_line", "clay.agent_runtime.stop"]
  test "late stopped pictures update the same activity live and after reload", %{
    conn: conn,
    project: p
  } do
    held_turn(p)
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    tool = Clay.Chat.append(p, :tool, name: "look", summary: "")
    Clay.Chat.append(p, :narration, text: "Checking the opening")
    item = Clay.Chat.append(p, :pad_item, source: "look", pictures: ["missing.png"])
    assert has_element?(view, "#chat-#{activity_id(p, tool)} #pad-tile-#{item["id"]}")
    {entries, nil} = ClayWeb.ChatComponents.arrange(Clay.Chat.history(p), running: true)
    turn = ClayWeb.ChatComponents.open_turn(entries)
    assert turn["id"] == "#{activity_id(p, tool)}"
    assert turn["pad"]["recent"] == [item]
    {:ok, mounted, _} = live(conn, ~p"/p/#{p.id}")
    assert has_element?(mounted, "#chat-#{activity_id(p, tool)} #pad-tile-#{item["id"]}")
    assert has_element?(mounted, ".kc-turn[data-state=working]")

    next =
      Clay.Chat.append(p, :pad_item,
        source: "check_fit",
        pictures: [],
        check: %{"tone" => "pass", "label" => "All clear"}
      )

    assert has_element?(mounted, "#chat-#{activity_id(p, tool)} #pad-tile-#{next["id"]}")
    assert :ok = Clay.Agent.stop_turn(p.id)
    assert_receive {:agent, :idle}, 5_000
    assert has_element?(view, "#pad-row-#{activity_id(p, tool)}")

    usage =
      Clay.Chat.append(p, :status,
        usage: %{"backend" => "claude", "ordinary_input" => 10, "output" => 3}
      )

    result = %{
      isError: false,
      content: [
        %{type: "image", data: Base.encode64(File.read!("priv/static/images/kiln/t_trophy.png"))}
      ]
    }

    actor = %Clay.MCP.LocalActor{tenant_id: p.tenant_id, project_id: p.id}
    Clay.Workpad.took(result, "printability", %{}, p, actor)
    late = List.last(Clay.Chat.history(p))

    for page <- [view, mounted] do
      assert has_element?(page, "#pad-row-#{activity_id(p, tool)}", "2 pictures")
      refute has_element?(page, "#chat-activity-#{late["id"]}")
      assert has_element?(page, "#usage-#{usage["id"]}")
      refute has_element?(page, ".kc-turn[data-state=working]")
      page |> element("#pad-row-#{activity_id(p, tool)}") |> render_click()
      assert has_element?(page, "#pad-item-#{item["id"]}")
      assert has_element?(page, "#pad-item-#{late["id"]}")
      page |> element("#chapter-detail-close[phx-click=pad_close]") |> render_click()
    end

    {:ok, reloaded, _} = live(conn, ~p"/p/#{p.id}")
    Clay.Workpad.took(result, "printability", %{}, p, actor)
    later = List.last(Clay.Chat.history(p))

    for page <- [view, mounted, reloaded] do
      assert has_element?(page, "#pad-row-#{activity_id(p, tool)}", "3 pictures")
      page |> element("#pad-row-#{activity_id(p, tool)}") |> render_click()
      assert has_element?(page, "#pad-item-#{later["id"]}")
      assert has_element?(page, "#pad-item-#{item["id"]}")
      page |> element("#chapter-detail-close[phx-click=pad_close]") |> render_click()

      assert length(Enum.filter(chat_ids(page), &String.starts_with?(&1, "chat-activity-"))) == 1
      assert has_element?(page, "#chat-entries", "Stopped.")
    end

    assert :ok = Clay.Agent.send_message(p.id, "Now check the box")
    assert_receive {:agent, :running}, 5_000
    next_tool = Clay.Chat.append(p, :tool, name: "Read", summary: "")
    Clay.Workpad.took(result, "printability", %{}, p, actor)
    next_item = List.last(Clay.Chat.history(p))

    for page <- [view, mounted, reloaded] do
      assert has_element?(page, "#chat-#{activity_id(p, next_tool)} #pad-tile-#{next_item["id"]}")
      refute has_element?(page, "#chat-#{activity_id(p, tool)} #pad-tile-#{next_item["id"]}")
      assert length(Enum.filter(chat_ids(page), &String.starts_with?(&1, "chat-activity-"))) == 2
    end

    assert :ok = Clay.Agent.stop_turn(p.id)
    assert_receive {:agent, :idle}, 5_000

    assert Enum.count(
             Clay.Chat.history(p),
             &(&1["kind"] == "status" and &1["text"] == "Stopped.")
           ) == 2
  end

  @tag spec: "clay.drafting_areas.tells_drafts_apart"
  test "draft chapters agree live and mounted, and detail switches drafts across turns", %{
    conn: conn,
    project: p
  } do
    older = area_item(p, "hinged", "Hinged lid")
    Clay.Chat.append(p, :assistant, text: "An earlier picture.")
    held_turn(p)
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    a = area_item(p, "hinged", "Hinged lid")
    b = area_item(p, "sliding", "Sliding lid")
    turn = "#{activity_id(p, a)}"

    {:ok, mounted, _} = live(conn, ~p"/p/#{p.id}")

    for page <- [view, mounted] do
      assert has_element?(page, "#pad-tile-#{a["id"]}.kc-turn-chapter", "Hinged lid")
      assert has_element?(page, "#pad-tile-#{b["id"]}.kc-turn-chapter", "Sliding lid")

      assert has_element?(
               page,
               "#pad-tile-#{a["id"]}[phx-click]",
               "Hinged lid · Looked at it"
             )

      assert has_element?(page, "#pad-strip-#{turn}", "Hinged lid")
      assert has_element?(page, "#pad-strip-#{turn}", "Sliding lid")
      page |> element("#pad-tile-#{a["id"]}") |> render_click()
      assert has_element?(page, "#pad-view-hinged[aria-pressed=true]", "Hinged lid")
      assert has_element?(page, "#pad-item-#{older["id"]}")
      assert has_element?(page, "#pad-item-#{a["id"]}")
      refute has_element?(page, "#pad-item-#{b["id"]}")

      page |> element("#pad-view-all") |> render_click()
      assert has_element?(page, "#pad-view-all[aria-pressed=true]")
      assert has_element?(page, "#pad-item-#{a["id"]}")
      assert has_element?(page, "#pad-item-#{b["id"]}")
      refute has_element?(page, "#pad-item-#{older["id"]}")

      page |> element("#pad-view-sliding") |> render_click()
      assert has_element?(page, "#pad-view-sliding[aria-pressed=true]")
      refute has_element?(page, "#pad-item-#{a["id"]}")
      assert has_element?(page, "#pad-item-#{b["id"]}")

      for tampered <- ["../hinged", "unknown", %{"area" => "hinged"}] do
        render_click(page, "pad_view", %{"view" => tampered})
        assert has_element?(page, "#pad-view-sliding[aria-pressed=true]")
        refute has_element?(page, "#pad-item-#{a["id"]}")
      end

      # The current draft filter hides this other draft's item. Fake its selection.
      render_click(page, "pad_pick", %{"item" => a["id"]})
      assert has_element?(page, "#pad-item-#{b["id"]}-pick[aria-pressed=true]")

      assert has_element?(
               page,
               "#pad-comment-form label",
               "Commenting on Sliding lid: Looked at it"
             )
    end

    fresh_a = area_item(p, "hinged", "Hinged lid")
    fresh_b = area_item(p, "sliding", "Sliding lid")

    for page <- [view, mounted] do
      assert has_element?(page, "#pad-item-#{fresh_b["id"]}")
      refute has_element?(page, "#pad-item-#{fresh_a["id"]}")
      page |> element("#pad-view-all") |> render_click()
      assert has_element?(page, "#pad-item-#{fresh_a["id"]}")
      assert has_element?(page, "#pad-item-#{fresh_b["id"]}")
    end

    comment(view, "Keep the sliding lid")
    [comment] = Clay.Workpad.Comments.fold(Clay.Chat.pad_comment_history(p))

    # A retained comment keeps its draft's name after that draft is discarded.
    send(view.pid, {:chat, Map.put(comment, "area_name", "Sliding lid")})
    assert has_element?(view, "#pad-comment-#{comment["id"]} .kc-user-note", "Sliding lid")

    assert :ok = Clay.Agent.stop_turn(p.id)
    assert_receive {:agent, :idle}, 5_000
    view |> element("#pad-row-#{turn}") |> render_click()
    assert has_element?(view, "#pad-view-all[aria-pressed=true]")
    refute has_element?(view, ".k-activity-tray img")
  end

  @tag spec: "clay.drafting_areas.tells_drafts_apart"
  test "a turn without drafts adds no draft controls and opens without an area query", %{
    conn: conn,
    project: p
  } do
    held_turn(p)
    item = Clay.Chat.append(p, :pad_item, source: "look", pictures: [])
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    handler = trace_queries(view, :area)

    view |> element("#pad-tile-#{item["id"]}") |> render_click()
    refute has_element?(view, "#pad-views, .kc-pad-area, .kc-pad-legend")
    # No drafts means no view picker. Fake its event to prove it remains inert.
    render_click(view, "pad_view", %{"view" => "all"})
    refute has_element?(view, "#pad-views")
    refute_hot_path_reads(view, handler)
  end

  @tag spec: "clay.drafting_areas.parameterized_options"
  test "a variants set stays one chapter and labels every picture and failed option by its values",
       %{
         conn: conn,
         project: p
       } do
    File.cp!("priv/static/images/kiln/t_trophy.png", Path.join(p.dir, "one.png"))
    File.cp!("priv/static/images/kiln/t_knob.png", Path.join(p.dir, "two.png"))
    held_turn(p)
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")

    item =
      Clay.Chat.append(p, :pad_item,
        source: "variants",
        summary: "The agent's prose is not an option label",
        pictures: ["one.png", "two.png", "missing.png"],
        area_id: "hinged",
        area_name: "Hinged lid",
        options: [
          %{"label" => "Small", "values" => %{"height" => 20}, "picture" => 0},
          %{
            "label" => "Tall",
            "values" => %{"height" => 40, "spacings" => [1, 2]},
            "error" => "Render failed"
          },
          %{"label" => "Medium", "values" => %{"height" => 30}, "picture" => 1},
          %{"label" => "Wide", "values" => %{"width" => 50}, "picture" => 2}
        ]
      )

    assert has_element?(view, "#pad-tile-#{item["id"]}.kc-turn-chapter", "Hinged lid")
    assert has_element?(view, "#pad-strip-#{activity_id(p, item)} .kc-turn-chapter:only-child")
    view |> element("#pad-tile-#{item["id"]}") |> render_click()
    assert has_element?(view, "#pad-item-#{item["id"]}-pick.kc-pad-options", "4 options")
    assert has_element?(view, "#pad-item-#{item["id"]}-pick img[alt='Small: height 20']")
    assert has_element?(view, "#pad-item-#{item["id"]}-pick img[alt='Medium: height 30']")
    refute has_element?(view, "#pad-item-#{item["id"]}-pick img[alt='Wide: width 50']")

    assert has_element?(view, "#pad-option-#{item["id"]}-0 .kc-pad-caption", "Small: height 20")
    assert has_element?(view, "#pad-option-#{item["id"]}-0-picture img[src*='one.png']")

    assert has_element?(
             view,
             "#pad-option-#{item["id"]}-0-picture[phx-click*='#chat-image-full']"
           )

    assert has_element?(view, "#pad-option-#{item["id"]}-1", "Tall: height 40, spacings [1,2]")

    assert has_element?(
             view,
             "#pad-option-#{item["id"]}-1 .k-status-text[data-tone=fail]",
             "Render failed"
           )

    refute has_element?(view, "#pad-option-#{item["id"]}-1 img")
    assert has_element?(view, "#pad-option-#{item["id"]}-2-picture img[src*='two.png']")

    assert has_element?(
             view,
             "#pad-option-#{item["id"]}-3 .k-empty",
             "This picture is no longer kept"
           )
  end

  @tag spec: "clay.drafting_areas.tells_drafts_apart"
  test "draft item queries stay inside their project and cap at the newest two hundred", %{
    conn: conn,
    project: p,
    scope: scope
  } do
    {:ok, other} = Clay.Projects.create(scope, "Other draft pictures")
    foreign = area_item(other, "hinged", "Private lid")

    items =
      Clay.Chat.insert(
        p,
        for(
          _ <- 1..205,
          do:
            {:pad_item,
             [source: "look", pictures: [], area_id: "hinged", area_name: "Hinged lid"]}
        )
      )

    assert Clay.Chat.area_items(p, "hinged", 500) == Enum.drop(items, 5)
    assert Clay.Chat.area_items(p, "hinged", 2) == Enum.take(items, -2)
    assert Clay.Chat.area_items(p, "../hinged", 200) == []
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    refute has_element?(view, "#pad-item-#{foreign["id"]}")
  end

  @tag spec: "clay.drafting_pictures.bounded_page"
  test "three hundred completed items mount as one row and load only when opened", %{
    conn: conn,
    project: p
  } do
    items =
      Clay.Chat.insert(
        p,
        for n <- 1..300 do
          {:pad_item,
           source: "look",
           pictures: ["old.png"],
           area_id: "draft-#{rem(n, 3)}",
           area_name: "Draft #{rem(n, 3)}"}
        end
      )

    [first | _] = items
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    assert has_element?(view, "#pad-row-#{activity_id(p, first)}", "3 drafts, 300 pictures")
    refute has_element?(view, ".k-activity-tray img")
    refute has_element?(view, "#pad-items")
    view |> element("#pad-row-#{activity_id(p, first)}") |> render_click()
    assert has_element?(view, "#pad-items[phx-update=stream] #pad-item-#{first["id"]}")
    # The rendered page cannot show whether the server kept the loaded item list.
    assigns = :sys.get_state(view.pid).socket.assigns
    refute Enum.any?(Map.values(assigns), &pad_list?/1)
    refute Enum.any?(Map.values(assigns.pad), &pad_list?/1)
  end

  @tag spec: "clay.drafting_pictures.bounded_page"
  test "every picture in a selected item enlarges, and selection updates streamed tiles", %{
    conn: conn,
    project: p
  } do
    for name <- ["one.png", "two.png"],
        do: File.cp!("priv/static/images/kiln/t_trophy.png", Path.join(p.dir, name))

    first = Clay.Chat.append(p, :pad_item, source: "look", pictures: ["one.png", "two.png"])
    second = Clay.Chat.append(p, :pad_item, source: "look", pictures: ["two.png"])
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    view |> element("#pad-row-#{activity_id(p, first)}") |> render_click()
    assert has_element?(view, "#pad-item-#{second["id"]}-pick[aria-pressed=true]")
    view |> element("#pad-item-#{first["id"]}-pick") |> render_click()
    assert has_element?(view, "#pad-item-#{first["id"]}-pick[aria-pressed=true]")
    assert has_element?(view, "#pad-item-#{second["id"]}-pick[aria-pressed=false]")
    assert has_element?(view, "#pad-hero-picture img[src*='one.png']")
    assert has_element?(view, "#pad-hero-picture-1 img[src*='two.png']")
  end

  @tag spec: "clay.drafting_pictures.bounded_page"
  test "missing item ids keep an empty sheet usable", %{conn: conn, project: p} do
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    render_click(view, "pad_pick", %{"item" => "missing"})
    assert has_element?(view, "#pad-sheet[data-show=false]")

    render_click(view, "pad_open", %{
      "turn" => "missing",
      "first" => "missing",
      "last" => "missing"
    })

    assert has_element?(view, "#pad-sheet .k-empty", "Nothing from this turn is left")
    render_click(view, "pad_pick", %{"item" => "missing"})
    assert has_element?(view, "#pad-sheet .k-empty", "Nothing from this turn is left")
    view |> element("#chapter-detail-close") |> render_click()
    assert has_element?(view, "#pad-sheet[data-show=false]")
  end

  @tag spec: "clay.drafting_pictures.bounded_page"
  test "opening another completed turn resets the stream to that turn's items", %{
    conn: conn,
    project: p
  } do
    before =
      Clay.Chat.append(p, :pad_item,
        source: "check_fit",
        pictures: [],
        check: %{"tone" => "pass", "label" => "All clear"}
      )

    first =
      Clay.Chat.append(p, :pad_item,
        source: "check_fit",
        pictures: [],
        check: %{"tone" => "pass", "label" => "All clear"}
      )

    Clay.Chat.append(p, :user, text: "Another turn")

    other =
      Clay.Chat.append(p, :pad_item,
        source: "check_fit",
        pictures: [],
        check: %{"tone" => "pass", "label" => "All clear"}
      )

    last =
      Clay.Chat.append(p, :pad_item,
        source: "check_fit",
        pictures: [],
        check: %{"tone" => "pass", "label" => "All clear"}
      )

    assert Clay.Chat.pad_items(p, first["id"], first["id"]) == [first]
    assert Clay.Chat.pad_items(p, other["id"], other["id"]) == [other]
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    view |> element("#pad-row-activity-#{before["id"]}") |> render_click()
    assert has_element?(view, "#pad-item-#{first["id"]}")
    refute has_element?(view, "#pad-item-#{other["id"]}")
    view |> element("#pad-row-activity-#{other["id"]}") |> render_click()
    assert has_element?(view, "#pad-item-#{other["id"]}")
    assert has_element?(view, "#pad-item-#{last["id"]}")
    refute has_element?(view, "#pad-item-#{before["id"]}")
    refute has_element?(view, "#pad-item-#{first["id"]}")
  end

  @tag spec: "clay.drafting_pictures.bounded_page"
  test "overflow opens all items and a different turn never enters the open sheet", %{
    conn: conn,
    project: p
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    send(view.pid, {:agent, :running})

    items =
      for _ <- 1..8,
          do:
            Clay.Chat.append(p, :pad_item,
              source: "check_fit",
              pictures: [],
              check: %{"tone" => "pass", "label" => "All clear"}
            )

    first = hd(items)
    assert has_element?(view, "#pad-more-#{activity_id(p, first)}", "+2")
    view |> element("#pad-more-#{activity_id(p, first)}") |> render_click()
    for item <- items, do: assert(has_element?(view, "#pad-item-#{item["id"]}"))
    Clay.Chat.append(p, :user, text: "A new turn")

    other =
      Clay.Chat.append(p, :pad_item,
        source: "check_fit",
        pictures: [],
        check: %{"tone" => "pass", "label" => "All clear"}
      )

    assert has_element?(view, "#pad-tile-#{other["id"]}")
    refute has_element?(view, "#pad-item-#{other["id"]}")
  end

  @tag spec: "clay.drafting_pictures.appears_unprompted"
  test "tool-only turns have no drafting strip or row", %{conn: conn, project: p} do
    {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
    send(view.pid, {:agent, :running})
    tool = Clay.Chat.append(p, :tool, name: "scene", summary: "")
    assert has_element?(view, "#chat-#{activity_id(p, tool)} .kc-turn[data-state=working]")
    refute has_element?(view, "[id^=pad-strip-]")
    send(view.pid, {:agent, :idle})
    assert has_element?(view, "#chat-#{activity_id(p, tool)} .kc-turn[data-state=done]")
    refute has_element?(view, "[id^=pad-row-]")
  end

  @tag :openscad
  @tag spec: "clay.drafting_pictures.not_the_design"
  test "a looks-only agent turn ends without saving a revision", %{project: p} do
    held_turn(p)
    before = Clay.History.fingerprint(p)
    actor = %Clay.MCP.LocalActor{tenant_id: p.tenant_id, project_id: p.id}
    assert %{isError: false} = Clay.MCP.Tools.call("look", %{}, p.id, actor)
    assert Enum.any?(Clay.Chat.history(p), &(&1["kind"] == "pad_item"))
    assert :ok = Clay.Agent.stop_turn(p.id)
    assert_receive {:agent, :idle}, 5_000
    assert Clay.History.fingerprint(p) == before
    assert Clay.History.list(p) == []
  end

  @tag spec: "clay.drafting_notes.visible_in_strip"
  test "real note chapters retain their glyphs, pictures and text in detail, then fold to counts",
       %{
         conn: conn,
         project: p
       } do
    {:ok, view, _} = live(put_connect_params(conn, %{"tz_offset" => -300}), ~p"/p/#{p.id}")
    send(view.pid, {:agent, :running})
    actor = %Clay.MCP.LocalActor{tenant_id: p.tenant_id, project_id: p.id}
    File.cp!("priv/static/images/kiln/t_trophy.png", Path.join(p.dir, "reference.png"))

    notes = [
      {"measurement", "Pocket: 17 mm wide", "hero-variable", "reference.png"},
      {"decision", "The lid opens flat", "hero-check-circle", nil},
      {"problem", "The lid touches the vials", "hero-exclamation-triangle", "reference.png"}
    ]

    items =
      for {kind, text, glyph, image} <- notes do
        args = %{"kind" => kind, "text" => text}
        args = if image, do: Map.put(args, "image", image), else: args
        assert %{isError: false} = Clay.MCP.Tools.call("post_note", args, p.id, actor)
        item = List.last(Clay.Chat.history(p))
        tile = "#pad-tile-#{item["id"]}"
        assert has_element?(view, "#{tile}.kc-turn-chapter", text)
        assert has_element?(view, tile, String.capitalize(kind))
        view |> element(tile) |> render_click()
        detail = "#pad-item-#{item["id"]}-pick"
        assert has_element?(view, "#{detail}.kc-pad-tile-note .kc-pad-tile-caption", text)
        assert has_element?(view, "#{detail} .#{glyph}")
        if image, do: assert(has_element?(view, "#{detail} img"))
        item
      end

    [measurement, decision, problem] = items
    [gone] = problem["pictures"]
    File.rm!(Path.join(p.dir, gone))
    view |> element("#pad-tile-#{problem["id"]}") |> render_click()
    assert has_element?(view, "#pad-hero .k-empty-title", "This picture is no longer kept")
    assert has_element?(view, "#pad-hero .kc-pad-caption", "Problem")
    assert has_element?(view, "#pad-hero .kc-pad-note", problem["text"])

    assert has_element?(
             view,
             "#pad-item-#{problem["id"]}-pick .kc-pad-placeholder .hero-exclamation-triangle"
           )

    assert has_element?(
             view,
             "#pad-item-#{problem["id"]}-pick .kc-pad-tile-caption",
             problem["text"]
           )

    view |> element("#pad-item-#{measurement["id"]}-pick") |> render_click()
    assert has_element?(view, "#pad-hero img")
    assert has_element?(view, "#pad-hero .kc-pad-note", measurement["text"])
    view |> element("#pad-item-#{decision["id"]}-pick") |> render_click()
    refute has_element?(view, "#pad-hero img")
    assert has_element?(view, "#pad-hero .kc-pad-note", decision["text"])
    view |> element("#chapter-detail-close") |> render_click()
    Clay.Chat.append(p, :assistant, text: "The case holds six vials. It prints open flat.")
    send(view.pid, {:agent, :idle})
    assert has_element?(view, "#pad-row-activity-#{measurement["id"]}", "2 pictures, 3 notes")

    assert has_element?(
             view,
             "#pad-row-activity-#{measurement["id"]} .k-status-text[data-tone=warn]",
             "1 problem"
           )
  end

  @tag spec: "clay.drafting_notes.visible_in_strip"
  test "an assumption has its glyph and an unexpected item time leaves the sheet usable", %{
    project: p
  } do
    item = %{
      "kind" => "pad_item",
      "id" => "odd-time",
      "source" => "post_note",
      "note" => "assumption",
      "text" => "Vials lift straight up",
      "pictures" => [],
      "at" => "not a timestamp"
    }

    html =
      render_component(&ClayWeb.Chat.Pad.sheet/1,
        pad: %{selected: item},
        items: [{"pad-item-odd-time", item}],
        project: p,
        tz_offset: -300
      )

    doc = LazyHTML.from_fragment(html)

    assert LazyHTML.query(doc, "#pad-item-odd-time-pick .hero-question-mark-circle")
           |> Enum.any?()

    assert LazyHTML.query(doc, "#pad-hero .kc-pad-note") |> LazyHTML.text() == item["text"]
    assert LazyHTML.query(doc, "#pad-hero time") |> LazyHTML.text() |> String.trim() == ""
  end

  describe "drafting comments" do
    setup do
      originals =
        Map.new(
          [
            :screen_chat,
            :screening,
            :template_router,
            :narrator,
            :hosted,
            :local,
            :chatgpt,
            :claude,
            :codex
          ],
          &{&1, Application.fetch_env(:clay, &1)}
        )

      Application.put_env(:clay, :screen_chat, false)
      Application.put_env(:clay, :template_router, enabled: false)
      Application.put_env(:clay, :narrator, enabled: false)
      Application.put_env(:clay, :hosted, false)

      on_exit(fn -> restore_env(originals) end)

      :ok
    end

    @tag spec: "clay.drafting_comments.visible_state"
    test "opening a live note submits a comment, receives state updates and resumes the same line after reload",
         %{conn: conn, project: p} do
      held_turn(p)
      {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
      tool = Clay.Chat.append(p, :tool, name: "look", summary: "")
      note = comment_note(p)
      view |> element("#pad-tile-#{note["id"]}") |> render_click()
      assert has_element?(view, "#pad-comment-form #pad-comment-text")
      assert has_element?(view, "#pad-comment-send", "Comment")
      assert has_element?(view, "#pad-comment-form label", "Commenting on: Wall: 1.6 mm")

      comment(view, "Make the walls 2 mm instead")

      [comment] = Clay.Workpad.Comments.fold(Clay.Chat.pad_comment_history(p))
      assert comment["item"] == note["id"]

      assert_comment(view, comment["id"], "The agent reads this at its next step")

      assert has_element?(view, "#pad-comment-status", "The agent reads this at its next step")
      assert has_element?(view, "#pad-sheet[data-show=true]")
      assert has_element?(view, "#pad-comment-text[value='']")
      assert Clay.Agent.status(p.id) == :running
      assert_push_event(view, "chat:bottom", %{})

      {:ok, mounted, _} = live(conn, ~p"/p/#{p.id}")
      assert chat_ids(mounted) == chat_ids(view)
      assert has_element?(mounted, "#chat-#{activity_id(p, tool)} .kc-turn[data-state=working]")

      assert_comment(mounted, comment["id"], "The agent reads this at its next step")

      Clay.Chat.append(p, :tool, name: "check_fit", summary: "")

      for page <- [view, mounted] do
        assert has_element?(page, "#chat-#{activity_id(p, tool)} .kc-rawlog-name", "check_fit")

        assert Enum.count(
                 LazyHTML.query(LazyHTML.from_fragment(render(page)), "#chat-entries .kc-turn")
               ) == 1
      end

      Clay.Chat.append(p, :pad_comment_state, comment: comment["id"], state: "received")
      assert has_element?(view, "#pad-comment-status", "The agent has it")
      assert_comment(view, comment["id"], "The agent has it")
      assert has_element?(view, "#chat-#{activity_id(p, tool)} .kc-turn[data-state=working]")
      {:ok, received, _} = live(conn, ~p"/p/#{p.id}")
      assert chat_ids(received) == chat_ids(view)

      assert_comment(received, comment["id"], "The agent has it")
    end

    @tag spec: "clay.drafting_comments.visible_state"
    test "overflow selects canonical items and clears status when picking or reopening", %{
      conn: conn,
      project: p,
      scope: scope
    } do
      held_turn(p)
      File.cp!("priv/static/images/kiln/t_trophy.png", Path.join(p.dir, "picture.png"))
      {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
      note = comment_note(p)
      for _ <- 1..6, do: comment_note(p)
      picture = Clay.Chat.append(p, :pad_item, source: "look", pictures: ["picture.png"])
      {:ok, other} = Clay.Projects.create(scope, "Other comments")
      foreign = comment_note(other)
      view |> element("#pad-more-#{activity_id(p, note)}") |> render_click()
      assert has_element?(view, "#pad-comment-form")
      view |> element("#pad-item-#{note["id"]}-pick") |> render_click()
      assert has_element?(view, "#pad-comment-form label", "Commenting on: Wall: 1.6 mm")
      view |> element("#pad-item-#{picture["id"]}-pick") |> render_click()
      assert has_element?(view, "#pad-comment-form label", "Commenting on: Looked at it")

      view
      |> form("#pad-comment-form", comment: %{text: "Keep this shape"})
      |> render_submit(%{"item" => foreign["id"], "label" => "forged"})

      [comment] = Clay.Workpad.Comments.fold(Clay.Chat.pad_comment_history(p))
      assert comment["item"] == picture["id"]
      assert comment["label"] == nil
      assert comment["path"] == "picture.png"

      assert has_element?(
               view,
               "#pad-comment-#{comment["id"]} p.kc-user-note",
               "About this picture"
             )

      assert Clay.Chat.pad_comment_history(other) == []
      assert has_element?(view, "#pad-comment-status", "The agent reads this at its next step")
      view |> element("#pad-item-#{note["id"]}-pick") |> render_click()
      refute has_element?(view, "#pad-comment-status")
      comment(view, "Keep the wall")
      assert has_element?(view, "#pad-comment-status", "The agent reads this at its next step")
      view |> element("#chapter-detail-close") |> render_click()
      assert has_element?(view, "#pad-sheet[data-show=false]")
      refute has_element?(view, "#pad-comment-status")
      view |> element("#pad-more-#{activity_id(p, note)}") |> render_click()
      assert has_element?(view, "#pad-sheet[data-show=true]")
      refute has_element?(view, "#pad-comment-status")
      assert_comment(view, comment["id"], "The agent reads this at its next step")
    end

    @tag spec: "clay.drafting_comments.visible_state"
    test "updating an earlier turn's comment moves neither activity nor a later comment", %{
      conn: conn,
      project: p
    } do
      held_turn(p)
      {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
      first = comment_note(p)
      view |> element("#pad-tile-#{first["id"]}") |> render_click()

      comment(view, "Keep the first wall")

      [first_comment] = Clay.Workpad.Comments.fold(Clay.Chat.pad_comment_history(p))

      Clay.Chat.append(p, :turn_end,
        turn_id: String.replace_prefix(activity_id(p, first), "activity-", "")
      )

      reply = Clay.Chat.append(p, :assistant, text: "Checking the lid next")
      Clay.Chat.append(p, :turn_start, [])
      next = comment_note(p)
      view |> element("#pad-tile-#{next["id"]}") |> render_click()
      refute has_element?(view, "#pad-comment-status")
      comment(view, "Change the lid")
      [_, next_comment] = Clay.Workpad.Comments.fold(Clay.Chat.pad_comment_history(p))
      Clay.Chat.append(p, :tool, name: "look", summary: "")
      before_ids = chat_ids(view)
      Clay.Chat.append(p, :pad_comment_state, comment: first_comment["id"], state: "received")

      assert_comment(view, first_comment["id"], "The agent has it")

      assert has_element?(view, "#pad-comment-status", "The agent reads this at its next step")
      assert chat_ids(view) == before_ids

      expected = [
        "chat-#{activity_id(p, first)}",
        "chat-#{first_comment["id"]}",
        "chat-#{reply["id"]}",
        "chat-#{activity_id(p, next)}",
        "chat-#{next_comment["id"]}"
      ]

      assert Enum.filter(before_ids, &(&1 in expected)) == expected

      {:ok, mounted, _} = live(conn, ~p"/p/#{p.id}")
      assert chat_ids(mounted) == before_ids

      assert_comment(mounted, first_comment["id"], "The agent has it")
    end

    @tag spec: "clay.drafting_comments.none_lost"
    test "a carried comment clears its footer and hides behind its real user message live and after reload",
         %{
           conn: conn,
           project: p
         } do
      Clay.Chat.subscribe(p.id)
      start_supervised!({Clay.Agent, p.id})
      start_comment_turn(p, p.dir)
      {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
      note = comment_note(p)
      view |> element("#pad-tile-#{note["id"]}") |> render_click()
      comment(view, "Use 2 mm walls")
      [comment] = Clay.Workpad.Comments.fold(Clay.Chat.pad_comment_history(p))
      assert has_element?(view, "#pad-sheet[data-show=true]")
      assert has_element?(view, "#pad-comment-status", "The agent reads this at its next step")
      comment_end(p.dir, 1, "claude")
      text = "About the note \"Wall: 1.6 mm\": Use 2 mm walls"
      assert_receive {:chat, %{"kind" => "user", "text" => ^text} = bubble}, 10_000
      assert_receive {:chat, %{"kind" => "pad_comment_state", "state" => "carried"}}, 10_000
      comment_ready()
      _ = :sys.get_state(view.pid)
      assert has_element?(view, "#pad-sheet[data-show=true]")
      {:ok, mounted, _} = live(conn, ~p"/p/#{p.id}")

      for page <- [view, mounted] do
        refute has_element?(page, "#pad-comment-status")
        refute has_element?(page, "#pad-comment-#{comment["id"]}")
        assert has_element?(page, "#chat-#{comment["id"]}[hidden]")
        assert has_element?(page, "#chat-#{bubble["id"]} .kc-bubble", text)
      end

      assert chat_ids(mounted) == chat_ids(view)
    end

    @tag spec: "clay.drafting_comments.none_lost"
    test "reset preserves the dropped row and an idle notification parks pending comments", %{
      conn: conn,
      project: p
    } do
      {view, _note} = comment_page(conn, p)
      comment(view, "Use 2 mm walls")
      [comment] = Clay.Workpad.Comments.fold(Clay.Chat.pad_comment_history(p))
      send(view.pid, {:agent, :idle})

      assert_comment(view, comment["id"], "Goes with your next message")

      assert has_element?(view, "#pad-comment-status", "Goes with your next message")

      view |> element("#menu-new-chat") |> render_click()

      assert_comment(view, comment["id"], "Not sent: you started a new conversation")

      assert has_element?(view, "#pad-comment-status", "Not sent: you started a new conversation")
      {:ok, mounted, _} = live(conn, ~p"/p/#{p.id}")

      assert_comment(mounted, comment["id"], "Not sent: you started a new conversation")
    end

    @tag spec: "clay.drafting_comments.idle_and_screening"
    test "an idle picture comment closes the sheet and shows its real message in chat", %{
      conn: conn,
      project: p
    } do
      held_turn(p, running: false)
      File.cp!("priv/static/images/kiln/t_trophy.png", Path.join(p.dir, "picture.png"))
      picture = Clay.Chat.append(p, :pad_item, source: "look", pictures: ["picture.png"])
      {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
      view |> element("#pad-row-activity-#{picture["id"]}") |> render_click()
      comment(view, "   ")
      assert has_element?(view, "#pad-comment-form .k-field-error", "Write a comment first.")
      comment(view, "Keep this shape")
      text = "About this picture: Keep this shape"
      assert_receive {:chat, %{"kind" => "user", "text" => ^text} = bubble}, 5_000
      assert has_element?(view, "#pad-sheet[data-show=false]")
      refute has_element?(view, "#pad-comment-status")
      assert has_element?(view, "#chat-#{bubble["id"]} .kc-bubble", text)
      assert_push_event(view, "chat:bottom", %{})
      assert Clay.Chat.pad_comment_history(p) == []
      assert has_element?(view, ".kc-turn[data-state=working] .k-activity-what", "Thinking")
      view |> element("#pad-row-activity-#{picture["id"]}") |> render_click()
      assert input_value(view, "#pad-comment-text") == ""
      refute has_element?(view, "#pad-comment-form .k-field-error")
      refute has_element?(view, "#pad-comment-status")
    end

    for {running?, scores, action} <- [
          {false, %{"prohibited_weapons" => 0.99}, "block"},
          {true, %{}, "hold"}
        ] do
      @tag spec: "clay.drafting_comments.visible_state"
      test "a screened #{action} comment closes the sheet and shows its card in chat", %{
        conn: conn,
        project: p
      } do
        {view, _} = comment_page(conn, p, running: unquote(running?))
        Application.put_env(:clay, :screen_chat, true)

        Application.put_env(:clay, :screening,
          jev:
            Clay.ScreeningFakes.endpoint(Clay.ScreeningFakes.jev(unquote(Macro.escape(scores)))),
          moderation:
            if(unquote(action) == "hold",
              do: Clay.ScreeningFakes.endpoint(%{"error" => "down"}, 500),
              else: Clay.ScreeningFakes.endpoint(Clay.ScreeningFakes.moderation())
            )
        )

        assert {:ok, _} = Clay.Screening.update_policy(%{"mode" => "enforce"})
        comment(view, "Use 2 mm walls")
        assert has_element?(view, "#pad-sheet[data-show=false]")
        refute has_element?(view, "#pad-comment-status")

        assert_receive {:chat, %{"kind" => "screening", "action" => unquote(action)} = card},
                       10_000

        _ = :sys.get_state(view.pid)
        assert Clay.Agent.status(p.id) == if(unquote(running?), do: :running, else: :idle)
        assert has_element?(view, "#chat-#{card["id"]}")
        assert Clay.Chat.pad_comment_history(p) == []
      end
    end

    @tag spec: "clay.drafting_comments.idle_and_screening"
    test "a refused Local Codex start closes the sheet", %{conn: conn, project: p} do
      {view, _} = comment_page(conn, p, running: false)
      comments_cli(p.dir, "codex")
      Clay.Projects.update(p, agent_backend: "codex")
      file = Path.join(p.dir, "chatgpt.json")
      File.write!(file, ~s({"access_token":"old","refresh_token":"r","expires_at":0}))

      Application.put_env(:clay, :local, true)
      Application.put_env(:clay, :chatgpt, file: file)
      assert %{available?: true, signed_in?: true} = Clay.ChatGPT.status()
      comment(view, "Use 2 mm walls")
      assert_receive {:chat, %{"kind" => "status", "level" => "error"} = error}, 10_000
      assert_receive {:agent, :idle}, 10_000
      _ = :sys.get_state(view.pid)
      assert has_element?(view, "#pad-sheet[data-show=false]")
      refute has_element?(view, "#pad-comment-status")
      assert has_element?(view, "#chat-#{error["id"]}", error["text"])
      assert error["text"] =~ "Sign in with ChatGPT"
      refute File.exists?(Path.join(p.dir, "comment_runs"))
      assert Clay.Agent.status(p.id) == :idle
    end

    for gate <- [:sign_in, :admission] do
      @tag spec: "clay.drafting_comments.idle_and_screening"
      test "an idle comment respects the composer's #{gate} gate and keeps refused words", %{
        conn: conn,
        project: p,
        scope: scope
      } do
        {view, _} = comment_page(conn, p, running: false)

        error =
          case unquote(gate) do
            :sign_in ->
              Application.put_env(:clay, :local, true)
              Application.put_env(:clay, :chatgpt, file: Path.join(p.dir, "signed-out.json"))
              "Sign in with ChatGPT on the Usage page to start a turn."

            :admission ->
              "Too many attempts."
          end

        view
        |> form("#pad-comment-form", comment: %{text: "Keep these words"})
        |> render_change(%{"_target" => ["comment", "text"]})

        if unquote(gate) == :admission do
          Application.put_env(:clay, :hosted, true)
          for _ <- 1..6, do: assert(:ok = Clay.Admission.check(:turns, scope, conn.remote_ip))
        end

        refute has_element?(view, "#flash-error")
        comment(view, "Keep these words")

        if unquote(gate) == :admission do
          # Overlays hides #pad-comment-form while hosted is enabled; verify AbuseProtection
          # preserved the error and draft words on the socket without starting the agent.
          assigns = :sys.get_state(view.pid).socket.assigns
          assert assigns.pad_comment_error =~ error
          assert assigns.pad_comment_form[:text].value == "Keep these words"
        else
          assert has_element?(view, "#pad-comment-form .k-field-error", error)
          assert input_value(view, "#pad-comment-text") == "Keep these words"
        end

        assert Clay.Agent.status(p.id) == :idle
        refute has_element?(view, "#pad-comment-status")
      end
    end

    @tag spec: [
           "clay.drafting_comments.idle_and_screening",
           "clay.agent_runtime.stopping_feedback"
         ]
    test "running and stopping comments bypass both the sign_in and admission composer gates", %{
      conn: conn,
      project: p,
      scope: scope
    } do
      {view, _} = comment_page(conn, p)

      # Trigger admission rate limit once and also enable the local sign-in gate.
      Application.put_env(:clay, :hosted, true)
      for _ <- 1..6, do: assert(:ok = Clay.Admission.check(:turns, scope, conn.remote_ip))

      assert {:error, {:rate_limited, seconds}} =
               Clay.Admission.check(:turns, scope, conn.remote_ip)

      assert seconds in 1..10
      Application.put_env(:clay, :hosted, false)

      for {agent, gate} <- [
            {:running, :sign_in},
            {:running, :admission},
            {:stopping, :sign_in},
            {:stopping, :admission}
          ] do
        Clay.Chat.broadcast(p.id, {:agent, agent})
        _ = render(view)

        case gate do
          :sign_in ->
            Application.put_env(:clay, :local, true)
            Application.put_env(:clay, :chatgpt, file: Path.join(p.dir, "signed-out.json"))

          :admission ->
            Application.put_env(:clay, :local, false)
        end

        comment(view, "Use 2 mm walls (#{agent}/#{gate})")
        refute has_element?(view, "#pad-comment-form .k-field-error")
        assert has_element?(view, "#pad-comment-status", "The agent reads this at its next step")

        latest =
          p |> Clay.Chat.pad_comment_history() |> Clay.Workpad.Comments.fold() |> List.last()

        assert_comment(view, latest["id"], "The agent reads this at its next step")
      end
    end

    @tag spec: "clay.drafting_comments.idle_and_screening"
    test "a read-only account loses the form and a stale form keeps its refused words", %{
      conn: conn,
      project: p,
      scope: scope
    } do
      {view, _} = comment_page(conn, p)
      now = DateTime.utc_now()

      assert {:ok, _} =
               Clay.Usage.configure_account(
                 scope.tenant_id,
                 :free,
                 now,
                 DateTime.shift(now, month: 1)
               )

      comment(view, "Keep these words")

      assert has_element?(
               view,
               "#pad-comment-form .k-field-error",
               "Read-only: downloads still work"
             )

      assert input_value(view, "#pad-comment-text") == "Keep these words"
      view |> element("#tab-chat") |> render_click()
      assert has_element?(view, "#pad-hero", "Wall: 1.6 mm")
      refute has_element?(view, "#pad-comment-form")
    end

    @tag spec: "clay.drafting_comments.idle_and_screening"
    test "unreadable or array local metadata reports a retryable error and keeps the sheet and words",
         %{
           conn: conn,
           project: p
         } do
      {view, _} = comment_page(conn, p, running: false)
      metadata = Path.join(p.dir, ".clay/project.json")
      saved = File.read!(metadata)

      for bad <- ["", "[]"] do
        File.write!(metadata, bad)

        try do
          comment(view, "Use 2 mm walls")

          assert has_element?(view, "#pad-sheet[data-show=true]")

          assert has_element?(
                   view,
                   "#pad-comment-form .k-field-error",
                   "Couldn't send your comment. Try again."
                 )

          assert input_value(view, "#pad-comment-text") == "Use 2 mm walls"
          refute has_element?(view, "#pad-comment-status")
          assert Clay.Chat.pad_comment_history(p) == []
        after
          File.write!(metadata, saved)
        end
      end
    end

    @tag spec: "clay.drafting_comments.idle_and_screening"
    test "invalid text and allowance errors retain the words in the actual form", %{
      conn: conn,
      project: p
    } do
      {view, _note} = comment_page(conn, p)

      for {text, error} <- [
            {"   ", "Write a comment first."},
            {String.duplicate("x", 1001), "Keep your comment to 1000 characters or fewer."}
          ] do
        comment(view, text)
        assert has_element?(view, "#pad-comment-form .k-field-error", error)
        assert has_element?(view, "#pad-sheet[data-show=true]")
        assert input_value(view, "#pad-comment-text") == text
        assert Clay.Chat.pad_comment_history(p) == []
      end

      view
      |> form("#pad-comment-form", comment: %{text: "Keep these words"})
      |> render_change(%{"_target" => ["comment", "text"]})

      refute has_element?(view, "#pad-comment-form .k-field-error")

      # Fake a map where the textarea can only send text.
      render_submit(view, "pad_comment", %{"comment" => %{"text" => %{}}})
      assert has_element?(view, "#pad-comment-form .k-field-error", "Write your comment as text.")
      assert input_value(view, "#pad-comment-text") == "Keep these words"
      Clay.Projects.update(p, allowance_pause: %{"prompt" => "Make a case", "reason" => "cost"})

      comment(view, "Please keep these words")

      assert has_element?(
               view,
               "#pad-comment-form .k-field-error",
               "Add an allowance for another change"
             )

      assert input_value(view, "#pad-comment-text") == "Please keep these words"
      assert Clay.Chat.pad_comment_history(p) == []
    end

    @tag spec: "clay.drafting_comments.local_only"
    test "a forged hosted submit keeps its words, reports unavailable and appends no comment", %{
      conn: conn,
      project: p
    } do
      {view, note} = comment_page(conn, p)
      Application.put_env(:clay, :hosted, true)
      comment(view, "Keep my words")
      refute has_element?(view, "#pad-comment-form")
      assert has_element?(view, "#flash-error", "Comments are only available in Clay Local.")

      assert Clay.Chat.pad_comment_history(p) == []
      Application.put_env(:clay, :hosted, false)
      view |> element("#pad-item-#{note["id"]}-pick") |> render_click()

      assert has_element?(
               view,
               "#pad-comment-form .k-field-error",
               "Comments are only available in Clay Local."
             )

      assert input_value(view, "#pad-comment-text") == "Keep my words"
    end

    @tag spec: "clay.drafting_comments.trust_boundary"
    test "another project's working item cannot be selected or submitted", %{
      conn: conn,
      project: p,
      scope: scope
    } do
      held_turn(p)
      {:ok, other} = Clay.Projects.create(scope, "Private working material")
      foreign = comment_note(other)
      {:ok, view, _} = live(conn, ~p"/p/#{p.id}")

      render_click(view, "pad_open", %{
        "first" => foreign["id"],
        "last" => foreign["id"],
        "item" => foreign["id"],
        "turn" => "activity-#{foreign["id"]}"
      })

      render_click(view, "pad_pick", %{"item" => foreign["id"]})
      refute has_element?(view, "#pad-comment-form")

      render_submit(view, "pad_comment", %{
        "comment" => %{"text" => "Do not lose this"},
        "item" => foreign["id"]
      })

      assert has_element?(view, "#flash-error", "Choose a picture or note in this project first.")

      note = comment_note(p)

      view |> element("#pad-tile-#{note["id"]}") |> render_click()

      assert input_value(view, "#pad-comment-text") == "Do not lose this"

      assert Clay.Chat.pad_comment_history(p) == []
      assert Clay.Chat.pad_comment_history(other) == []
    end

    @tag spec: ["clay.drafting_comments.visible_state", "clay.studio_shell.conversation_window"]
    test "mount merges two older open comments and a recent one once in order", %{
      conn: conn,
      project: p
    } do
      held_turn(p, running: false)
      note = comment_note(p)

      older =
        for text <- ["Older A", "Older B"] do
          Clay.Chat.append(p, :pad_comment,
            item: note["id"],
            text: text,
            state: "next"
          )
        end

      tools =
        Clay.Chat.insert(p, for(_ <- 1..405, do: {:tool, [name: "Read", summary: "later.scad"]}))

      recent = Clay.Chat.append(p, :pad_comment, item: note["id"], text: "Recent", state: "next")
      {:ok, view, _} = live(conn, ~p"/p/#{p.id}")
      comments = older ++ [recent]

      for comment <- comments,
          do: assert_comment(view, comment["id"], "Goes with your next message")

      [first, second, last] = Enum.map(comments, &"chat-#{&1["id"]}")
      assert chat_ids(view) == ["chat-1", "chat-#{activity_id(p, note)}", first, second, last]
      turn = :sys.get_state(view.pid).socket.assigns.last_turn
      assert Enum.map(turn["tools"], & &1["id"]) == Enum.map(tools, & &1["id"])
    end
  end

  defp reply_snapshot(view, question, queued) do
    document = view |> render() |> LazyHTML.from_fragment()

    %{
      open_question: :sys.get_state(view.pid).socket.assigns.open_question,
      rows:
        LazyHTML.query(document, "#chat-entries > .kc-item:not([hidden])")
        |> LazyHTML.attribute("id"),
      question: LazyHTML.query(document, "#question-#{question["id"]}") |> LazyHTML.to_html(),
      reply: LazyHTML.query(document, "#chat-#{queued["id"]}") |> LazyHTML.to_html()
    }
  end

  defp activity_id(project, entry) do
    project
    |> Clay.Chat.conversation_page()
    |> Map.fetch!(:entries)
    |> Enum.reduce_while(nil, fn item, marker ->
      cond do
        item["id"] == entry["id"] -> {:halt, "activity-#{marker || entry["id"]}"}
        item["kind"] == "turn_start" -> {:cont, item["id"]}
        item["kind"] == "user" and item["queued"] != true -> {:cont, nil}
        true -> {:cont, marker}
      end
    end)
  end

  defp area_item(project, id, name) do
    Clay.Chat.append(project, :pad_item,
      source: "look",
      pictures: ["old.png"],
      area_id: id,
      area_name: name
    )
  end

  defp comment_page(conn, project, opts \\ []) do
    held_turn(project, opts)
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    note = comment_note(project)

    selector =
      if Keyword.get(opts, :running, true),
        do: "#pad-tile-#{note["id"]}",
        else: "#pad-row-#{activity_id(project, note)}"

    view |> element(selector) |> render_click()
    {view, note}
  end

  defp assert_comment(view, id, status),
    do: assert(has_element?(view, "#pad-comment-#{id} [role=status]", status))

  defp trace_queries(view, kind \\ :content) do
    if kind == :content do
      :erlang.trace_pattern({:file, :read_file, 1}, true, [:local])
      :erlang.trace(view.pid, true, [:call])
      on_exit(fn -> :erlang.trace_pattern({:file, :read_file, 1}, false, [:local]) end)
    end

    test = self()
    handler = make_ref()

    # Ownership and comparison checks remain required. Observe the cached content's own reads.
    :ok =
      :telemetry.attach(
        handler,
        [:clay, :repo, :query],
        fn _, _, meta, _ ->
          relevant? =
            case kind do
              :content ->
                String.contains?(meta.query, [
                  ~s(FROM "jobs"),
                  ~s(FROM "chat_events"),
                  ~s(FROM "chat_logs")
                ])

              :area ->
                String.contains?(meta.query, "area_id")
            end

          if self() == view.pid and relevant?,
            do: send(test, {:hot_path_query, handler, meta.query})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    handler
  end

  defp refute_hot_path_reads(view, handler) do
    pid = view.pid
    barrier = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^barrier}
    refute_received {:hot_path_query, ^handler, _}
    refute_received {:trace, ^pid, :call, {:file, :read_file, _}}
  end

  defp comment(view, text) do
    view |> form("#pad-comment-form", comment: %{text: text}) |> render_submit()
  end

  defp comment_note(project) do
    Clay.Chat.append(project, :pad_item,
      source: "post_note",
      note: "measurement",
      text: "Wall: 1.6 mm",
      pictures: []
    )
  end

  defp chat_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#chat-entries > .kc-item")
    |> LazyHTML.attribute("id")
  end

  defp input_value(view, selector) do
    [value] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("input")
      |> LazyHTML.attribute("value")

    value
  end

  defp held_turn(p, opts \\ []) do
    original = Application.fetch_env!(:clay, :claude)
    fake = Path.join(p.dir, "fake-claude")
    fifo = Path.join(p.dir, "turn-fifo")
    {_, 0} = System.cmd("mkfifo", [fifo])

    File.write!(
      fake,
      "#!/bin/sh\nread line < '#{fifo}'\n"
    )

    File.chmod!(fake, 0o755)
    Application.put_env(:clay, :claude, fake)
    on_exit(fn -> Application.put_env(:clay, :claude, original) end)
    Clay.Projects.update(p, agent_backend: "claude")
    pid = start_supervised!({Clay.Agent, p.id})
    Clay.Chat.subscribe(p.id)

    if Keyword.get(opts, :running, true) do
      assert :ok = Clay.Agent.send_message(p.id, "Inspect the opening")
      assert_receive {:agent, :running}, 5_000
    end

    _ = :sys.get_state(pid)
    pid
  end

  defp pad_list?(value) when is_list(value),
    do: Enum.any?(value, &match?(%{"kind" => "pad_item"}, &1))

  defp pad_list?(_), do: false
end
