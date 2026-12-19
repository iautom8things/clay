defmodule ClayWeb.StoppedTurnLiveTest do
  # The workspace and the agent CLI are app config.
  # shared: application config claude, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  setup do
    tmp = Path.join(System.tmp_dir!(), "clay-stopped-live-#{System.unique_integer([:positive])}")
    workspace = Application.fetch_env!(:clay, :workspace)
    claude = Application.fetch_env!(:clay, :claude)
    Application.put_env(:clay, :workspace, tmp)

    dir = Path.join(tmp, "zt_stopped")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "zt_stopped.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      ~s({"version": 1, "objects": [], "negatives": [], "collisions": []})
    )

    entries = [
      %{"id" => "1", "kind" => "user", "text" => "A flexi bat", "at" => "2026-10-16T10:00:00Z"},
      %{
        "id" => "2",
        "kind" => "status",
        "level" => "error",
        "resume" => true,
        "text" => "The agent stopped responding for 5 min, so Clay ended the turn.",
        "at" => "2026-10-16T10:09:00Z"
      }
    ]

    File.write!(
      Path.join(dir, ".clay/chat.jsonl"),
      Enum.map(entries, &[Jason.encode!(&1), "\n"])
    )

    cli = Path.join(tmp, "fake-claude")

    File.write!(cli, """
    #!/bin/sh
    echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Picked it up"}]}}'
    echo '{"type":"result","is_error":false}'
    """)

    File.chmod!(cli, 0o755)
    Application.put_env(:clay, :claude, cli)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, workspace)
      Application.put_env(:clay, :claude, claude)
      Clay.History.settle()
      File.rm_rf(tmp)
    end)

    %{project: Clay.Projects.get!("zt_stopped")}
  end

  test "a stopped turn offers Continue, which picks the conversation up", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _html} = live(conn, ~p"/p/zt_stopped")
    assert has_element?(view, "#quick-continue")

    Clay.Chat.subscribe(Clay.Project.key(project))
    view |> element("#quick-continue") |> render_click()

    assert_receive {:chat, %{"kind" => "user", "text" => "Continue where you left off."}}, 5000
    assert_receive {:agent, :idle}, 10_000
    refute has_element?(view, "#quick-continue")
  end

  test "Continue appears when Clay stops a turn and goes once something is said", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/p/zt_stopped")

    send(view.pid, {:chat, %{"id" => "3", "kind" => "assistant", "text" => "Hi"}})
    refute has_element?(view, "#quick-continue")

    send(
      view.pid,
      {:chat,
       %{
         "id" => "4",
         "kind" => "status",
         "level" => "error",
         "resume" => true,
         "text" => "The agent turn ran out of time after 1 h."
       }}
    )

    assert has_element?(view, "#quick-continue")
  end
end
