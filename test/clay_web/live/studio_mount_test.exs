defmodule ClayWeb.StudioMountTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration
  import Phoenix.LiveViewTest
  alias Clay.{Chat, History, Project, Projects}
  alias ClayWeb.Project.Live.Conversation

  setup :register_and_log_in_local_owner

  setup do
    previous = Application.fetch_env!(:clay, :workspace)
    root = Path.join(System.tmp_dir!(), "clay-studio-mount-#{System.unique_integer([:positive])}")
    Application.put_env(:clay, :workspace, root)
    dir = Path.join(root, "zt_studio_mount")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "main.scad"), "cube(10);\n")
    File.write!(Path.join(dir, ".clay/out/scene.json"), ~s({"version":1,"objects":[]}))
    project = Projects.get!("zt_studio_mount")

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
      File.rm_rf!(root)
    end)

    %{project: project}
  end

  @tag spec: "clay.studio_shell.busy_agent"
  test "the page opens on what a busy agent published, without asking it", %{
    conn: conn,
    project: project
  } do
    test = self()

    # Stands in for an agent deep in a long callback: it answers no call.
    start_supervised!(
      {Task,
       fn ->
         published = %{status: :running, activity: nil}
         {:ok, _} = Registry.register(Clay.AgentRegistry, project.id, published)
         send(test, :busy)

         receive do
           {:"$gen_call", _from, request} -> send(test, {:asked, request})
         end
       end}
    )

    assert_receive :busy
    document = conn |> get(~p"/p/#{project.id}") |> html_response(200) |> LazyHTML.from_document()
    assert Enum.any?(LazyHTML.query(document, "#viewer[data-agent-running=true]"))
    assert Enum.any?(LazyHTML.query(document, "#chat-studio-connecting"))
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#shell-working")
    assert has_element?(view, "#viewer[data-agent-running=true]")
    assert has_element?(view, "#composer-form[data-running=true]")
    refute_received {:asked, _}
  end

  @tag spec: "clay.studio_feedback.startup"
  test "inline viewer STLs negotiate compression and preserve every geometry byte", %{
    conn: conn,
    project: project
  } do
    # A complete binary STL with enough triangles to exercise the wire saving.
    triangle =
      <<0::float-little-32, 0::float-little-32, 1::float-little-32, 0::float-little-32,
        0::float-little-32, 0::float-little-32, 2::float-little-32, 0::float-little-32,
        0::float-little-32, 0::float-little-32, 3::float-little-32, 0::float-little-32,
        0::little-16>>

    bytes = <<0::640, 4096::little-32>> <> :binary.copy(triangle, 4096)
    File.write!(Path.join(project.dir, "mesh.stl"), bytes)

    assert conn |> get(~p"/files/#{project.id}/mesh.stl") |> response(200) == bytes
    {url, headers} = mesh_client(conn, project)

    compressed = Req.get!(url, headers: [{"accept-encoding", "gzip"} | headers], raw: true)
    assert compressed.status == 200
    assert Req.Response.get_header(compressed, "content-encoding") == ["gzip"]
    assert :zlib.gunzip(compressed.body) == bytes
    assert byte_size(compressed.body) < byte_size(bytes) / 2
    assert Req.Response.get_header(compressed, "cache-control") == ["private, max-age=31536000"]
    assert Req.Response.get_header(compressed, "vary") == ["accept-encoding"]
    assert Req.Response.get_header(compressed, "x-content-type-options") == ["nosniff"]

    identity =
      Req.get!(url, headers: [{"accept-encoding", "gzip;q=0, *;q=0"} | headers], raw: true)

    assert identity.status == 200
    assert Req.Response.get_header(identity, "content-encoding") == []
    assert identity.body == bytes

    File.ln_s!(Path.join(project.dir, "mesh.stl"), Path.join(project.dir, "linked.stl"))
    assert get(conn, ~p"/files/#{project.id}/linked.stl").status == 404
  end

  @tag spec: "clay.studio_feedback.startup"
  test "STL downloads and files above eight MiB keep the file transport", %{
    conn: conn,
    project: project
  } do
    path = Path.join(project.dir, "mesh.stl")
    bytes = "download bytes"
    File.write!(path, bytes)
    {url, headers} = mesh_client(conn, project)
    headers = [{"accept-encoding", "gzip"} | headers]

    download = Req.get!(url <> "?download=part.stl", headers: headers, raw: true)
    assert download.status == 200
    assert download.body == bytes
    assert Req.Response.get_header(download, "content-encoding") == []

    assert Req.Response.get_header(download, "content-disposition") == [
             ~s(attachment; filename="part.stl")
           ]

    boundary = :binary.copy(<<0>>, 8 * 1024 * 1024)
    File.write!(path, boundary)
    compressed = Req.get!(url, headers: headers, raw: true)
    assert compressed.status == 200
    assert Req.Response.get_header(compressed, "content-encoding") == ["gzip"]
    assert :zlib.gunzip(compressed.body) == boundary

    large = boundary <> <<0>>
    File.write!(path, large)
    response = Req.get!(url, headers: headers, raw: true)
    assert response.status == 200
    assert Req.Response.get_header(response, "content-encoding") == []
    assert response.body == large
  end

  defp mesh_client(conn, project) do
    %{value: cookie} = get(conn, ~p"/usage").resp_cookies["_clay_key"]

    server =
      start_supervised!(
        {Bandit, plug: ClayWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {"http://127.0.0.1:#{port}/files/#{project.id}/mesh.stl", [{"cookie", "_clay_key=#{cookie}"}]}
  end

  @tag spec: "clay.studio_feedback.startup"
  test "the production loader preserves early pushes and cancels navigation work" do
    assert {_, 0} =
             System.cmd("node", ["--test", "assets/viewer-test/studio-loader.test.mjs"],
               stderr_to_stdout: true
             )
  end

  @tag spec: "clay.studio_shell.conversation_window"
  test "pages include their initiating user and never cut a long tool turn", %{project: project} do
    entries = for turn <- 1..12, entry <- turn_entries(turn, 3), do: entry
    last = turn_entries(13, 200)
    publish(project, entries ++ last)
    page = Chat.conversation_page(project)
    assert page.entries == last
    assert page.older?

    pages = collect_pages(project, page)
    assert Enum.flat_map(Enum.reverse(pages), & &1.entries) == entries ++ last
    assert Enum.all?(pages, fn page -> hd(page.entries)["kind"] == "user" end)

    assert length(Enum.uniq_by(Enum.flat_map(pages, & &1.entries), & &1["id"])) ==
             length(entries ++ last)
  end

  @tag spec: "clay.studio_shell.conversation_window"
  test "a legacy conversation without a user stays complete", %{project: project} do
    entries = for n <- 1..55, do: entry(n, "assistant", "legacy #{n}")
    publish(project, entries)
    page = Chat.conversation_page(project)
    assert page.entries == entries
    refute page.older?
  end

  @tag spec: "clay.studio_feedback.startup"
  test "dead mount omits conversation and revision cards while showing honest startup", %{
    conn: conn,
    project: project,
    scope: scope
  } do
    Chat.reply(project, "Only after join")
    {:ok, _} = History.checkpoint(project, "Saved", "agent")

    socket =
      %Phoenix.LiveView.Socket{
        endpoint: ClayWeb.Endpoint,
        router: ClayWeb.Router,
        private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
      }
      |> Phoenix.Component.assign(project: project, current_scope: scope)
      |> Conversation.init()
      |> Conversation.load()

    assert socket.assigns.revision_seen == 0
    assert socket.assigns.last_reply == nil
    document = conn |> get(~p"/p/#{project.id}") |> html_response(200) |> LazyHTML.from_document()
    assert Enum.count(LazyHTML.query(document, "#viewer [data-studio-progress]")) == 1

    assert Enum.count(
             LazyHTML.query(document, "#viewer [data-studio-poster][hidden][decoding=sync]")
           ) == 1

    assert Enum.count(LazyHTML.query(document, "head script[blocking=render]")) == 1

    assert Enum.any?(
             LazyHTML.query(
               document,
               "head script[defer][blocking=render][phx-track-static][src$='/app.js']"
             )
           )

    assert Enum.count(LazyHTML.query(document, "#chat-entries > *")) == 1
    assert Enum.count(LazyHTML.query(document, "#chat-studio-connecting")) == 1
  end

  @tag spec: "clay.studio_shell.conversation_window"
  test "connected route prepends older turns without resetting the newest stream", %{
    conn: conn,
    project: project
  } do
    entries = for turn <- 1..24, entry <- turn_entries(turn, 3), do: entry
    publish(project, entries)
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert {:user_only, _reason} = Clay.MCP.Parity.table()["chat_older"]
    first = hd(entries)
    last = List.last(entries)
    refute has_element?(view, "#chat-#{first["id"]}")
    assert has_element?(view, "#chat-#{last["id"]}")
    assert_push_event(view, "chat:page", %{older: true})
    for _ <- 1..5, do: render_hook(view, "chat_older", %{})
    assert has_element?(view, "#chat-#{first["id"]}")
    assert has_element?(view, "#chat-#{last["id"]}")
    assert_push_event(view, "chat:page", %{older: false})
    Chat.reply(project, "After paging")
    assert has_element?(view, "#chat-entries", "After paging")
  end

  @tag spec: "clay.studio_shell.conversation_window"
  test "an answered question at an older page edge remains readable", %{
    conn: conn,
    project: project
  } do
    older = turn_entries(1, 3)
    question = entry(1999, "question", "Which size?") |> Map.put("options", ["Small", "Large"])
    following = for turn <- 2..9, entry <- turn_entries(turn, 3), do: entry
    publish(project, older ++ [question] ++ following)
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    refute has_element?(view, "#chat-#{question["id"]}")
    render_hook(view, "chat_older", %{})
    assert has_element?(view, "#chat-#{question["id"]}")
    assert has_element?(view, "#chat-entry-2000")
    refute has_element?(view, "#open-question")
  end

  @tag spec: "clay.studio_shell.conversation_window"
  test "private screened requests participate in the same window without leaking projects", %{
    project: project
  } do
    publish(project, turn_entries(1, 3))
    {:ok, private} = Chat.append_private(project, text: "A screened request")
    other_dir = Path.join(Path.dirname(project.dir), "zt_other_studio")
    File.mkdir_p!(other_dir)
    File.write!(Path.join(other_dir, "main.scad"), "cube(2);")
    other = Projects.get!("zt_other_studio")
    {:ok, _} = Chat.append_private(other, text: "Another project")
    page = Chat.conversation_page(project, nil, 1)
    assert page.entries == [private]
    assert page.older?
    assert Chat.conversation_page(project, page.before).entries == turn_entries(1, 3)
  end

  @tag spec: "clay.studio_shell.conversation_window"
  test "legacy entries without timestamps remain in their complete turn", %{project: project} do
    [user | rest] = turn_entries(1, 60)
    entries = [Map.delete(user, "at") | rest]
    publish(project, entries)
    assert Chat.conversation_page(project).entries == entries
  end

  @tag spec: "clay.studio_shell.conversation_window"
  test "equal legacy timestamps preserve publication order across page boundaries", %{
    project: project
  } do
    entries =
      for turn <- 1..20, entry <- turn_entries(turn, 3) do
        entry
        |> Map.put("at", "2026-11-01T12:00:00Z")
        |> Map.put("id", Ecto.UUID.generate())
      end

    publish(project, entries)
    pages = collect_pages(project, Chat.conversation_page(project))
    assert Enum.flat_map(Enum.reverse(pages), & &1.entries) == entries
    assert Enum.all?(pages, fn page -> hd(page.entries)["kind"] == "user" end)
  end

  for state <- ~w(carried received), page <- [:initial, :older] do
    @tag spec: "clay.studio_shell.conversation_window"
    test "#{state} receipt resolves on the #{page} page from project history", %{
      conn: conn,
      project: project
    } do
      comment = entry(2, "pad_comment", "Use the smaller lip") |> Map.put("state", "next")

      receipt =
        entry(4, "pad_comment_state", "")
        |> Map.merge(%{"comment" => comment["id"], "state" => unquote(state)})

      # Exactly 42 entries: the newest forty begin at the second user.
      entries =
        [entry(1, "user", "First"), comment, entry(3, "user", "Next"), receipt] ++
          Enum.map(5..42, &entry(&1, "assistant", "Newer #{&1}"))

      # Put the receipt beyond the initial page too, to exercise both page paths.
      entries =
        if unquote(page) == :initial do
          # Receipt publication is later; its legacy timestamp sorts onto an older page.
          [entry(0, "user", "Earlier")] ++
            Enum.map(entries, fn
              ^receipt -> Map.put(receipt, "at", entry(0, "user", "")["at"])
              ^comment -> Map.put(comment, "at", entry(4, "user", "")["at"])
              entry -> entry
            end)
        else
          entries
        end

      publish(project, entries)

      other_dir = Path.join(Path.dirname(project.dir), "zt_other_receipt")
      File.mkdir_p!(other_dir)
      File.write!(Path.join(other_dir, "main.scad"), "cube(2);")
      File.mkdir_p!(Path.join(other_dir, ".clay"))
      other = Projects.get!("zt_other_receipt")
      publish(other, [Map.put(comment, "state", "dropped")])

      {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
      if unquote(page) == :older, do: render_hook(view, "chat_older", %{})

      if unquote(state) == "carried" do
        assert has_element?(view, "#chat-entry-2[hidden]")
      else
        assert has_element?(view, "#chat-entry-2", "The agent has it")
      end

      refute has_element?(view, "#chat-entry-2", "Goes with your next message")
    end
  end

  @tag spec: "clay.studio_shell.lazy_history"
  test "History deep links still load the retained revision index", %{
    conn: conn,
    project: project
  } do
    {:ok, revision} = History.checkpoint(project, "First saved design", "user")
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}?sheet=history")
    assert has_element?(view, "#history-sheet")
    render_async(view)
    assert has_element?(view, "[phx-click=history_pick][phx-value-n='#{revision["n"]}']")
  end

  @tag spec: "clay.perf_budgets.bundle"
  test "the root retains the deferred shell bootstrap" do
    document =
      ClayWeb.Layouts.root(%{__changed__: nil, inner_content: Phoenix.HTML.raw("")})
      |> rendered_to_string()
      |> LazyHTML.from_document()

    assert Enum.count(LazyHTML.query(document, "script[defer][src$='/app.js']")) == 1
    refute Enum.any?(LazyHTML.query(document, "head script[blocking=render]"))
  end

  defp collect_pages(project, %{older?: true} = page),
    do: [page | collect_pages(project, Chat.conversation_page(project, page.before))]

  defp collect_pages(_, page), do: [page]

  defp publish(project, entries) do
    File.write!(
      Project.path(project, "chat.jsonl"),
      Enum.map(entries, &[Jason.encode!(&1), "\n"])
    )

    Chat.history(project, 1)
  end

  defp turn_entries(turn, tools) do
    start = turn * 1000

    [entry(start, "user", "Request #{turn}")] ++
      for(n <- 1..tools, do: entry(start + n, "tool", "Tool #{n}")) ++
      [entry(start + tools + 1, "assistant", "Reply #{turn}")]
  end

  defp entry(n, kind, text) do
    %{
      "id" => "entry-#{n}",
      "kind" => kind,
      "text" => text,
      "name" => "render",
      "at" => DateTime.from_unix!(1_780_000_000 + n) |> DateTime.to_iso8601()
    }
  end
end
