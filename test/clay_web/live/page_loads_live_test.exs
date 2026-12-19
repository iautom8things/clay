defmodule ClayWeb.PageLoadsLiveTest do
  # Hosted, an account loads ClayWeb.PageLoads.max() pages that read project
  # files at once: a dead render or a connected mount past that waits its
  # turn, one past the line goes to /page-loads, the projects page reads its
  # cards again only with a slot free, and a kept-alive connection keeps
  # nothing of the page it served.
  # shared: application config hosted, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  import Clay.Test.Hosted
  import Phoenix.LiveViewTest

  alias Clay.Projects
  alias ClayWeb.PageLoads

  @moduletag :tmp_dir

  setup %{conn: conn, tmp_dir: tmp} do
    put_env(:workspace, Path.join(tmp, "workspace"))
    put_env(:hosted, true)

    user = Clay.AccountsFixtures.user_fixture()
    scope = Clay.Accounts.Scope.for_user(user)
    allowance(scope)
    {:ok, project} = Projects.create(scope, "Box")

    %{
      conn: log_in_user(conn, user),
      scope: scope,
      tenant: scope.tenant_id,
      project: project,
      path: ~p"/p/#{project.id}"
    }
  end

  # Loads that take every slot the account has, until told to finish.
  defp hold(tenant) do
    test = self()

    for _ <- 1..PageLoads.max() do
      pid =
        spawn_link(fn ->
          PageLoads.run(tenant, fn ->
            send(test, {:loading, self()})
            receive do: (:finish -> :ok)
          end)
        end)

      assert_receive {:loading, ^pid}
      pid
    end
  end

  # Starts `fun` in a task, returned once the task has asked for one of the tenant's slots.
  defp start_in_line(tenant, fun) do
    once_asked(tenant, fn ->
      task = Task.async(fun)
      {task.pid, task}
    end)
  end

  # Runs `fun`, which returns the pid it got to ask for one of the tenant's
  # slots and a result, and returns the result once that pid has asked.
  defp once_asked(tenant, fun) do
    server = Process.whereis(PageLoads)
    :erlang.trace(server, true, [:receive])
    {pid, result} = fun.()

    assert_receive {:trace, ^server, :receive,
                    {:"$gen_call", {^pid, _tag}, {:start, ^tenant, _mode}}},
                   to_timeout(second: 5)

    :erlang.trace(server, false, [:receive])
    result
  end

  # Loads that fill the tenant's line behind the ones holding its slots.
  defp line_up(tenant) do
    for _ <- 1..PageLoads.max_waiting(),
        do: start_in_line(tenant, fn -> PageLoads.run(tenant, fn -> :ok end) end)
  end

  # Runs `fun`, and returns its result and the pids that asked for one of the tenant's slots meanwhile.
  defp slots_asked(tenant, fun) do
    server = Process.whereis(PageLoads)
    :erlang.trace(server, true, [:receive])
    result = fun.()
    :erlang.trace(server, false, [:receive])
    ref = :erlang.trace_delivered(server)
    assert_receive {:trace_delivered, ^server, ^ref}
    {result, asked(tenant, [])}
  end

  defp asked(tenant, pids) do
    receive do
      {:trace, _server, :receive, {:"$gen_call", {pid, _tag}, {:start, ^tenant, _mode}}} ->
        asked(tenant, [pid | pids])

      {:trace, _server, :receive, _message} ->
        asked(tenant, pids)
    after
      0 -> Enum.reverse(pids)
    end
  end

  test "a dead render waits for one of the account's loads, and another account's doesn't",
       %{conn: conn, tenant: tenant, path: path} do
    [first | _] = hold(tenant)

    page = start_in_line(tenant, fn -> get(conn, path) end)
    refute Task.yield(page, 0)

    other = Clay.AccountsFixtures.user_fixture()
    scope = Clay.Accounts.Scope.for_user(other)
    allowance(scope)
    {:ok, project} = Projects.create(scope, "Lid")
    assert html_response(get(log_in_user(build_conn(), other), ~p"/p/#{project.id}"), 200)
    refute Task.yield(page, 0)

    send(first, :finish)
    assert html_response(Task.await(page), 200) =~ "Box"
  end

  test "a connected mount waits for one of the account's loads too",
       %{conn: conn, tenant: tenant, path: path} do
    rendered = get(conn, path)
    [first | _] = hold(tenant)
    Process.send_after(first, :finish, 30)

    {{us, {:ok, view, _html}}, asked} =
      slots_asked(tenant, fn -> :timer.tc(fn -> live(rendered) end) end)

    assert asked == [view.pid]
    assert us >= 30_000
  end

  test "a page past the account's line goes to /page-loads at once, dead or connected",
       %{conn: conn, tenant: tenant, path: path} do
    pages = for path <- [path, ~p"/"], do: {path, get(conn, path)}
    [first | _] = hold(tenant)
    line = line_up(tenant)

    for {path, rendered} <- pages do
      busy = ~p"/page-loads?#{[return_to: path]}"
      assert redirected_to(get(conn, path), 302) == busy
      assert {:error, {:redirect, %{to: ^busy}}} = live(rendered)
    end

    send(first, :finish)
    assert Task.await_many(line) == List.duplicate({:ok, :ok}, PageLoads.max_waiting())
    for {path, _} <- pages, do: assert(html_response(get(conn, path), 200) =~ "Box")
  end

  test "with no slot free, the projects page keeps its cards and never waits in line; with a slot free, it reads them in one",
       %{conn: conn, scope: scope, tenant: tenant, project: project} do
    put_env(:history_thumbnails, true)
    {:ok, view, _html} = live(conn, ~p"/")
    [first | _] = hold(tenant)

    {:ok, _} = Projects.create(scope, "Lid")
    send(view.pid, {:thumb, project.id})
    page = Task.async(fn -> render(view) end)
    assert {:ok, html} = Task.yield(page, to_timeout(second: 2))
    refute html =~ "Lid"

    # The whole line is still there for page loads.
    line = line_up(tenant)
    send(first, :finish)
    assert Task.await_many(line) == List.duplicate({:ok, :ok}, PageLoads.max_waiting())

    {html, asked} =
      slots_asked(tenant, fn ->
        send(view.pid, {:thumb, project.id})
        render(view)
      end)

    assert html =~ "Lid"
    assert asked == [view.pid]
  end

  test "/page-loads says why, asks to retry later, offers the page again, and requires sign-in",
       %{conn: conn, path: path} do
    assert build_conn() |> get(~p"/page-loads") |> redirected_to() == ~p"/users/log-in"

    busy = get(conn, ~p"/page-loads?#{[return_to: path]}")

    assert get_resp_header(busy, "retry-after") == ["5"]
    doc = busy |> html_response(503) |> LazyHTML.from_document()
    assert doc |> LazyHTML.query("h1") |> LazyHTML.text() =~ "Clay is loading your other pages"
    assert retry(doc) == [path]
    # Nothing on it connects a socket.
    assert Enum.empty?(LazyHTML.query(doc, "[data-phx-session]"))

    doc =
      conn
      |> get(~p"/page-loads?#{[return_to: "//evil.example"]}")
      |> html_response(503)
      |> LazyHTML.from_document()

    assert retry(doc) == ["/"]
  end

  defp retry(doc), do: doc |> LazyHTML.query("#page-loads-retry") |> LazyHTML.attribute("href")

  # Bandit serves HTTP/1.1 requests in the connection's process and keeps it
  # for the next one. Without collecting it after each, the connection holds
  # what a page at the caps decoded, up to 94 MB, until its 5th request.
  test "a kept-alive connection keeps nothing of the page it loaded",
       %{conn: conn, project: project, path: path} do
    for {rel, body} <- at_caps(project) do
      File.mkdir_p!(Path.dirname(Path.join(project.dir, rel)))
      File.write!(Path.join(project.dir, rel), body)
    end

    %{value: cookie} = get(conn, ~p"/usage").resp_cookies["_clay_key"]
    options = Keyword.merge(ClayWeb.Endpoint.config(:http), plug: ClayWeb.Endpoint, port: 0)
    server = start_supervised!({Bandit, [startup_log: false] ++ options})
    {:ok, {ip, port}} = ThousandIsland.listener_info(server)

    # Two connections: the first one's request loads the code it runs, which
    # collects its process anyway in the test's interactive mode.
    for _ <- 1..2 do
      {:ok, socket} = :gen_tcp.connect(ip, port, [:binary, active: false])

      :ok =
        :gen_tcp.send(
          socket,
          "GET #{path} HTTP/1.1\r\nhost: localhost\r\ncookie: _clay_key=#{cookie}\r\n\r\n"
        )

      assert {"200", _body} = read_response(socket, "")
    end

    {:ok, connections} = ThousandIsland.connection_pids(server)
    assert length(connections) == 2

    for connection <- connections do
      # Idle, the connection waits for its next request.
      _ = :sys.get_state(connection)
      assert {:memory, bytes} = Process.info(connection, :memory)
      assert bytes < 1_000_000
    end
  end

  defp read_response(socket, acc) do
    {:ok, data} = :gen_tcp.recv(socket, 0, to_timeout(second: 30))
    acc = acc <> data

    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      [_, status] = Regex.run(~r/\AHTTP\/1.1 (\d+)/, head)
      {status, body}
    else
      _ -> read_response(socket, acc)
    end
  end
end
