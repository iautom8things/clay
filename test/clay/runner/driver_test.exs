defmodule Clay.Runner.DriverTest do
  # The worker role, hosted, with no Postgres: a fake client, a loopback
  # object store and a fake Codex that writes main.scad.
  # shared: application config openscad, Driver is global
  use Clay.TestCase, async: false
  @moduletag area: :runner

  @moduletag :integration
  import ExUnit.CaptureLog

  alias Clay.Gateway.Body
  alias Clay.MCP.ToolGroup
  alias Clay.Runner.{Driver, Protocol, Recap}
  alias Clay.Test.{FakeGateway, FakeRunnerClient, ObjectStorePlug}

  @moduletag :tmp_dir
  @stale "00000000-0000-4000-8000-00000000dead"
  @outgrown "Clay stopped this turn: the conversation grew too large for Clay's model " <>
              "gateway again after making room for it twice. Send a message to carry on, " <>
              "or ask for a smaller step."

  setup %{tmp_dir: tmp} = context do
    Process.put(:real_settle, context[:real_settle])
    if context[:real_settle], do: Clay.Test.Hosted.put_env(:history_thumbnails, true)

    for {key, value} <- [
          hosted: true,
          role: :worker,
          codex: Path.join(tmp, "codex"),
          codex_config: %{},
          settings_file: Path.join(tmp, "settings.json"),
          gateway_shapes_file: Path.join(tmp, "shapes.json"),
          gateway_safety_key: String.duplicate("k", 32)
        ] do
      previous = Application.fetch_env(:clay, key)
      Application.put_env(:clay, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:clay, key, old)
          :error -> Application.delete_env(:clay, key)
        end
      end)
    end

    fake_codex(Path.join(tmp, "codex"))
    objects = Path.join(tmp, "objects")
    File.mkdir_p!(objects)

    store =
      start_supervised!(
        {Bandit,
         plug: {ObjectStorePlug, %{test: self(), root: objects}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(store)
    start_supervised!(Clay.Runner.Worker)
    %{log: Path.join(tmp, "codex.log"), objects: objects, store: "http://127.0.0.1:#{port}"}
  end

  # Prints a thread, a shell call and a reply around writing main.scad, as
  # `codex exec --json` does. Like the real CLI it links its helpers under
  # $CODEX_HOME/tmp/arg0 and removes them only when it ends cleanly, and
  # snapshots its shell's exports, the capability among them. A prompt
  # starting HOLD-1S holds it for a second, HOLD-30S for 30, FLOOD prints
  # past the output limit and then holds, LINK leaves a
  # symlink in the project, RECONNECT reports an error that passes, FAIL
  # fails after one, BROKEN writes SCAD that doesn't parse; the stale thread
  # fails the way a lost rollout does. CALL starts a tool call on Clay's
  # loopback, with the URL and token Codex gets, and holds once the tool has
  # written `started`; CALL-EXIT then ends normally.
  defp fake_codex(path) do
    File.write!(path, """
    #!/bin/sh
    echo "$1 $2 $3" >> "$(dirname "$0")/codex.log"
    for arg; do
      case "$arg" in mcp_servers.clay.url=*) url=${arg#mcp_servers.clay.url=}; url=${url#\\"}; url=${url%\\"} ;; esac
    done
    call_clay() {
      python3 -I -c 'import json, os, sys, urllib.request
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "render", "arguments": {}}}).encode()
    headers = {"Authorization": "Bearer " + os.environ["CLAY_MCP_TOKEN"], "Content-Type": "application/json"}
    print(urllib.request.urlopen(urllib.request.Request(sys.argv[1], body, headers), timeout=120).read().decode())' "$url" > "$(dirname "$0")/call.out" 2>&1 &
      while [ ! -e "$(dirname "$0")/started" ]; do sleep 0.05; done
    }
    printf '%s' "$SSL_CERT_FILE" > "$(dirname "$0")/ssl_cert_file"
    helpers="$CODEX_HOME/tmp/arg0/codex-arg0$$"
    mkdir -p "$helpers" && ln -s "$0" "$helpers/apply_patch" && ln -s "$0" "$helpers/codex-execve-wrapper"
    mkdir -p "$CODEX_HOME/shell_snapshots"
    printf 'export CLAY_SESSION_CAPABILITY=%s\n' "$CLAY_SESSION_CAPABILITY" > "$CODEX_HOME/shell_snapshots/$$.sh"
    if [ "$2" = "resume" ]; then thread="$3"; else thread=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen | tr 'A-Z' 'a-z'); fi
    if [ "$thread" = "#{@stale}" ]; then
      echo '{"type":"turn.failed","error":{"message":"no rollout found for thread id #{@stale}"}}'
      exit 1
    fi
    echo '{"type":"thread.started","thread_id":"'"$thread"'"}'
    echo '{"type":"item.started","item":{"type":"command_execution","command":"cat main.scad"}}'
    for prompt; do :; done
    scad='cube(10);'
    case "$prompt" in
      HOLD-300MS*) sleep 0.12 ;;
      HOLD-1S*) sleep 1 ;;
      HOLD-30S*) sleep 30 ;;
      FLOOD*)
        python3 -I -c 'import sys
    for _ in range(68): sys.stdout.write("x" * 1000000 + "\\n")'
        sleep 30 ;;
      CALL-EXIT*) call_clay ;;
      CALL*) call_clay; sleep 30 ;;
      LINK*) ln -s /etc/hosts hosts ;;
      BROKEN*) scad='cube(10' ;;
      RECONNECT*) echo '{"type":"error","message":"Reconnecting... 1/5"}' ;;
      FAIL*)
        echo '{"type":"error","message":"Reconnecting... 1/5"}'
        echo '{"type":"error","message":"stream disconnected"}'
        echo '{"type":"turn.failed","error":{"message":"stream disconnected"}}'
        exit 1 ;;
    esac
    printf '%s\\n' "$scad" > main.scad
    echo '{"type":"item.completed","item":{"type":"agent_message","text":"Made a 10 mm cube."}}'
    echo '{"type":"turn.completed","usage":{}}'
    rm -rf "$helpers"
    """)

    File.chmod!(path, 0o755)
  end

  defp start_driver(work, opts \\ []) do
    test = self()

    # The last driver's loopback goes with it, before this one registers its own.
    if loopback = Process.whereis(Clay.MCP.Loopback) do
      ref = Process.monitor(loopback)
      assert_receive {:DOWN, ^ref, :process, ^loopback, _reason}, 5_000
    end

    credentials = %{"capability" => "fixture-capability", "session_id" => Ecto.UUID.generate()}

    opts =
      Keyword.merge(
        [
          gateway_url: "https://gateway.clay.internal:444",
          work: work,
          heartbeat: to_timeout(minute: 1),
          answer_timeout: to_timeout(second: 10),
          bootstrap: fn _url, _opts ->
            :ok = Clay.Runner.Worker.authenticate(credentials, "http://127.0.0.1:1/v1")
            {:ok, credentials}
          end,
          settle_fun:
            if(Process.get(:real_settle) || Keyword.has_key?(opts, :settle_timeout),
              do: &Clay.Runner.Settle.run/3,
              else: &fake_settle/3
            ),
          start_client: &FakeRunnerClient.start(&1, test)
        ],
        opts
      )

    start_supervised!({Driver, opts})
  end

  defp fake_settle(project, _reply, _timeout) do
    file = Clay.Assembly.manifest_path(project)
    File.mkdir_p!(Path.dirname(file))

    File.write!(
      file,
      Jason.encode!(%{"version" => 1, "objects" => [], "negatives" => [], "collisions" => []})
    )

    :ok
  end

  defp command(driver, seq, kind, payload) do
    command = %{"seq" => seq, "kind" => kind, "payload" => payload}
    assert :ok = Protocol.command(command)
    send(driver, {:runner_command, self(), command})
  end

  defp restore(driver, seq, payload \\ %{}) do
    command(
      driver,
      seq,
      "restore",
      Map.merge(%{"version" => 0, "slug" => "box", "main" => "main.scad"}, payload)
    )
  end

  # Control signs the archive's SHA-256 into the POST policy.
  defp stage(driver, seq, store, key, sha) do
    fields =
      Jason.encode!(%{
        "key" => key,
        "policy" => "signed-by-control",
        "x-amz-checksum-sha256" => sha |> Base.decode16!(case: :lower) |> Base.encode64()
      })

    command(driver, seq, "stage", %{"url" => store <> "/bucket", "fields" => fields})
  end

  # A turn's end renders, draws and saves a revision before its checkpoint.
  defp next_event(timeout \\ to_timeout(second: 30)) do
    assert_receive {:event, _seq, kind, payload}, timeout
    {kind, payload}
  end

  # The events up to and including the first of `kind`.
  defp events_until(kind, acc \\ []) do
    case next_event() do
      {^kind, _} = event -> Enum.reverse([event | acc])
      event -> events_until(kind, [event | acc])
    end
  end

  # The client goes with its driver, before the next one starts its own.
  defp stop_driver do
    client = Process.whereis(Clay.Runner.Driver.Client)
    ref = Process.monitor(client)
    stop_supervised!(Driver)
    assert_receive {:DOWN, ^ref, :process, ^client, _reason}
  end

  defp await_client_down do
    if client = Process.whereis(Clay.Runner.Driver.Client) do
      ref = Process.monitor(client)
      assert_receive {:DOWN, ^ref, :process, ^client, _reason}, 5_000
    end

    _ = stop_supervised(Driver)
    stop_supervised!(Clay.Runner.Worker)
    start_supervised!(Clay.Runner.Worker)
    :ok
  end

  defp acks(seqs), do: Enum.map(seqs, &{"command_ack", %{"command_seq" => &1}})

  defp project(work), do: Path.join(work, "project")

  # The last packed archive's files, with the manifest's and revisions' JSON.
  defp packed(work) do
    keep? = &(&1 == ".clay/out/scene.json" or String.ends_with?(&1, "/meta.json"))
    data = File.read!(Path.join(work, "runner/checkpoint.tar.zst"))
    {:ok, %{files: files, bodies: bodies}} = Clay.Storage.CheckpointReader.read(data, keep?)
    {files, Map.new(bodies, fn {path, json} -> {path, Jason.decode!(json)} end)}
  end

  test "starts from the task environment: the gateway CA, then bootstrap and the socket from either URL form",
       %{tmp_dir: tmp} do
    test = self()
    work = Path.join(tmp, "work")
    credentials = %{"capability" => "fixture-capability", "session_id" => Ecto.UUID.generate()}

    for gateway_url <- [
          "https://gateway.clay.internal:444",
          "wss://gateway.clay.internal:444/runner/websocket"
        ] do
      driver =
        start_driver(work,
          gateway_url: gateway_url,
          ca_pem: "-----BEGIN CERTIFICATE-----\nfixture\n",
          bootstrap: fn url, opts ->
            send(test, {:bootstrap, url, opts})
            :ok = Clay.Runner.Worker.authenticate(credentials, "http://127.0.0.1:1/v1")
            {:ok, credentials}
          end,
          start_client: fn opts ->
            send(test, {:client, opts})
            FakeRunnerClient.start(opts, test)
          end
        )

      ca = Path.join(work, "runner/gateway-ca.pem")

      assert_receive {:bootstrap, "https://gateway.clay.internal:444/runner/bootstrap", opts}
      assert opts[:transport_opts] == [cacertfile: ca]
      assert opts[:attempts] == 6

      assert_receive {:client, opts}
      assert opts[:url] == "wss://gateway.clay.internal:444/runner/websocket"
      assert opts[:capability] == "fixture-capability"
      assert opts[:session_id] == credentials["session_id"]
      assert opts[:outbox_path] == Path.join(work, "runner/outbox.json")
      assert opts[:owner] == driver
      assert opts[:transport_opts] == [cacertfile: ca]
      assert File.read!(ca) == "-----BEGIN CERTIFICATE-----\nfixture\n"

      if String.starts_with?(gateway_url, "https:") do
        restore(driver, 1)
        command(driver, 2, "turn", %{"text" => "make a cube"})
        assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
        assert File.read!(Path.join(tmp, "ssl_cert_file")) == ca
      end

      stop_driver()
      stop_supervised!(Clay.Runner.Worker)
      start_supervised!(Clay.Runner.Worker)
      File.rm_rf!(work)
    end

    # The token is single-use: a driver that can't bootstrap stops for good.
    driver = start_driver(work, bootstrap: fn _url, _opts -> {:error, :bootstrap_unavailable} end)
    ref = Process.monitor(driver)
    assert_receive {:DOWN, ^ref, :process, ^driver, :start_failed}
  end

  test "startup refuses invalid_origin, client_start, and loopback_start before running a turn",
       %{tmp_dir: tmp, log: log} do
    owner = self()

    for {failure, gateway_url} <- [
          {:invalid_origin, "http://gateway.clay.internal:444"},
          {:client_start, "https://gateway.clay.internal:444"},
          {:loopback_start, "https://gateway.clay.internal:444"}
        ] do
      credentials = %{"capability" => "fixture-capability", "session_id" => Ecto.UUID.generate()}

      opts = [
        gateway_url: gateway_url,
        work: Path.join(tmp, "work-#{failure}"),
        bootstrap: fn _url, _opts ->
          send(owner, {:bootstrap_attempted, failure})
          {:ok, credentials}
        end,
        start_client: fn _opts ->
          send(owner, {:client_start_attempted, failure})
          {:error, :client_unavailable}
        end
      ]

      opts =
        if failure == :loopback_start do
          Keyword.merge(opts,
            start_client: fn client_opts ->
              send(owner, {:client_start_attempted, failure})
              FakeRunnerClient.start(client_opts, owner)
            end,
            loopback: [name: Driver]
          )
        else
          opts
        end

      # The startup link captures even a failure before the test can install a monitor.
      start_supervised!(
        {Task,
         fn ->
           Process.flag(:trap_exit, true)
           {:ok, driver} = Driver.start_link(opts)

           receive do
             {:EXIT, ^driver, reason} -> send(owner, {:startup_exit, failure, reason})
           end
         end},
        id: {:startup_guard, failure}
      )

      assert_receive {:startup_exit, ^failure, :start_failed}, 5_000

      if failure == :invalid_origin do
        refute_received {:bootstrap_attempted, ^failure}
        refute_received {:client_start_attempted, ^failure}
      else
        assert_received {:bootstrap_attempted, ^failure}
        assert_received {:client_start_attempted, ^failure}
      end

      refute_received {:event, _, _, _}
      refute File.exists?(log)
    end
  end

  test "version 0 writes its source; a turn's text, tool calls and heartbeats reach control, then its checkpoint",
       %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")
    driver = start_driver(work, heartbeat: 40)

    restore(driver, 1, %{"source" => "cube(1);\n"})
    assert next_event() == {"command_ack", %{"command_seq" => 1}}
    assert File.read!(Path.join(project(work), "main.scad")) == "cube(1);\n"

    command(driver, 2, "turn", %{"text" => "HOLD-300MS, then make a cube"})
    events = events_until("checkpoint")
    {kinds, [{"checkpoint", %{"sha256" => sha, "size" => size}}]} = Enum.split(events, -1)
    assert {"progress", %{"text" => "shell: cat main.scad"}} in kinds
    assert {"chat", %{"text" => "Made a 10 mm cube."}} in kinds
    assert Enum.count(kinds, &(&1 == {"progress", %{}})) >= 3

    archive = Path.join(work, "runner/checkpoint.tar.zst")
    assert sha == Clay.Storage.file_sha256(archive)
    assert size == File.stat!(archive).size
    assert File.read!(Path.join(project(work), "main.scad")) == "cube(10);\n"
  end

  test "turn_completed waits for a late checkpoint answer; acks stay in order and replays are handled once",
       %{tmp_dir: tmp, store: store, log: log} do
    work = Path.join(tmp, "work")
    # The 400 ms quiet window below must sit well inside the answer deadline on a loaded runner.
    driver = start_driver(work, answer_timeout: 2_000)
    restore(driver, 1)
    assert next_event() == {"command_ack", %{"command_seq" => 1}}

    command(driver, 2, "turn", %{"text" => "make a cube"})

    assert {"checkpoint", %{"sha256" => sha, "size" => size}} =
             events_until("checkpoint") |> List.last()

    key = "staging/session/project/lease/#{Ecto.UUID.generate()}"
    stage(driver, 3, store, key, sha)
    assert_receive {:posted, %{"key" => ^key, "policy" => "signed-by-control"}, bytes}, 5_000
    assert Clay.Storage.sha256(bytes) == sha

    assert next_event() ==
             {"artifact",
              %{"key" => key, "sha256" => sha, "size" => size, "name" => "checkpoint"}}

    # The answer is late, most of the way to the timeout, and the gateway
    # replays commands it already sent.
    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "make a cube"})
    stage(driver, 3, store, key, sha)
    refute_receive {:event, _, _, _}, 400
    refute_received {:posted, _, _}

    command(driver, 4, "checkpoint", %{"version" => 1})
    assert events_until("command_ack") == [{"turn_completed", %{}} | acks([2])]
    assert next_event() == {"command_ack", %{"command_seq" => 3}}
    assert next_event() == {"command_ack", %{"command_seq" => 4}}
    assert length(File.read!(log) |> String.split("\n", trim: true)) == 1

    # The next turn runs once that one completed.
    command(driver, 5, "turn", %{"text" => "make it bigger"})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
  end

  test "an answer that can't be this turn's is acknowledged but doesn't end it",
       %{tmp_dir: tmp, store: store} do
    driver = start_driver(Path.join(tmp, "work"))
    restore(driver, 1)
    assert next_event() == {"command_ack", %{"command_seq" => 1}}

    # A version while Codex runs, and before anything was staged.
    command(driver, 2, "turn", %{"text" => "HOLD-300MS, then make a cube"})
    command(driver, 3, "checkpoint", %{"version" => 1})
    events = events_until("checkpoint")
    refute Enum.any?(events, &match?({"turn_completed", _}, &1))
    {"checkpoint", %{"sha256" => sha}} = List.last(events)
    command(driver, 4, "checkpoint", %{"version" => 1})
    refute_receive {:event, _, _, _}, 300

    key = "staging/session/project/lease/#{Ecto.UUID.generate()}"
    stage(driver, 5, store, key, sha)
    assert {"artifact", %{"key" => ^key}} = next_event()
    command(driver, 6, "checkpoint", %{"version" => 1})
    assert events_until("command_ack") == [{"turn_completed", %{}} | acks([2])]
    assert Enum.map(3..6, fn _ -> next_event() end) == acks(3..6)
  end

  test "a stage naming another archive is passed over; the turn's own is posted",
       %{tmp_dir: tmp, store: store} do
    driver = start_driver(Path.join(tmp, "work"))
    restore(driver, 1)
    assert next_event() == {"command_ack", %{"command_seq" => 1}}

    command(driver, 2, "turn", %{"text" => "make a cube"})
    assert {"checkpoint", %{"sha256" => sha}} = events_until("checkpoint") |> List.last()

    # A late stage for an earlier turn's archive.
    stage(driver, 3, store, "staging/s/p/l/#{Ecto.UUID.generate()}", String.duplicate("0", 64))
    refute_receive {:posted, _, _}, 300
    refute_received {:event, _, _, _}

    key = "staging/s/p/l/#{Ecto.UUID.generate()}"
    stage(driver, 4, store, key, sha)
    assert_receive {:posted, %{"key" => ^key}, bytes}, 5_000
    assert Clay.Storage.sha256(bytes) == sha
    assert {"artifact", %{"key" => ^key, "sha256" => ^sha}} = next_event()

    command(driver, 5, "checkpoint", %{"version" => 1})
    assert events_until("command_ack") == [{"turn_completed", %{}} | acks([2])]
    assert Enum.map(3..5, fn _ -> next_event() end) == acks(3..5)
  end

  test "malformed stage fields complete the turn without posting or promoting", %{
    tmp_dir: tmp,
    store: store
  } do
    driver = start_driver(Path.join(tmp, "work"))
    restore(driver, 1)
    assert next_event() == {"command_ack", %{"command_seq" => 1}}

    Enum.with_index(
      [
        "{",
        "{}",
        ~s({"key":1}),
        ~s({"key":"staging/x","policy":1})
      ],
      fn fields, i ->
        turn_seq = 2 + i * 2
        stage_seq = turn_seq + 1
        command(driver, turn_seq, "turn", %{"text" => "make a cube"})
        assert {"checkpoint", _} = events_until("checkpoint") |> List.last()

        command(driver, stage_seq, "stage", %{"url" => store <> "/bucket", "fields" => fields})
        assert events_until("command_ack") == [{"turn_completed", %{}} | acks([turn_seq])]
        assert next_event() == {"command_ack", %{"command_seq" => stage_seq}}
        refute_received {:posted, _, _}
        refute_received {:event, _, "artifact", _}
      end
    )
  end

  test "a refused POST, or no answer in time, completes the turn without a promotion",
       %{tmp_dir: tmp, store: store} do
    driver = start_driver(Path.join(tmp, "work"), answer_timeout: 120)
    restore(driver, 1)
    assert next_event() == {"command_ack", %{"command_seq" => 1}}

    command(driver, 2, "turn", %{"text" => "make a cube"})
    assert {"checkpoint", %{"sha256" => sha}} = events_until("checkpoint") |> List.last()
    stage(driver, 3, store, "staging/refuse/#{Ecto.UUID.generate()}", sha)
    assert events_until("command_ack") == [{"turn_completed", %{}} | acks([2])]
    assert next_event() == {"command_ack", %{"command_seq" => 3}}

    command(driver, 4, "turn", %{"text" => "make a cube"})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    assert events_until("command_ack") == [{"turn_completed", %{}} | acks([4])]
  end

  test "a stop while the turn waits behind a restore drops it unrun", %{
    tmp_dir: tmp,
    store: store,
    objects: objects,
    log: log
  } do
    source = Path.join(tmp, "source")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "main.scad"), "cube(3);\n")
    {:ok, _} = Clay.Storage.Archive.pack(source, Path.join(objects, "checkpoint-1"))

    driver = start_driver(Path.join(tmp, "work"))
    restore(driver, 1, %{"version" => 1, "url" => store <> "/objects/slow/checkpoint-1"})
    command(driver, 2, "turn", %{"text" => "make a cube"})
    command(driver, 3, "stop", %{})
    _ = :sys.get_state(driver)
    assert_receive {:held, download}, 5_000
    send(download, :release)

    assert Enum.map(1..3, fn _ -> next_event(to_timeout(second: 10)) end) == acks(1..3)
    refute_receive {:event, _, _, _}, 300
    refute File.exists?(log)
  end

  test "a turn before any restore stops the session", %{tmp_dir: tmp} do
    driver = start_driver(Path.join(tmp, "work"))
    ref = Process.monitor(driver)
    command(driver, 1, "turn", %{"text" => "make a cube"})
    assert next_event() == {"stopped", %{"reason" => "not_restored"}}
    assert_receive {:DOWN, ^ref, :process, ^driver, :normal}, 5_000
    refute_received {:event, _, _, _}
  end

  test "a checkpoint over the byte limit fails the restore; the same one under it restores",
       %{tmp_dir: tmp, store: store, objects: objects} do
    source = Path.join(tmp, "source")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "main.scad"), "cube(3);\n")
    File.write!(Path.join(source, "noise.bin"), :crypto.strong_rand_bytes(4_000))
    {:ok, %{size: size}} = Clay.Storage.Archive.pack(source, Path.join(objects, "large"))
    assert size > 1_000

    driver = start_driver(Path.join(tmp, "over"), max_restore: 1_000)
    ref = Process.monitor(driver)
    restore(driver, 1, %{"version" => 1, "url" => store <> "/objects/large"})
    command(driver, 2, "turn", %{"text" => "make a cube"})
    assert next_event() == {"stopped", %{"reason" => "restore_failed"}}
    assert_receive {:DOWN, ^ref, :process, ^driver, :normal}, 5_000
    refute_received {:event, _, _, _}

    stop_supervised!(Clay.Runner.Worker)
    start_supervised!(Clay.Runner.Worker)
    driver = start_driver(Path.join(tmp, "under"), max_restore: size)
    restore(driver, 1, %{"version" => 1, "url" => store <> "/objects/large"})
    assert next_event() == {"command_ack", %{"command_seq" => 1}}
    assert File.read!(Path.join(project(Path.join(tmp, "under")), "main.scad")) == "cube(3);\n"
  end

  test "a restore's settings are the session's printer and fits, and the checkpoint doesn't carry them",
       %{tmp_dir: tmp, store: store, objects: objects} do
    settings = ~s({"printer":"a1mini","fits":{"a1mini/pla":{"slip":0.35}}})
    first = Path.join(tmp, "first")
    driver = start_driver(first)
    restore(driver, 1, %{"settings" => settings})
    assert next_event() == {"command_ack", %{"command_seq" => 1}}

    assert Clay.Settings.file() == Path.join(first, "runner/settings.json")
    assert File.read!(Clay.Settings.file()) == settings
    project = %Clay.Project{slug: "box", dir: project(first), main: "main.scad"}
    assert Clay.Settings.default_printer(project) == "a1mini"
    assert %{"source" => "measured", "slip" => 0.35} = Clay.Settings.fit(project, nil, "pla")

    command(driver, 2, "turn", %{"text" => "make a cube"})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    archive = File.read!(Path.join(first, "runner/checkpoint.tar.zst"))

    {:ok, %{files: files, bodies: bodies}} =
      Clay.Storage.CheckpointReader.read(archive, fn _path -> true end, oversize: :skip)

    assert Map.has_key?(files, "main.scad")
    refute Enum.any?(Map.keys(files), &(Path.basename(&1) == "settings.json"))
    refute Enum.any?(bodies, fn {_path, body} -> body =~ "a1mini/pla" end)

    File.write!(Path.join(objects, "checkpoint-1"), archive)
    stop_driver()
    stop_supervised!(Clay.Runner.Worker)
    start_supervised!(Clay.Runner.Worker)

    # The next session restores that checkpoint without settings: the defaults.
    second = Path.join(tmp, "second")
    driver = start_driver(second)
    restore(driver, 1, %{"version" => 1, "url" => store <> "/objects/checkpoint-1"})
    assert next_event() == {"command_ack", %{"command_seq" => 1}}
    assert Clay.Settings.file() == Path.join(second, "runner/settings.json")
    refute File.exists?(Clay.Settings.file())
    project = %{project | dir: project(second)}
    assert Clay.Settings.default_printer(project) == "x1c"
    assert Clay.Settings.fit(project, nil, "pla")["source"] == "default"
  end

  test "settings that can't be written fail the restore and leave the settings file as it was",
       %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")
    File.mkdir_p!(Path.join(work, "runner/settings.json"))
    before = Clay.Settings.file()
    driver = start_driver(work)
    ref = Process.monitor(driver)

    restore(driver, 1, %{"settings" => ~s({"printer":"a1mini"})})
    assert next_event() == {"stopped", %{"reason" => "restore_failed"}}
    assert_receive {:DOWN, ^ref, :process, ^driver, :normal}, 5_000
    assert Clay.Settings.file() == before
  end

  @fixtures "priv/static/gallery/fit-coupon"

  # Stages `file` in the object store under a fresh key, then sends the
  # `fit_photo` naming it; `path` is where the store serves it.
  defp fit_photo(driver, seq, store, objects, file, path \\ "/objects/") do
    key = "staging/project/#{Ecto.UUID.generate()}#{Path.extname(file)}"
    File.cp!(file, Path.join(objects, Path.basename(key)))

    command(driver, seq, "fit_photo", %{
      "key" => key,
      "url" => store <> path <> Path.basename(key),
      "name" => Path.basename(file),
      "part" => "lid"
    })

    key
  end

  defp refused(key, reason),
    do: {"fit_claim_refused", %{"key" => key, "part" => "lid", "reason" => reason}}

  # The next event that isn't a bare heartbeat.
  defp next_answer do
    case next_event() do
      {"progress", payload} when payload == %{} -> next_answer()
      event -> event
    end
  end

  test "a fit photo is checked at once, even mid-turn: the mat's photo claims, a desk photo is refused",
       %{tmp_dir: tmp, store: store, objects: objects} do
    work = Path.join(tmp, "work")
    driver = start_driver(work)
    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "HOLD-30S cube"})
    assert next_event() == {"command_ack", %{"command_seq" => 1}}
    assert next_event() == {"progress", %{"text" => "shell: cat main.scad"}}

    mat = Path.join(@fixtures, "clay-mat-a4.png")
    data = File.read!(mat)
    key = fit_photo(driver, 3, store, objects, mat)

    assert next_event() ==
             {"fit_claim",
              %{
                "key" => key,
                "sha256" => Clay.Storage.sha256(data),
                "size" => byte_size(data),
                "part" => "lid",
                "paper" => "a4"
              }}

    desk = fit_photo(driver, 4, store, objects, Path.join(@fixtures, "holes.png"))
    assert next_event() == refused(desk, "no_mat")
    assert File.ls!(Path.join(work, "uploads")) == []
    refute File.exists?(Path.join(project(work), Path.basename(key)))

    # The turn ran on throughout; the photos are acknowledged after it, in order.
    command(driver, 5, "stop", %{})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    command(driver, 6, "checkpoint", %{"reason" => "storage_cap"})
    assert events_until("command_ack") == [{"turn_completed", %{}} | acks([2])]
    assert Enum.map(3..6, fn _ -> next_event() end) == acks(3..6)
  end

  test "a photo over its limit or past its URL is refused; a slow one keeps the session awake",
       %{tmp_dir: tmp, store: store, objects: objects} do
    work = Path.join(tmp, "work")
    driver = start_driver(work, heartbeat: 100)

    # The download stops just past a PNG's 25,000,000 bytes, short of the
    # store's 100 MB.
    command(driver, 1, "fit_photo", %{
      "key" => "staging/project/big.png",
      "url" => store <> "/objects/endless",
      "name" => "big.png",
      "part" => "lid"
    })

    assert next_answer() == {"command_ack", %{"command_seq" => 1}}
    assert next_answer() == refused("staging/project/big.png", "unreadable")
    assert_receive {:streamed, streamed}, 5_000
    assert streamed in 25_000_000..50_000_000

    command(driver, 2, "fit_photo", %{
      "key" => "staging/project/gone.png",
      "url" => store <> "/objects/expired",
      "name" => "gone.png",
      "part" => "lid"
    })

    assert next_answer() == {"command_ack", %{"command_seq" => 2}}
    assert next_answer() == refused("staging/project/gone.png", "unavailable")

    # Hold the store until a heartbeat proves the download keeps the session awake.
    mat = Path.join(@fixtures, "clay-mat-a4.png")
    key = fit_photo(driver, 3, store, objects, mat, "/objects/slow/")
    assert next_event() == {"command_ack", %{"command_seq" => 3}}
    assert_receive {:held, download}, 5_000
    assert next_event(to_timeout(second: 1)) == {"progress", %{}}
    send(download, :release)
    assert {"fit_claim", %{"key" => ^key}} = next_answer()
    refute_receive {:event, _, _, _}, 300
    assert File.ls!(Path.join(work, "uploads")) == []
  end

  test "photos are checked one at a time, in the order they arrive",
       %{tmp_dir: tmp, store: store, objects: objects} do
    driver = start_driver(Path.join(tmp, "work"))
    mat = Path.join(@fixtures, "clay-mat-a4.png")
    first = fit_photo(driver, 1, store, objects, mat, "/objects/held/")
    second = fit_photo(driver, 2, store, objects, mat, "/objects/held/")
    assert Enum.map(1..2, fn _ -> next_event() end) == acks(1..2)

    assert_receive {:held, download}, 5_000
    refute_receive {:held, _second_download}, 300
    send(download, :release)
    assert {"fit_claim", %{"key" => ^first}} = next_answer()

    assert_receive {:held, download}, 5_000
    send(download, :release)
    assert {"fit_claim", %{"key" => ^second}} = next_answer()
  end

  test "an expired checkpoint URL stops the session before any turn or checkpoint",
       %{tmp_dir: tmp, store: store} do
    driver = start_driver(Path.join(tmp, "work"))
    ref = Process.monitor(driver)

    restore(driver, 1, %{"version" => 2, "url" => store <> "/objects/expired"})
    command(driver, 2, "turn", %{"text" => "make a cube"})

    assert next_event() == {"stopped", %{"reason" => "restore_failed"}}
    assert_receive {:DOWN, ^ref, :process, ^driver, :normal}, 5_000
    refute_received {:event, _, _, _}
    refute File.exists?(Path.join(tmp, "work/runner/checkpoint.tar.zst"))
  end

  test "restore refuses bad workspace paths and invalid restore payloads before starting a turn",
       %{
         tmp_dir: tmp,
         log: log
       } do
    for failure <- [:project_directory, :source_write] do
      work = Path.join(tmp, "work-#{failure}")
      File.mkdir_p!(work)

      case failure do
        :project_directory -> File.write!(project(work), "blocks mkdir")
        :source_write -> File.mkdir_p!(Path.join(project(work), "main.scad"))
      end

      driver = start_driver(work)
      ref = Process.monitor(driver)
      restore(driver, 1, %{"source" => "cube(1);\n"})
      command(driver, 2, "turn", %{"text" => "make a cube"})

      assert next_event() == {"stopped", %{"reason" => "restore_failed"}}
      assert_receive {:DOWN, ^ref, :process, ^driver, :normal}, 5_000
      await_client_down()
      refute_received {:event, _, _, _}
      refute File.exists?(log)
    end

    for {payload, reason} <- [
          {%{"version" => 0, "slug" => "box", "main" => "../escape.scad"}, "invalid_main"},
          {%{"version" => 1, "slug" => "box", "main" => "main.scad"}, "no_checkpoint_url"}
        ] do
      driver = start_driver(Path.join(tmp, "work-#{reason}"))
      ref = Process.monitor(driver)
      command(driver, 1, "restore", payload)
      assert {"stopped", %{"reason" => "restore_failed"}} = next_event()
      assert_receive {:DOWN, ^ref, :process, ^driver, :normal}, 5_000
      await_client_down()
      refute_received {:event, _, _, _}
    end
  end

  test "a corrupt downloaded checkpoint stops the session before running a turn", %{
    tmp_dir: tmp,
    store: store,
    objects: objects,
    log: log
  } do
    bytes = "not a checkpoint archive"
    File.write!(Path.join(objects, "corrupt"), bytes)
    work = Path.join(tmp, "work")
    driver = start_driver(work)
    ref = Process.monitor(driver)

    restore(driver, 1, %{"version" => 1, "url" => store <> "/objects/corrupt"})
    command(driver, 2, "turn", %{"text" => "make a cube"})

    assert next_event() == {"stopped", %{"reason" => "restore_failed"}}
    assert_receive {:DOWN, ^ref, :process, ^driver, :normal}, 5_000
    assert File.read!(Path.join(work, "runner/restore.tar.zst")) == bytes
    refute_received {:event, _, _, _}
    refute File.exists?(log)
    refute File.exists?(Path.join(work, "runner/checkpoint.tar.zst"))
  end

  test "a restored checkpoint resumes its saved thread; fresh starts a new one",
       %{tmp_dir: tmp, store: store, objects: objects, log: log} do
    first = Path.join(tmp, "first")
    driver = start_driver(first)
    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "make a cube"})
    assert {"checkpoint", %{"sha256" => sha}} = events_until("checkpoint") |> List.last()
    stage(driver, 3, store, "staging/session/project/lease/#{Ecto.UUID.generate()}", sha)
    assert {"artifact", _} = next_event()
    command(driver, 4, "checkpoint", %{"version" => 1})
    assert events_until("command_ack") == [{"turn_completed", %{}} | acks([2])]
    assert Enum.map(3..4, fn _ -> next_event() end) == acks(3..4)

    thread = File.read!(Path.join(project(first), ".clay/codex/clay-thread"))
    File.cp!(Path.join(first, "runner/checkpoint.tar.zst"), Path.join(objects, "checkpoint-1"))
    stop_driver()
    stop_supervised!(Clay.Runner.Worker)
    start_supervised!(Clay.Runner.Worker)

    # A new task restores at the same fixed path under its own work directory.
    second = Path.join(tmp, "second")
    driver = start_driver(second)
    restore(driver, 1, %{"version" => 1, "url" => store <> "/objects/checkpoint-1"})
    assert next_event() == {"command_ack", %{"command_seq" => 1}}
    assert File.read!(Path.join(project(second), "main.scad")) == "cube(10);\n"

    command(driver, 2, "turn", %{"text" => "make it bigger"})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()

    assert File.read!(log) |> String.split("\n", trim: true) |> List.last() ==
             "exec resume #{thread}"

    command(driver, 3, "checkpoint", %{"reason" => "storage_cap"})
    assert {"turn_completed", %{}} in events_until("turn_completed")

    command(driver, 4, "turn", %{"text" => "start over", "fresh" => true})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    assert File.read!(log) |> String.split("\n", trim: true) |> List.last() =~ ~r/^exec --json/
    refute File.read!(Path.join(project(second), ".clay/codex/clay-thread")) == thread
  end

  test "stop kills Codex mid-turn and the turn still checkpoints, leaving Codex's helper links out",
       %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")
    driver = start_driver(work)
    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "HOLD-30S cube"})
    assert next_event() == {"command_ack", %{"command_seq" => 1}}
    assert next_event() == {"progress", %{"text" => "shell: cat main.scad"}}

    command(driver, 3, "stop", %{})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    refute File.exists?(Path.join(project(work), "main.scad"))

    assert [_ | _] =
             Path.wildcard(Path.join(project(work), ".clay/codex/tmp/arg0/*/apply_patch"))

    assert [snapshot] = Path.wildcard(Path.join(project(work), ".clay/codex/shell_snapshots/*"))
    assert File.read!(snapshot) =~ "fixture-capability"

    restored = Path.join(tmp, "restored")
    :ok = Clay.Storage.Archive.unpack(Path.join(work, "runner/checkpoint.tar.zst"), restored)
    assert File.dir?(Path.join(restored, ".clay/codex"))
    refute File.exists?(Path.join(restored, ".clay/codex/tmp"))
    refute File.exists?(Path.join(restored, ".clay/codex/shell_snapshots"))

    refute Path.wildcard(Path.join(restored, "**"), match_dot: true)
           |> Enum.filter(&File.regular?/1)
           |> Enum.any?(&(File.read!(&1) =~ "fixture-capability"))

    command(driver, 4, "checkpoint", %{"reason" => "storage_cap"})
    assert events_until("command_ack") == [{"turn_completed", %{}} | acks([2])]
    assert next_event() == {"command_ack", %{"command_seq" => 3}}
    assert next_event() == {"command_ack", %{"command_seq" => 4}}
  end

  test "stop has the gateway cut the model request Codex left, and checkpoints once it answers",
       %{tmp_dir: tmp} do
    driver = start_driver(Path.join(tmp, "work"), bootstrap: fake_gateway())
    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "HOLD-30S cube"})
    assert next_event() == {"command_ack", %{"command_seq" => 1}}
    assert next_event() == {"progress", %{"text" => "shell: cat main.scad"}}

    command(driver, 3, "stop", %{})
    assert_receive {:gateway_cancel, handler, ["Bearer fixture-capability"]}, 5_000
    refute_receive {:event, _seq, "checkpoint", _payload}, 500
    send(handler, :answer)
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    command(driver, 4, "checkpoint", %{"reason" => "storage_cap"})
    assert {"turn_completed", %{}} in events_until("turn_completed")

    # A turn whose Codex ends by itself left nothing running.
    command(driver, 5, "turn", %{"text" => "make a cube"})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    refute_received {:gateway_cancel, _handler, _authorization}
  end

  for {limit, text, opts} <- [
        {"the turn deadline", "HOLD-30S cube", [turn_timeout: 300]},
        {"its output limit", "FLOOD cube", []}
      ] do
    @text text
    @opts opts
    test "a Codex stopped at #{limit} has the gateway cut its request too", %{tmp_dir: tmp} do
      driver = start_driver(Path.join(tmp, "work"), [bootstrap: fake_gateway()] ++ @opts)
      restore(driver, 1)
      command(driver, 2, "turn", %{"text" => @text})
      assert next_event() == {"command_ack", %{"command_seq" => 1}}

      assert_receive {:gateway_cancel, handler, ["Bearer fixture-capability"]}, 10_000
      send(handler, :answer)
      assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
      refute_received {:gateway_cancel, _handler, _authorization}
    end
  end

  test "stop kills a running tool call while the gateway is still cutting the request, and logs a cut it refuses",
       %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")

    driver =
      start_driver(work, bootstrap: fake_gateway(), loopback: [call: sleeping_tool(tmp)])

    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "CALL then hold"})
    assert next_event() == {"command_ack", %{"command_seq" => 1}}
    assert_receive {:sleeping, sleeper}, 10_000

    log =
      capture_log(fn ->
        command(driver, 3, "stop", %{})
        assert_receive {:gateway_cancel, handler, _authorization}, 5_000
        assert :ok = Clay.Process.await_exit([String.to_integer(sleeper)], 5_000)
        refute_received {:event, _seq, "checkpoint", _payload}
        send(handler, {:answer, 503})
        assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
      end)

    assert log =~ "worker_model_cut_failed"
    assert log =~ "503"
  end

  test "a saved thread Codex no longer has is retried once without it",
       %{tmp_dir: tmp, log: log} do
    work = Path.join(tmp, "work")
    driver = start_driver(work)
    restore(driver, 1)
    assert next_event() == {"command_ack", %{"command_seq" => 1}}
    File.mkdir_p!(Path.join(project(work), ".clay/codex"))
    File.write!(Path.join(project(work), ".clay/codex/clay-thread"), @stale)

    command(driver, 2, "turn", %{"text" => "make a cube"})
    events = events_until("checkpoint")
    assert {"chat", %{"text" => "Made a 10 mm cube."}} in events
    refute Enum.any?(events, &match?({"chat", %{"text" => "Agent error" <> _}}, &1))

    assert File.read!(log) |> String.split("\n", trim: true) |> Enum.map(&String.slice(&1, 0, 11)) ==
             ["exec resume", "exec --json"]
  end

  test "an agent error reaches the chat once, when Codex exits, and one that passes not at all",
       %{tmp_dir: tmp} do
    driver = start_driver(Path.join(tmp, "work"))
    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "FAIL"})
    events = events_until("checkpoint")

    assert for({"chat", %{"text" => "Agent error" <> _} = chat} <- events, do: chat["text"]) == [
             "Agent error: stream disconnected"
           ]

    command(driver, 3, "checkpoint", %{"reason" => "storage_cap"})
    assert {"turn_completed", %{}} in events_until("turn_completed")

    command(driver, 4, "turn", %{"text" => "RECONNECT, then make a cube"})
    events = events_until("checkpoint")
    assert {"chat", %{"text" => "Made a 10 mm cube."}} in events
    refute Enum.any?(events, &match?({"chat", %{"text" => "Agent error" <> _}}, &1))
  end

  test "the worker application stops when its driver exits", %{tmp_dir: tmp} do
    previous = Application.fetch_env(:clay, Driver)
    owner = self()

    Application.put_env(:clay, Driver,
      gateway_url: "https://gateway.clay.internal:444",
      work: Path.join(tmp, "work"),
      bootstrap: fn _url, _opts ->
        send(owner, {:bootstrap_waiting, self()})
        receive do: (:fail_bootstrap -> {:error, :bootstrap_unavailable})
      end
    )

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, Driver, value)
        :error -> Application.delete_env(:clay, Driver)
      end
    end)

    driver = Enum.find(Clay.Application.children(:worker), &match?(%{id: Driver}, &1))
    options = Keyword.delete(Clay.Application.supervisor_options(), :name)

    supervisor =
      start_supervised!(%{
        id: :worker_application,
        start: {Supervisor, :start_link, [[driver], options]},
        restart: :temporary,
        type: :supervisor
      })

    ref = Process.monitor(supervisor)
    assert_receive {:bootstrap_waiting, driver_pid}
    send(driver_pid, :fail_bootstrap)

    assert_receive {:DOWN, ^ref, :process, ^supervisor, :shutdown}, 5_000
  end

  test "a project the archive refuses completes its turn with a notice and no checkpoint",
       %{tmp_dir: tmp} do
    driver = start_driver(Path.join(tmp, "work"))
    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "LINK the hosts file"})
    events = events_until("turn_completed")

    assert {"chat", %{"text" => "Clay couldn't save this version of the project."}} in events
    refute Enum.any?(events, &match?({"checkpoint", _}, &1))
    assert next_event() == {"command_ack", %{"command_seq" => 2}}
  end

  describe "the settle at a turn's end" do
    @describetag :openscad
    @describetag real_settle: true

    test "packs the render, the card and a revision named by the reply; a turn that changes nothing adds none",
         %{tmp_dir: tmp} do
      work = Path.join(tmp, "work")
      driver = start_driver(work)
      restore(driver, 1)
      command(driver, 2, "turn", %{"text" => "make a cube"})
      assert {"checkpoint", _} = events_until("checkpoint") |> List.last()

      {files, json} = packed(work)
      assert [%{"id" => id, "url" => url} = object] = json[".clay/out/scene.json"]["objects"]
      refute Map.has_key?(object, "error")
      assert url =~ "/.clay/out/objects/#{id}.stl?v="
      assert Map.has_key?(files, ".clay/out/objects/#{id}.stl")
      assert Map.has_key?(files, ".clay/out/card.png")
      refute Map.has_key?(files, ".clay/out/views.png")
      refute Map.has_key?(files, ".clay/out/model.stl")

      assert %{"label" => "Made a 10 mm cube.", "source" => "agent"} =
               json[".clay/history/0001/meta.json"]

      assert Map.has_key?(files, ".clay/history/0001/thumb.png")

      command(driver, 3, "checkpoint", %{"reason" => "storage_cap"})
      assert {"turn_completed", %{}} in events_until("turn_completed")
      command(driver, 4, "turn", %{"text" => "make a cube"})
      assert {"checkpoint", _} = events_until("checkpoint") |> List.last()

      {files, _json} = packed(work)

      assert Enum.filter(Map.keys(files), &String.ends_with?(&1, "/meta.json")) ==
               [".clay/history/0001/meta.json"]
    end

    test "a SCAD error still checkpoints, with the error in the manifest", %{tmp_dir: tmp} do
      work = Path.join(tmp, "work")
      driver = start_driver(work)
      restore(driver, 1)
      command(driver, 2, "turn", %{"text" => "BROKEN cube"})
      assert {"checkpoint", _} = events_until("checkpoint") |> List.last()

      {_files, json} = packed(work)
      assert [%{"error" => error}] = json[".clay/out/scene.json"]["objects"]
      assert error =~ "error"
    end
  end

  test "a settle past its deadline still checkpoints, leaving out the stale manifest and the revision",
       %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")
    driver = start_driver(work, settle_timeout: 1)
    restore(driver, 1)
    assert next_event() == {"command_ack", %{"command_seq" => 1}}
    stale = Path.join(project(work), ".clay/out/scene.json")
    File.mkdir_p!(Path.dirname(stale))
    File.write!(stale, ~s({"objects": []}))

    command(driver, 2, "turn", %{"text" => "make a cube"})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()

    {files, _json} = packed(work)
    assert Map.has_key?(files, "main.scad")
    refute Map.has_key?(files, ".clay/out/scene.json")
    refute Enum.any?(Map.keys(files), &String.starts_with?(&1, ".clay/history/"))
  end

  # ---- loopback MCP ------------------------------------------------------

  # A stand-in tool: a command that sleeps in its own process, its OS pid
  # sent to the test, then never answers. It ignores TERM, so it outlives its
  # port by the second its supervisor waits before KILL. `drain: true` lets
  # Codex go on at once and starts the command only once the turn's drain
  # waits on the call.
  defp sleeping_tool(tmp, opts \\ []) do
    test = self()
    started = Path.join(tmp, "started")

    fn _name, _args, _key, _project ->
      if opts[:drain] do
        File.write!(started, "")
        await_drain()
      end

      pidfile = Path.join(tmp, "sleep.pid")
      pid_fifo(pidfile)

      port =
        Clay.Process.open("/bin/sh", [
          "-c",
          ~s(trap '' TERM; echo $$ > "$0"; exec sleep 30),
          pidfile
        ])

      send(test, {:sleeping, await_pid(pidfile)})
      File.write!(started, "")

      receive do
        {^port, {:exit_status, _}} -> Clay.MCP.Server.tool_error("woke")
      end
    end
  end

  defp await_drain,
    do: Clay.TestTasks.await_state(Clay.MCP.Loopback, &match?(%{awaiting: {_, _, _}}, &1))

  defp await_pid(pidfile) do
    assert {pid, 0} = Clay.Process.cmd("/bin/cat", [pidfile], timeout: 5_000)
    String.trim(pid)
  end

  defp pid_fifo(pidfile) do
    assert {_, 0} = System.cmd("mkfifo", [pidfile])
  end

  defp running?(os_pid),
    do: match?({_, 0}, System.cmd("/bin/kill", ["-0", os_pid], stderr_to_stdout: true))

  defp loopback_call(work, name) do
    key = Clay.Project.key(%Clay.Project{slug: "box", dir: project(work)})

    Req.post!("http://127.0.0.1:#{Clay.MCP.Loopback.port()}/mcp/#{key}",
      json: %{
        "jsonrpc" => "2.0",
        "id" => 9,
        "method" => "tools/call",
        "params" => %{"name" => name}
      },
      headers: [{"authorization", "Bearer fixture-capability"}],
      retry: false
    ).body["result"]
  end

  test "stop kills a running tool call and what it started before the checkpoint; later calls are refused",
       %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")
    driver = start_driver(work, loopback: [call: sleeping_tool(tmp)])
    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "CALL then hold"})
    assert next_event() == {"command_ack", %{"command_seq" => 1}}

    # Codex called through the loopback with its token.
    assert_receive {:sleeping, sleeper}, 10_000
    assert running?(sleeper)

    command(driver, 3, "stop", %{})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    refute running?(sleeper)

    assert %{"isError" => true, "content" => [%{"text" => text}]} = loopback_call(work, "scene")
    assert text =~ "only while a turn runs"
  end

  test "a call still running when Codex exits gets the grace, then is killed before the checkpoint",
       %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")
    driver = start_driver(work, loopback: [call: sleeping_tool(tmp)], drain_grace: 150)
    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "CALL-EXIT, then make a cube"})

    assert_receive {:sleeping, sleeper}, 10_000
    called = System.monotonic_time(:millisecond)
    events = events_until("checkpoint")
    assert System.monotonic_time(:millisecond) - called >= 500
    assert {"chat", %{"text" => "Made a 10 mm cube."}} in events
    refute running?(sleeper)
  end

  test "a stop during the drain's grace kills the call then, and what it started meanwhile is gone before the checkpoint",
       %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")

    driver =
      start_driver(work,
        loopback: [call: sleeping_tool(tmp, drain: true)],
        drain_grace: to_timeout(minute: 1)
      )

    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "CALL-EXIT, then make a cube"})

    # Codex has exited and the drain waits on the call, which only now starts
    # its command.
    assert_receive {:sleeping, sleeper}, 10_000
    command(driver, 3, "stop", %{})
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    refute running?(sleeper)
  end

  @tag real_settle: true
  test "a background thumbnail still drawing is stopped before the checkpoint is packed",
       %{tmp_dir: tmp} do
    test = self()
    openscad = Path.join(tmp, "openscad")
    pid_fifo(Path.join(tmp, "openscad.pid"))

    File.write!(
      openscad,
      "#!/bin/sh\ntrap '' TERM\necho $$ > \"$(dirname \"$0\")/openscad.pid\"\nexec sleep 30\n"
    )

    File.chmod!(openscad, 0o755)
    previous = Application.fetch_env!(:clay, :openscad)
    Application.put_env(:clay, :openscad, openscad)
    on_exit(fn -> Application.put_env(:clay, :openscad, previous) end)

    # A history save after a render: the save draws its thumbnail in the
    # background, which here never finishes.
    save = fn _name, _args, _key, project ->
      File.write!(Path.join(project.dir, "main.scad"), "cube(5);\n")
      File.mkdir_p!(Clay.Project.path(project, "out"))
      File.write!(Clay.Assembly.manifest_path(project), ~s({"version": 1, "objects": []}))
      {:ok, _} = Clay.History.checkpoint(project, "Before the cube", "agent")
      drawing = await_pid(Path.join(tmp, "openscad.pid"))
      send(test, {:thumbnail, Task.Supervisor.children(Clay.ThumbSup), drawing})
      File.write!(Path.join(tmp, "started"), "")
      Clay.MCP.Server.tool_error("saved")
    end

    # The settle's render meets the same OpenSCAD, so it is cut short too.
    driver =
      start_driver(Path.join(tmp, "work"),
        loopback: [call: save],
        settle: 300,
        settle_timeout: 300
      )

    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "CALL-EXIT, then make a cube"})

    assert_receive {:thumbnail, [thumbnail], drawing}, 10_000
    ref = Process.monitor(thumbnail)
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    assert_receive {:DOWN, ^ref, :process, ^thumbnail, _}, 5_000
    refute running?(drawing)
  end

  @tag real_settle: true
  test "a thumbnail a call starts during the drain's grace, then returns, is gone before the checkpoint",
       %{tmp_dir: tmp} do
    test = self()
    openscad = Path.join(tmp, "openscad")
    pid_fifo(Path.join(tmp, "openscad.pid"))

    # Only the first OpenSCAD, the thumbnail's, hangs. The settle's fail at
    # once, so the settle's own wait can't stand in for the drain's.
    File.write!(openscad, """
    #!/bin/sh
    pidfile="$(dirname "$0")/openscad.pid"
    [ -e "$pidfile.seen" ] && exit 1
    touch "$pidfile.seen"
    trap '' TERM
    echo $$ > "$pidfile"
    exec sleep 30
    """)

    File.chmod!(openscad, 0o755)
    previous = Application.fetch_env!(:clay, :openscad)
    Application.put_env(:clay, :openscad, openscad)
    on_exit(fn -> Application.put_env(:clay, :openscad, previous) end)

    # Codex goes on at once; the save waits until the drain waits on it, so
    # its thumbnail is in neither the drain's first look nor a killed call's.
    save = fn _name, _args, _key, project ->
      File.write!(Path.join(tmp, "started"), "")
      await_drain()
      File.write!(Path.join(project.dir, "main.scad"), "cube(5);\n")
      File.mkdir_p!(Clay.Project.path(project, "out"))
      File.write!(Clay.Assembly.manifest_path(project), ~s({"version": 1, "objects": []}))
      {:ok, _} = Clay.History.checkpoint(project, "Before the cube", "agent")
      send(test, {:thumbnail, await_pid(Path.join(tmp, "openscad.pid"))})
      Clay.MCP.Server.tool_error("saved")
    end

    driver = start_driver(Path.join(tmp, "work"), loopback: [call: save], settle: 300)
    restore(driver, 1)
    command(driver, 2, "turn", %{"text" => "CALL-EXIT, then make a cube"})

    assert_receive {:thumbnail, drawing}, 10_000
    assert {"checkpoint", _} = events_until("checkpoint") |> List.last()
    refute running?(drawing)
  end

  # ---- a thread the gateway refuses ---------------------------------------

  # A fake Codex that keeps its thread in a rollout and sends all of it to
  # Clay.Test.FakeGateway with each request, as Codex 0.160 does.
  defp thread_codex(tmp) do
    script = Path.expand("../../support/fake_codex_thread.py", __DIR__)
    capture = Path.expand("../../fixtures/gateway/codex-worker-0.160.0.json", __DIR__)

    File.write!(Path.join(tmp, "codex"), """
    #!/bin/sh
    exec python3 -I "#{script}" "#{capture}" "$(dirname "$0")/threads.log" "$@"
    """)

    Path.join(tmp, "threads.log")
  end

  defp runs(log) do
    for line <- File.read!(log) |> String.split("\n", trim: true), do: Jason.decode!(line)
  end

  defp fake_gateway do
    File.write!(
      Application.fetch_env!(:clay, :gateway_shapes_file),
      Jason.encode!(FakeGateway.registry())
    )

    gateway =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: {FakeGateway, self()}, ip: {127, 0, 0, 1}, port: 0},
          id: :fake_gateway
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(gateway)
    url = "http://127.0.0.1:#{port}/v1"

    fn _url, _opts ->
      credentials = %{"capability" => "fixture-capability", "session_id" => Ecto.UUID.generate()}
      :ok = Clay.Runner.Worker.authenticate(credentials, url)
      {:ok, credentials}
    end
  end

  defp pictures(tmp, kind) do
    dir = Path.join(tmp, kind)
    File.mkdir_p!(dir)
    python = Path.join(Application.fetch_env!(:clay, :py_project), ".venv/bin/python")
    script = Path.expand("../../support/render_pictures.py", __DIR__)
    {_, 0} = System.cmd(python, ["-I", script, dir, "7", kind])
    for n <- 0..6, do: Path.join(dir, "#{n}.png")
  end

  defp check_assembly(pictures) do
    fn "check_assembly", _args, _key, _project ->
      ToolGroup.ok([
        %{type: "text", text: "Seven issues."} | Enum.map(pictures, &ToolGroup.image/1)
      ])
    end
  end

  # One turn to its end, its checkpoint answered without a promotion.
  defp run_turn(driver, seq, text, payload \\ %{}) do
    command(driver, seq, "turn", Map.put(payload, "text", text))
    events = events_until("checkpoint")
    command(driver, seq + 1, "checkpoint", %{"reason" => "storage_cap"})
    events ++ events_until("turn_completed")
  end

  # "ASSEMBLY n" turns, one check_assembly each, until the gateway's outcome
  # for one isn't `:ok`.
  defp until_refused(driver, n \\ 1) do
    events = run_turn(driver, 2 * n, "ASSEMBLY #{n}")
    assert_receive {:gateway, outcome, bytes, pictures}

    if outcome == :ok,
      do: until_refused(driver, n + 1),
      else: %{turn: n, refused: outcome, bytes: bytes, pictures: pictures, events: events}
  end

  defp rollouts(work),
    do: Path.wildcard(Path.join(project(work), ".clay/codex/sessions/*/*/*/rollout-*.jsonl"))

  # The full thread was resumed, so it compacted, and carried on with its old
  # thread ID.
  defp made_room(events, log, turn) do
    assert {"progress",
            %{"text" => "Summarizing the conversation to make room: it grew too large."}} in events

    assert {"chat", %{"text" => "Picked up after summarizing."}} in events
    refute Enum.any?(events, &match?({"chat", %{"text" => "Agent error" <> _}}, &1))
    refute Enum.any?(events, &match?({"progress", %{"text" => "Started a fresh" <> _}}, &1))

    [%{"args" => ["exec", "resume", old]} = full, %{"args" => ["exec", "resume", old]} = resumed] =
      Enum.take(runs(log), -2)

    assert full["prompt"] =~ ~r/^ASSEMBLY #{turn}\b/

    assert resumed["prompt"] =~
             ~r/^Clay summarized this conversation to fit Clay's model gateway\. Carry on from the user's last message\./

    old
  end

  @tag timeout: to_timeout(minute: 3)
  test "check_assembly pictures go out small, and a thread at the gateway's bound compacts and carries on",
       %{tmp_dir: tmp} do
    log = thread_codex(tmp)
    pictures = pictures(tmp, "render")
    work = Path.join(tmp, "work")

    driver =
      start_driver(work, bootstrap: fake_gateway(), loopback: [call: check_assembly(pictures)])

    restore(driver, 1)

    %{turn: turn, refused: :context_full, bytes: bytes, pictures: sent, events: events} =
      until_refused(driver)

    # As drawn, the same pictures would have passed the body cap by then.
    png = Enum.sum_by(pictures, &div(File.stat!(&1).size * 4 + 2, 3))
    assert bytes < Body.max_bytes() and turn * png > Body.max_bytes()
    assert length(sent) == 7 * turn
    assert Enum.all?(sent, &(&1 == {"image/jpeg", {768, 576}}))

    old = made_room(events, log, turn)

    # The gateway takes the compaction request, the whole history less the
    # tools, though the request before it was over the bound.
    assert_receive {:gateway, :compaction, _bytes, compacted}
    assert length(compacted) == 7 * turn
    assert_receive {:gateway, :ok, _bytes, []}
    assert File.read!(Path.join(project(work), ".clay/codex/clay-thread")) == old

    # The next turn resumes the same thread, without the old pictures.
    run_turn(driver, 2 * turn + 2, "ASSEMBLY again")
    assert %{"args" => ["exec", "resume", ^old]} = List.last(runs(log))
    assert_receive {:gateway, :ok, _bytes, again}
    assert length(again) == 7
  end

  @tag timeout: to_timeout(minute: 3)
  test "a thread past 6 MiB of pictures compacts before the body cap", %{tmp_dir: tmp} do
    log = thread_codex(tmp)
    pictures = pictures(tmp, "noise")
    work = Path.join(tmp, "work")

    driver =
      start_driver(work, bootstrap: fake_gateway(), loopback: [call: check_assembly(pictures)])

    restore(driver, 1)

    %{turn: turn, refused: :context_full, bytes: bytes, events: events} = until_refused(driver)
    assert bytes > Body.max_bytes() - 2 * 1_048_576 and bytes <= Body.max_bytes()
    made_room(events, log, turn)
    assert_receive {:gateway, :compaction, compacted, _pictures}
    assert compacted < bytes
    assert_receive {:gateway, :ok, _bytes, []}
  end

  @tag timeout: to_timeout(minute: 2)
  test "a round trip past the body cap gets a 413 Codex reads, and starts over from a recap",
       %{tmp_dir: tmp} do
    log = thread_codex(tmp)
    work = Path.join(tmp, "work")
    driver = start_driver(work, bootstrap: fake_gateway())
    restore(driver, 1)
    run_turn(driver, 2, "Make a box")
    assert_receive {:gateway, :ok, _bytes, []}

    events = run_turn(driver, 4, "HUGE output, please")
    assert_receive {:gateway, :body_too_large, bytes, []}
    assert bytes > Body.max_bytes()

    assert File.read!(Path.rootname(log) <> ".errors") =~
             ~r/\Aunexpected status 413 Payload Too Large: {"error":"body_too_large"}, url: \S+\n\z/

    assert {"progress",
            %{
              "text" =>
                "Started a fresh conversation from a summary: the last one grew too large."
            }} in events

    assert {"chat", %{"text" => "Picked up from the summary."}} in events

    assert [_, %{"args" => ["exec", "resume", _]}, %{"args" => ["exec", "--json" | _]} = fresh] =
             runs(log)

    assert fresh["prompt"] =~ "User: Make a box\nYou: Checked.\nUser: HUGE output, please\n"
    assert_receive {:gateway, :ok, _bytes, []}
    assert [_fresh] = rollouts(work)
  end

  @tag timeout: to_timeout(minute: 2)
  test "a resumed thread refused before it did anything starts over from the recap its checkpoint kept, questions included; fresh clears it",
       %{tmp_dir: tmp, store: store, objects: objects} do
    log = thread_codex(tmp)
    bootstrap = fake_gateway()
    first = Path.join(tmp, "first")
    driver = start_driver(first, bootstrap: bootstrap)
    restore(driver, 1)
    assert next_event() == {"command_ack", %{"command_seq" => 1}}

    Driver.chat(%{
      "kind" => "question",
      "text" => "Which lid?",
      "options" => ["Snap", %{"label" => "Hinged"}]
    })

    run_turn(driver, 2, "2")
    assert_receive {:gateway, :ok, _bytes, []}
    File.cp!(Path.join(first, "runner/checkpoint.tar.zst"), Path.join(objects, "checkpoint-1"))
    stop_driver()
    stop_supervised!(Clay.Runner.Worker)
    start_supervised!(Clay.Runner.Worker)

    second = Path.join(tmp, "second")
    driver = start_driver(second, bootstrap: bootstrap)
    restore(driver, 1, %{"version" => 1, "url" => store <> "/objects/checkpoint-1"})
    events = run_turn(driver, 2, "REFUSED, with nothing done")

    assert {"chat", %{"text" => "Picked up from the summary."}} in events
    refute Enum.any?(events, &match?({"chat", %{"text" => "Agent error" <> _}}, &1))

    [_first, %{"args" => ["exec", "resume", old]}, %{"args" => ["exec", "--json" | _]} = fresh] =
      runs(log)

    assert fresh["prompt"] =~
             "oldest first:\n\nYou: Which lid?\n\n1. Snap\n2. Hinged\nUser: 2\nYou: Checked.\n" <>
               "User: REFUSED, with nothing done\n\nCarry on"

    assert [rollout] = rollouts(second)
    refute rollout =~ old

    run_turn(driver, 4, "start over", %{"fresh" => true})
    project = %Clay.Project{slug: "box", dir: project(second)}
    assert Recap.read(project) == [{:user, "start over"}, {:agent, "Checked."}]
    assert [%{"args" => ["exec", "--json" | _]} | _] = Enum.reverse(runs(log))
    assert [_new] = rollouts(second)
  end

  @tag timeout: to_timeout(minute: 2)
  test "a turn starts over at most twice, then ends with a line saying so",
       %{tmp_dir: tmp} do
    log = thread_codex(tmp)
    work = Path.join(tmp, "work")
    driver = start_driver(work)
    restore(driver, 1)
    message = "GROW " <> String.duplicate("a part with many pictures ", 100)

    events = run_turn(driver, 2, message)

    assert Enum.count(events, &match?({"progress", %{"text" => "Started a fresh" <> _}}, &1)) ==
             2

    assert {"chat", %{"text" => @outgrown}} in events

    refute Enum.any?(events, &match?({"chat", %{"text" => "Agent error" <> _}}, &1))

    assert [first | restarts] = runs(log)
    assert %{"args" => ["exec", "--json" | _]} = first

    # Each fresh thread has the whole message, though the recap cuts it.
    for run <- restarts do
      assert %{"args" => ["exec", "--json" | _]} = run
      assert run["prompt"] =~ "User: #{message}\nYou ran: render\n"
    end

    # The two it started over from are forgotten; the next turn resumes the last.
    assert length(restarts) == 2
    assert [last] = rollouts(work)
    assert last =~ File.read!(Path.join(project(work), ".clay/codex/clay-thread"))
  end

  @tag timeout: to_timeout(minute: 2)
  test "a thread full again after compacting twice ends the turn with a line saying so",
       %{tmp_dir: tmp} do
    log = thread_codex(tmp)
    work = Path.join(tmp, "work")
    driver = start_driver(work, bootstrap: fake_gateway())
    restore(driver, 1)

    events = run_turn(driver, 2, "FULL of pictures")

    assert Enum.count(events, &match?({"progress", %{"text" => "Summarizing the" <> _}}, &1)) ==
             2

    assert {"chat", %{"text" => @outgrown}} in events
    refute Enum.any?(events, &match?({"chat", %{"text" => "Agent error" <> _}}, &1))

    # Each resume compacted the same thread first.
    [%{"args" => ["exec", "--json" | _]} | resumes] = runs(log)
    thread = File.read!(Path.join(project(work), ".clay/codex/clay-thread"))

    assert [%{"args" => ["exec", "resume", ^thread]}, %{"args" => ["exec", "resume", ^thread]}] =
             resumes

    assert_receive {:gateway, :compaction, _bytes, []}
    assert_receive {:gateway, :compaction, _bytes, []}
  end

  @tag timeout: to_timeout(minute: 2)
  test "a full thread whose rollouts reached 24 MiB starts over from the recap instead, and is forgotten",
       %{tmp_dir: tmp} do
    log = thread_codex(tmp)
    work = Path.join(tmp, "work")
    driver = start_driver(work, bootstrap: fake_gateway())
    restore(driver, 1)
    run_turn(driver, 2, "Make a box")
    assert_receive {:gateway, :ok, _bytes, []}

    # Codex's own events, which compaction keeps along with every item.
    [old] = rollouts(work)
    padding = Jason.encode!(%{type: "event_msg", payload: String.duplicate("x", 24 * 1_048_576)})
    File.write!(old, padding <> "\n", [:append])

    events = run_turn(driver, 4, "FULL of pictures")

    assert {"progress",
            %{
              "text" =>
                "Started a fresh conversation from a summary: the last one grew too large."
            }} in events

    assert {"chat", %{"text" => "Picked up from the summary."}} in events
    refute Enum.any?(events, &match?({"progress", %{"text" => "Summarizing" <> _}}, &1))
    refute Enum.any?(events, &match?({"chat", %{"text" => "Agent error" <> _}}, &1))

    assert [_, %{"args" => ["exec", "resume", _]}, %{"args" => ["exec", "--json" | _]} = fresh] =
             runs(log)

    assert fresh["prompt"] =~ "User: Make a box\nYou: Checked.\nUser: FULL of pictures\n"
    assert_receive {:gateway, :ok, _bytes, []}
    refute_received {:gateway, :compaction, _bytes, _pictures}
    assert [new] = rollouts(work)
    refute new == old
  end

  @tag timeout: to_timeout(minute: 2)
  test "a thread lost while it makes room is retried fresh with the user's message",
       %{tmp_dir: tmp} do
    log = thread_codex(tmp)
    work = Path.join(tmp, "work")
    driver = start_driver(work, bootstrap: fake_gateway())
    restore(driver, 1)
    run_turn(driver, 2, "Make a box")
    assert_receive {:gateway, :ok, _bytes, []}

    events = run_turn(driver, 4, "LOSE the lid")

    assert {"progress",
            %{"text" => "Summarizing the conversation to make room: it grew too large."}} in events

    assert {"chat", %{"text" => "Checked."}} in events
    refute Enum.any?(events, &match?({"chat", %{"text" => "Agent error" <> _}}, &1))

    assert [
             _,
             %{"args" => ["exec", "resume", old]} = lost,
             %{"args" => ["exec", "resume", old]},
             %{"args" => ["exec", "--json" | _]} = fresh
           ] = runs(log)

    assert lost["prompt"] =~ ~r/^LOSE the lid\b/
    assert fresh["prompt"] =~ ~r/^LOSE the lid\b/
  end

  test "a fresh thread refused before it did anything isn't started over",
       %{tmp_dir: tmp} do
    log = thread_codex(tmp)
    driver = start_driver(Path.join(tmp, "work"))
    restore(driver, 1)

    events = run_turn(driver, 2, "REFUSED, with nothing done")

    assert for({"chat", %{"text" => "Agent error" <> _} = chat} <- events, do: chat["text"]) == [
             ~s(Agent error: {"error":"context_limit"})
           ]

    refute Enum.any?(events, &match?({"progress", %{"text" => "Started a fresh" <> _}}, &1))
    assert [%{"args" => ["exec", "--json" | _]}] = runs(log)
  end

  test "bootstrap refuses an invalid session id without authenticating" do
    assert {:error, :invalid_credentials} =
             Clay.Runner.Worker.authenticate(
               %{"capability" => "fixture", "session_id" => "not-a-uuid"},
               "https://gateway.test"
             )

    assert_raise ArgumentError, "Worker bootstrap credentials are required", fn ->
      Clay.Runner.Worker.credentials!()
    end
  end
end
