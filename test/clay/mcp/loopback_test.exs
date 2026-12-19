defmodule Clay.MCP.LoopbackTest do
  # The hosted worker's MCP listener, in the worker role with no Repo.
  # shared: application config hosted is global
  use Clay.TestCase, async: false
  @moduletag area: :mcp
  @moduletag :integration

  alias Clay.MCP.{Loopback, Tools}
  alias Clay.Project

  @moduletag :tmp_dir
  @capability "loopback-capability-canary"

  setup %{tmp_dir: tmp} do
    for {key, value} <- [hosted: true, role: :worker] do
      previous = Application.fetch_env(:clay, key)
      Application.put_env(:clay, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:clay, key, old)
          :error -> Application.delete_env(:clay, key)
        end
      end)
    end

    project = %Project{slug: "box", dir: tmp, main: "main.scad"}
    %{project: project, key: Project.key(project)}
  end

  defp start_loopback(key, opts \\ []) do
    loopback =
      start_supervised!(
        {Loopback, Keyword.merge([key: key, capability: @capability, name: nil], opts)}
      )

    %{loopback: loopback, port: Loopback.port(loopback)}
  end

  defp post(port, key, body, headers \\ []) do
    Req.post!("http://127.0.0.1:#{port}/mcp/#{key}",
      body: if(is_binary(body), do: body, else: Jason.encode!(body)),
      headers: [{"authorization", "Bearer " <> @capability} | headers],
      retry: false,
      receive_timeout: to_timeout(second: 30)
    )
  end

  defp rpc(port, key, method, params \\ %{}) do
    post(port, key, %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
  end

  defp tool(port, key, name, args \\ %{}) do
    %{status: 200, body: %{"result" => result}} =
      rpc(port, key, "tools/call", %{"name" => name, "arguments" => args})

    result
  end

  defp text(%{"content" => [%{"text" => text} | _]}), do: text

  # Every description in a tool's definition, nested ones included.
  defp descriptions(%{} = map) do
    Enum.flat_map(map, fn
      {"description", text} when is_binary(text) -> [text]
      {_key, value} -> descriptions(value)
    end)
  end

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []

  # Calls reach the loopback through their own connections, so wait until
  # `n` are queued before the next one arrives.
  defp await_waiting(loopback, n),
    do: Clay.TestTasks.await_state(loopback, &(length(&1.waiting) == n))

  # The status line of a request sent as raw bytes, its body never sent: a
  # check that read the body would wait for it instead of answering.
  defp status_without_body(port, key, headers, length \\ 100) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    request =
      ["POST /mcp/#{key} HTTP/1.1\r\n", Enum.map(headers, fn {k, v} -> "#{k}: #{v}\r\n" end)] ++
        ["content-type: application/json\r\ncontent-length: #{length}\r\n\r\n"]

    :ok = :gen_tcp.send(socket, request)
    {:ok, "HTTP/1.1 " <> <<status::binary-size(3), _::binary>>} = :gen_tcp.recv(socket, 0, 2_000)
    :gen_tcp.close(socket)
    String.to_integer(status)
  end

  test "Host, Origin and the bearer are checked before the body is read", %{key: key} do
    %{port: port} = start_loopback(key)
    host = {"host", "127.0.0.1:#{port}"}
    bearer = {"authorization", "Bearer " <> @capability}

    assert status_without_body(port, key, [{"host", "localhost:#{port}"}, bearer]) == 403
    assert status_without_body(port, key, [{"host", "127.0.0.1"}, bearer]) == 403

    assert status_without_body(port, key, [host, {"origin", "http://127.0.0.1:#{port}"}, bearer]) ==
             403

    assert status_without_body(port, key, [host]) == 401
    assert status_without_body(port, key, [host, {"authorization", "Bearer wrong"}]) == 401
    assert status_without_body(port, key, [host, {"authorization", @capability}]) == 401

    # The same request with the right headers waits for its body.
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "POST /mcp/#{key} HTTP/1.1\r\nhost: 127.0.0.1:#{port}\r\nauthorization: Bearer #{@capability}\r\ncontent-length: 100\r\n\r\n"
      )

    assert {:error, :timeout} = :gen_tcp.recv(socket, 0, 300)
    :gen_tcp.close(socket)
  end

  test "only POST /mcp/<project key> is served, one JSON message of at most 4 MiB",
       %{key: key} do
    %{port: port} = start_loopback(key)
    url = "http://127.0.0.1:#{port}"
    auth = [{"authorization", "Bearer " <> @capability}]

    assert Req.get!(url <> "/mcp/#{key}", headers: auth, retry: false).status == 405
    assert Req.delete!(url <> "/mcp/#{key}", headers: auth, retry: false).status == 405
    assert post(port, Ecto.UUID.generate(), %{}).status == 404
    assert Req.post!(url <> "/mcp", headers: auth, body: "{}", retry: false).status == 404
    assert Req.post!(url <> "/", headers: auth, body: "{}", retry: false).status == 404

    assert status_without_body(
             port,
             key,
             [{"host", "127.0.0.1:#{port}"}, {"authorization", "Bearer " <> @capability}],
             4 * 1024 * 1024 + 1
           ) == 413

    # Exactly 4 MiB is answered.
    ping = ~s({"jsonrpc":"2.0","id":7,"method":"ping","params":{"pad":""}})
    pad = String.duplicate("x", 4 * 1024 * 1024 - byte_size(ping))
    body = String.replace(ping, ~s("pad":""), ~s("pad":"#{pad}"))
    assert byte_size(body) == 4 * 1024 * 1024
    assert %{status: 200, body: %{"id" => 7, "result" => %{}}} = post(port, key, body)

    batch = [%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}]
    assert %{body: %{"error" => %{"code" => -32600}}} = post(port, key, batch)
    assert %{body: %{"error" => %{"code" => -32700}}} = post(port, key, "{not json")
    assert %{status: 202} = post(port, key, %{"jsonrpc" => "2.0", "method" => "initialized"})
  end

  @tag spec: "clay.cut_connector_workflow.local_only_guard"
  test "tools/list is the worker profile without a project argument; initialize names no other tool",
       %{key: key} do
    %{port: port} = start_loopback(key)

    assert %{status: 200, body: %{"result" => %{"tools" => tools}}} = rpc(port, key, "tools/list")
    names = Enum.map(tools, & &1["name"])

    assert length(names) == 36
    assert names == Tools.worker_profile()
    refute Enum.any?(tools, &Map.has_key?(&1["inputSchema"]["properties"], "project"))

    Application.put_env(:clay, :hosted, false)
    local_names = Enum.map(Tools.definitions(), & &1.name)
    Application.put_env(:clay, :hosted, true)
    excluded = local_names -- names

    assert Enum.sort(excluded) ==
             ~w(add_traced build_reference copy_objects discard_draft draw_sheet export_guide export_laser export_print list_comparisons list_drafts list_projects mat open_draft post_note reprint_connector show_image show_user take_proposal trace variants)

    assert %{body: %{"result" => %{"instructions" => instructions}}} =
             rpc(port, key, "initialize", %{"protocolVersion" => "2025-06-18"})

    for name <- excluded, do: refute(instructions =~ ~r/\b#{name}\b/, name)

    # Code mode shows the model every description, its arguments' included:
    # none sends it to a left-out tool, a picture card or an upload.
    for tool <- tools, text <- descriptions(tool) do
      for name <- excluded, do: refute(text =~ ~r/\b#{name}\b/, "#{tool["name"]}: #{name}")
      refute text =~ ~r/\bcards?\b|\.clay\/media/, tool["name"]
    end

    assert Enum.find(tools, &(&1["name"] == "ask_user"))["description"] =~
             "shows in the chat as text"

    assert %{body: %{"result" => %{}}} = rpc(port, key, "ping")
    assert %{body: %{"error" => %{"code" => -32601}}} = rpc(port, key, "resources/list")
  end

  @tag spec: "clay.cut_connector_workflow.local_only_guard"
  test "tools/call runs only during a turn, and never a tool outside the profile",
       %{key: key, project: project} do
    %{loopback: loopback, port: port} = start_loopback(key)

    assert %{"isError" => true} = result = tool(port, key, "templates")
    assert text(result) =~ "only while a turn runs"

    :ok = Loopback.open(loopback, project)
    assert %{"isError" => false} = result = tool(port, key, "templates")
    assert text(result) =~ "new_part"

    for name <- ~w(variants show_image export_print reprint_connector mat list_projects) do
      assert %{"isError" => true} = result = tool(port, key, name)
      assert text(result) =~ "not available in hosted Clay"
    end

    # The key is the worker's project's, whatever reaches Clay.MCP.Tools.
    other = %Clay.MCP.WorkerActor{project: %{project | dir: project.dir <> "-other"}}
    assert %{isError: true} = Tools.call("templates", %{}, key, other)

    :ok = Loopback.close(loopback)
    assert %{"isError" => true} = tool(port, key, "templates")
  end

  test "calls run one at a time in arrival order; four may wait and a sixth is busy",
       %{key: key, project: project} do
    test = self()

    call = fn name, _args, _key, _project ->
      send(test, {:started, name, self()})

      receive do
        :go -> %{content: [%{type: "text", text: name}], isError: false}
      end
    end

    %{loopback: loopback, port: port} = start_loopback(key, call: call)
    :ok = Loopback.open(loopback, project)

    call_async = fn name -> Task.async(fn -> tool(port, key, name) end) end
    first = call_async.("first")
    assert_receive {:started, "first", first_pid}

    waiting =
      for n <- 2..5 do
        task = call_async.("call#{n}")
        await_waiting(loopback, n - 1)
        task
      end

    busy = Task.await(call_async.("sixth"))
    assert busy["isError"]
    assert text(busy) =~ "busy"
    refute_received {:started, _, _}

    send(first_pid, :go)
    assert text(Task.await(first)) == "first"

    for {task, n} <- Enum.with_index(waiting, 2) do
      name = "call#{n}"
      assert_receive {:started, ^name, pid}
      refute_received {:started, _, _}
      send(pid, :go)
      assert text(Task.await(task)) == name
    end
  end

  test "a queued call's deadline counts from its arrival", %{key: key, project: project} do
    test = self()

    call = fn name, _args, _key, _project ->
      send(test, {:started, name, System.monotonic_time(:millisecond)})
      receive do: (:release -> :ok)
    end

    %{loopback: loopback, port: port} = start_loopback(key, call: call, deadline: 1_000)
    :ok = Loopback.open(loopback, project)

    first = Task.async(fn -> tool(port, key, "first") end)
    assert_receive {:started, "first", _}
    Process.send_after(self(), :age_first_call, 500)
    assert_receive :age_first_call, 1_000

    arrived = System.monotonic_time(:millisecond)
    second = Task.async(fn -> tool(port, key, "second") end)

    assert text(Task.await(first)) =~ "didn't finish within 1 s"
    assert_receive {:started, "second", started}, 2_000
    result = Task.await(second)
    answered = System.monotonic_time(:millisecond)

    # Counted from its start it would end 1 s after the first one did.
    assert text(result) =~ "didn't finish within 1 s of the call"
    assert started - arrived >= 400
    assert answered - arrived < 1_300
  end

  test "close fails waiting calls; await kills the running one after its grace and names what it started",
       %{key: key, project: project} do
    test = self()

    call = fn name, _args, _key, _project ->
      {:os_pid, command} = Port.info(Clay.Process.open("sleep", ["30"]), :os_pid)
      send(test, {:started, name, self(), command})
      receive do: (:release -> :ok)
    end

    %{loopback: loopback, port: port} = start_loopback(key, call: call)
    :ok = Loopback.open(loopback, project)

    running = Task.async(fn -> tool(port, key, "running") end)
    assert_receive {:started, "running", pid, command}
    queued = Task.async(fn -> tool(port, key, "queued") end)
    await_waiting(loopback, 1)

    :ok = Loopback.close(loopback)
    assert text(Task.await(queued)) =~ "The turn ended before `queued` ran"
    assert %{"isError" => true} = tool(port, key, "late")

    ref = Process.monitor(pid)
    started = System.monotonic_time(:millisecond)
    # Killing the task closes its port: only a look from before finds the command.
    assert command in Loopback.await(loopback, 300)
    assert System.monotonic_time(:millisecond) - started >= 300
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert text(Task.await(running)) =~ "The turn ended, so `running` was stopped"
    refute_received {:started, "queued", _, _}
    assert :ok = Clay.Process.await_exit([command], to_timeout(second: 5))
  end

  test "a call killed before the drain waits is still named by the next await, and only that one",
       %{key: key, project: project} do
    test = self()

    call = fn name, _args, _key, _project ->
      {:os_pid, command} = Port.info(Clay.Process.open("sleep", ["30"]), :os_pid)
      send(test, {:started, name, command})
      receive do: (:release -> :ok)
    end

    %{loopback: loopback, port: port} = start_loopback(key, call: call)
    :ok = Loopback.open(loopback, project)
    running = Task.async(fn -> tool(port, key, "running") end)
    assert_receive {:started, "running", command}

    # A stop that lands before the drain closes the loopback and waits.
    :ok = Loopback.kill(loopback)
    assert text(Task.await(running)) =~ "The turn ended, so `running` was stopped"
    :ok = Loopback.close(loopback)
    assert command in Loopback.await(loopback, 300)
    assert Loopback.await(loopback, 300) == []
    assert :ok = Clay.Process.await_exit([command], to_timeout(second: 5))

    # A new turn starts with none.
    :ok = Loopback.open(loopback, project)
    running = Task.async(fn -> tool(port, key, "running") end)
    assert_receive {:started, "running", command}
    :ok = Loopback.kill(loopback)
    Task.await(running)
    :ok = Loopback.open(loopback, project)
    assert Loopback.await(loopback, 300) == []
    assert :ok = Clay.Process.await_exit([command], to_timeout(second: 5))
  end

  @tag :capture_log
  test "a result's PNGs go out as JPEGs with a long side of at most 768 px; the rest as it was",
       %{key: key, project: project} do
    check = png(project.dir, "check.png", 1000, 750)
    look = png(project.dir, "look.png", 1200, 1200)
    small = png(project.dir, "small.png", 300, 200)

    call = fn
      "look", _args, _key, _project ->
        Clay.MCP.ToolGroup.ok([
          %{type: "text", text: "Three views."},
          Clay.MCP.ToolGroup.image(check),
          Clay.MCP.ToolGroup.image(look),
          Clay.MCP.ToolGroup.image(small)
        ])

      "broken", _args, _key, _project ->
        Clay.MCP.ToolGroup.ok([%{type: "image", data: "not base64!", mimeType: "image/png"}])
    end

    %{loopback: loopback, port: port} = start_loopback(key, call: call)
    :ok = Loopback.open(loopback, project)

    assert %{"isError" => false, "content" => [text | pictures]} = tool(port, key, "look")
    assert text == %{"type" => "text", "text" => "Three views."}

    assert for(
             %{"type" => "image", "mimeType" => "image/jpeg", "data" => data} = picture <-
               pictures,
             map_size(picture) == 3,
             do: data |> Base.decode64!() |> Clay.Gateway.Image.dimensions()
           ) == [{768, 576}, {768, 768}, {300, 200}]

    assert tool(port, key, "broken")["content"] == [
             %{"type" => "image", "data" => "not base64!", "mimeType" => "image/png"}
           ]
  end

  defp png(dir, name, width, height) do
    chunk = fn type, data ->
      <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>
    end

    row = <<0>> <> :binary.copy(<<40, 90, 160>>, width)
    path = Path.join(dir, name)

    File.write!(
      path,
      <<137, 80, 78, 71, 13, 10, 26, 10>> <>
        chunk.("IHDR", <<width::32, height::32, 8, 2, 0, 0, 0>>) <>
        chunk.("IDAT", :zlib.compress(:binary.copy(row, height))) <> chunk.("IEND", "")
    )

    path
  end

  test "the listener is bound to 127.0.0.1 only", %{key: key} do
    %{port: port} = start_loopback(key)

    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    assert {:ok, {{127, 0, 0, 1}, ^port}} = :inet.peername(socket)
    :gen_tcp.close(socket)

    {:ok, interfaces} = :inet.getifaddrs()

    for {_name, opts} <- interfaces,
        {:addr, {a, _, _, _} = address} <- opts,
        a != 127 do
      assert {:error, :econnrefused} = :gen_tcp.connect(address, port, [:binary], 1_000)
    end
  end
end
