defmodule ClayWeb.PageLoadMemoryTest do
  # A memory measurement for page loads: what
  # loading a project page at the mirror's caps costs control while it runs,
  # over a real Bandit server as the endpoint configures it. Run it with
  # --only page_load_memory.
  # shared: application config hosted, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  use Oban.Testing, repo: Clay.Repo

  import Clay.Test.Hosted

  alias Clay.Projects
  alias Clay.Projects.Record
  alias Clay.Storage.{Checkpoints, Mirror}

  @moduletag :page_load_memory
  @moduletag :tmp_dir
  @moduletag timeout: :infinity

  # The account's projects, one unless the test's `projects` tag says how many.
  setup %{conn: conn, tmp_dir: tmp} = context do
    put_env(:workspace, Path.join(tmp, "workspace"))

    user = Clay.AccountsFixtures.user_fixture()
    scope = Clay.Accounts.Scope.for_user(user)
    allowance(scope)

    projects =
      for n <- 1..Map.get(context, :projects, 1) do
        {:ok, project} = Projects.create(scope, "Box #{n}")
        promote(scope, project, tmp, at_caps(project))
        project
      end

    put_env(:hosted, true)

    # The mirror keeps every file, so the pages read them all.
    for project <- projects do
      assert :ok = perform_job(Mirror, %{project_id: project.id})

      for rel <- Map.keys(at_caps(project)),
          do: assert(File.regular?(Path.join(project.dir, rel)))
    end

    options = Keyword.merge(ClayWeb.Endpoint.config(:http), plug: ClayWeb.Endpoint, port: 0)
    server = start_supervised!({Bandit, [startup_log: false] ++ options})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    # A browser's session: its cookie, and the CSRF token its pages carry.
    %{value: cookie} = get(log_in_user(conn, user), ~p"/usage").resp_cookies["_clay_key"]
    client = %{port: port, cookie: "_clay_key=#{cookie}"}
    {200, page, _socket} = request(client, "GET", ~p"/usage")
    [_, csrf] = Regex.run(~r/name="csrf-token" content="([^"]+)"/, page)

    %{
      client: Map.put(client, :csrf, csrf),
      path: ~p"/p/#{hd(projects).id}",
      tenant: scope.tenant_id
    }
  end

  # Packs and promotes `files` as a forged checkpoint, as a worker would.
  defp promote(scope, project, tmp, files) do
    tar = Path.join(tmp, "forged.tar")

    :ok =
      :erl_tar.create(String.to_charlist(tar), for({rel, body} <- files, do: {~c"#{rel}", body}))

    data = tar |> File.read!() |> :zstd.compress() |> IO.iodata_to_binary()

    {:ok, lease} = Checkpoints.acquire(scope, project, Ecto.UUID.generate())
    base = Clay.Repo.get!(Record, project.id).storage_version
    {:ok, claim} = Checkpoints.stage(scope, project, lease.token, data)
    {:ok, _} = Checkpoints.promote(scope, project, lease.token, base, claim)
  end

  test "dead renders of one account's worst page at once", %{client: client, path: path} do
    dead_renders(client, path, [1, 4, 8])
  end

  # Each card reads its project's manifest.
  @tag projects: 10
  test "dead renders of the projects page at once, ten projects at the caps", %{client: client} do
    dead_renders(client, ~p"/", [1, 4, 8, 16])
  end

  # Past the account's line, a render goes to /page-loads with a 302.
  defp dead_renders(client, path, ns) do
    for n <- ns do
      {peak, ms, answers} =
        measure(fn ->
          1..n
          |> Task.async_stream(
            fn _ ->
              {status, body, socket} = request(client, "GET", path)
              :gen_tcp.close(socket)
              {status, byte_size(body)}
            end,
            max_concurrency: n,
            timeout: :infinity
          )
          |> Enum.map(fn {:ok, answer} -> answer end)
        end)

      statuses = answers |> Enum.map(&elem(&1, 0)) |> Enum.frequencies()
      size = for({200, size} <- answers, do: size) |> Enum.max()

      IO.puts(
        "dead renders of #{path} N=#{n}: peak +#{mb(peak)} MB, #{ms} ms, " <>
          "#{inspect(statuses)}, #{size} bytes each 200"
      )
    end
  end

  # Bandit renders a dead page in the connection's own process and keeps the
  # process for the connection's next request.
  test "what kept-alive connections hold after a page load each", %{client: client, path: path} do
    gc_all()
    base = :erlang.memory(:total)

    sockets =
      for _ <- 1..8 do
        {200, _body, socket} = request(client, "GET", path)
        socket
      end

    held = :erlang.memory(:total) - base
    gc_all()
    collected = :erlang.memory(:total) - base
    Enum.each(sockets, &:gen_tcp.close/1)

    IO.puts("8 kept-alive connections: +#{mb(held)} MB, +#{mb(collected)} MB after a GC")
  end

  # A connected page keeps what its mount left over until it hibernates,
  # 15 s idle, so the account's open pages cost most while they are fresh.
  test "freshly opened pages, then dead renders at once", %{client: client, path: path} do
    gc_all()
    base = :erlang.memory(:total)

    pages =
      for _ <- 1..ClayWeb.OpenPages.max() do
        {200, page, socket} = request(client, "GET", path)
        :gen_tcp.close(socket)
        socket = send_join(client, path, page)
        assert reply_status(socket) == "ok"
        socket
      end

    fresh = :erlang.memory(:total) - base

    {peak, ms, _answers} =
      measure_from(base, fn ->
        1..8
        |> Task.async_stream(fn _ -> request(client, "GET", path) end,
          max_concurrency: 8,
          timeout: :infinity
        )
        |> Enum.each(fn {:ok, {200, _body, socket}} -> :gen_tcp.close(socket) end)
      end)

    Process.send_after(self(), :hibernate_elapsed, to_timeout(second: 16))
    assert_receive :hibernate_elapsed, to_timeout(second: 20)
    idle = :erlang.memory(:total) - base
    Enum.each(pages, &:gen_tcp.close/1)

    IO.puts(
      "#{length(pages)} fresh project pages: +#{mb(fresh)} MB; with 8 dead renders at once: " <>
        "peak +#{mb(peak)} MB, #{ms} ms; idle 16 s: +#{mb(idle)} MB"
    )
  end

  # "Open here", then the page joins over a fresh socket, again and again
  # without waiting for the joins: each takeover closes the account's oldest
  # page, which stops counting at once, though it may still be mounting.
  test "Open here and a join on a fresh socket, in a loop", %{client: client, path: path} do
    takeovers(client, path)
  end

  @tag projects: 10
  test "Open here and a join of the projects page, in a loop", %{client: client} do
    takeovers(client, ~p"/")
  end

  defp takeovers(client, path) do
    {200, page, socket} = request(client, "GET", path)
    :gen_tcp.close(socket)

    pages =
      for _ <- 1..ClayWeb.OpenPages.max(), do: client |> send_join(path, page) |> reply_status()

    assert Enum.all?(pages, &(&1 == "ok"))

    for n <- [4, 8] do
      {peak, ms, statuses} =
        measure(fn ->
          sockets =
            for _ <- 1..n do
              body = URI.encode_query(%{"_csrf_token" => client.csrf, "return_to" => path})
              {302, _body, post} = request(client, "POST", ~p"/open-pages", body)
              :gen_tcp.close(post)
              socket = send_join(client, path, page)
              # The next takeover must wait until this channel has joined.
              {socket, reply_status(socket)}
            end

          sockets |> Enum.map(fn {_socket, reply} -> reply end) |> Enum.frequencies()
        end)

      IO.puts(
        "takeovers of #{path} N=#{n}: peak +#{mb(peak)} MB, #{ms} ms, joins #{inspect(statuses)}"
      )
    end
  end

  # The account's slots held, a flood of requests whose clients go away
  # without their answers. A request waiting in line doesn't see its socket
  # close, so it stays there, and runs its mount once its turn comes.
  test "a flood of page loads from one account while its slots are held",
       %{client: client, path: path, tenant: tenant} do
    {200, page, socket} = request(client, "GET", path)
    :gen_tcp.close(socket)

    floods = [
      {"dead renders", 200, fn -> send_request(client, "GET", path) end},
      {"takeovers", 100, fn -> takeover(client, path, page) end}
    ]

    for {what, n, send_one} <- floods do
      holds = hold(tenant)
      server = Process.whereis(ClayWeb.PageLoads)
      :erlang.trace(server, true, [:send])
      gc_all()
      base = :erlang.memory(:total)

      {us, sockets} = :timer.tc(fn -> for _ <- 1..n, do: send_one.() end)

      answers =
        sockets
        |> Task.async_stream(&answer/1, max_concurrency: n, timeout: :infinity)
        |> Enum.map(fn {:ok, answer} -> answer end)
        |> Enum.frequencies()

      Enum.each(sockets, &:gen_tcp.close/1)
      gc_all()
      parked = :erlang.memory(:total) - base

      Enum.each(holds, &send(&1, :finish))
      idle(server)
      :erlang.trace(server, false, [:send])

      IO.puts(
        "#{what} N=#{n} in #{div(us, 1000)} ms: #{inspect(answers)}, +#{mb(parked)} MB held " <>
          "with the clients gone, #{admitted(server, 0)} loads ran afterwards"
      )
    end
  end

  # Loads that take every slot the account has, until told to finish.
  defp hold(tenant) do
    test = self()

    for _ <- 1..ClayWeb.PageLoads.max() do
      pid =
        spawn_link(fn ->
          ClayWeb.PageLoads.run(tenant, fn ->
            send(test, {:holding, self()})
            receive do: (:finish -> :ok)
          end)
        end)

      assert_receive {:holding, ^pid}
      pid
    end
  end

  # Waits for every load to finish: with none running, none waits.
  defp idle(server), do: Clay.TestTasks.await_state(server, &(&1.running == %{}))

  # How many loads PageLoads let start, from its traced replies.
  defp admitted(server, count) do
    receive do
      {:trace, ^server, :send, {_tag, {:ok, ref}}, _to} when is_reference(ref) ->
        admitted(server, count + 1)

      {:trace, ^server, :send, {_tag, ref}, _to} when is_reference(ref) ->
        admitted(server, count + 1)

      {:trace, ^server, :send, _message, _to} ->
        admitted(server, count)
    after
      0 -> count
    end
  end

  # "Open here", then a join over a fresh socket, its reply not read.
  defp takeover(client, path, page) do
    body = URI.encode_query(%{"_csrf_token" => client.csrf, "return_to" => path})
    {302, _body, post} = request(client, "POST", ~p"/open-pages", body)
    :gen_tcp.close(post)
    send_join(client, path, page)
  end

  # What a request got within 2 s: its status and where it was sent, or "waiting".
  defp answer(socket) do
    case :gen_tcp.recv(socket, 0, to_timeout(second: 2)) do
      {:ok, "HTTP/1.1 " <> <<status::binary-size(3), _::binary>> = head} ->
        location = Regex.run(~r/location: ([^?\r]+)/i, head, capture: :all_but_first)
        Enum.join([status | location || []], " ")

      {:ok, frame} ->
        frame |> join_reply() |> Enum.join(" ")

      {:error, :timeout} ->
        "waiting"
    end
  end

  # A join's reply in one unmasked frame, as the server sends it.
  defp join_reply(<<_::4, 1::4, 0::1, len::7, rest::binary>>) do
    payload =
      case len do
        126 -> with <<n::16, payload::binary-size(n), _::binary>> <- rest, do: payload
        127 -> with <<n::64, payload::binary-size(n), _::binary>> <- rest, do: payload
        n -> binary_part(rest, 0, n)
      end

    case Jason.decode!(payload) do
      [_, _, _, "phx_reply", %{"status" => status, "response" => %{"redirect" => %{"to" => to}}}] ->
        [status, "redirect", to |> URI.parse() |> Map.fetch!(:path)]

      [_, _, _, "phx_reply", %{"status" => status}] ->
        [status]
    end
  end

  ## A browser, over raw sockets

  # Sends a request and returns its socket without reading the response.
  defp send_request(client, method, path) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", client.port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "#{method} #{path} HTTP/1.1\r\nhost: localhost\r\ncookie: #{client.cookie}\r\n\r\n"
      )

    socket
  end

  defp request(client, method, path, body \\ "") do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", client.port, [:binary, active: false])

    headers =
      "#{method} #{path} HTTP/1.1\r\nhost: localhost\r\ncookie: #{client.cookie}\r\n" <>
        "content-type: application/x-www-form-urlencoded\r\ncontent-length: #{byte_size(body)}\r\n\r\n"

    :ok = :gen_tcp.send(socket, headers <> body)
    {status, body} = read_response(socket, "")
    {status, body, socket}
  end

  defp read_response(socket, acc) do
    {:ok, data} = :gen_tcp.recv(socket, 0, to_timeout(minute: 1))
    acc = acc <> data

    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      [_, status] = Regex.run(~r/\AHTTP\/1.1 (\d+)/, head)
      {String.to_integer(status), body}
    else
      _ -> read_response(socket, acc)
    end
  end

  # Joins the dead-rendered `page` over a fresh LiveView socket, as the
  # browser does, and returns the socket without waiting for the reply.
  defp send_join(client, path, page) do
    [_, id] = Regex.run(~r/id="(phx-[^"]+)" data-phx-main/, page)
    [_, session] = Regex.run(~r/data-phx-session="([^"]+)"/, page)
    [_, static] = Regex.run(~r/data-phx-static="([^"]+)"/, page)

    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", client.port, [:binary, active: false])
    key = Base.encode64(:crypto.strong_rand_bytes(16))

    :ok =
      :gen_tcp.send(
        socket,
        "GET /live/websocket?#{URI.encode_query(%{"_csrf_token" => client.csrf, "vsn" => "2.0.0"})} HTTP/1.1\r\n" <>
          "host: localhost\r\norigin: http://localhost\r\ncookie: #{client.cookie}\r\n" <>
          "upgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-version: 13\r\n" <>
          "sec-websocket-key: #{key}\r\n\r\n"
      )

    {:ok, "HTTP/1.1 101" <> _} = recv_until(socket, "\r\n\r\n", "")

    message =
      Jason.encode!([
        "1",
        "1",
        "lv:#{id}",
        "phx_join",
        %{
          "url" => "http://localhost#{path}",
          "params" => %{"_csrf_token" => client.csrf, "_mounts" => 0},
          "session" => session,
          "static" => static
        }
      ])

    :ok = :gen_tcp.send(socket, frame(message))
    socket
  end

  defp recv_until(socket, mark, acc) do
    {:ok, data} = :gen_tcp.recv(socket, 0, to_timeout(minute: 1))
    acc = acc <> data
    if String.contains?(acc, mark), do: {:ok, acc}, else: recv_until(socket, mark, acc)
  end

  # A masked text frame, as a client sends it.
  defp frame(text) do
    size = byte_size(text)

    length =
      cond do
        size < 126 -> <<1::1, size::7>>
        size < 65_536 -> <<1::1, 126::7, size::16>>
        true -> <<1::1, 127::7, size::64>>
      end

    <<1::1, 0::3, 1::4>> <> length <> <<0::32>> <> text
  end

  defp reply_status(socket) do
    {:ok, <<_::4, _opcode::4, 0::1, len::7>>} = :gen_tcp.recv(socket, 2, to_timeout(minute: 1))

    size =
      case len do
        126 -> with {:ok, <<n::16>>} <- :gen_tcp.recv(socket, 2), do: n
        127 -> with {:ok, <<n::64>>} <- :gen_tcp.recv(socket, 8), do: n
        n -> n
      end

    {:ok, payload} =
      if size > 0, do: :gen_tcp.recv(socket, size, to_timeout(minute: 1)), else: {:ok, ""}

    case Jason.decode(payload) do
      {:ok, ["1", "1", _topic, "phx_reply", %{"status" => status} = reply]} ->
        if get_in(reply, ["response", "redirect"]), do: "redirect", else: status

      _ ->
        reply_status(socket)
    end
  end

  ## Measuring

  # The VM's growth over what it holds after collecting every process, at its
  # peak while `fun` runs, sampled every 2 ms.
  defp measure(fun) do
    gc_all()
    measure_from(:erlang.memory(:total), fun)
  end

  # The same over `base`, without collecting anything first.
  defp measure_from(base, fun) do
    sampler = spawn_link(fn -> sample(base) end)
    {us, result} = :timer.tc(fun)
    send(sampler, {:stop, self()})
    assert_receive {:peak, peak}, to_timeout(second: 5)
    {peak - base, div(us, 1000), result}
  end

  defp sample(peak) do
    receive do
      {:stop, from} -> send(from, {:peak, peak})
    after
      2 -> sample(max(peak, :erlang.memory(:total)))
    end
  end

  defp gc_all, do: Enum.each(Process.list(), &:erlang.garbage_collect/1)

  defp mb(bytes), do: Float.round(bytes / 1_000_000, 1)
end
