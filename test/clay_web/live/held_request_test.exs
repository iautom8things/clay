defmodule ClayWeb.HeldRequestTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag spec: "clay.uploads.first_message_kept"

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  alias Clay.Projects

  @png <<0x89, "PNG", "\r\n", 0x1A, "\n">>
  @text "A hook for this rail"

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_held_request_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    dir = Path.join(tmp, "zt_held")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "zt_held.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      ~s({"version": 1, "objects": [], "negatives": [], "collisions": []})
    )

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    %{project: Projects.get!("zt_held")}
  end

  # Stands in for the project's agent: answers each message with the next reply and
  # reports it here, so a second send can't hide.
  defp agent(project, replies \\ [:ok, :ok, :ok]) do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, _} = Registry.register(Clay.AgentRegistry, project.id, nil)
         send(test, :agent_ready)

         for reply <- replies do
           receive do
             {:"$gen_call", from, request} when elem(request, 0) == :message ->
               send(test, {:sent, elem(request, 1), elem(request, 2)})
               GenServer.reply(from, reply)
           end
         end
       end}
    )

    assert_receive :agent_ready
  end

  defp open(conn, project) do
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
    view
  end

  defp entry(name), do: %{name: name, content: @png, type: "image/png"}

  # What the composer's hook does with files from the projects page.
  defp hand_off(view, held, names, count \\ nil) do
    files =
      file_input(view, "#composer-form", :attach, Enum.map(names, &entry/1))

    view
    |> element("#composer")
    |> render_hook("send_when_attached", %{
      "request" => held["id"],
      "text" => held["text"],
      "count" => count || length(names)
    })

    files
  end

  # Sends what the field holds.
  defp submit(view), do: view |> form("#composer-form") |> render_submit()

  defp submit(view, text),
    do: view |> element("#composer-form") |> render_submit(%{"text" => text})

  defp stall_timer(view), do: :sys.get_state(view.pid).socket.assigns.held_timer

  test "the projects page saves the message before it opens the project", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view
    |> element("#make")
    |> render_hook("make_attach", %{
      "files" => [
        %{
          "id" => "a1",
          "name" => "rail.png",
          "type" => "image/png",
          "size" => 9,
          "preview" => nil
        }
      ]
    })

    assert {:error, {:live_redirect, %{to: "/p/" <> id}}} =
             view |> form("#make", %{"text" => @text}) |> render_submit()

    held = Projects.held_request(Projects.get!(id))
    assert %{"text" => @text, "files" => ["rail.png"]} = held
    request = held["id"]
    assert_push_event(view, "make:handoff", %{project: ^id, request: ^request, ids: ["a1"]})
  end

  test "a reload mid-upload keeps the text and says the file didn't arrive", %{
    conn: conn,
    project: project
  } do
    agent(project)
    held = Projects.hold_request(project, @text, ["rail.png"])
    first = open(conn, project)
    refute has_element?(first, "#held-notice")
    files = hand_off(first, held, ["rail.png"])
    render_upload(files, "rail.png", 50)
    GenServer.stop(first.pid)

    # The text is there before any script runs.
    page = conn |> get(~p"/p/#{project.id}") |> html_response(200) |> LazyHTML.from_document()
    assert page |> LazyHTML.query("#composer") |> LazyHTML.text() =~ @text

    # The new page's hook has no files.
    view = open(conn, project)
    view |> element("#composer") |> render_hook("held_missing", %{})
    assert has_element?(view, "#composer", @text)
    assert has_element?(view, "#held-notice", "rail.png didn't arrive")
    refute has_element?(view, "#held-retry")
    refute_received {:sent, _, _}

    view |> element("#held-send") |> render_click()
    assert_push_event(view, "composer:send", %{})
    submit(view)
    assert_receive {:sent, @text, []}
    assert_push_event(view, "composer:sent", %{})
    refute has_element?(view, "#held-notice")
    assert Projects.held_request(project) == nil
  end

  test "an upload that stops moving says so, and Try again starts it over", %{
    conn: conn,
    project: project
  } do
    agent(project)
    held = Projects.hold_request(project, @text, ["rail.png"])
    view = open(conn, project)
    files = hand_off(view, held, ["rail.png"])
    waiting = stall_timer(view)
    assert Process.read_timer(waiting) in 1..20_000

    # Progress starts the wait over.
    render_upload(files, "rail.png", 40)
    refute Process.read_timer(waiting)
    assert Process.read_timer(stall_timer(view)) in 1..20_000
    refute has_element?(view, "#held-notice")

    # That timer's message, early.
    send(view.pid, :held_stalled)
    assert has_element?(view, "#held-notice", "rail.png not uploaded yet")
    assert has_element?(view, "#composer", @text)
    assert has_element?(view, "#held-send")

    # It was only slow.
    render_upload(files, "rail.png", 10)
    refute has_element?(view, "#held-notice")

    send(view.pid, :held_stalled)
    view |> element("#held-retry") |> render_click()
    assert_push_event(view, "composer:retry", %{})
    refute has_element?(view, "#held-notice")
    refute has_element?(view, "#composer-attachments")

    # A Send that waited on the cancelled upload can't leave the file behind.
    submit(view)
    refute_received {:sent, _, _}

    view |> hand_off(held, ["rail.png"]) |> render_upload("rail.png")
    assert_push_event(view, "composer:send", %{})
    submit(view)
    assert_receive {:sent, @text, [".clay/media/" <> _]}
  end

  test "sending without a stalled file sends what did arrive", %{conn: conn, project: project} do
    agent(project)
    held = Projects.hold_request(project, @text, ["a.png", "b.png"])
    view = open(conn, project)
    # The test uploader closes an input's other uploads when one is cancelled; browsers don't.
    stalled = file_input(view, "#composer-form", :attach, [entry("b.png")])
    render_upload(stalled, "b.png", 30)
    view |> hand_off(held, ["a.png"], 2) |> render_upload("a.png")
    send(view.pid, :held_stalled)
    assert has_element?(view, "#held-notice", "2 files not uploaded yet")

    view |> element("#held-send") |> render_click()
    assert_push_event(view, "composer:send", %{})
    submit(view)
    assert_receive {:sent, @text, [photo]}
    assert photo =~ "a.png"
  end

  test "the usual path sends once, whatever another page still shows", %{
    conn: conn,
    project: project
  } do
    agent(project)
    held = Projects.hold_request(project, @text, ["rail.png"])
    stale = open(conn, project)
    edited = open(conn, project)
    view = open(conn, project)

    view |> hand_off(held, ["rail.png"]) |> render_upload("rail.png")
    assert_push_event(view, "composer:send", %{})
    submit(view)
    assert_receive {:sent, @text, [_photo]}
    assert Projects.held_request(project) == nil

    # Another tab with the same draft, and a late handoff on a page opened since.
    submit(stale)
    assert_push_event(stale, "composer:sent", %{})
    later = open(conn, project)
    later |> hand_off(held, ["rail.png"]) |> render_upload("rail.png")
    refute_push_event(later, "composer:send", %{})
    refute_received {:sent, _, _}

    # A tab that changed the draft has a new message.
    submit(edited, "Make it red")
    assert_receive {:sent, "Make it red", []}
    assert_push_event(edited, "composer:sent", %{})
  end

  test "a refused send keeps the message and its photo", %{conn: conn, project: project} do
    agent(project, [{:error, :history_not_saved}, :ok])
    held = Projects.hold_request(project, @text, ["rail.png"])
    view = open(conn, project)
    view |> hand_off(held, ["rail.png"]) |> render_upload("rail.png")
    submit(view)
    assert_receive {:sent, @text, [photo]}
    assert_push_event(view, "composer:not_sent", %{})
    assert Projects.held_request(project) == held

    submit(view)
    assert_receive {:sent, @text, [^photo]}
    assert Projects.held_request(project) == nil
    refute_received {:sent, _, _}
  end

  test "a send that may have gone out isn't offered again", %{conn: conn, project: project} do
    agent(project, [{:error, :submission_interrupted}])
    held = Projects.hold_request(project, @text, ["rail.png"])
    view = open(conn, project)
    view |> hand_off(held, ["rail.png"]) |> render_upload("rail.png")
    submit(view)
    assert_receive {:sent, @text, [_photo]}
    refute_push_event(view, "composer:sent", %{})
    assert Projects.held_request(project) == nil
  end

  test "a first message without files that couldn't be sent comes back too", %{
    conn: conn,
    project: project
  } do
    Projects.hold_request(project, @text, [])
    view = open(conn, project)
    view |> element("#composer") |> render_hook("held_missing", %{})
    assert has_element?(view, "#composer", @text)
    assert has_element?(view, "#held-notice", "Couldn't confirm your message went out")
  end

  test "a held message is claimed once", %{project: project} do
    held = Projects.hold_request(project, @text, [])
    assert Projects.take_request(project, Ecto.UUID.generate()) == :gone
    assert Projects.take_request(project, held["id"]) == :ok
    assert Projects.take_request(project, held["id"]) == :gone

    # Giving one back never replaces a newer one.
    newer = Projects.hold_request(project, "Newer", [])
    Projects.return_request(project, held)
    assert Projects.held_request(project) == newer
  end
end
