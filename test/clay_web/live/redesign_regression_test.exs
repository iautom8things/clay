defmodule ClayWeb.RedesignRegressionTest do
  # shared: application config plugins_dir, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration

  import Phoenix.LiveViewTest

  alias Clay.{History, Plugins, Projects}

  @moduletag :tmp_dir
  setup :register_and_log_in_local_owner

  setup %{tmp_dir: tmp} do
    workspace = Application.fetch_env!(:clay, :workspace)
    plugins = Application.fetch_env!(:clay, :plugins_dir)
    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :plugins_dir, Path.expand("plugins"))
    Plugins.reload()

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, workspace)
      Application.put_env(:clay, :plugins_dir, plugins)
      Plugins.reload()
    end)

    dir = Path.join(tmp, "j1_regression")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "main.scad"), "width = 20; // [10:1:50]\ncube(width);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: "j1-main", objects: [], negatives: [], collisions: []})
    )

    %{project: Projects.get!("j1_regression")}
  end

  @tag spec: "clay.studio_shell.url_compatibility"
  test "legacy destinations can be revisited after navigating through the new tabs", ctx do
    for {tab, destination} <- [
          {"chat", "#chat-panel"},
          {"objects", "#objects-tab"},
          {"area", "#area-panel"},
          {"tune", "#tune-tab"},
          {"media", "#media-tab"},
          {"checks", "#checks-panel"}
        ] do
      path = ~p"/p/#{ctx.project.id}?tab=#{tab}&sel=missing"
      {:ok, view, _} = live(ctx.conn, path)
      assert has_element?(view, destination), "legacy destination #{tab}"
      refute has_element?(view, "#inspector-back")
      view |> element("#tab-chat") |> render_click()
      assert has_element?(view, "#tab-chat[aria-selected=true]")
      {:ok, reloaded, _} = live(ctx.conn, path)
      assert has_element?(reloaded, destination), "reloaded destination #{tab}"
    end
  end

  @tag spec: ["clay.studio_shell.destinations", "clay.plugins.chat_handoff"]
  test "every bundled launcher remains reachable and examples await the person's Send", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?sheet=plugins")
    render_async(view)
    assert Plugins.broken() == []
    manifests = Plugins.list()

    installed =
      Path.wildcard("plugins/*/manifest.json")
      |> Enum.map(&(Path.dirname(&1) |> Path.basename()))
      |> Enum.sort()

    assert Enum.map(manifests, & &1["id"]) == installed

    for manifest <- manifests do
      assert has_element?(view, "#plugin-#{manifest["id"]}"), manifest["id"]
      assert {:ok, description} = Plugins.describe(manifest["id"])
      assert is_binary(description) and byte_size(description) > 0
    end

    view |> element("#plugin-mirror") |> render_click()
    assert has_element?(view, "#tab-chat[aria-selected=true]")
    assert has_element?(view, "#composer")
    assert_push_event(view, "composer:focus", %{detent: "medium"})

    for manifest <- manifests,
        {%{"say" => say}, index} <- Enum.with_index(manifest["examples"]) do
      if index == 0 and manifest["id"] not in ~w(texture print_extras curve_split) do
        view |> element("#command-plugins") |> render_click()
        render_async(view)
        view |> element("#plugin-#{manifest["id"]}") |> render_click()
      else
        # Fake examples without a sender: launchers only send their first example,
        # and Texture, Colors and Curve split launch dedicated panels instead.
        render_hook(view, "plugin_example", %{"say" => say, "plugin" => manifest["title"]})
      end

      assert has_element?(view, "#composer", say), manifest["id"]
      assert_push_event(view, "composer:focus", %{detent: "medium"})
      assert Clay.Jobs.list(ctx.project.id) == []
    end

    assert Clay.Jobs.list(ctx.project.id) == []
    assert Clay.Plugins.Runs.list(ctx.project) == []
  end

  @tag spec: "agents.eval_lineup.runs"
  test "standalone eval startup can score export identity and undo", ctx do
    script = Path.join(ctx.tmp_dir, "cold_eval.exs")

    File.write!(script, """
    try do
      Clay.Eval.main(["--only", "j1_missing_scenario"])
    catch
      :exit, {:shutdown, 2} -> :ok
    end

    if List.keymember?(Application.started_applications(), :clay, 0),
      do: raise("the standalone evaluator started the full application")

    # An eval project has an owner, and a render reads more of the app for one.
    Ecto.Adapters.SQL.Sandbox.start_owner!(Clay.Repo, shared: true)
    tenant = Clay.Repo.insert!(%Clay.Accounts.Tenant{})

    project = %Clay.Project{
      id: Ecto.UUID.generate(),
      tenant_id: tenant.id,
      slug: "cold_eval_hash",
      main: "main.scad",
      dir: List.last(System.argv())
    }

    hash = Clay.Export.input_hash(project)
    if byte_size(hash) != 64, do: raise("export identity was not computed")

    main = Path.join(project.dir, project.main)
    original = File.read!(main)
    {:ok, saved} = Clay.History.checkpoint(project, "Before the plugin", "user")
    File.write!(main, "cube(5);")
    {:ok, restored} = Clay.History.restore(project, saved["n"])
    if File.read!(main) != original, do: raise("the undo check could not restore the design")
    if error = restored["render_error"], do: raise("the restored design did not render: " <> error)
    IO.puts("eval cold start pass")
    """)

    {output, rc} =
      System.cmd(
        "mix",
        ["run", "--no-start", "--no-compile", "--no-deps-check", script, ctx.project.dir],
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert rc == 0, output
    assert output =~ "eval cold start pass"
  end
end
