defmodule ClayWeb.ProjectsLiveTest do
  # The workspace is app config, so tests that swap it can't run alongside each other.
  # shared: application config codex_app_server_binary, codex_app_server_probe, local_owner, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  alias Clay.{Projects, Repo, Thumbnails}
  alias Clay.Projects.Record
  alias ClayWeb.ProjectsLive

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_projects_live_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    File.mkdir_p!(tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)
  end

  test "with no projects it invites the first part", %{conn: conn, user: user} do
    document = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    assert Enum.count(LazyHTML.query(document, "#projects")) == 1
    assert Enum.count(LazyHTML.query(document, "#make")) == 1
    {:ok, view, _html} = live(conn, ~p"/")
    assert view |> element("#projects-empty", "Make your first part") |> has_element?()
    refute has_element?(view, "#project-search")
    assert has_element?(view, "#sign-out[data-method=delete]")
    assert has_element?(view, "#signed-in-email", user.email)
  end

  test "the Settings menu names the workspace and wraps it at path separators", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    workspace = Application.fetch_env!(:clay, :workspace)
    html = view |> element("#settings-workspace") |> render()

    assert html =~ "Projects live in"
    assert html =~ "<wbr"
    refute html =~ "break-all"
    assert html |> LazyHTML.from_fragment() |> LazyHTML.text() =~ workspace
  end

  @tag spec: "clay.agent_runtime.codex_probe"
  test "Settings shows the Codex sign-in state", %{conn: conn} do
    original = Application.fetch_env(:clay, :codex_app_server_binary)
    home = System.get_env("CODEX_HOME")
    scenario = System.get_env("CODEX_PROBE_SCENARIO")

    System.put_env(
      "CODEX_HOME",
      Path.join(System.tmp_dir!(), "codex-settings-#{System.unique_integer([:positive])}")
    )

    System.put_env("CODEX_PROBE_SCENARIO", "signed_out")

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
    {:ok, view, _} = live(conn, ~p"/")
    assert has_element?(view, "#settings-codex-account", "Run codex login")
  end

  @tag spec: "clay.agent_runtime.codex_probe"
  test "cold Settings renders while a probe waits and updates when it returns", %{conn: conn} do
    originals =
      for key <- [:codex_app_server_binary, :codex_app_server_probe],
          do: {key, Application.fetch_env(:clay, key)}

    old_home = System.get_env("CODEX_HOME")
    home = Path.join(System.tmp_dir!(), "codex-pending-#{System.unique_integer([:positive])}")
    System.put_env("CODEX_HOME", home)
    caller = self()

    Application.put_env(:clay, :codex_app_server_probe, fn _opts ->
      send(caller, {:probe_waiting, self()})

      receive do
        :release -> {:ok, %{account: nil, limits: nil, models: []}}
      end
    end)

    Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env(originals)

      if old_home,
        do: System.put_env("CODEX_HOME", old_home),
        else: System.delete_env("CODEX_HOME")
    end)

    {:ok, view, _} = live(conn, ~p"/")
    assert has_element?(view, "#settings-codex-account", "Checking sign-in")
    assert_receive {:probe_waiting, task}
    send(task, :release)
    assert_receive {:codex_probe, ^home}, 5_000
    send(view.pid, {:codex_probe, home})
    assert has_element?(view, "#settings-codex-account", "Run codex login")
  end

  test "suggestion chips hand their text to the make field's fill listener", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    [[["dispatch", fill]]] =
      view
      |> element(".projects-ideas")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("button[phx-click*='clay:fill']")
      |> LazyHTML.attribute("phx-click")
      |> Enum.take(1)
      |> Enum.map(&Jason.decode!/1)

    assert %{"event" => "clay:fill", "to" => "#make-text", "detail" => %{"value" => text}} = fill
    assert text =~ "Gridfinity"
  end

  test "card times count days on the browser's clock" do
    at = DateTime.to_unix(~U[2026-10-06 20:00:00Z])
    now = DateTime.to_unix(~U[2026-10-07 03:30:00Z])

    # 13:00 and 20:30 on Oct 6 in UTC-7, the same day there, but Oct 6 and Oct 7 in UTC.
    assert ProjectsLive.ago(at, now, -420) == "7 h ago"
    assert ProjectsLive.ago(at, now, 0) == "Yesterday"
    # Saturday 20:00 UTC is already Sunday 01:45 in UTC+5:45.
    assert ProjectsLive.ago(at - 3 * 86_400, now, 0) == "Saturday"
    assert ProjectsLive.ago(at - 3 * 86_400, now, 345) == "Sunday"
  end

  test "the newest project is the Continue card; search filters in the browser", %{conn: conn} do
    {:ok, project} = Clay.Projects.create("Knurled knob")
    {:ok, view, html} = live(conn, ~p"/")

    assert view |> element("#continue", "Knurled knob") |> has_element?()
    assert has_element?(view, "#project-#{project.id}[data-title='knurled knob']")
    assert has_element?(view, "#projects[phx-hook]")
    # No file names, slugs or the workspace on the cards.
    refute html =~ "knurled_knob.scad"
  end

  # A browser submits on Enter through the form's first submit button, which
  # LiveViewTest doesn't emulate: if that weren't Send, the text would be dropped.
  test "Enter in the make field submits through Send", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    [first | _] =
      view
      |> element("#make")
      |> render()
      |> LazyHTML.from_fragment()
      # A button with no type submits too.
      |> LazyHTML.query(
        "button:not([type=button]):not([type=reset]), input[type=submit], input[type=image]"
      )
      |> Enum.to_list()

    assert LazyHTML.attribute(first, "id") == ["make-send"]
  end

  test "Start from photos starts a project and opens it on Media", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert {:error, {:live_redirect, %{to: first}}} =
             view |> element("#start-photos") |> render_click()

    [one] = Clay.Projects.list()
    assert first == "/p/#{one.id}?tab=media"

    {:ok, view, _html} = live(conn, ~p"/")

    assert {:error, {:live_redirect, %{to: second}}} =
             view |> element("#start-photos") |> render_click()

    assert {:ok, two} = Clay.Projects.get("new_project_2")
    assert second == "/p/#{two.id}?tab=media"
  end

  test "Start from photos skips a reserved folder after its files were removed", %{conn: conn} do
    {:ok, reserved} = Clay.Projects.create("New project")

    original =
      Clay.Repo.get!(Clay.Projects.Record, reserved.id)
      |> Map.take([:id, :tenant_id, :dir])

    File.rm_rf!(reserved.dir)
    assert {:error, "new_project already exists"} = Clay.Projects.create("New project")

    {:ok, view, _html} = live(conn, ~p"/")

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#start-photos") |> render_click()

    assert {:ok, project} = Clay.Projects.get("new_project_2")
    assert to == "/p/#{project.id}?tab=media"
    assert project.id != reserved.id
    refute File.exists?(reserved.dir)

    assert Clay.Repo.get!(Clay.Projects.Record, reserved.id)
           |> Map.take([:id, :tenant_id, :dir]) == original
  end

  @tag spec: "clay.projects.bounded_card_reads"
  test "a page load makes the same file calls with 3 projects as with 30", %{conn: conn} do
    for n <- 1..3, do: drawn!("Small #{n}")
    few = file_calls(conn)

    for n <- 4..30, do: drawn!("Small #{n}")
    many = file_calls(conn)

    assert few.count == many.count
    assert many.count <= 10, "file calls while loading: #{inspect(many.calls)}"
  end

  @tag spec: "clay.projects.bounded_card_reads"
  test "a folder added outside Clay shows up, its card fills in, and it drops out once removed",
       %{conn: conn} do
    local_owner = Application.get_env(:clay, :local_owner, false)
    # Clay Local imports new workspace folders when it lists projects.
    Application.put_env(:clay, :local_owner, true)
    on_exit(fn -> Application.put_env(:clay, :local_owner, local_owner) end)
    dir = Path.join(Application.fetch_env!(:clay, :workspace), "handmade")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "part.scad"), "cube(10);")
    # A drawn picture, so no background draw starts on a folder this test removes.
    File.write!(Path.join(dir, ".clay/out/card.png"), "png")
    File.touch!(Path.join(dir, ".clay/out/card.png"), System.os_time(:second) + 60)

    {:ok, view, _html} = live(conn, ~p"/")
    record = Repo.get_by!(Record, slug: "handmade")
    assert has_element?(view, "#project-#{record.id}[data-title='handmade']")

    render_async(view)
    assert Repo.get!(Record, record.id).card["title"] == "Handmade"
    assert has_element?(view, "#project-#{record.id} img")

    File.rm_rf!(dir)
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#project-#{record.id}")
  end

  @tag spec: "clay.projects.bounded_card_reads"
  test "the newest card leads and a card's collision shows its badge", %{conn: conn} do
    old = drawn!("Old tray")
    new = drawn!("New tray")
    now = System.os_time(:second)

    for {project, at} <- [{old, now - 3_600}, {new, now - 60}] do
      File.touch!(Path.join(project.dir, ".clay"), at)
      File.touch!(Path.join(project.dir, project.main), at)
    end

    path = Clay.Assembly.manifest_path(old)
    File.write!(path, Jason.encode!(%{"objects" => [%{"role" => "part"}], "collisions" => [%{}]}))
    :ok = Projects.refresh_card(old)
    :ok = Projects.refresh_card(new)

    {:ok, view, _html} = live(conn, ~p"/")
    assert view |> element("#continue", "New tray") |> has_element?()

    ids =
      view
      |> element("#project-grid")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a[data-project]")
      |> LazyHTML.attribute("id")

    assert ids == ["project-#{new.id}", "project-#{old.id}"]
    assert view |> element("#project-#{old.id}", "Collision") |> has_element?()
    refute view |> element("#project-#{new.id}", "Collision") |> has_element?()
  end

  test "a title is the first words of the request" do
    assert Clay.Projects.draft_title("a hook for a 19 mm board that holds a tape measure") ==
             "A hook for a 19 mm"

    assert Clay.Projects.draft_title("Drill bit caddy.") == "Drill bit caddy"
    assert Clay.Projects.draft_title("") == "New project"
  end

  # A project whose card picture is newer than its files, so loading the page
  # starts no background draw.
  defp drawn!(title) do
    {:ok, project} = Projects.create(title)
    File.mkdir_p!(Path.dirname(Thumbnails.path(project)))
    File.write!(Thumbnails.path(project), "png")
    File.touch!(Thumbnails.path(project), System.os_time(:second) + 60)
    :ok = Projects.refresh_card(project)
    project
  end

  # Every :file and :prim_file call the page's own processes make while it
  # loads: the dead render here, then the LiveView's connected mount.
  defp file_calls(conn) do
    collector = spawn_link(fn -> collect([]) end)
    patterns = [{:file, :_, :_}, {:prim_file, :_, :_}]
    Enum.each(patterns, &:erlang.trace_pattern(&1, true, [:global]))
    :erlang.trace(:all, true, [:call, {:tracer, collector}])

    {:ok, view, _html} = live(conn, ~p"/")
    _ = render(view)

    :erlang.trace(:all, false, [:call])
    Enum.each(patterns, &:erlang.trace_pattern(&1, false, [:global]))
    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}
    send(collector, {:done, self()})
    assert_receive {:calls, calls}

    page = for {pid, mfa} <- calls, pid in [self(), view.pid], do: mfa
    %{count: length(page), calls: page}
  end

  defp collect(calls) do
    receive do
      {:trace, pid, :call, {m, f, args}} -> collect([{pid, {m, f, length(args)}} | calls])
      {:done, to} -> send(to, {:calls, Enum.reverse(calls)})
    end
  end
end
