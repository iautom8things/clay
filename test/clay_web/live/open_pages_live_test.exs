defmodule ClayWeb.OpenPagesLiveTest do
  # Hosted, an account keeps ClayWeb.OpenPages.max() signed-in pages connected;
  # one more goes to /open-pages before its own mount reads anything.
  # shared: application config hosted, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :openscad
  use Oban.Testing, repo: Clay.Repo

  import Clay.Test.Hosted
  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Clay.Projects
  alias Clay.Projects.Record
  alias Clay.Storage.Mirror
  alias ClayWeb.OpenPages

  @moduletag :tmp_dir

  setup %{conn: conn, tmp_dir: tmp} do
    put_env(:workspace, Path.join(tmp, "workspace"))
    put_env(:hosted, true)

    user = Clay.AccountsFixtures.user_fixture()
    scope = Clay.Accounts.Scope.for_user(user)
    allowance(scope)

    {:ok, project} = Projects.create(scope, "Box")
    %{conn: log_in_user(conn, user), project: project, tenant: scope.tenant_id}
  end

  # A full account: the projects page, usage, fit and the project.
  defp fill(conn, project) do
    for path <- [~p"/", ~p"/usage", ~p"/fit", ~p"/p/#{project.id}"] do
      {:ok, view, _html} = live(conn, path)
      view
    end
  end

  # Closing a tab: its socket goes, and the page with it.
  defp close(view) do
    {_ref, _topic, proxy} = view.proxy
    ref = Process.monitor(view.pid)
    Process.unlink(proxy)
    Process.exit(proxy, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
  end

  # A promoted version the mirror hasn't caught up with: a project page's
  # own mount queues its run, so a queued run means that mount ran.
  defp behind(project) do
    Clay.Repo.update_all(from(p in Record, where: p.id == ^project.id),
      set: [storage_version: 3]
    )
  end

  test "one page past the cap goes to /open-pages before its mount reads anything",
       %{conn: conn, project: project, tenant: tenant} do
    views = fill(conn, project)
    behind(project)
    path = ~p"/p/#{project.id}"

    # A reload's old copy is still connected while the new one renders, so
    # the dead render is never refused.
    assert html_response(get(conn, path), 200)

    assert {:error, {:redirect, %{to: to}}} = live(conn, path)
    assert to == ~p"/open-pages?#{[return_to: path]}"
    refute_enqueued(worker: Mirror)
    assert OpenPages.count(tenant) == OpenPages.max()

    close(hd(views))

    assert {:ok, _view, _html} = live(conn, path)
    assert_enqueued(worker: Mirror, args: %{project_id: project.id})
    assert OpenPages.count(tenant) == OpenPages.max()
  end

  test "a tab that rejoins on a new socket at the cap takes its own page's place",
       %{conn: conn, project: project, tenant: tenant} do
    path = ~p"/p/#{project.id}"
    tab = get(conn, path)
    {:ok, old, _html} = live(tab)
    others = for path <- [~p"/", ~p"/usage", ~p"/fit"], do: elem(live(conn, path), 1)

    # The tab's socket dropped without a close frame, so the server still
    # counts its page there while the tab joins the same page on a new one.
    assert {:ok, rejoined, _html} = live(tab)
    assert_redirect(old, ~p"/open-pages?#{[return_to: path, closed: true]}")
    assert OpenPages.count(tenant) == OpenPages.max()
    assert render(rejoined) =~ "Box"
    for view <- others, do: assert(render(view))
  end

  test "a duplicated tab below the cap keeps the original open",
       %{conn: conn, project: project, tenant: tenant} do
    path = ~p"/p/#{project.id}"
    tab = get(conn, path)
    {:ok, original, _html} = live(tab)

    # "Duplicate tab" and history restores reuse the cached page, and with it
    # the original's LiveView id.
    assert {:ok, duplicate, _html} = live(tab)
    assert OpenPages.count(tenant) == 2
    assert render(original) =~ "Box"
    assert render(duplicate) =~ "Box"
    refute_redirected(original)
  end

  test "every page the cap counts is refused back to itself", %{conn: conn, project: project} do
    fill(conn, project)

    paths =
      for %{path: route, metadata: %{phoenix_live_view: {_, _, _, %{name: :authenticated}}}} <-
            ClayWeb.Router.__routes__() do
        path = String.replace(route, ":slug", project.id)

        assert {:error, {:redirect, %{to: to}}} = live(conn, path)
        assert to == ~p"/open-pages?#{[return_to: path]}"
        assert OpenPages.return_path(path) == path
        path
      end

    assert Enum.sort(paths) ==
             Enum.sort([~p"/", ~p"/usage", ~p"/fit", ~p"/comparisons", ~p"/p/#{project.id}"])
  end

  test "a full account still moves between pages in a tab", %{conn: conn, project: project} do
    [projects | _] = fill(conn, project)

    assert {:ok, view, _html} = live_redirect(projects, to: ~p"/p/#{project.id}")
    assert {:ok, _view, _html} = live_redirect(view, to: ~p"/usage")
  end

  test "Open here closes the oldest page and opens this one",
       %{conn: conn, project: project, tenant: tenant} do
    [oldest | _] = fill(conn, project)
    path = ~p"/p/#{project.id}"

    conn = post(conn, ~p"/open-pages", %{"return_to" => path})

    assert redirected_to(conn) == path
    assert_redirect(oldest, ~p"/open-pages?#{[return_to: ~p"/", closed: true]}")
    assert OpenPages.count(tenant) == OpenPages.max() - 1
    assert {:ok, _view, _html} = live(conn, path)
  end

  test "Open here with room to spare closes nothing", %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")

    conn = post(conn, ~p"/open-pages", %{"return_to" => "https://evil.example"})

    assert redirected_to(conn) == ~p"/"
    assert render(view) =~ "Box"
  end

  test "the page says why and offers both ways on", %{conn: conn, project: project} do
    path = ~p"/p/#{project.id}"
    doc = page(conn, return_to: path)

    assert text(doc, "h1") =~ "Clay is open in 4 other pages"
    # One explanatory line, as the other account pages have (DESIGN.md 7.12).
    assert text(doc, "h1 + p") == "Your account keeps 4 pages open across tabs and devices."
    assert attr(doc, "form#open-here-form", "action") == ["/open-pages"]
    assert attr(doc, "form#open-here-form", "method") == ["post"]
    assert attr(doc, "#open-here-form input[name=return_to]", "value") == [path]
    assert attr(doc, "#open-pages-retry", "href") == [path]
    # Nothing on it connects a socket.
    assert Enum.empty?(LazyHTML.query(doc, "[data-phx-session]"))

    doc = page(conn, return_to: "//evil.example", closed: true)

    assert text(doc, "h1") =~ "This page closed"
    assert text(doc, "h1 + p") == "You opened another page, and your account keeps 4 open."
    assert attr(doc, "#open-here-form input[name=return_to]", "value") == ["/"]
    assert Enum.empty?(LazyHTML.query(doc, "#open-pages-retry"))
  end

  defp page(conn, query),
    do: conn |> get(~p"/open-pages?#{query}") |> html_response(200) |> LazyHTML.from_document()

  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()
  defp attr(doc, selector, name), do: doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  test "signed out, /open-pages asks you to sign in" do
    conn = build_conn() |> get(~p"/open-pages")
    assert redirected_to(conn) == ~p"/users/log-in"
  end

  test "local Clay counts nothing", %{conn: conn, project: project, tenant: tenant} do
    put_env(:hosted, false)

    for _ <- 1..(OpenPages.max() + 2),
        do: assert({:ok, _view, _html} = live(conn, ~p"/p/#{project.id}"))

    assert OpenPages.count(tenant) == 0
  end
end
