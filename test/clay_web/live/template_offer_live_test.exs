defmodule ClayWeb.TemplateOfferLiveTest do
  # The workspace and the agent CLI are app config.
  # shared: application config claude, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  setup do
    tmp = Path.join(System.tmp_dir!(), "clay-offer-live-#{System.unique_integer([:positive])}")
    workspace = Application.fetch_env!(:clay, :workspace)
    claude = Application.fetch_env!(:clay, :claude)
    Application.put_env(:clay, :workspace, tmp)

    dir = Path.join(tmp, "zt_offer")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "zt_offer.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      ~s({"version": 1, "objects": [], "negatives": [], "collisions": []})
    )

    entries = [
      %{"id" => "1", "kind" => "user", "text" => "A 2x1 gridfinity bin for my calipers"},
      %{
        "id" => "2",
        "kind" => "template",
        "template" => "gridfinity_bin",
        "title" => "Gridfinity bin",
        "description" => "A standard gridfinity bin.",
        "image" => "gridfinity_bin.png",
        "prompt" => "A 2x1 gridfinity bin for my calipers"
      }
    ]

    File.write!(
      Path.join(dir, ".clay/chat.jsonl"),
      Enum.map(entries, &[Jason.encode!(&1), "\n"])
    )

    cli = Path.join(tmp, "fake-claude")

    File.write!(cli, """
    #!/bin/sh
    echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Making the bin"}]}}'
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

    %{project: Clay.Projects.get!("zt_offer")}
  end

  test "an open offer opens Add on its template, and that is counted", %{conn: conn} do
    ref = :telemetry_test.attach_event_handlers(self(), [[:clay, :template_router, :answer]])
    on_exit(fn -> :telemetry.detach(ref) end)
    {:ok, view, _html} = live(conn, ~p"/p/zt_offer")

    assert has_element?(view, "#offer-2 img[src='/templates/gridfinity_bin.png']")
    assert has_element?(view, "#offer-decline-2")
    refute has_element?(view, "#quick-prompts")

    view |> element("#offer-use-2") |> render_click()

    assert has_element?(view, "#add-panel #template-gridfinity_bin input[name=template]")

    assert_received {[:clay, :template_router, :answer], ^ref, %{count: 1},
                     %{answer: :used, template: "gridfinity_bin"}}
  end

  test "Ask Claude instead starts the agent and settles the offer", %{
    conn: conn,
    project: project
  } do
    ref = :telemetry_test.attach_event_handlers(self(), [[:clay, :template_router, :answer]])
    on_exit(fn -> :telemetry.detach(ref) end)
    {:ok, view, _html} = live(conn, ~p"/p/zt_offer")
    Clay.Chat.subscribe(Clay.Project.key(project))

    view |> element("#offer-decline-2") |> render_click()

    refute has_element?(view, "#offer-decline-2")
    assert has_element?(view, "#offer-use-2")
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Making the bin"}}, 10_000
    assert_receive {:agent, :idle}, 10_000

    assert_receive {[:clay, :template_router, :answer], ^ref, %{count: 1},
                    %{answer: :declined, template: "gridfinity_bin"}}
  end

  test "a message after the offer settles it, also after a reload", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/p/zt_offer")

    send(
      view.pid,
      {:chat,
       %{
         "id" => "3",
         "kind" => "user",
         "text" => "Something else",
         "at" => "2026-10-06T10:00:00Z"
       }}
    )

    refute has_element?(view, "#offer-decline-2")
    assert has_element?(view, "#quick-prompts")

    project = Clay.Projects.get!("zt_offer")
    Clay.Chat.append(project, :assistant, text: "Sure")
    {:ok, view, _html} = live(conn, ~p"/p/zt_offer")
    assert has_element?(view, "#offer-use-2")
    refute has_element?(view, "#offer-decline-2")

    Clay.Chat.subscribe(Clay.Project.key(project))
    # The settled offer has no Decline button. Fake a stale decline.
    render_click(view, "template_decline", %{"id" => "2"})
    refute_receive {:chat, %{"kind" => "assistant", "text" => "Making the bin"}}, 500
  end
end
