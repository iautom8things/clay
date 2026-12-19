defmodule Clay.Agent.TemplateOfferTest do
  # The workspace, the agent CLI and the router are app config.
  # shared: application config claude, screen_chat, screening, template_router and related settings is global
  use Clay.DataCase, async: false
  @moduletag area: :agent

  alias Clay.{Agent, Chat, History, Projects}
  alias Clay.ScreeningFakes, as: Fake

  setup do
    keys = [:workspace, :claude, :screening, :screen_chat, :template_router]
    original = Map.new(keys, &{&1, Application.fetch_env(:clay, &1)})
    tmp = Path.join(System.tmp_dir!(), "clay-offer-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :template_router, enabled: true)
    Application.put_env(:clay, :screen_chat, false)

    # A stand-in for `claude -p` that leaves a mark, and its prompt, when it runs.
    ran = Path.join(tmp, "agent-ran")
    prompts = Path.join(tmp, "agent-prompts")
    cli = Path.join(tmp, "fake-claude")

    File.write!(cli, """
    #!/bin/sh
    echo run >> #{ran}
    printf '%s\\n' "$2" >> #{prompts}
    echo '{"type":"system","subtype":"init","session_id":"fake"}'
    echo '{"type":"assistant","message":{"content":[{"type":"text","text":"On it"}]}}'
    echo '{"type":"result","is_error":false}'
    """)

    File.chmod!(cli, 0o755)
    Application.put_env(:clay, :claude, cli)

    on_exit(fn ->
      for {key, value} <- original do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      History.settle()
      File.rm_rf!(tmp)
    end)

    {:ok, project} = Projects.create("Calipers bin")
    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))
    %{project: project, ran: ran, prompts: prompts}
  end

  defp jev(scores),
    do: Application.put_env(:clay, :screening, jev: Fake.endpoint(Fake.jev_templates(scores)))

  defp runs(ran), do: if(File.exists?(ran), do: ran |> File.read!() |> String.split(), else: [])

  # Moderation that holds a message containing `text` until the test sends `:screen`.
  defp held_moderation(text) do
    test = self()

    [
      api_key: "fake-key",
      plug: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        if body =~ text do
          send(test, {:screening, self()})

          receive do
            :screen -> :ok
          end
        end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(Fake.moderation()))
      end
    ]
  end

  # A router answer that waits until the test sends `:route` to the returned pid.
  defp held_router(scores) do
    test = self()

    hold = fn ->
      send(test, {:routing, self()})

      receive do
        :route -> :ok
      end
    end

    Application.put_env(:clay, :screening, jev: Fake.jev_router(scores, hold))
  end

  test "a request a template can make is offered it, and no agent starts", %{
    project: project,
    ran: ran
  } do
    jev(%{"gridfinity_bin" => 0.94})
    assert :ok = Agent.send_message(project.slug, "A 2x1 gridfinity bin for my calipers")

    assert_receive {:chat, %{"kind" => "template"} = offer}, 5_000
    assert_receive {:agent, :idle}, 5_000

    assert %{
             "template" => "gridfinity_bin",
             "title" => "Gridfinity bin",
             "prompt" => "A 2x1 gridfinity bin for my calipers"
           } = offer

    assert Agent.status(project.slug) == :idle
    assert runs(ran) == []
    assert [%{"kind" => "user"}, %{"kind" => "template"}] = Chat.history(project)
  end

  test "Ask Claude instead sends the request once, and later messages go straight to the agent",
       %{project: project, ran: ran} do
    jev(%{"hook" => 0.9})
    Agent.send_message(project.slug, "A hook for my extension cord")
    assert_receive {:chat, %{"kind" => "template", "id" => id}}, 5_000
    assert_receive {:agent, :idle}, 5_000

    assert :ok = Agent.decline_template(project.slug, id)
    assert {:error, :busy} = Agent.decline_template(project.slug, id)
    assert_receive {:chat, %{"kind" => "assistant", "text" => "On it"}}, 10_000
    assert_receive {:agent, :idle}, 10_000
    assert runs(ran) == ["run"]
    assert {:error, :settled} = Agent.decline_template(project.slug, id)

    Agent.send_message(project.slug, "Make the hook deeper")
    refute_receive {:chat, %{"kind" => "template"}}, 500
    assert_receive {:agent, :idle}, 10_000
    assert runs(ran) == ["run", "run"]
  end

  test "below the threshold, or with Jev down, the agent starts as before", %{
    project: project,
    ran: ran
  } do
    jev(%{"gridfinity_bin" => 0.4})
    Agent.send_message(project.slug, "A lamp shade with a twist")
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    assert_receive {:agent, :idle}, 10_000
    assert runs(ran) == ["run"]
    refute Enum.any?(Chat.history(project), &(&1["kind"] == "template"))
  end

  test "an outage starts the agent", %{project: project, ran: ran} do
    Application.put_env(:clay, :screening, jev: Fake.endpoint(%{}, 503))
    Agent.send_message(project.slug, "A gridfinity bin")
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    assert_receive {:agent, :idle}, 10_000
    assert runs(ran) == ["run"]
  end

  test "after a fresh conversation the next message goes to the agent, not the router", %{
    project: project,
    ran: ran
  } do
    jev(%{"hook" => 0.4})
    Agent.send_message(project.slug, "A hook with a twist")
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    assert_receive {:agent, :idle}, 10_000

    Agent.reset(project.slug)
    assert Clay.Projects.get!(project.slug).agent_sessions == %{}

    jev(%{"hook" => 0.99})
    Agent.send_message(project.slug, "A plain hook")
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    assert_receive {:agent, :idle}, 10_000
    assert runs(ran) == ["run", "run"]
    refute Enum.any?(Chat.history(project), &(&1["kind"] == "template"))
  end

  test "an offer something was said after can't be declined, also after a reset", %{
    project: project,
    ran: ran
  } do
    jev(%{"hook" => 0.9})
    Agent.send_message(project.slug, "A hook for my extension cord")
    assert_receive {:chat, %{"kind" => "template", "id" => id}}, 5_000
    assert_receive {:agent, :idle}, 5_000

    Agent.send_message(project.slug, "Actually, a shelf bracket")
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    assert_receive {:agent, :idle}, 10_000

    Agent.reset(project.slug)
    assert {:error, :settled} = Agent.decline_template(project.slug, id)
    refute_receive {:chat, %{"kind" => "assistant"}}, 300
    assert runs(ran) == ["run"]
  end

  test "with chat screening on, an allowed first message is routed", %{
    project: project,
    ran: ran
  } do
    Application.put_env(:clay, :screen_chat, true)

    Application.put_env(:clay, :screening,
      jev: Fake.jev_router(%{"gridfinity_bin" => 0.95}),
      moderation: Fake.endpoint(Fake.moderation())
    )

    assert :ok = Agent.send_message(project.slug, "A 2x1 gridfinity bin")
    assert_receive {:chat, %{"kind" => "template", "template" => "gridfinity_bin"}}, 5_000
    assert_receive {:agent, :idle}, 5_000
    assert runs(ran) == []
    assert [%{"kind" => "user"}, %{"kind" => "template"}] = Chat.history(project)
  end

  test "a message sent while routing runs both with the agent, without an offer", %{
    project: project,
    ran: ran,
    prompts: prompts
  } do
    held_router(%{"gridfinity_bin" => 0.95})
    Agent.send_message(project.slug, "A gridfinity bin")
    assert_receive {:routing, router}, 5_000
    Agent.send_message(project.slug, "with a label slot")

    send(router, :route)
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    assert_receive {:agent, :idle}, 10_000
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    assert_receive {:agent, :idle}, 10_000
    assert runs(ran) == ["run", "run"]
    assert File.read!(prompts) =~ "A gridfinity bin"
    assert File.read!(prompts) =~ "with a label slot"
    refute Enum.any?(Chat.history(project), &(&1["kind"] == "template"))
  end

  test "with screening on, a message still being screened when routing answers runs both", %{
    project: project,
    ran: ran,
    prompts: prompts
  } do
    Application.put_env(:clay, :screen_chat, true)
    test = self()

    hold = fn ->
      send(test, {:routing, self()})

      receive do
        :route -> :ok
      end
    end

    Application.put_env(:clay, :screening,
      jev: Fake.jev_router(%{"gridfinity_bin" => 0.95}, hold),
      moderation: held_moderation("label slot")
    )

    Agent.send_message(project.slug, "A gridfinity bin")
    assert_receive {:routing, router}, 5_000
    Agent.send_message(project.slug, "with a label slot")
    assert_receive {:screening, screener}, 5_000

    send(router, :route)
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    send(screener, :screen)
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    assert_receive {:agent, :idle}, 10_000

    assert runs(ran) == ["run", "run"]
    assert File.read!(prompts) =~ "A gridfinity bin"
    assert File.read!(prompts) =~ "with a label slot"
    refute Enum.any?(Chat.history(project), &(&1["kind"] == "template"))
  end

  test "Ask Claude instead while a later message is screened is busy, then settled", %{
    project: project,
    ran: ran
  } do
    Application.put_env(:clay, :screen_chat, true)

    Application.put_env(:clay, :screening,
      jev: Fake.jev_router(%{"hook" => 0.9}),
      moderation: held_moderation("deeper")
    )

    Agent.send_message(project.slug, "A hook for my extension cord")
    assert_receive {:chat, %{"kind" => "template", "id" => id}}, 5_000
    assert_receive {:agent, :idle}, 5_000

    Agent.send_message(project.slug, "Make it deeper")
    assert_receive {:screening, screener}, 5_000
    assert {:error, :busy} = Agent.decline_template(project.slug, id)

    send(screener, :screen)
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    assert_receive {:agent, :idle}, 10_000
    assert {:error, :settled} = Agent.decline_template(project.slug, id)
    assert runs(ran) == ["run"]
  end

  test "Stop while routing drops the routed message and pauses the queued one until Send now", %{
    project: project,
    ran: ran,
    prompts: prompts
  } do
    held_router(%{"gridfinity_bin" => 0.95})
    Agent.send_message(project.slug, "A gridfinity bin")
    assert_receive {:routing, router}, 5_000
    ref = Process.monitor(router)
    Agent.send_message(project.slug, "with a label slot")

    Agent.stop_turn(project.slug)
    assert_receive {:DOWN, ^ref, :process, _, _}, 1_000
    assert_receive {:agent, :idle}, 10_000
    refute_receive {:chat, %{"kind" => "assistant"}}, 200
    assert runs(ran) == []

    assert [%{id: queued_id, text: "with a label slot", paused: true}] =
             Agent.pending_queue(project.id)

    assert :ok = Agent.send_queued_now(project.slug, queued_id)
    assert_receive {:chat, %{"kind" => "assistant"}}, 10_000
    assert_receive {:agent, :idle}, 10_000

    assert runs(ran) == ["run"]
    assert File.read!(prompts) =~ "with a label slot"
    refute File.read!(prompts) =~ "A gridfinity bin"
    [{pid, _}] = Registry.lookup(Clay.AgentRegistry, project.id)
    assert %{queue: [], routing: nil} = :sys.get_state(pid)
  end
end
