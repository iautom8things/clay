defmodule ClayWeb.StudioCuesTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest
  alias Clay.{History, Projects}
  alias Clay.Studio.Cues

  setup :register_and_log_in_local_owner
  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    dir = Path.join(tmp, "studio_cues")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "main.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: "cue-test", objects: [], negatives: [], collisions: []})
    )

    %{project: Projects.get!("studio_cues")}
  end

  defp publish(ctx, changes \\ %{}) do
    attrs =
      Map.merge(
        %{
          turn_id: "turn",
          feed_id: "main",
          generation: 1,
          kind: :part_completed,
          targets: ["base"],
          result: %{h: "mesh-hash"}
        },
        changes
      )

    Cues.publish(ctx.scope, ctx.project.id, attrs)
  end

  defp cursor(view), do: :sys.get_state(view.pid).socket.assigns.studio_cursor

  defp await_page(view, seq) do
    assert_push_event(view, "studio:cues", %{through_seq: ^seq}, 2000)
  end

  @tag spec: [
         "clay.studio_cues.recovery",
         "clay.studio_cues.bounded",
         "clay.studio_composition.feature_ownership"
       ]
  test "two tabs apply the same snapshot and resume independently after reconnect", ctx do
    {:ok, tab_a, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    {:ok, tab_b, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert {:ok, %{seq: 1}} = publish(ctx)
    await_page(tab_a, 1)
    await_page(tab_b, 1)
    assert cursor(tab_a) == {"turn", 1}
    assert cursor(tab_b) == {"turn", 1}
    render_hook(tab_a, "studio_ack", %{turn_id: "turn", through_seq: 1})
    assert {:ok, %{seq: 2}} = publish(ctx, %{kind: :turn_completed})
    await_page(tab_a, 2)
    # B deliberately has not acknowledged its first page.
    assert cursor(tab_b) == {"turn", 1}
    render_hook(tab_b, "studio_resume", %{})

    assert_push_event(
      tab_b,
      "studio:cues",
      %{snapshot: true, through_seq: 2, cues: [%{seq: 1}, %{seq: 2, kind: :turn_completed}]},
      2000
    )

    {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

    assert_push_event(
      reloaded,
      "studio:cues",
      %{snapshot: true, through_seq: 2, cues: [%{seq: 1}, %{seq: 2, kind: :turn_completed}]},
      2000
    )

    assigns = :sys.get_state(reloaded.pid).socket.assigns
    assert assigns.studio_cursor == {"turn", 2}
    refute Map.has_key?(assigns, :studio_cues)
    refute Map.has_key?(assigns, :studio_history)
    assert has_element?(reloaded, "#chat-entries[phx-update=stream]")
  end

  @tag spec: ["clay.studio_cues.recovery", "clay.studio_cues.bounded"]
  test "a busy cue journal queues one browser acknowledgement per delivered page", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert {:ok, %{seq: 1}} = publish(ctx)
    await_page(view, 1)

    ack_burst(view, 1)

    assert {:ok, %{seq: 2}} = publish(ctx)
    await_page(view, 2)
    ack_burst(view, 2)

    render_hook(view, "studio_resume", %{turn_id: "turn", through_seq: 999})
    assert_push_event(view, "studio:cues", %{snapshot: true, through_seq: 2}, 2000)
    ack_burst(view, 2)

    assert {:ok, %{seq: 3}} = publish(ctx, %{kind: :turn_completed})
    await_page(view, 3)
  end

  defp ack_burst(view, seq) do
    owner = view.pid
    :ok = :sys.suspend(Cues)

    try do
      for _ <- 1..20 do
        render_hook(view, "studio_ack", %{turn_id: "turn", through_seq: seq})
      end

      assert has_element?(view, "#chat-entries")
      {:messages, messages} = Process.info(Process.whereis(Cues), :messages)

      assert Enum.count(messages, fn
               {:"$gen_cast", {:ack, ^owner, _, "turn", ^seq}} -> true
               _ -> false
             end) == 1
    after
      :sys.resume(Cues)
    end
  end

  @tag spec: "clay.studio_cues.recovery"
  test "duplicate envelopes have no effect and a gap requests an authoritative snapshot", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert {:ok, row} = publish(ctx)
    await_page(view, 1)
    ref = :sys.get_state(view.pid).socket.assigns.studio_subscription

    page = %{
      topic: "studio:#{ctx.project.id}",
      project_id: ctx.project.id,
      turn_id: "turn",
      from_seq: 1,
      through_seq: 1,
      snapshot: true,
      cues: [row],
      generations: %{"main" => 1}
    }

    send(view.pid, {:studio_cues, ref, page})
    assert cursor(view) == {"turn", 1}
    refute_push_event(view, "studio:cues", _)
    send(view.pid, {:studio_cues, ref, %{page | from_seq: 9, through_seq: 9, snapshot: false}})
    assert_push_event(view, "studio:cues", %{snapshot: true, from_seq: 1, through_seq: 1}, 2000)
    assert cursor(view) == {"turn", 1}
    # A forged browser ack must not advance the server's cursor.
    render_hook(view, "studio_ack", %{turn_id: "turn", through_seq: 999})
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed})
    assert cursor(view) == {"turn", 1}
    render_hook(view, "studio_ack", %{turn_id: "turn", through_seq: 1})
    await_page(view, 2)
  end

  @tag spec: ["clay.studio_cues.recovery", "clay.studio_cues.bounded"]
  test "a slow routed tab follows intervening turns without resetting to the newest", ctx do
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed})
    {:ok, fast, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    {:ok, slow, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    await_page(fast, 1)
    await_page(slow, 1)
    render_hook(fast, "studio_ack", %{turn_id: "turn", through_seq: 1})

    for turn <- ["turn-2", "turn-3"] do
      assert {:ok, _} = publish(ctx, %{turn_id: turn, kind: :turn_completed})
      assert_push_event(fast, "studio:cues", %{turn_id: ^turn, snapshot: false}, 2000)
      render_hook(fast, "studio_ack", %{turn_id: turn, through_seq: 1})
    end

    render_hook(slow, "studio_ack", %{turn_id: "turn", through_seq: 1})
    assert_push_event(slow, "studio:cues", %{turn_id: "turn-2", snapshot: false}, 2000)
    render_hook(slow, "studio_ack", %{turn_id: "turn-2", through_seq: 1})
    assert_push_event(slow, "studio:cues", %{turn_id: "turn-3", snapshot: false}, 2000)
  end

  @tag spec: "clay.studio_cues.recovery"
  test "an ahead cursor receives its replacement snapshot and later turns", ctx do
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed})
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    await_page(view, 1)
    render_hook(view, "studio_resume", %{turn_id: "turn", through_seq: 999})
    assert_push_event(view, "studio:cues", %{snapshot: true, from_seq: 1, through_seq: 1}, 2000)
    render_hook(view, "studio_ack", %{turn_id: "turn", through_seq: 1})
    assert {:ok, _} = publish(ctx, %{turn_id: "next", kind: :turn_completed})
    assert_push_event(view, "studio:cues", %{turn_id: "next", through_seq: 1}, 2000)
  end

  @tag spec: "clay.studio_cues.recovery"
  test "an ahead cursor pages the replacement snapshot before continuing", ctx do
    for _ <- 1..70, do: assert({:ok, _} = publish(ctx))
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    await_page(view, 64)
    render_hook(view, "studio_resume", %{turn_id: "turn", through_seq: 999})
    assert_push_event(view, "studio:cues", %{snapshot: true, from_seq: 1, through_seq: 64}, 2000)
    render_hook(view, "studio_ack", %{turn_id: "turn", through_seq: 64})

    assert_push_event(
      view,
      "studio:cues",
      %{snapshot: false, from_seq: 65, through_seq: 70},
      2000
    )

    render_hook(view, "studio_ack", %{turn_id: "turn", through_seq: 70})
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed})
    assert_push_event(view, "studio:cues", %{from_seq: 71, through_seq: 71}, 2000)
  end

  @tag spec: ["clay.studio_cues.owner_bridge", "clay.project_access.tenant_boundary"]
  test "foreign project pages and feed requests cannot subscribe to the owner's stream", ctx do
    other = Clay.AccountsFixtures.user_fixture()
    foreign_conn = log_in_user(build_conn(), other)
    assert {:error, {:redirect, %{to: "/"}}} = live(foreign_conn, ~p"/p/#{ctx.project.id}")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    # Resume accepts only a cursor on the existing authenticated subscription.
    render_hook(view, "studio_resume", %{project_id: Ecto.UUID.generate(), feed_id: "foreign"})
    assert {:ok, _} = publish(ctx)
    assert_push_event(view, "studio:cues", %{project_id: id, through_seq: 1}, 2000)
    assert id == ctx.project.id
  end

  @tag spec: ["clay.studio_cues.owner_bridge", "clay.project_access.persisted_ownership"]
  test "an existing page loses its stream when persisted ownership changes", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert {:ok, _} = publish(ctx)
    await_page(view, 1)
    other = Clay.AccountsFixtures.user_fixture()

    Clay.Repo.get!(Clay.Projects.Record, ctx.project.id)
    |> Ecto.Changeset.change(tenant_id: other.tenant_id)
    |> Clay.Repo.update!()

    render_hook(view, "studio_ack", %{turn_id: "turn", through_seq: 1})
    assert_redirect(view, "/")
  end

  @tag spec: "clay.studio_cues.recovery"
  test "a known browser cursor resumes with continuation rather than losing its next page", ctx do
    assert {:ok, _} = publish(ctx)
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed})
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    await_page(view, 2)
    render_hook(view, "studio_resume", %{turn_id: "turn", through_seq: 1})

    assert_push_event(
      view,
      "studio:cues",
      %{snapshot: false, from_seq: 2, through_seq: 2, cues: [%{seq: 2, kind: :turn_completed}]},
      2000
    )

    assert cursor(view) == {"turn", 2}
  end

  @tag spec: ["clay.studio_cues.recovery", "clay.studio_composition.event_contract"]
  test "late delivery for a destroyed subscription leaves the current page untouched", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    socket = :sys.get_state(view.pid).socket

    assert {:noreply, ^socket} =
             ClayWeb.Project.Live.Cues.info({:studio_cues, make_ref(), %{}}, socket)

    assert {:noreply, ^socket} =
             ClayWeb.Project.Live.Cues.info({:studio_cues_closed, make_ref()}, socket)

    assert ClayWeb.ProjectLive.event_owner("studio_ack") == ClayWeb.Project.Live.Cues
    assert ClayWeb.ProjectLive.event_owner("studio_resume") == ClayWeb.Project.Live.Cues
  end
end
