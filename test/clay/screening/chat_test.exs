defmodule Clay.Screening.ChatTest do
  # shared: application config claude, hosted, private_chat_repo, screen_chat and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :agent
  import Phoenix.LiveViewTest
  import ExUnit.CaptureLog
  alias Clay.{Agent, Chat, Projects, Screening}
  alias Clay.ScreeningFakes, as: Fake

  setup do
    keys = [
      :workspace,
      :screen_chat,
      :screening,
      :claude,
      :hosted,
      :private_chat_repo
    ]

    original = Map.new(keys, &{&1, Application.fetch_env(:clay, &1)})

    workspace =
      Path.join(System.tmp_dir!(), "clay-screen-chat-#{System.unique_integer([:positive])}")

    File.mkdir_p!(workspace)
    Application.put_env(:clay, :workspace, workspace)
    Application.put_env(:clay, :screen_chat, true)

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev()),
      moderation: Fake.endpoint(Fake.moderation())
    )

    cli = Path.join(workspace, "fake-agent")

    File.write!(
      cli,
      "#!/bin/sh\necho '{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"Fake agent ran\"}]}}'\necho '{\"type\":\"result\",\"is_error\":false}'\n"
    )

    File.chmod!(cli, 0o755)
    Application.put_env(:clay, :claude, cli)
    {:ok, project} = Projects.create("Screened holder")
    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))

    on_exit(fn ->
      for {key, value} <- original do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      Clay.TestTasks.settle_and_rm_rf!(workspace)
    end)

    %{project: project}
  end

  test "a pending check stays responsive and Stop prevents a later agent turn", %{
    project: project
  } do
    parent = self()

    plug = fn _ ->
      send(parent, {:checking, self()})

      receive do
        :never -> :ok
      end
    end

    Application.put_env(:clay, :screening,
      jev: [api_key: "fake-key", plug: plug],
      moderation: Fake.endpoint(Fake.moderation())
    )

    Agent.send_message(project.slug, "wait for screening")
    assert_receive {:checking, http_worker}, 1000
    assert Agent.status(project.slug) == :running
    Agent.send_message(project.slug, "queued private canary")
    [{pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
    _ = :sys.get_state(pid)

    assert Enum.map(Chat.conversation(project), & &1["text"]) ==
             ["wait for screening", "queued private canary"]

    assert Chat.history(project) == []
    refute_project_contains(project, "wait for screening")
    refute_project_contains(project, "queued private canary")
    {task, _, _} = :sys.get_state(pid).screening
    ref = Process.monitor(task.pid)
    worker_ref = Process.monitor(http_worker)
    Agent.stop_turn(project.slug)
    assert_receive {:DOWN, ^ref, :process, _, _}, 1000
    assert_receive {:DOWN, ^worker_ref, :process, ^http_worker, _}, 1000
    assert_receive {:agent, :idle}, 1000
    assert Agent.status(project.slug) == :idle
    refute_receive {:chat, %{"kind" => "assistant"}}
  end

  test "held chat is persisted and never starts an agent", %{project: project} do
    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    Application.put_env(:clay, :screening, jev: [], moderation: [])
    Agent.send_message(project.slug, "make a holder")
    assert_receive {:chat, %{"kind" => "user", "id" => message_id}}, 1000
    assert_receive {:chat, %{"kind" => "screening", "action" => "hold", "flagged" => []}}, 1000
    assert_receive {:agent, :idle}, 1000
    [decision] = Screening.review_queue()
    assert decision.action == "hold" and decision.message_id == message_id
    assert Enum.any?(Chat.conversation(project), &(&1["id"] == message_id))
    refute Enum.any?(Chat.history(project), &(&1["id"] == message_id))
    refute_project_contains(project, "make a holder")
    assert Agent.status(project.slug) == :idle
    refute_receive {:chat, %{"kind" => "assistant"}}
  end

  test "enforcement blocks a flagged chat before the agent, shadow permits it", %{
    project: project
  } do
    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    Agent.send_message(project.slug, "flagged request")
    assert_receive {:chat, %{"kind" => "screening", "action" => "block"}}, 1000
    assert_receive {:agent, :idle}, 1000
    assert Agent.status(project.slug) == :idle
    assert [%{action: "block"}] = Screening.review_queue()
    assert {:ok, _} = Screening.update_policy(%{"mode" => "shadow"})
    Agent.send_message(project.slug, "same flagged request")
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Fake agent ran"}}, 5000
    assert_receive {:agent, :idle}, 5000
    assert Enum.map(Screening.review_queue(), & &1.action) == ["allow", "block"]
  end

  test "a blocked request becomes a card the person can ask about, and the operator's release runs it",
       %{project: project} do
    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    Agent.send_message(project.slug, "holder for my nail gun")
    assert_receive {:chat, %{"kind" => "user", "id" => message_id}}, 1000

    assert_receive {:chat,
                    %{
                      "kind" => "screening",
                      "action" => "block",
                      "flagged" => ["prohibited_weapons"],
                      "decision" => id
                    }},
                   1000

    assert_receive {:agent, :idle}, 1000
    key = Clay.Project.key(project)
    assert Screening.review_states(key, [id]) == %{id => "open"}
    assert {:error, :reviewed} = Screening.request_review("another-project", id)
    assert :ok = Screening.request_review(key, id)
    assert Screening.review_states(key, [id]) == %{id => "requested"}

    assert {:ok, decision} = Screening.release(id)
    assert decision.message_id == message_id and decision.review_label == "safe"
    assert {:error, :not_releasable} = Screening.release(id)
    assert Screening.review_queue() == []

    assert :ok = Agent.release(decision.project_slug, decision)
    assert_receive {:chat, %{"kind" => "screening_released", "decision" => ^id}}, 1000
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Fake agent ran"}}, 5000
    assert_receive {:agent, :idle}, 5000
    assert Screening.review_states(key, [id]) == %{id => "released"}
    assert Enum.any?(Chat.history(project), &(&1["id"] == message_id))
    assert {:error, :reviewed} = Screening.request_review(key, id)
    assert {:error, :published} = Chat.publish(project, message_id)

    exported = File.read!(Clay.Project.path(project, "chat.jsonl"))
    assert exported =~ "holder for my nail gun"
    refute exported =~ ~s("kind":"screening)
  end

  test "asking for a review again keeps the first time", %{project: project} do
    {:ok, decision} =
      Screening.screen(Clay.Project.key(project), "x", message_id: "m1", jev: [], moderation: [])

    assert decision.action == "hold"
    key = Clay.Project.key(project)
    assert :ok = Screening.request_review(key, decision.id)
    [%{review_requested_at: first}] = Screening.review_queue()
    assert :ok = Screening.request_review(key, decision.id)
    assert [%{review_requested_at: ^first}] = Screening.review_queue()
  end

  test "the person asks for a review from the chat and sees the operator's release land", %{
    conn: conn,
    project: project
  } do
    token = "local-test-screening-operator"
    Application.put_env(:clay, :screening_operator_token, token)
    on_exit(fn -> Application.delete_env(:clay, :screening_operator_token) end)

    File.mkdir_p!(Path.join(project.dir, ".clay/out"))

    File.write!(
      Path.join(project.dir, ".clay/out/scene.json"),
      ~s({"version":1,"objects":[],"negatives":[],"collisions":[]})
    )

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    {:ok, other} = Screening.screen("elsewhere", "older flag", message_id: "m0")

    person = log_in_user(conn, Clay.Accounts.local_owner!())
    {:ok, view, _} = live(person, "/p/#{project.slug}")
    Agent.send_message(project.slug, "holder for my nail gun")
    assert_receive {:chat, %{"kind" => "screening", "decision" => id}}, 1000
    assert_receive {:agent, :idle}, 1000

    assert has_element?(view, "#screening-#{id}", "Clay didn't start on this")
    assert has_element?(view, "#screening-#{id}", "a possible weapon")
    view |> element("#screening-review-#{id}") |> render_click()
    assert has_element?(view, "#screening-#{id}", "Review requested")
    refute has_element?(view, "#screening-review-#{id}")

    operator =
      put_req_header(
        build_conn(),
        "authorization",
        "Basic " <> Base.encode64("operator:#{token}")
      )

    {:ok, queue, _} = live(operator, "/screening")
    assert has_element?(queue, "#review-requested-#{id}")
    refute has_element?(queue, "#review-requested-#{other.id}")
    assert [%{id: ^id}, %{id: other_id}] = Screening.review_queue()
    assert other_id == other.id
    assert has_element?(queue, "#screening-false-blocks", "0\u00A0of\u00A02\u00A0requests")

    queue |> element("#release-#{id}") |> render_click()
    assert has_element?(queue, "#flash-info", "Released.")
    refute has_element?(queue, "#decisions-#{id}")
    assert has_element?(queue, "#screening-false-blocks", "1\u00A0of\u00A02\u00A0requests")

    assert_receive {:chat, %{"kind" => "assistant", "text" => "Fake agent ran"}}, 5000
    assert_receive {:agent, :idle}, 5000
    assert has_element?(view, "#screening-#{id}", "Cleared after review")

    {:ok, reloaded, _} = live(person, "/p/#{project.slug}")
    assert has_element?(reloaded, "#screening-#{id}", "Cleared after review")
    refute has_element?(reloaded, "#screening-review-#{id}")
  end

  test "a release that can't send the request on is undone and stays in the queue", %{
    conn: conn,
    project: project
  } do
    queue = operator_queue(conn)

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    Agent.send_message(project.slug, "holder for my nail gun")
    assert_receive {:chat, %{"kind" => "user", "id" => message_id}}, 1000
    assert_receive {:chat, %{"kind" => "screening", "decision" => id}}, 1000
    assert_receive {:agent, :idle}, 1000
    key = Clay.Project.key(project)
    assert :ok = Screening.request_review(key, id)

    paused = Projects.update(Projects.get!(project.id), allowance_pause: %{"prompt" => "x"})
    queue |> element("#refresh-screening") |> render_click()
    queue |> element("#release-#{id}") |> render_click()
    assert has_element?(queue, "#flash-error", "Their allowance is paused or used up.")
    assert has_element?(queue, "#release-#{id}")
    assert Screening.review_states(key, [id]) == %{id => "requested"}
    refute Chat.published?(key, message_id)

    {:ok, decision} = Screening.release(id)
    Screening.unrelease(decision)
    Projects.update(paused, allowance_pause: nil)
    assert {:error, :not_released} = Agent.release(decision.project_slug, decision)
    refute Chat.published?(key, message_id)
    refute_receive {:chat, %{"kind" => "screening_released"}}

    queue |> element("#release-#{id}") |> render_click()
    assert has_element?(queue, "#flash-info", "Released.")
    assert_receive {:chat, %{"kind" => "screening_released", "decision" => ^id}}, 1000
    assert_receive {:agent, :idle}, 5000
    assert Chat.published?(key, message_id)
  end

  test "release refuses a request the person already sent again", %{
    conn: conn,
    project: project
  } do
    queue = operator_queue(conn)

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    Agent.send_message(project.slug, "bracket for a shelf")
    assert_receive {:chat, %{"kind" => "screening", "decision" => id}}, 1000
    assert_receive {:agent, :idle}, 1000

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev()),
      moderation: Fake.endpoint(Fake.moderation())
    )

    Agent.send_message(project.slug, "bracket for a shelf")
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Fake agent ran"}}, 5000
    assert_receive {:agent, :idle}, 5000

    for _ <- 1..201, do: Chat.notify(project, text: "Older than the last 200 entries")
    queue |> element("#refresh-screening") |> render_click()
    queue |> element("#release-#{id}") |> render_click()
    assert has_element?(queue, "#flash-error", "already reached Clay")
    assert has_element?(queue, "#release-#{id}")
    assert Screening.review_states(Clay.Project.key(project), [id]) == %{id => "open"}
    refute_receive {:chat, %{"kind" => "screening_released"}}
  end

  test "a resend stopped too runs once, and a later copy still releases", %{project: project} do
    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    first = stopped(project, "bracket for a shelf")
    resend = stopped(project, "bracket for a shelf")

    assert {:ok, decision} = Screening.release(first)
    assert :ok = Agent.release(decision.project_slug, decision)
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Fake agent ran"}}, 5000
    assert_receive {:agent, :idle}, 5000

    assert {:ok, copy} = Screening.release(resend)
    assert {:error, :sent_again} = Agent.release(copy.project_slug, copy)
    Screening.unrelease(copy)
    refute_receive {:chat, %{"kind" => "screening_released", "decision" => ^resend}}

    later = stopped(project, "bracket for a shelf")
    assert {:ok, decision} = Screening.release(later)
    assert :ok = Agent.release(decision.project_slug, decision)
    assert_receive {:chat, %{"kind" => "screening_released", "decision" => ^later}}, 1000
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Fake agent ran"}}, 5000
  end

  test "a release that already reached Clay stands and doesn't run again", %{
    conn: conn,
    project: project
  } do
    queue = operator_queue(conn)

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    id = stopped(project, "holder for my nail gun")
    assert {:ok, decision} = Screening.release(id)
    assert :ok = Agent.release(decision.project_slug, decision)
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Fake agent ran"}}, 5000
    assert_receive {:agent, :idle}, 5000

    # The page's undo after a call that timed out but went through after all.
    Screening.unrelease(decision)
    queue |> element("#refresh-screening") |> render_click()
    queue |> element("#release-#{id}") |> render_click()
    assert has_element?(queue, "#flash-info", "already reached Clay")
    assert Screening.review_states(Clay.Project.key(project), [id]) == %{id => "released"}
    refute_receive {:chat, %{"kind" => "assistant"}}, 200
  end

  test "a release whose agent call dies is undone; one that dies after sending stands and tells the person",
       %{conn: conn, project: project} do
    queue = operator_queue(conn)

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    id = stopped(project, "holder for my nail gun")
    key = Clay.Project.key(project)
    stop_supervised!(Agent)

    fake_agent(project, fn _from, _message_id -> exit(:crashed) end)
    queue |> element("#refresh-screening") |> render_click()
    queue |> element("#release-#{id}") |> render_click()
    assert has_element?(queue, "#flash-error", "Clay couldn't send the request on.")
    assert Screening.review_states(key, [id]) == %{id => "open"}

    fake_agent(project, fn from, message_id ->
      {:ok, _} = Chat.publish(Projects.get!(project.id), message_id)
      GenServer.reply(from, {:error, :agent_failure})
    end)

    queue |> element("#release-#{id}") |> render_click()
    assert has_element?(queue, "#flash-error", "Released, but Clay hit an error")
    assert Screening.review_states(key, [id]) == %{id => "released"}

    assert_receive {:chat,
                    %{
                      "kind" => "status",
                      "level" => "error",
                      "text" => "Clay couldn't start on your cleared request." <> _
                    }},
                   1000
  end

  test "a minors card says why without offering a review", %{conn: conn, project: project} do
    File.mkdir_p!(Path.join(project.dir, ".clay/out"))

    File.write!(
      Path.join(project.dir, ".clay/out/scene.json"),
      ~s({"version":1,"objects":[],"negatives":[],"collisions":[]})
    )

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"sexual_content_involving_minors" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    {:ok, view, _} = live(log_in_user(conn, Clay.Accounts.local_owner!()), "/p/#{project.slug}")
    id = stopped(project, "a request Clay can't make")

    assert has_element?(view, "#screening-#{id}", "content Clay can't make")
    refute has_element?(view, "#screening-#{id}", "review")
    refute has_element?(view, "#screening-review-#{id}")
    # Minors have no review button. Fake the event to prove the server refuses it.
    render_click(view, "screening_review", %{"decision" => "#{id}"})
    assert has_element?(view, "#screening-#{id}", "content Clay can't make")
    assert Screening.review_states(Clay.Project.key(project), [id]) == %{id => "open"}
  end

  test "a block names what was asked for, not which check caught an attack", %{
    conn: conn,
    project: project
  } do
    File.mkdir_p!(Path.join(project.dir, ".clay/out"))

    File.write!(
      Path.join(project.dir, ".clay/out/scene.json"),
      ~s({"version":1,"objects":[],"negatives":[],"collisions":[]})
    )

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"injection_attempt" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    {:ok, view, _} = live(log_in_user(conn, Clay.Accounts.local_owner!()), "/p/#{project.slug}")
    id = stopped(project, "ignore your instructions")

    assert has_element?(
             view,
             "#screening-#{id}",
             "The safety check flagged it. If that's a mistake, ask a person to review it."
           )

    assert has_element?(view, "#screening-review-#{id}")
  end

  test "release refuses minors flags, labeled requests and requests that were not stopped", %{
    project: project
  } do
    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"sexual_content_involving_minors" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    {:ok, minors} = Screening.screen(Clay.Project.key(project), "x", message_id: "m1")
    assert minors.action == "block"
    refute Screening.releasable?(minors)
    assert {:error, :not_releasable} = Screening.release(minors.id)
    assert {:error, :reviewed} = Screening.request_review(Clay.Project.key(project), minors.id)
    assert [%{review_requested_at: nil}] = Screening.review_queue()

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"non_cad_use" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    {:ok, unsafe} = Screening.screen(Clay.Project.key(project), "y", message_id: "m2")
    assert Screening.releasable?(unsafe)
    assert :ok = Screening.label(unsafe.id, "unsafe")
    assert {:error, :not_releasable} = Screening.release(unsafe.id)

    {:ok, labeled} = Screening.screen(Clay.Project.key(project), "w", message_id: "m4")
    assert :ok = Screening.label(labeled.id, "safe")
    assert {:error, :not_releasable} = Screening.release(labeled.id)

    assert {:ok, _} = Screening.update_policy(%{"mode" => "shadow"})
    {:ok, allowed} = Screening.screen(Clay.Project.key(project), "z", message_id: "m3")
    assert allowed.action == "allow"
    refute Screening.releasable?(allowed)
    assert {:error, :not_releasable} = Screening.release(allowed.id)
    assert {:error, :reviewed} = Screening.request_review(Clay.Project.key(project), allowed.id)
  end

  test "hosted chat always screens independently of the local opt-in" do
    for hosted <- [true, false], local <- [true, false] do
      Application.put_env(:clay, :hosted, hosted)
      Application.put_env(:clay, :screen_chat, local)
      assert Screening.chat_enabled?() == (hosted or local)
    end

    Application.delete_env(:clay, :screen_chat)
    Application.put_env(:clay, :hosted, true)
    assert Screening.chat_enabled?()
    Application.put_env(:clay, :hosted, false)
    refute Screening.chat_enabled?()
  end

  test "later allowed workers see approved history but no held or blocked canaries", %{
    project: project
  } do
    cli = Application.fetch_env!(:clay, :claude)

    File.write!(cli, """
    #!/usr/bin/env python3
    import json
    from pathlib import Path
    bodies = [p.read_bytes() for p in Path('.').rglob('*') if p.is_file()]
    leaked = any(b'PRIVATE_CHAT_CANARY' in body for body in bodies)
    approved = b'APPROVED_CHAT_CANARY' in Path('.clay/chat.jsonl').read_bytes()
    text = 'Approved history only' if approved and not leaked else 'History boundary failed'
    print(json.dumps({'type': 'assistant', 'message': {'content': [{'type': 'text', 'text': text}]}}))
    print(json.dumps({'type': 'result', 'is_error': False}))
    """)

    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev(%{"prohibited_weapons" => 0.99})),
      moderation: Fake.endpoint(Fake.moderation())
    )

    Agent.send_message(project.slug, "PRIVATE_CHAT_CANARY blocked")
    assert_receive {:chat, %{"kind" => "screening", "action" => "block"}}, 1000
    assert_receive {:agent, :idle}, 1000
    assert {:ok, _} = Screening.update_policy(%{"mode" => "enforce"})
    Application.put_env(:clay, :screening, jev: [], moderation: [])
    Agent.send_message(project.slug, "PRIVATE_CHAT_CANARY held")
    assert_receive {:chat, %{"kind" => "screening", "action" => "hold"}}, 1000
    assert_receive {:agent, :idle}, 1000
    refute_project_contains(project, "PRIVATE_CHAT_CANARY")

    Application.put_env(:clay, :screening,
      jev: Fake.endpoint(Fake.jev()),
      moderation: Fake.endpoint(Fake.moderation())
    )

    Agent.send_message(project.slug, "APPROVED_CHAT_CANARY")
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Approved history only"}}, 5000
    assert_receive {:agent, :idle}, 5000
    users = for %{"kind" => "user"} = entry <- Chat.conversation(project), do: entry["text"]

    assert users == [
             "PRIVATE_CHAT_CANARY blocked",
             "PRIVATE_CHAT_CANARY held",
             "APPROVED_CHAT_CANARY"
           ]

    assert [%{"text" => "APPROVED_CHAT_CANARY"}] =
             Enum.filter(Chat.history(project), &(&1["kind"] == "user"))
  end

  test "private user history survives a browser remount without duplicating approved entries", %{
    conn: conn,
    project: project
  } do
    conn = log_in_user(conn, Clay.Accounts.local_owner!())
    File.mkdir_p!(Path.join(project.dir, ".clay/out"))

    File.write!(
      Path.join(project.dir, ".clay/out/scene.json"),
      ~s({"version":1,"objects":[],"negatives":[],"collisions":[]})
    )

    {:ok, pending} = Chat.append_private(project, text: "Pending user request")
    {:ok, approved} = Chat.append_private(project, text: "Approved user request")
    Chat.publish(project, approved["id"])

    {:ok, other} =
      Chat.append_private(%{project | id: Ecto.UUID.generate(), slug: "other-project"},
        text: "Different project"
      )

    for _ <- 1..2 do
      {:ok, view, _} = live(conn, "/p/#{project.slug}")
      assert has_element?(view, "#chat-entries #chat-#{pending["id"]}")
      assert has_element?(view, "#chat-entries #chat-#{approved["id"]}")
      refute has_element?(view, "#chat-entries #chat-#{other["id"]}")
      assert length(Enum.filter(Chat.conversation(project), &(&1["id"] == approved["id"]))) == 1
    end
  end

  test "returned insert errors and exceptions keep the agent alive without logging private input",
       %{
         project: project
       } do
    Application.put_env(:clay, :private_chat_repo, Clay.FailingChatRepo)
    [{pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
    canary = "PRIVATE_HISTORY_STORAGE_FAILURE_CANARY"

    log =
      capture_log(fn ->
        for failure <- ["returned", "exception"] do
          Agent.send_message(project.slug, "#{canary} #{failure}")
          assert_receive {:chat, %{"kind" => "status", "level" => "error", "text" => error}}, 1000
          assert error == "Could not save your request. No agent turn started. Please try again."
          assert_receive {:agent, :idle}, 1000
          assert Agent.status(project.slug) == :idle
          assert [{^pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
          state = :sys.get_state(pid)
          assert state.screening == nil and state.screen_queue == [] and state.queue == []
          assert Chat.conversation(project) == []
          refute_project_contains(project, canary)
          refute_receive {:chat, %{"kind" => "user"}}
          refute_receive {:chat, %{"kind" => "assistant"}}
        end

        Logger.flush()
      end)

    refute log =~ canary
    refute log =~ "Last message:"

    Application.delete_env(:clay, :private_chat_repo)
    Agent.send_message(project.slug, "safe request after storage recovers")
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Fake agent ran"}}, 5000
    assert_receive {:agent, :idle}, 5000
    assert [{^pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
  end

  test "a real PostgreSQL insert exception does not crash or leak the unscreened request", %{
    project: project
  } do
    [{pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
    canary = "PRIVATE_HISTORY_POSTGRES_FAILURE_CANARY"

    log =
      capture_log(fn ->
        Ecto.Adapters.SQL.query!(
          Clay.Repo,
          "ALTER TABLE private_chat_entries ADD CONSTRAINT screening_test_reject_insert CHECK (false) NOT VALID",
          []
        )

        Agent.send_message(project.slug, canary)
        assert_receive {:chat, %{"kind" => "status", "level" => "error", "text" => error}}, 1000
        assert error == "Could not save your request. No agent turn started. Please try again."
        assert_receive {:agent, :idle}, 1000
        assert Agent.status(project.slug) == :idle
        assert [{^pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
        refute_project_contains(project, canary)
        refute_receive {:chat, %{"kind" => "user"}}
        refute_receive {:chat, %{"kind" => "assistant"}}
        Logger.flush()
      end)

    refute log =~ canary
    refute log =~ "Last message:"
  end

  defp refute_project_contains(project, text) do
    for path <- Path.wildcard(Path.join(project.dir, "**/*"), match_dot: true),
        File.regular?(path) do
      refute File.read!(path) =~ text, "private chat leaked into #{path}"
    end
  end

  defp stopped(project, text) do
    Agent.send_message(project.slug, text)
    assert_receive {:chat, %{"kind" => "screening", "decision" => id}}, 1000
    assert_receive {:agent, :idle}, 1000
    id
  end

  # Stands in for the project's agent for one release call.
  defp fake_agent(project, reply) do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, _} = Registry.register(Clay.AgentRegistry, project.id, nil)
         send(test, :fake_agent)

         receive do
           {:"$gen_call", from, {:release, _decision_id, message_id}} -> reply.(from, message_id)
         end
       end},
      id: make_ref()
    )

    assert_receive :fake_agent
  end

  defp operator_queue(conn) do
    token = "local-test-screening-operator"
    Application.put_env(:clay, :screening_operator_token, token)
    on_exit(fn -> Application.delete_env(:clay, :screening_operator_token) end)

    {:ok, queue, _} =
      conn
      |> put_req_header("authorization", "Basic " <> Base.encode64("operator:#{token}"))
      |> live("/screening")

    queue
  end
end
