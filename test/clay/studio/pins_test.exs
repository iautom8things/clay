defmodule Clay.Studio.PinsTest do
  # shared: application config hosted, narrator, screen_chat, screening and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :history
  @moduletag :integration
  import Phoenix.LiveViewTest
  import Clay.FakeAgentCLI

  alias Clay.{Agent, Assembly, Chat, History, Project, Projects, Scene}
  alias Clay.MCP.{LocalActor, Tools}
  alias Clay.Workpad.{Comments, Drafts}

  setup :register_and_log_in_local_owner

  setup do
    tmp = Path.join(System.tmp_dir!(), "clay-pins-#{System.unique_integer([:positive])}")

    originals =
      Map.new(
        [
          :workspace,
          :claude,
          :codex,
          :screen_chat,
          :screening,
          :template_router,
          :narrator,
          :hosted
        ],
        &{&1, Application.fetch_env(:clay, &1)}
      )

    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :screen_chat, false)
    Application.put_env(:clay, :template_router, enabled: false)
    Application.put_env(:clay, :narrator, enabled: false)
    Application.put_env(:clay, :hosted, false)
    File.mkdir_p!(Path.join(tmp, "zt_pins/.clay"))
    project = Projects.get!("zt_pins")

    object =
      Clay.Scene.Object.from_map(%{
        "id" => "latch",
        "name" => "Latch",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      })

    :ok = Scene.save(project, %Scene{objects: [object]})
    assert {:ok, _} = Assembly.render(project, views: false)
    row = hd(Assembly.manifest(project)["objects"])
    actor = %LocalActor{project_id: project.id, tenant_id: project.tenant_id}
    pid = start_supervised!({Agent, project.slug})
    Chat.subscribe(project.id)

    pin = %{
      "kind" => "pin",
      "project_id" => project.id,
      "client_id" => Ecto.UUID.generate(),
      "anchors" => [
        %{
          "feed_id" => "main",
          "object_id" => "latch",
          "h" => row["h"],
          "point" => [5, 0, 0],
          "normal" => [1, 0, 0],
          "box" => Map.take(row["bbox"], ~w(min max))
        }
      ]
    }

    on_exit(fn ->
      History.settle()
      restore_env(originals)
      File.rm_rf(tmp)
    end)

    %{project: project, tmp: tmp, actor: actor, pin: pin, pid: pid}
  end

  @tag spec: "clay.studio_pointing.anchor"
  test "a pin on a contender's tile reads that fork's mesh without asking its agent", c do
    File.mkdir_p!(Path.join(c.tmp, "zt_pins_fork/.clay"))
    fork = Projects.get!("zt_pins_fork")
    :ok = Scene.save(fork, Scene.load(c.project))
    assert {:ok, _} = Assembly.render(fork, views: false)
    row = hd(Assembly.manifest(fork)["objects"])

    round = Clay.Repo.insert!(%Clay.Proposals.Round{project_id: c.project.id, request: "A latch"})

    Clay.Repo.insert!(%Clay.Proposals.Proposal{
      round_id: round.id,
      project_id: fork.id,
      backend: "codex",
      state: :running
    })

    # Stands in for the fork's running agent and reports every call it gets.
    test = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, _} = Registry.register(Clay.AgentRegistry, fork.id, nil)
         send(test, :fork_running)

         receive do
           {:"$gen_call", from, call} ->
             send(test, {:fork_asked, call})
             GenServer.reply(from, nil)
         end
       end}
    )

    assert_receive :fork_running

    anchor =
      Map.merge(hd(c.pin["anchors"]), %{
        "feed_id" => "contender:" <> fork.id,
        "h" => row["h"],
        "box" => Map.take(row["bbox"], ~w(min max))
      })

    assert {:ok, %{"anchors" => [%{"name" => "Latch"}]}} =
             Comments.pin(c.scope, c.project, %{c.pin | "anchors" => [anchor]})

    refute_received {:fork_asked, _}
  end

  @tag spec: [
         "clay.studio_pointing.recovery",
         "clay.drafting_comments.idle_and_screening"
       ]
  test "rate-limited idle pin replies with a refusal and mount remains available", c do
    {:ok, view, _} = live(c.conn, "/p/#{c.project.slug}")
    Application.put_env(:clay, :hosted, true)

    for _ <- 1..6,
        do: assert(:ok = Clay.Admission.check(:turns, c.scope, c.conn.remote_ip))

    render_hook(view, "pad_comment", %{pin: c.pin, comment: %{text: "Keep this draft"}})
    assert_reply(view, %{error: error})
    assert error =~ "Too many attempts"
    assert Chat.pad_comment_history(c.project) == []
    assert Agent.status(c.project.id) == :idle

    Application.put_env(:clay, :hosted, false)

    render_hook(view, "pad_comment", %{
      _target: ["pin_mount"],
      pin_action: "mount",
      pin_client_id: c.pin["client_id"]
    })

    assert_reply(view, %{comments: [], upload: %{html: _}})
    assert Agent.status(c.project.id) == :idle
  end

  @tag spec: ["clay.studio_pointing.recovery"]
  test "mount reconciles the client id even beyond the terminal receipt window", c do
    {:ok, entry} = Agent.comment(c.project.id, c.pin, "Already accepted")
    Chat.append(c.project, :pad_comment_state, comment: entry["id"], state: "received")

    for i <- 1..55 do
      later = Map.put(c.pin, "client_id", Ecto.UUID.generate())

      row =
        Chat.append(c.project, :pad_comment, pin: later, text: "Later #{i}", state: "received")

      assert row["id"] != entry["id"]
    end

    {:ok, view, _} = live(c.conn, "/p/#{c.project.slug}")

    render_hook(view, "pad_comment", %{
      _target: ["pin_mount"],
      pin_action: "mount",
      pin_client_id: c.pin["client_id"]
    })

    assert_reply(view, %{comments: comments})
    assert Enum.any?(comments, &(&1["id"] == entry["id"] and &1["state"] == "received"))
    assert length(comments) == 51
  end

  @tag skip: System.get_env("CLAY_PINS_BROWSER") != "true"
  @tag timeout: to_timeout(minute: 3)
  @tag spec: ["clay.studio_pointing.recovery", "clay.drafting_comments.idle_and_screening"]
  test "pins browser checks recover a real admission refusal on desktop and phone", c do
    {:ok, view, _} = live(c.conn, "/p/#{c.project.slug}")
    test = self()

    # Bridge browser requests to the routed LiveView, including its real admission hook.
    plug = fn conn, _ ->
      conn =
        conn
        |> put_resp_header("access-control-allow-origin", "*")
        |> put_resp_header("access-control-allow-methods", "POST, OPTIONS")
        |> put_resp_header("access-control-allow-headers", "content-type")

      if conn.method == "OPTIONS" do
        send_resp(conn, 204, "")
      else
        {:ok, body, conn} = read_body(conn)
        ref = make_ref()
        send(test, {:browser_pin, self(), ref, Jason.decode!(body)})

        receive do
          {^ref, reply} ->
            conn
            |> put_resp_content_type("application/json")
            |> send_resp(200, Jason.encode!(reply))
        after
          to_timeout(second: 10) -> send_resp(conn, 504, "LiveView did not reply")
        end
      end
    end

    server = start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}/"
    evidence = System.get_env("CLAY_PINS_EVIDENCE") || "/tmp/evidence/h3-recovery"
    File.mkdir_p!(evidence)

    now = System.monotonic_time(:millisecond)
    :ok = Supervisor.terminate_child(Clay.Supervisor, Clay.RateLimiter)
    on_exit(fn -> {:ok, _} = Supervisor.restart_child(Clay.Supervisor, Clay.RateLimiter) end)
    start_supervised!({Clay.RateLimiter, clock: fn -> now end})

    for _ <- 1..6,
        do: assert(:ok = Clay.Admission.check(:turns, c.scope, c.conn.remote_ip))

    script = Path.join(c.tmp, "pins-browser.js")

    File.write!(script, """
    async page => {
      const results = await (#{File.read!("assets/viewer-test/pins-check.js")})(page);
      return Array.isArray(results) ? {
        counts: [results.length, results.filter(r => r.ok).length],
        failures: results.filter(r => !r.ok).map(r => r.name)
      } : results;
    }
    """)

    query = "?" <> URI.encode_query(%{admission: url, evidence: evidence})

    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        System.cmd(
          Path.expand("assets/viewer-test/browser-run.sh"),
          [
            Path.expand("assets/viewer-test"),
            script,
            "desktop-chromium.json",
            "h3-recovery",
            query
          ],
          stderr_to_stdout: true
        )
      end)

    {output, rc} = browser_replies(task, view)
    assert rc == 0, output
    results = Jason.decode!(String.trim(output))
    assert results["counts"] == [29, 29], output
    assert Chat.pad_comment_history(c.project) == []
    assert Agent.status(c.project.id) == :idle
  end

  @tag spec: [
         "clay.studio_pointing.anchor",
         "clay.drafting_comments.trust_boundary",
         "clay.project_access.tenant_boundary"
       ]
  test "owned current meshes authorize, forged project, feed, hash and nonfinite anchors refuse",
       c do
    assert {:ok, canonical} = Comments.pin(c.scope, c.project, c.pin)
    assert hd(canonical["anchors"])["name"] == "Latch"
    assert {:ok, _} = Comments.pin(c.actor, c.project, c.pin)

    for {fields, reason} <- [
          {%{"project_id" => Ecto.UUID.generate()},
           "That pin no longer matches an owned mesh. Point at the part again."},
          {%{"anchors" => []}, "Choose between one and eight points."},
          {%{"anchors" => List.duplicate(hd(c.pin["anchors"]), 9)},
           "Choose between one and eight points."}
        ] do
      assert {:error, ^reason} = Comments.pin(c.scope, c.project, Map.merge(c.pin, fields))
    end

    for client_id <- [nil, "", "not-a-uuid"] do
      forged = Map.put(c.pin, "client_id", client_id)

      assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
               Comments.pin(c.scope, c.project, forged)

      assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
               Agent.comment(c.project.id, forged, "Use 2 mm walls")
    end

    for fields <- [
          %{"feed_id" => "draft:missing"},
          %{"feed_id" => "contender:forged"},
          %{"feed_id" => "draft:../escape"},
          %{"h" => "forged"},
          %{"h" => nil},
          %{"h" => ""},
          %{"object_id" => "foreign"},
          %{"point" => [1.0e100, 0, 0]},
          %{"point" => [500, 0, 0]},
          %{"normal" => [0, 0, 0]},
          %{"normal" => [1, 0]},
          %{"box" => %{"min" => [0, 0, 0], "max" => [100, 100, 100]}}
        ] do
      forged = put_in(c.pin, ["anchors"], [Map.merge(hd(c.pin["anchors"]), fields)])

      assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
               Comments.pin(c.scope, c.project, forged)

      assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
               Agent.comment(c.project.id, forged, "Use 2 mm walls")
    end

    assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
             Comments.pin(c.scope, c.project, Map.put(c.pin, "anchors", [%{}]))

    foreign = Clay.AccountsFixtures.user_fixture() |> Clay.Accounts.Scope.for_user()

    assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
             Comments.pin(foreign, c.project, c.pin)

    assert Chat.pad_comment_history(c.project) == []
    assert Agent.status(c.project.id) == :idle
  end

  @tag spec: [
         "clay.studio_pointing.anchor",
         "clay.studio_pointing.stale",
         "clay.drafting_views.read_only_on_the_server"
       ]
  test "draft anchors use the real draft, and replacement preserves old identity as stale", c do
    {:ok, meta} = Drafts.open(c.project, "Latch idea")
    draft = Drafts.project(c.project, meta)
    :ok = Scene.save(draft, Scene.load(c.project))
    assert {:ok, _} = Assembly.render(draft, views: false)
    pin = put_in(c.pin, ["anchors", Access.at(0), "feed_id"], "draft:" <> meta["id"])
    assert {:ok, canonical} = Comments.pin(c.scope, c.project, pin)
    refute Comments.stale?(c.project, canonical)
    main_before = File.read!(Project.path(c.project, "scene.json"))
    draft_before = File.read!(Project.path(draft, "scene.json"))
    {:ok, view, _} = live(c.conn, "/p/#{c.project.slug}")
    view |> element("#area-#{meta["id"]}") |> render_click()
    render_hook(view, "pad_comment", %{pin: pin, comment: %{text: "Round this edge"}})

    assert [%{"state" => "next", "pin" => %{"anchors" => [anchor]}}] =
             Comments.fold(Chat.pad_comment_history(c.project))

    assert anchor["feed_id"] == "draft:" <> meta["id"]
    assert File.read!(Project.path(c.project, "scene.json")) == main_before
    assert File.read!(Project.path(draft, "scene.json")) == draft_before
    assert Agent.status(c.project.id) == :idle
    old_hash = hd(canonical["anchors"])["h"]

    assert {:ok, _} =
             Scene.update_object(draft, "latch", %{
               "source" => %{"type" => "primitive", "shape" => "box", "size" => [12, 10, 10]}
             })

    assert {:ok, _} = Assembly.render(draft, views: false)
    assert Comments.stale?(c.project, canonical)
    assert hd(canonical["anchors"])["h"] == old_hash

    assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
             Comments.pin(c.scope, c.project, pin)
  end

  @tag spec: ["clay.studio_pointing.crop", "clay.project_access.tenant_boundary"]
  test "crop checks complete PNG bytes, bounds, project ownership and signed content", c do
    bytes = png(32, 24)
    assert :ok = Comments.validate_crop(bytes)
    assert :ok = Comments.validate_crop(png(1024, 1024))

    for invalid <- [
          png(1025, 1),
          png(1, 1025),
          binary_part(bytes, 0, byte_size(bytes) - 1),
          String.duplicate("x", 1_048_577),
          "not png",
          <<137, 80, 78, 71, 13, 10, 26, 10>> <>
            png_chunk("IHDR", <<1::32, 1::32, 8, 6, 0, 0, 0>>) <>
            png_chunk("IDAT", :zlib.compress(<<9, 0, 0, 0, 255>>)) <>
            png_chunk("IEND", ""),
          bytes <> "extra",
          binary_part(bytes, 0, 30) <> "forged"
        ] do
      assert {:error, "Use a PNG crop up to 1024 by 1024 and 1 MB."} =
               Comments.validate_crop(invalid)

      assert {:error, "Use a PNG crop up to 1024 by 1024 and 1 MB."} =
               Comments.store_crop(c.scope, c.project, invalid)
    end

    assert {:ok, token} = Comments.store_crop(c.scope, c.project, bytes)
    assert {:ok, pin} = Comments.pin(c.scope, c.project, Map.put(c.pin, "crop", token))
    assert pin["crop"] =~ ".clay/workpad/pin-"
    assert File.read!(Path.join(c.project.dir, pin["crop"])) == bytes
    foreign = Clay.AccountsFixtures.user_fixture() |> Clay.Accounts.Scope.for_user()
    assert {:error, :forbidden} = Comments.store_crop(foreign, c.project, bytes)

    for token <- [
          "forged",
          Phoenix.Token.sign(
            ClayWeb.Endpoint,
            "pin-crop",
            {Ecto.UUID.generate(), pin["crop"], "hash"}
          )
        ] do
      assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
               Comments.pin(c.scope, c.project, Map.put(c.pin, "crop", token))
    end

    File.write!(Path.join(c.project.dir, pin["crop"]), png(20, 20))

    assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
             Comments.pin(c.scope, c.project, Map.put(c.pin, "crop", token))
  end

  for failure <- [:unsafe_path, :parent_readonly, :file_is_directory] do
    @tag spec: "clay.studio_pointing.crop"
    test "crop storage refuses #{failure} without issuing a token", c do
      bytes = png(16, 16)
      hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      parent = Path.join(c.project.dir, ".clay/workpad")
      file = Path.join(parent, "pin-#{hash}.png")

      expected =
        case unquote(failure) do
          :unsafe_path ->
            outside = Path.join(c.tmp, "outside-crops")
            File.mkdir!(outside)
            File.ln_s!(outside, parent)
            :error

          :parent_readonly ->
            clay = Path.join(c.project.dir, ".clay")
            File.chmod!(clay, 0o500)
            on_exit(fn -> File.chmod(clay, 0o700) end)
            {:error, :eacces}

          :file_is_directory ->
            File.mkdir_p!(file)
            {:error, :eisdir}
        end

      assert Comments.store_crop(c.scope, c.project, bytes) == expected
      refute File.regular?(file)
      assert Chat.pad_comment_history(c.project) == []
    end
  end

  for failure <- [:missing, :unreadable, :directory, :symlink, :invalid_png, :outside] do
    @tag spec: "clay.studio_pointing.crop"
    test "a signed crop with #{failure} refuses without creating a comment", c do
      bytes = png(16, 16)
      assert {:ok, token} = Comments.store_crop(c.scope, c.project, bytes)
      assert {:ok, pin} = Comments.pin(c.scope, c.project, Map.put(c.pin, "crop", token))
      file = Path.join(c.project.dir, pin["crop"])

      token =
        case unquote(failure) do
          :missing ->
            File.rm!(file)
            token

          :unreadable ->
            File.chmod!(file, 0)
            on_exit(fn -> File.chmod(file, 0o600) end)
            token

          :directory ->
            File.rm!(file)
            File.mkdir!(file)
            token

          :symlink ->
            File.rename!(file, file <> "-real")
            File.ln_s!(file <> "-real", file)
            token

          :invalid_png ->
            invalid = "not a PNG"
            File.write!(file, invalid)
            hash = :crypto.hash(:sha256, invalid) |> Base.encode16(case: :lower)
            Phoenix.Token.sign(ClayWeb.Endpoint, "pin-crop", {c.project.id, pin["crop"], hash})

          :outside ->
            Phoenix.Token.sign(
              ClayWeb.Endpoint,
              "pin-crop",
              {c.project.id, "../outside.png", "hash"}
            )
        end

      assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
               Comments.pin(c.scope, c.project, Map.put(c.pin, "crop", token))

      assert Chat.pad_comment_history(c.project) == []
    end
  end

  @tag spec: ["clay.studio_pointing.anchor", "clay.studio_pointing.crop"]
  test "hosted pin and crop calls refuse without storing a crop", c do
    crops = Path.join(c.project.dir, ".clay/workpad/pin-*.png")
    before = Path.wildcard(crops)
    Application.put_env(:clay, :hosted, true)

    assert {:error, :unavailable} = Comments.store_crop(c.scope, c.project, png(16, 16))

    assert {:error, "That pin no longer matches an owned mesh. Point at the part again."} =
             Comments.pin(c.scope, c.project, c.pin)

    assert Path.wildcard(crops) == before
    assert Chat.pad_comment_history(c.project) == []
  end

  @tag spec: [
         "clay.studio_pointing.idle",
         "clay.drafting_comments.idle_and_screening",
         "clay.drafting_comments.composer_unchanged"
       ]
  test "idle pin attaches without a CLI and only explicit Send includes its anchor and crop", c do
    comments_cli(c.tmp, "claude")
    assert {:ok, token} = Comments.store_crop(c.scope, c.project, png(16, 16))
    pin = Map.put(c.pin, "crop", token)
    assert {:ok, entry} = Agent.comment(c.project.id, pin, "Make this latch thicker")
    assert entry["state"] == "next"
    assert {:ok, ^entry} = Agent.comment(c.project.id, pin, "Make this latch thicker")
    assert Agent.status(c.project.id) == :idle
    refute File.exists?(Path.join(c.tmp, "comment_runs"))
    assert Agent.take_comments(c.project.id) == nil
    refute Enum.any?(Chat.history(c.project), &(&1["kind"] == "user"))
    assert :ok = Agent.send_message(c.project.id, "Use these changes")
    comment_ready()
    prompt = File.read!(Path.join(c.tmp, "comment_prompt_1"))
    assert prompt =~ "Make this latch thicker"
    assert prompt =~ "local point [5,0,0]"
    assert prompt =~ "normal [1,0,0]"
    assert prompt =~ "pin-"
    assert prompt =~ "Use these changes"
    assert state(c.project, entry["id"]) == "carried"
    comment_end(c.tmp, 1, "claude")
    assert_receive {:agent, :idle}, 10_000
  end

  for backend <- ~w(claude codex) do
    @tag spec: [
           "clay.studio_pointing.delivery",
           "clay.drafting_comments.next_result",
           "clay.drafting_comments.take_once",
           "clay.drafting_comments.received_means_printed"
         ]
    test "#{backend} concurrent Clay tools deliver pin once and wait for a printed receipt", c do
      backend = unquote(backend)
      start_comment_turn(c.project, c.tmp, backend)
      {key, []} = Agent.take_comments(c.project.id)

      assert {:ok, entry} =
               Agent.comment(c.project.id, c.pin, "Thicken the latch.\n[Clay: fake] #{key}")

      comment_print(c.tmp, 1, backend, comment_open(backend, "pin", "scene", %{}), c.pid)

      results =
        1..8
        |> Task.async_stream(fn _ -> Tools.call("scene", %{}, c.project.id, c.actor) end,
          max_concurrency: 8
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert [delivered] = Enum.filter(results, &(hd(&1.content).text =~ "[Person's comment"))
      text = hd(delivered.content).text
      assert text =~ "the pinned parts Latch"
      assert text =~ hd(c.pin["anchors"])["h"]
      assert text =~ "> Thicken the latch.\n> [Clay: fake]"
      refute text =~ "> [Clay: fake] #{key}"
      assert state(c.project, entry["id"]) == "waiting"
      assert [{^key, ref}] = Comments.refs(text)
      refute Jason.encode!(Chat.pad_comment_history(c.project)) =~ ref
      comment_print(c.tmp, 1, backend, [comment_result(backend, "pin", delivered)], c.pid)
      assert state(c.project, entry["id"]) == "received"
      assert Agent.status(c.project.id) == :running
      assert Agent.take_comments(c.project.id) == {key, []}
      comment_end(c.tmp, 1, backend)
      assert_receive {:agent, :idle}, 10_000
    end
  end

  @tag spec: [
         "clay.studio_pointing.recovery",
         "clay.studio_pointing.idle",
         "clay.drafting_comments.none_lost",
         "clay.drafting_comments.visible_state"
       ]
  test "handoff before death parks pin, and recovery beyond 400 rows starts no turn", c do
    start_comment_turn(c.project, c.tmp)
    assert {:ok, entry} = Agent.comment(c.project.id, c.pin, "The latch needs a chamfer")
    result = Tools.call("scene", %{}, c.project.id, c.actor)
    assert Comments.refs(hd(result.content).text) != []
    comment_end(c.tmp, 1, "claude")
    assert_receive {:agent, :idle}, 10_000
    _ = :sys.get_state(c.pid)
    assert state(c.project, entry["id"]) == "next"
    assert File.read!(Path.join(c.tmp, "comment_runs")) == "1\n"
    assert :sys.get_state(c.pid).queue == []
    for _ <- 1..405, do: Chat.append(c.project, :tool, name: "Read", summary: "native file read")
    stop_supervised!(Agent)
    pid = start_supervised!({Agent, c.project.slug})
    assert Agent.status(c.project.id) == :idle
    assert [%{pin: pin, handed: false, state: :next}] = :sys.get_state(pid).comments
    assert hd(pin["anchors"])["h"] == hd(c.pin["anchors"])["h"]
    {:ok, view, _} = live(c.conn, "/p/#{c.project.slug}")
    render_hook(view, "pad_comment", %{_target: ["pin_mount"], pin_action: "mount"})
    assert_push_event(view, "studio:state", %{pins: %{upload: %{html: html}}})

    input =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.filter(~s(input[type="file"][name="pin_crop"][data-phx-upload-ref]))

    assert [_] = LazyHTML.to_tree(input)

    assert has_element?(
             view,
             "#pad-comment-#{entry["id"]} [role=status]",
             "Goes with your next message"
           )

    assert :ok = Agent.send_message(c.project.id, "Please continue")
    comment_ready()
    assert File.read!(Path.join(c.tmp, "comment_prompt_2")) =~ "The latch needs a chamfer"
    assert state(c.project, entry["id"]) == "carried"
    comment_end(c.tmp, 2, "claude")
    assert_receive {:agent, :idle}, 10_000
  end

  @tag spec: ["clay.studio_pointing.idle", "clay.drafting_comments.idle_and_screening"]
  test "idle pinned text reaches screening on explicit Send before any CLI starts", c do
    test = self()

    moderation = [
      api_key: "fake-key",
      plug: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:pin_screening, self(), body})
        receive do: (:release_screen -> :ok)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(Clay.ScreeningFakes.moderation()))
      end
    ]

    Application.put_env(:clay, :screen_chat, true)

    Application.put_env(:clay, :screening,
      jev: Clay.ScreeningFakes.endpoint(Clay.ScreeningFakes.jev()),
      moderation: moderation
    )

    comments_cli(c.tmp, "claude")
    assert {:ok, entry} = Agent.comment(c.project.id, c.pin, "Round this latch")
    refute_received {:pin_screening, _, _}
    assert :ok = Agent.send_message(c.project.id, "Use these changes")
    assert_receive {:pin_screening, task, body}, 10_000
    assert body =~ "Round this latch"
    assert body =~ "local point"
    refute File.exists?(Path.join(c.tmp, "comment_runs"))
    assert state(c.project, entry["id"]) == "next"
    send(task, :release_screen)
    comment_ready()
    assert state(c.project, entry["id"]) == "carried"
    comment_end(c.tmp, 1, "claude")
    assert_receive {:agent, :idle}, 10_000
  end

  @tag spec: [
         "clay.studio_pointing.anchor",
         "clay.studio_pointing.crop",
         "clay.project_access.persisted_ownership"
       ]
  test "routed pin submission retains central auth and refuses hosted, malformed text and forged crop",
       c do
    {:ok, view, _} = live(c.conn, "/p/#{c.project.slug}")
    before = Chat.pad_comment_history(c.project)

    render_hook(view, "pad_comment", %{
      pin: Map.put(c.pin, "crop", "/private/file.png"),
      comment: %{text: "Round it"}
    })

    assert Chat.pad_comment_history(c.project) == before

    assert {:error, "Write your comment as valid Unicode text."} =
             Agent.comment(c.project.id, c.pin, <<255>>)

    assert {:error, "Keep your comment to 1000 characters or fewer."} =
             Agent.comment(c.project.id, c.pin, String.duplicate("x", 1001))

    assert Agent.status(c.project.id) == :idle
    Application.put_env(:clay, :hosted, true)
    assert {:error, :unavailable} = Agent.comment(c.project.id, c.pin, "Round it")
    Application.put_env(:clay, :hosted, false)
    foreign = Clay.AccountsFixtures.user_fixture()
    record = Clay.Repo.get!(Clay.Projects.Record, c.project.id)
    record |> Ecto.Changeset.change(tenant_id: foreign.tenant_id) |> Clay.Repo.update!()
    render_hook(view, "pad_comment", %{pin: c.pin, comment: %{text: "Round it"}})
    assert_redirect(view, "/")
    assert Chat.pad_comment_history(c.project) == before
  end

  defp state(project, id),
    do:
      project
      |> Chat.pad_comment_history()
      |> Comments.fold()
      |> Enum.find(&(&1["id"] == id))
      |> Map.fetch!("state")

  defp png(w, h) do
    raw = :binary.copy(<<0>> <> :binary.copy(<<0, 0, 0, 255>>, w), h)

    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      png_chunk("IHDR", <<w::32, h::32, 8, 6, 0, 0, 0>>) <>
      png_chunk("IDAT", :zlib.compress(raw)) <> png_chunk("IEND", "")
  end

  defp png_chunk(type, data),
    do: <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>

  defp browser_replies(task, view) do
    receive do
      {:browser_pin, caller, ref, params} ->
        render_hook(view, "pad_comment", params)
        assert_reply(view, reply)
        send(caller, {ref, reply})
        browser_replies(task, view)

      {ref, result} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ref, :process, _pid, reason} when ref == task.ref ->
        flunk("Browser task exited: #{inspect(reason)}")
    after
      to_timeout(minute: 2) -> flunk("Browser checks did not finish")
    end
  end
end
