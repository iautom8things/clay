defmodule ClayWeb.ReelControllerTest do
  # shared: application config hosted, local_owner, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :history
  alias Clay.{Assembly, Projects}
  alias Clay.Studio.{Cues, Reel, ReelRetention}

  @moduletag :tmp_dir
  setup :register_and_log_in_user

  setup %{tmp_dir: tmp, scope: scope} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)
    {:ok, project} = Projects.create(scope, "Reel routes")
    path = Assembly.stl_path(project, "lid")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "original bytes")
    %{"h" => h} = Assembly.Stl.publish(path, %{})
    source = Assembly.Stl.asset(path, h)
    server = start_supervised!({Cues, name: nil})

    attrs = %{
      turn_id: "owner-turn",
      feed_id: "main",
      generation: 1,
      kind: :part_completed,
      targets: ["lid"],
      result: %{
        "id" => "lid",
        "h" => h,
        "url" => Clay.Project.url(project, source),
        "matrix" => [1]
      }
    }

    assert {:ok, _} = Cues.publish(scope, project.id, attrs, server)

    assert {:ok, _} =
             Cues.publish(
               scope,
               project.id,
               %{attrs | kind: :turn_completed, result: %{}},
               server
             )

    # Recording is queued behind admission; tests read the archive directly.
    :ok = Clay.Studio.ReelWriter.sync()
    %{project: project, source: source, server: server, attrs: attrs}
  end

  @tag spec: ["clay.studio_reel.record", "clay.project_access.tenant_boundary"]
  test "lazy authenticated data and existing byte routes retain the owner's original inode",
       ctx do
    base = "/reels/#{ctx.project.id}"
    index = get(ctx.conn, base)

    assert %{"turns" => [%{"turn_id" => "owner-turn", "closed" => true}]} =
             json_response(index, 200)

    assert get_resp_header(index, "cache-control") == ["private, no-store"]

    assert json_response(get(ctx.conn, base), 200) == json_response(index, 200)

    assert %{"cues" => [%{"seq" => 1}, %{"seq" => 2}]} =
             json_response(get(ctx.conn, base <> "/owner-turn"), 200)

    assert %{"cues" => [%{"seq" => 2}]} =
             json_response(get(ctx.conn, base <> "/owner-turn?after=1"), 200)

    assert %{"objects" => [%{"url" => url}]} =
             json_response(get(ctx.conn, base <> "/owner-turn/1"), 200)

    File.rename!(ctx.source, ctx.source <> ".renamed")
    File.write!(ctx.source, "replacement bytes")
    assert response(get(ctx.conn, url), 200) == "original bytes"

    other = Clay.AccountsFixtures.user_fixture()
    foreign = log_in_user(build_conn(), other)

    for endpoint <- [base, base <> "/owner-turn", base <> "/owner-turn/1", url] do
      assert response(get(foreign, endpoint), 404) != "original bytes"
    end

    # A cached project on the incoming conn cannot bypass routed authorization.
    stale = assign(foreign, :authorized_project, ctx.project)
    assert response(get(stale, base), 404) == "not found"

    routes = Enum.filter(ClayWeb.Router.__routes__(), &(&1.plug == ClayWeb.ReelController))
    assert Enum.map(routes, & &1.plug_opts) == [:index, :turn, :frame]

    for route <- routes do
      path =
        route.path
        |> String.replace(":slug", ctx.project.id)
        |> String.replace(":turn", "owner-turn")
        |> String.replace(":seq", "1")

      assert Phoenix.Router.route_info(ClayWeb.Router, "GET", path, "localhost").pipe_through == [
               :project_files
             ]
    end
  end

  @tag spec: "clay.studio_reel.record"
  test "unavailable, malformed and traversal requests disclose no source bytes", ctx do
    base = "/reels/#{ctx.project.id}"

    for suffix <- [
          "/missing",
          "/missing/1",
          "/owner-turn/nope",
          "/owner-turn/0",
          "/owner-turn?after=-1",
          "/%2e%2e/1"
        ] do
      assert %{"available" => false} = json_response(get(ctx.conn, base <> suffix), 404)
    end

    assert %{"objects" => [%{"url" => url}]} =
             json_response(get(ctx.conn, base <> "/owner-turn/1"), 200)

    assert response(get(ctx.conn, "/files/#{ctx.project.id}/%2e%2e/secret.stl"), 404) ==
             "not found"

    assert response(
             get(ctx.conn, "/files/#{ctx.project.id}/.clay/reel/%2e%2e/%2e%2e/%2e%2e/secret.stl"),
             404
           ) == "not found"

    # The generated frame path cannot be redirected through a symlink.
    file =
      Path.join(
        ctx.project.dir,
        URI.decode(String.replace_prefix(URI.parse(url).path, "/files/#{ctx.project.id}/", ""))
      )

    File.rm!(file)
    File.ln_s!(ctx.source, file)
    assert %{"available" => false} = json_response(get(ctx.conn, base <> "/owner-turn/1"), 404)
    assert response(get(ctx.conn, url), 404) == "not found"

    # Recording rejects both traversal and foreign project URLs.
    for bad_url <- ["/files/#{ctx.project.id}/../secret.stl", "/files/foreign/.clay/out/lid.stl"] do
      attrs = %{
        ctx.attrs
        | turn_id: "bad-#{System.unique_integer([:positive])}",
          result: %{"id" => "lid", "url" => bad_url}
      }

      assert {:ok, _} = Cues.publish(ctx.scope, ctx.project.id, attrs, ctx.server)
      assert {:error, :unavailable} = Reel.frame(ctx.project, attrs.turn_id, 1)
    end
  end

  @tag spec: ["clay.studio_reel.record", "clay.project_access.browser_sessions"]
  test "routes require a browser session and hosted refuses Local replay", ctx do
    keys = [:hosted, :local_owner]
    previous = Map.new(keys, &{&1, Application.fetch_env(:clay, &1)})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    Application.put_env(:clay, :local_owner, false)

    guest =
      build_conn()
      |> init_test_session(%{})
      |> assign(:current_scope, nil)
      |> Phoenix.Controller.fetch_flash([])

    guarded = ClayWeb.Router.require_file_user(guest, [])
    assert guarded.halted
    assert redirected_to(guarded) == "/users/log-in"
    base = "/reels/#{ctx.project.id}"

    for suffix <- ["", "/owner-turn", "/owner-turn/1"] do
      assert redirected_to(get(build_conn(), base <> suffix)) == "/users/log-in"
    end

    Application.put_env(:clay, :hosted, true)
    assert response(get(ctx.conn, base), 404) == "not found"
    assert {:error, :unavailable} = Reel.index(ctx.project)
    before = ReelRetention.usage()

    assert {:ok, _} =
             Cues.publish(ctx.scope, ctx.project.id, %{ctx.attrs | turn_id: "hosted"}, ctx.server)

    # The writer decides while hosted is still set.
    :ok = Clay.Studio.ReelWriter.sync()
    assert ReelRetention.usage() == before
  end

  @tag spec: "clay.studio_reel.budget"
  test "pruned turns and frames give an explicit unavailable response", ctx do
    assert {:ok, %{turns: 0}} = ReelRetention.sweep(max_bytes: 0)

    for suffix <- ["owner-turn", "owner-turn/1"] do
      assert %{"available" => false, "reason" => "Replay is unavailable."} =
               json_response(get(ctx.conn, "/reels/#{ctx.project.id}/#{suffix}"), 404)
    end

    assert %{"turns" => []} = json_response(get(ctx.conn, "/reels/#{ctx.project.id}"), 200)
    assert File.read!(ctx.source) == "original bytes"
  end

  @tag spec: "clay.studio_reel.record"
  test "archive metadata and journal symlinks cannot read or append to source artifacts", ctx do
    [entry] = ReelRetention.entries(ctx.project)

    cue =
      struct!(
        Clay.Studio.Cue,
        Map.merge(ctx.attrs, %{project_id: ctx.project.id, seq: 3, at_ms: 0})
      )

    for name <- ["events.jsonl", "meta.json"] do
      file = Path.join(entry.dir, name)
      original = File.read!(file)
      File.rm!(file)
      File.ln_s!(ctx.source, file)
      assert {:error, :unavailable} = Reel.turn(ctx.project, "owner-turn")
      refute Reel.record(ctx.project, cue) == :ok
      assert File.read!(ctx.source) == "original bytes"
      File.rm!(file)
      File.write!(file, original)
    end

    frames = Path.join(entry.dir, "frames")
    File.rename!(frames, frames <> ".saved")
    protected = Path.join(ctx.project.dir, "protected")
    File.mkdir_p!(Path.join(protected, "3"))
    artifact = Path.join(protected, "3/0.stl")
    File.write!(artifact, "preserve connector")
    File.ln_s!(protected, frames)

    assert {:error, :enospc} =
             Reel.record(ctx.project, cue, append: fn _, _ -> {:error, :enospc} end)

    assert File.read!(artifact) == "preserve connector"
  end
end
