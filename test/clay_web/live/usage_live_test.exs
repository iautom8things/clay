defmodule ClayWeb.UsageLiveTest do
  # shared: application config workspace, antigravity, antigravity_dev, codex_app_server_probe, hosted, local is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  import Phoenix.LiveViewTest

  alias Clay.Agent.Codex.AppServer
  alias Clay.Projects

  setup :register_and_log_in_local_owner

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_usage_live_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    originals =
      for key <- [
            :workspace,
            :hosted,
            :local,
            :antigravity_dev,
            :antigravity,
            :codex_app_server_probe,
            :codex_app_server_ttl
          ],
          do: {key, Application.fetch_env(:clay, key)}

    codex_home = Path.join(tmp, "codex-home")
    ag_root = Path.join(tmp, "ag-root")
    File.mkdir_p!(tmp)
    File.mkdir_p!(codex_home)
    File.mkdir_p!(ag_root)

    prev_codex_home = System.get_env("CODEX_HOME")
    System.put_env("CODEX_HOME", codex_home)

    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :hosted, false)
    Application.put_env(:clay, :local, false)
    Application.put_env(:clay, :codex_app_server_ttl, :timer.minutes(5))

    on_exit(fn ->
      for {key, original} <- originals do
        case original do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      if prev_codex_home,
        do: System.put_env("CODEX_HOME", prev_codex_home),
        else: System.delete_env("CODEX_HOME")

      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    %{tmp: tmp, ag_root: ag_root}
  end

  @tag spec: "agents.antigravity.setup"
  test "dead render skips live Antigravity probes and connected mount loads stats and both plan windows asynchronously",
       %{conn: conn, scope: scope, ag_root: ag_root} do
    parent = self()
    fake_cli = Path.join(ag_root, "fake-agy")
    File.write!(fake_cli, "#!/bin/sh\nexit 0\n")
    File.chmod!(fake_cli, 0o755)
    File.mkdir_p!(Path.join(ag_root, "profile"))

    File.write!(
      Path.join([ag_root, "profile", "clay-state.json"]),
      Jason.encode!(%{
        "runtime" => "cli",
        "ready" => true,
        "method" => "oauth-personal",
        "config_options" => [
          %{
            "id" => "model",
            "options" => [%{"value" => "gemini-4-neon", "name" => "Gemini Neon"}]
          }
        ]
      })
    )

    Application.put_env(:clay, :antigravity_dev, true)

    Application.put_env(:clay, :antigravity,
      platform: {{:unix, :darwin}, "aarch64"},
      root: ag_root,
      cli: fake_cli,
      run: fn op, _, _ ->
        send(parent, {:antigravity_probe, op})
        {:ok, []}
      end
    )

    future_reset = DateTime.add(DateTime.utc_now(), 48 * 3600, :second)

    Application.put_env(:clay, :codex_app_server_probe, fn _opts ->
      {:ok,
       %{
         account: %{"type" => "chatgpt", "planType" => "self_serve_business_prolite"},
         limits: %{
           "primary" => %{
             "usedPercent" => 100,
             "windowDurationMins" => 10080,
             "resetsAt" => DateTime.to_unix(future_reset)
           }
         },
         models: []
       }}
    end)

    # Warm the Codex AppServer cache so plan() returns the weekly window.
    Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")
    AppServer.refresh()
    assert_receive {:codex_probe, _}, 5_000

    {:ok, project} = Projects.create(scope, "Usage Box")

    Projects.update(project,
      agent_usage: [
        %{
          "at" => DateTime.to_iso8601(DateTime.utc_now()),
          "backend" => "claude",
          "model" => "claude-opus-5-5",
          "ordinary_input" => 1_500_000,
          "output" => 500_000,
          "estimated_cost_usd" => 12.5,
          "plan" => %{
            "label" => "Claude plan",
            "window" => "seven_day",
            "used_percent" => 50,
            "resets_at" => DateTime.to_iso8601(future_reset)
          }
        }
      ]
    )

    # Dead HTTP render must NOT spawn an Antigravity subprocess.
    html = conn |> get(~p"/usage") |> html_response(200)
    assert html =~ "Usage &amp; plans"
    assert html =~ "usage-harness-antigravity"
    assert html =~ "usage-window-codex-weekly"
    refute_received {:antigravity_probe, _}

    # Connected LiveView renders immediately and loads full stats + Claude & Codex windows via start_async.
    {:ok, view, _html} = live(conn, ~p"/usage")
    assert has_element?(view, "#usage-local-dashboard")
    assert has_element?(view, "#usage-harness-antigravity", "Google sign-in · 1 models")

    render_async(view)
    assert_receive {:antigravity_probe, "initialize"}, 2_000

    assert has_element?(view, "#usage-stats", "1")
    assert has_element?(view, "#usage-stats", "2.0M")
    assert has_element?(view, "#usage-stats", "$12.50")
    assert has_element?(view, "#usage-window-claude-seven_day", "Claude plan · 7-day window")
    assert has_element?(view, "#usage-window-claude-seven_day", "50% used")
    assert has_element?(view, "#usage-window-codex-weekly", "ChatGPT plan · weekly window")
    assert has_element?(view, "#usage-window-codex-weekly", "100% used")
    assert has_element?(view, "#usage-model-claude-claude-opus-5-5", "Claude · Opus 5.5")

    # Refresh triggers an async reload cleanly.
    view |> element("#usage-refresh") |> render_click()
    render_async(view)
    assert has_element?(view, "#usage-window-codex-weekly", "100% used")
    assert {:noreply, _} = ClayWeb.UsageLive.handle_info(:noop, %Phoenix.LiveView.Socket{})
  end
end
