defmodule ClayWeb.AntigravityLiveTest do
  # shared: application config antigravity, antigravity_dev, hosted, local is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration
  import Phoenix.LiveViewTest
  alias Clay.Agent.Antigravity.Setup
  @moduletag spec: "agents.antigravity.setup"
  setup :register_and_log_in_user

  setup do
    root = Path.join(System.tmp_dir!(), "clay-acp-ui-#{System.unique_integer([:positive])}")

    original =
      for key <- [:antigravity_dev, :antigravity, :local, :hosted],
          do: {key, Application.fetch_env(:clay, key)}

    Application.put_env(:clay, :antigravity_dev, true)
    Application.put_env(:clay, :local, false)
    Application.put_env(:clay, :hosted, false)

    Application.put_env(:clay, :antigravity,
      platform: {{:unix, :darwin}, "aarch64"},
      cli: false,
      root: root,
      run: fn
        "initialize", _, _ ->
          {:ok, []}

        "authenticate", _, callback ->
          callback.(%{
            "type" => "clay.auth_url",
            "url" => "https://accounts.google.com/o/oauth2/v2/auth?state=fake"
          })

          {:ok, [%{"type" => "clay.config", "configOptions" => options()}]}

        "refresh", _, _ ->
          {:ok, [%{"type" => "clay.config", "configOptions" => options()}]}

        "logout", _, _ ->
          {:ok, []}
      end
    )

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env(original)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  test "uninstalled setup offers the pinned download", %{conn: conn} do
    html = conn |> get(~p"/settings/antigravity") |> html_response(200)

    assert LazyHTML.from_fragment(html)
           |> LazyHTML.query("#antigravity-settings")
           |> LazyHTML.to_tree() != []

    {:ok, view, _} = live(conn, ~p"/settings/antigravity")
    assert has_element?(view, "#antigravity-not-installed")
    assert has_element?(view, "#antigravity-install", "Install Antigravity (98 MB)")
    refute has_element?(view, "#antigravity-google")
    refute has_element?(view, "#antigravity-ready")
  end

  test "signed-out setup presents both methods and the Google warning", %{conn: conn} do
    installed()
    {:ok, view, _} = live(conn, ~p"/settings/antigravity")
    assert has_element?(view, "#antigravity-signed-out")
    assert has_element?(view, "#antigravity-google-terms", "account suspended")
    assert has_element?(view, "#antigravity-faq[href='https://antigravity.google/docs/faq/']")
    assert has_element?(view, "#antigravity-api-key[type=password]")
    assert has_element?(view, "#antigravity-key-form", "You pay per token")
    refute has_element?(view, "#antigravity-ready")
  end

  test "the API key appears only as a blank password field and readiness follows a session", %{
    conn: conn
  } do
    installed()
    {:ok, view, _} = live(conn, ~p"/settings/antigravity")

    view
    |> form("#antigravity-key-form", antigravity: %{api_key: "fake-ui-api-key"})
    |> render_submit()

    render_async(view)
    assert has_element?(view, "#antigravity-ready")
    assert has_element?(view, "#antigravity-method", "Gemini API key")
    assert has_element?(view, "[id='antigravity-model-gemini-3.8-flash']", "Gemini Flash")
    refute has_element?(view, "[value='fake-ui-api-key']")
    view |> element("#antigravity-sign-out-sheet-confirm") |> render_click()
    render_async(view)
    assert has_element?(view, "#antigravity-api-key[value='']")
    refute File.exists?(Path.join(Setup.profile(), "api-key"))
  end

  test "Google sign-in and refresh use explicit session checks", %{conn: conn} do
    installed()
    {:ok, view, _} = live(conn, ~p"/settings/antigravity")
    view |> element("#antigravity-google") |> render_click()
    render_async(view)
    assert has_element?(view, "#antigravity-method", "Google sign-in")
    view |> element("#antigravity-refresh") |> render_click()
    render_async(view)
    assert has_element?(view, "[id='antigravity-model-gemini-3.8-flash']")
    view |> element("#antigravity-remove-sheet-confirm") |> render_click()
    render_async(view)
    assert has_element?(view, "#antigravity-not-installed")
  end

  test "failed session checks keep the page signed out", %{conn: conn} do
    installed()
    config = Application.fetch_env!(:clay, :antigravity)

    Application.put_env(
      :clay,
      :antigravity,
      Keyword.put(config, :run, fn
        "initialize", _, _ -> {:ok, []}
        "authenticate", _, _ -> {:error, "Antigravity needs sign-in."}
      end)
    )

    {:ok, view, _} = live(conn, ~p"/settings/antigravity")
    view |> element("#antigravity-google") |> render_click()
    render_async(view)
    assert has_element?(view, "#antigravity-error", "needs sign-in")
    assert has_element?(view, "#antigravity-signed-out")
    refute has_element?(view, "#antigravity-ready")
  end

  test "hosted and packaged builds cannot open setup", %{conn: conn} do
    for key <- [:hosted, :local] do
      Application.put_env(:clay, key, true)

      assert {:error, {redirect, %{to: "/"}}} =
               live(%{conn | host: "localhost"}, ~p"/settings/antigravity")

      assert redirect in [:redirect, :live_redirect]
      Application.put_env(:clay, key, false)
    end
  end

  test "a setup error in chat links to the settings page" do
    document =
      Phoenix.LiveViewTest.render_component(&ClayWeb.ChatComponents.entry/1,
        entry: %{
          "id" => "failure",
          "kind" => "status",
          "level" => "error",
          "text" => "Antigravity needs sign-in. Open /settings/antigravity."
        }
      )
      |> LazyHTML.from_fragment()

    assert Enum.count(
             LazyHTML.query(document, "#antigravity-setup-failure[href='/settings/antigravity']")
           ) == 1
  end

  test "cached agy setup opens ready and keeps the separate installer available", %{conn: conn} do
    config = Application.fetch_env!(:clay, :antigravity)

    Application.put_env(
      :clay,
      :antigravity,
      Keyword.put(config, :cli, Path.expand("test/support/fake_acp_agent"))
    )

    # Initial cached-session confirmation uses the same session boundary as Refresh.
    {:ok, view, _} = live(conn, ~p"/settings/antigravity")
    render_async(view)
    assert has_element?(view, "#antigravity-ready")
    assert has_element?(view, "#antigravity-cli-source.flex-col", "agy acp")
    assert has_element?(view, "[id='antigravity-model-gemini-3.8-flash']", "Gemini")

    assert has_element?(
             view,
             "#antigravity-remove-sheet-title",
             "Remove Clay's Antigravity profile?"
           )

    assert has_element?(view, "#antigravity-use-registry")
    view |> element("#antigravity-use-registry") |> render_click()
    render_async(view)
    assert has_element?(view, "#antigravity-install")
    assert has_element?(view, "#antigravity-use-cli")
  end

  test "other platforms get a plain unsupported message", %{conn: conn} do
    config = Application.fetch_env!(:clay, :antigravity)

    Application.put_env(
      :clay,
      :antigravity,
      Keyword.put(config, :platform, {{:unix, :linux}, "x86_64"})
    )

    {:ok, view, _} = live(conn, ~p"/settings/antigravity")
    assert has_element?(view, "#antigravity-unsupported", "Apple silicon")
    refute has_element?(view, "#antigravity-install")
  end

  test "cached login errors explain the terminal sign-in and can reconnect", %{
    conn: conn,
    root: root
  } do
    config = Application.fetch_env!(:clay, :antigravity)

    for {message, index} <-
          Enum.with_index([
            "Antigravity needs sign-in. Open /settings/antigravity.",
            "Antigravity could not start."
          ]) do
      run = fn
        "initialize", _, _ -> {:ok, []}
        "refresh", _, _ -> {:error, message}
      end

      cli_config =
        config
        |> Keyword.put(:root, Path.join(root, "login-#{index}"))
        |> Keyword.put(:cli, Path.expand("test/support/fake_acp_agent"))
        |> Keyword.put(:run, run)

      Application.put_env(:clay, :antigravity, cli_config)
      {:ok, view, _} = live(conn, ~p"/settings/antigravity")
      render_async(view)
      assert has_element?(view, "#antigravity-google", "Check agy's sign-in")
      assert has_element?(view, "#antigravity-cli-sign-in-help", "run agy in Terminal")
      refute has_element?(view, "#antigravity-key-form")
      view |> element("#antigravity-google") |> render_click()
      render_async(view)
      assert has_element?(view, "#antigravity-error", "Sign in with agy in a terminal")
      refute has_element?(view, "#antigravity-error", "Open /settings/antigravity")

      Application.put_env(:clay, :antigravity, Keyword.put(cli_config, :run, config[:run]))
      view |> element("#antigravity-google") |> render_click()
      render_async(view)
      assert has_element?(view, "#antigravity-ready")
    end
  end

  test "broken cached agy gives terminal repair advice and registry repair keeps its installer",
       %{conn: conn, root: root} do
    config = Application.fetch_env!(:clay, :antigravity)

    for selected <- ~w(cli registry) do
      runtime_config =
        config
        |> Keyword.put(:root, Path.join(root, "broken-#{selected}"))
        |> Keyword.put(:cli, Path.expand("test/support/fake_acp_agent"))
        |> Keyword.put(:run, fn _, _, _ -> {:error, "Could not start"} end)

      Application.put_env(:clay, :antigravity, runtime_config)
      installed()
      if selected == "cli", do: Setup.use_cli(), else: Setup.use_registry()
      {:ok, view, _} = live(conn, ~p"/settings/antigravity")
      render_async(view)

      if selected == "cli" do
        assert has_element?(view, "#antigravity-cli-broken", "Check agy in a terminal")
        refute has_element?(view, "#antigravity-install")
        refute has_element?(view, "#antigravity-not-installed")
        view |> element("#antigravity-use-registry") |> render_click()
        render_async(view)
        assert has_element?(view, "#antigravity-install")
      else
        assert has_element?(view, "#antigravity-install")
        assert has_element?(view, "#antigravity-not-installed", "Install it again")
      end
    end
  end

  test "disconnect and removal require a warning and report why an active turn stopped", %{
    conn: conn,
    root: root
  } do
    config = Application.fetch_env!(:clay, :antigravity)
    env = for key <- ~w(CLAY_FAKE_ACP_MODE CLAY_FAKE_ACP_LOG), do: {key, System.get_env(key)}

    on_exit(fn ->
      for {key, value} <- env,
          do: if(value, do: System.put_env(key, value), else: System.delete_env(key))
    end)

    for {selected, action} <- [{"registry", "remove"}, {"cli", "sign-out"}] do
      fake = Path.expand("test/support/fake_acp_agent")

      runtime_config =
        config
        |> Keyword.delete(:run)
        |> Keyword.put(:root, Path.join(root, "active-#{selected}-#{action}"))
        |> Keyword.put(:binary, fake)
        |> Keyword.put(:cli, fake)

      Application.put_env(:clay, :antigravity, runtime_config)
      log = Path.join(root, "#{selected}-#{action}.jsonl")
      System.put_env("CLAY_FAKE_ACP_LOG", log)
      System.put_env("CLAY_FAKE_ACP_MODE", "hang")

      if selected == "cli",
        do: assert(:ok = Setup.use_cli()),
        else: assert(:ok = Setup.sign_in("oauth-personal"))

      {exe, args, child_env} = Setup.command("turn", %{"cwd" => root})

      port =
        Clay.Process.open(exe, args, cd: root, env: child_env, line: Clay.Process.agent_line())

      on_exit(fn -> Clay.Process.close(port) end)
      await_active_turn(port)
      frames = log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

      pids =
        Enum.flat_map(frames, fn frame ->
          Enum.filter([frame["pid"], frame["grandchild_pid"]], &is_integer/1)
        end)

      {:ok, view, _} = live(conn, ~p"/settings/antigravity")
      trigger = if action == "sign-out", do: "antigravity-sign-out", else: "antigravity-remove"
      sheet = "#{trigger}-sheet"
      assert has_element?(view, "##{trigger}[popovertarget='#{sheet}']:not([phx-click])")

      if action == "remove" do
        title = %{
          "cli" => "Remove Clay's Antigravity profile?",
          "registry" => "Remove Antigravity?"
        }

        assert has_element?(view, "#antigravity-remove-sheet-title", title[selected])
      end

      assert has_element?(
               view,
               "##{sheet}[role='alertdialog']",
               "This stops running Antigravity turns"
             )

      assert has_element?(view, "#antigravity-ready")
      assert Setup.ready?()
      view |> element("##{sheet}-confirm") |> render_click()
      render_async(view, to_timeout(second: 15))
      error = stopped_turn(port, nil)
      assert error =~ "Antigravity was signed out in Settings"
      refute error =~ "could not read its turn configuration"
      assert Clay.Process.await_exit(pids, to_timeout(second: 5)) == :ok
    end
  end

  defp await_active_turn(port) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        if get_in(Jason.decode!(line), ["params", "update", "sessionUpdate"]) !=
             "agent_message_chunk",
           do: await_active_turn(port)
    after
      to_timeout(second: 15) -> flunk("adapter did not start")
    end
  end

  defp stopped_turn(port, error) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        stopped_turn(port, Jason.decode!(line)["error"] || error)

      {^port, {:exit_status, 1}} ->
        error
    after
      to_timeout(second: 15) -> flunk("adapter did not stop")
    end
  end

  defp installed do
    File.mkdir_p!(Path.dirname(Setup.binary()))
    File.write!(Setup.binary(), "fake UI runtime")
  end

  defp options,
    do: [
      %{
        "id" => "model",
        "type" => "select",
        "currentValue" => "gemini-3.8-flash",
        "options" => [%{"value" => "gemini-3.8-flash", "name" => "Gemini Flash"}]
      }
    ]
end
