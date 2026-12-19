defmodule ClayWeb.AllowanceLiveTest do
  # shared: application config agent_turn_timeout, billing_units, claude, local3d_project and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration
  import Phoenix.LiveViewTest
  import Ecto.Query
  alias Clay.{Agent, Allowance, Chat, History, Projects, Repo, Usage}
  alias Clay.Billing.Catalog
  alias Clay.Usage.Grant

  setup :register_and_log_in_local_owner

  setup %{scope: scope} do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_allowance_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    originals =
      Map.new(
        [
          :workspace,
          :claude,
          :billing_units,
          :screen_chat,
          :agent_turn_timeout,
          :py_project,
          :local3d_project
        ],
        &{&1, Application.fetch_env(:clay, &1)}
      )

    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :screen_chat, false)

    on_exit(fn ->
      for {key, original} <- originals do
        case original do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      History.settle()
      File.rm_rf!(tmp)
    end)

    now = DateTime.utc_now() |> DateTime.add(-10, :second)

    {:ok, _} =
      Usage.configure_account(scope.tenant_id, :credits, now, DateTime.shift(now, month: 1))

    {:ok, _} = Usage.top_up(scope.tenant_id, :starter, "allowance-fixture")
    {:ok, project} = Projects.create(scope, "Allowance holder")
    File.write!(Path.join(project.dir, "holder.scad"), "cube(10);\n")
    project = Projects.update(project, main: "holder.scad")
    File.mkdir_p!(Path.join(project.dir, ".clay/out"))

    File.write!(
      Path.join(project.dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1, objects: [], negatives: [], collisions: []})
    )

    %{project: project, tmp: tmp}
  end

  test "fuel gauge, separate fit allowance and dollars include settled cost rather than returned holds",
       %{conn: conn, scope: scope} do
    reservation = Ecto.UUID.generate()
    {:ok, _} = Usage.reserve(scope.tenant_id, Ecto.UUID.generate(), reservation, "10")
    {:ok, _} = Usage.settle(scope.tenant_id, reservation, "4")
    html = conn |> get(~p"/usage") |> html_response(200)

    assert LazyHTML.from_fragment(html) |> LazyHTML.query("#usage-page") |> LazyHTML.to_tree() !=
             []

    {:ok, usage, _} = live(conn, ~p"/usage")
    assert has_element?(usage, "#usage-balance", "96 credits")
    assert has_element?(usage, "#usage-fit", "10 fit credits")
    assert has_element?(usage, "#usage-dollars", "$0.16")
    assert has_element?(usage, "[role=progressbar][aria-valuenow='96']")
    refute has_element?(usage, "#usage-low")
  end

  test "low balance excludes outstanding holds and fit cannot refill the fuel gauge", %{
    conn: conn,
    scope: scope,
    project: project
  } do
    for amount <- ["75", "10"] do
      id = Ecto.UUID.generate()
      session = Ecto.UUID.generate()
      {:ok, _} = Usage.reserve(scope.tenant_id, session, id, amount)

      if amount == "75" do
        {:ok, _} = Usage.settle(scope.tenant_id, id, amount)
        {:ok, :closed} = Usage.close_session(scope.tenant_id, session)
      end
    end

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#allowance-gauge", "15 credits left")
    {:ok, usage, _} = live(conn, ~p"/usage")
    assert has_element?(usage, "#usage-low")
    assert has_element?(usage, "#usage-fit", "10 fit credits")
  end

  test "a metered balance shows one decimal place everywhere it appears", %{
    conn: conn,
    scope: scope,
    project: project
  } do
    reservation = Ecto.UUID.generate()
    {:ok, _} = Usage.reserve(scope.tenant_id, Ecto.UUID.generate(), reservation, "10")
    {:ok, _} = Usage.settle(scope.tenant_id, reservation, "3.652708167")

    {:ok, usage, _} = live(conn, ~p"/usage")
    assert has_element?(usage, "#usage-balance", "96.3 credits")
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#allowance-gauge[aria-label^='96.3 credits remaining']")
    assert has_element?(view, "#allowance-gauge", "96.3 credits left")
    {:ok, projects, _} = live(conn, ~p"/")
    assert has_element?(projects, "#allowance-gauge", "96.3 credits left")
    refute render(projects) =~ "96.34"
  end

  test "an empty balance says out, not low, and access agrees", %{
    conn: conn,
    scope: scope,
    project: project
  } do
    Repo.update_all(from(g in Grant, where: g.tenant_id == ^scope.tenant_id), set: [remaining: 0])

    {:ok, usage, _} = live(conn, ~p"/usage")
    assert has_element?(usage, "#usage-balance", "0 credits")
    assert has_element?(usage, "#usage-out", "You're out of credits")
    refute has_element?(usage, "#usage-low")
    assert Allowance.access(project) == {:error, :insufficient_credits}
  end

  test "Manage billing appears only once Stripe has a customer to manage", %{
    conn: conn,
    scope: scope
  } do
    {:ok, usage, _} = live(conn, ~p"/usage")
    refute has_element?(usage, "#manage-billing")

    assert {:error, :customer_not_found} = Clay.Billing.portal(scope)
    conn = conn |> put_req_header("accept", "text/html") |> post(~p"/billing/portal")
    assert redirected_to(conn) == ~p"/usage"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) == "No billing to manage yet"
    refute Phoenix.Flash.get(conn.assigns.flash, :error)

    billing_fixture()
    checkout(scope)
    {:ok, usage, _} = live(recycle(conn), ~p"/usage")
    assert has_element?(usage, "#billing-portal[action='/billing/portal'] #manage-billing")
  end

  test "local Clay without a usage account sells nothing and hides allowance links", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#menu-allowance")
    {:ok, projects, _} = live(conn, ~p"/")
    assert has_element?(projects, "#settings-allowance")

    local = Clay.AccountsFixtures.user_fixture()
    local_scope = Clay.Accounts.Scope.for_user(local)
    {:ok, local_project} = Projects.create(local_scope, "Unmetered")
    conn = log_in_user(build_conn(), local)

    {:ok, usage, _} = live(conn, ~p"/usage")
    assert has_element?(usage, "#usage-local", "No allowance needed")

    for id <-
          ~w(usage-trial usage-balance usage-low usage-out usage-offers own-key manage-billing) do
      refute has_element?(usage, "##{id}")
    end

    {:ok, projects, _} = live(conn, ~p"/")
    refute has_element?(projects, "#settings-allowance")
    refute has_element?(projects, "#allowance-gauge")
    {:ok, view, _} = live(conn, ~p"/p/#{local_project.id}")
    refute has_element?(view, "#menu-allowance")
    refute has_element?(view, "#allowance-gauge")
  end

  test "copy and offers follow catalog units", %{conn: conn, project: project} do
    Application.put_env(
      :clay,
      :billing_units,
      Map.merge(Catalog.units(), %{
        "singular" => "part",
        "plural" => "parts",
        "fit_plural" => "fit revisions"
      })
    )

    {:ok, usage, _} = live(conn, ~p"/usage")
    assert has_element?(usage, "#usage-balance", "100 parts")
    assert has_element?(usage, "#usage-fit", "10 fit revisions")
    assert has_element?(usage, "#offer-starter", "100 parts")
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#allowance-gauge", "100 parts left")
  end

  test "a pack stays writable after the monthly quota period ends", %{
    conn: conn,
    scope: scope,
    project: project
  } do
    now = DateTime.utc_now()

    {:ok, _} =
      Usage.configure_account(
        scope.tenant_id,
        :credits,
        DateTime.shift(now, month: -2),
        DateTime.shift(now, month: -1)
      )

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#composer-form")
    refute has_element?(view, "#allowance-read-only")
    assert Allowance.access(project) == :ok
  end

  test "a failed checkpoint stays paused until saving succeeds", %{
    conn: conn,
    project: project,
    tmp: tmp
  } do
    File.write!(History.dir(project), "blocked history directory")
    fake_cli(tmp, "cube(20);", 3.0)
    Chat.subscribe(project.id)
    start_supervised!({Agent, project.id})
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#composer-form") |> render_submit(%{"text" => "Make it bigger"})
    assert_receive {:agent, :idle}, 5000
    assert has_element?(view, "#allowance-saved", "couldn't save a revision")
    assert has_element?(view, "#allowance-continue", "Save and continue")
    assert Projects.get!(project.id).allowance_pause["revision"] == nil
    view |> element("#allowance-continue") |> render_click()
    assert has_element?(view, "#allowance-pause")
    assert has_element?(view, "#flash-error")
    assert Agent.status(project.id) == :idle
    File.rm!(History.dir(project))
    fake_cli(tmp, "cube(22);", 0.2)
    view |> element("#allowance-continue") |> render_click()
    assert_receive {:agent, :idle}, 5000
    assert Projects.get!(project.id).allowance_pause == nil
    assert File.read!(Path.join(History.dir(project), "0001/holder.scad")) =~ "cube(20)"
  end

  @tag spec: "clay.drafting_rule.send_survives_reconnect"
  test "estimate above threshold waits for explicit confirmation and can be canceled", %{
    conn: conn,
    project: project,
    tmp: tmp
  } do
    Projects.update(project, agent_usage: [%{"estimated_cost_usd" => 1.20}])
    fake_cli(tmp, "cube(12);", 0.2)
    Chat.subscribe(project.id)
    start_supervised!({Agent, project.id})
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#composer-form") |> render_submit(%{"text" => "Make it wider"})
    assert has_element?(view, "#allowance-estimate", "30 credits")
    # Nothing went out, so the composer keeps the text.
    refute_push_event(view, "composer:sent", %{})
    assert_push_event(view, "composer:not_sent", %{})
    assert Agent.status(project.id) == :idle
    assert Chat.history(project) == []
    view |> element("#allowance-cancel") |> render_click()
    refute has_element?(view, "#allowance-estimate")
    assert has_element?(view, "#composer", "Make it wider")
    view |> element("#composer-form") |> render_submit(%{"text" => "Make it wider"})
    view |> element("#allowance-confirm") |> render_click()
    assert_receive {:agent, :idle}, 5000
    assert File.read!(Path.join(project.dir, "holder.scad")) =~ "cube(12)"
    assert Enum.any?(Chat.history(project), &(&1["text"] == "Make it wider"))
  end

  test "exact threshold starts without confirmation", %{conn: conn, project: project, tmp: tmp} do
    Projects.update(project, agent_usage: [%{"estimated_cost_usd" => 1.0}])
    fake_cli(tmp, "cube(11);", 0.1)
    Chat.subscribe(project.id)
    start_supervised!({Agent, project.id})
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#composer-form") |> render_submit(%{"text" => "Small change"})
    refute has_element?(view, "#allowance-estimate")
    assert_push_event(view, "composer:sent", %{})
    assert_receive {:agent, :idle}, 5000
    assert File.read!(Path.join(project.dir, "holder.scad")) =~ "cube(11)"
  end

  test "forged Continue after Keep editing leaves history and the saved project untouched", %{
    conn: conn,
    project: project
  } do
    project = Projects.update(project, agent_usage: [%{"estimated_cost_usd" => 1.20}])
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#composer-form") |> render_submit(%{"text" => "Make it wider"})
    view |> element("#allowance-cancel") |> render_click()
    refute has_element?(view, "#allowance-estimate")
    refute has_element?(view, "#allowance-continue")

    render_click(view, "allowance_continue")

    assert has_element?(view, "#composer", "Make it wider")
    assert Chat.history(project) == []
    assert History.list(project) == []
    assert Projects.get!(project.id) == project
    assert File.read!(Path.join(project.dir, "holder.scad")) == "cube(10);\n"
    assert Registry.lookup(Clay.AgentRegistry, project.id) == []
  end

  for exported? <- [false, true] do
    @tag exported?: exported?
    test "read-only export refusal is visible with existing export #{exported?}", %{
      conn: conn,
      scope: scope,
      project: project,
      exported?: exported?
    } do
      export_dir = Clay.Export.dir(project)

      if exported? do
        File.mkdir_p!(export_dir)
        File.write!(Path.join(export_dir, "saved.3mf"), "saved print files")

        File.write!(
          Path.join(export_dir, "report.json"),
          Jason.encode!(%{
            "input_hash" => "old design",
            "printer_id" => "x1c",
            "plates" => [],
            "issues" => [],
            "file" => "export/saved.3mf"
          })
        )
      end

      now = DateTime.utc_now()

      {:ok, _} =
        Usage.configure_account(scope.tenant_id, :free, now, DateTime.shift(now, month: 1))

      {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
      view |> element("#print-button") |> render_click()
      files = Path.wildcard(Path.join(export_dir, "*")) |> Map.new(&{&1, File.read!(&1)})

      # Read-only mode has no Retry control. Fake a stale targeted retry.
      view |> with_target("#export-body") |> render_click("export_again", %{})

      assert has_element?(view, "#export-refused[role=alert]", "Your projects are read-only")

      assert has_element?(
               view,
               "#export-refused",
               "Download an existing export or add an allowance"
             )

      assert has_element?(view, "#export-refused a[href='/usage']", "Add an allowance")
      assert Clay.Jobs.list(project.id) == []
      assert Path.wildcard(Path.join(export_dir, "*")) |> Map.new(&{&1, File.read!(&1)}) == files

      if exported? do
        assert has_element?(
                 view,
                 "#print-download[href*='export/saved.3mf']:not([phx-click])",
                 "Download existing print file"
               )

        download = get(conn, "/files/#{project.id}/export/saved.3mf?download=1")
        assert download.status == 200
        assert download.resp_body == "saved print files"
      end
    end
  end

  @tag spec: "clay.studio_shell.destinations"
  test "a read-only account opens its laser files but can't export again", %{
    conn: conn,
    scope: scope,
    project: project
  } do
    File.write!(
      Path.join(project.dir, ".clay/scene.json"),
      Jason.encode!(%{
        version: 1,
        objects: [
          %{
            id: "holder",
            role: "part",
            source: %{type: "scad", file: "holder.scad"},
            laser: %{material: "basswood_3"}
          }
        ]
      })
    )

    laser_dir = Clay.Laser.Export.dir(project)
    File.mkdir_p!(Path.join(laser_dir, "sheets"))
    File.write!(Path.join(laser_dir, "sheets/holder_sheet1.svg"), "<svg/>")

    File.write!(
      Path.join(laser_dir, "report.json"),
      Jason.encode!(%{
        "input_hash" => "old design",
        "sheets" => [
          %{
            "n" => 1,
            "name" => "Basswood plywood, 3 mm",
            "material_title" => "Basswood plywood, 3 mm",
            "size_mm" => [300, 300],
            "file" => "export/laser/sheets/holder_sheet1.svg",
            "image" => "export/laser/sheets/sheet1.png",
            "parts" => [%{"id" => "holder"}],
            "time_s" => 40
          }
        ],
        "materials" => [
          %{"id" => "basswood_3", "title" => "Basswood plywood, 3 mm", "thickness" => 3}
        ],
        "parts" => [],
        "issues" => [],
        "colors" => %{"cut" => "#ff0000", "score" => "#0000ff", "engrave" => "#000000"},
        "settings" => "export/laser/settings.md",
        "total_time_s" => 40
      })
    )

    now = DateTime.utc_now()
    {:ok, _} = Usage.configure_account(scope.tenant_id, :free, now, DateTime.shift(now, month: 1))

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    # Read-only mode disables the launcher. Fake a stale open to read existing files.
    render_click(view, "laser_open")

    assert has_element?(view, "#laser-download-1[download][href*='holder_sheet1.svg']")
    assert has_element?(view, "#laser-ready", "Out of date")
    assert Clay.Jobs.list(project.id) == []

    view |> element("#laser-ready button[phx-click=laser_again]") |> render_click()

    assert has_element?(view, "#laser-refused", "Your projects are read-only")
    assert has_element?(view, "#laser-refused a[href='/usage']", "Add an allowance")
    assert Clay.Jobs.list(project.id) == []
  end

  for reason <- [:cost, :wall_time] do
    @tag ceiling: reason
    test "#{reason} ceiling saves revision, survives reconnect and continues only on request", %{
      conn: conn,
      project: project,
      tmp: tmp,
      ceiling: reason
    } do
      original_timeout = %{agent_turn_timeout: Application.fetch_env(:clay, :agent_turn_timeout)}

      if reason == :wall_time,
        do: Application.put_env(:clay, :agent_turn_timeout, 200)

      fake_cli(tmp, "cube(20);", if(reason == :cost, do: 3.0, else: nil))
      Chat.subscribe(project.id)
      start_supervised!({Agent, project.id})
      {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
      view |> element("#composer-form") |> render_submit(%{"text" => "Make it bigger"})

      if reason == :wall_time do
        assert_receive {:chat, %{"kind" => "assistant", "text" => "Working fixture"}}, 5000
      end

      assert_receive {:agent, :idle}, 5000
      assert has_element?(view, "#allowance-pause")

      if reason == :cost do
        usage = Enum.find(Chat.history(project), &is_map(&1["usage"]))
        assert usage
        assert has_element?(view, "#chat-entries [data-kind=activity] #usage-#{usage["id"]}")
        refute has_element?(view, "#chat-entries > #chat-#{usage["id"]}")
      end

      assert File.read!(Path.join(History.dir(project), "0001/holder.scad")) =~ "cube(10)"
      fresh = Projects.get!(project.id)
      assert fresh.allowance_pause["revision"] == 2
      assert fresh.allowance_pause["reason"] == if(reason == :cost, do: "cost", else: "wall_time")
      assert File.read!(Path.join(History.dir(project), "0002/holder.scad")) =~ "cube(20)"
      assert {:error, :allowance_paused} = Agent.send_message(project.id, "Queue more")
      {:ok, reconnect, _} = live(conn, ~p"/p/#{project.id}")
      assert has_element?(reconnect, "#allowance-saved", "Revision 2 is saved")
      fake_cli(tmp, "cube(22);", 0.2)
      if reason == :wall_time, do: Clay.FakeAgentCLI.restore_env(original_timeout)
      reconnect |> element("#allowance-continue") |> render_click()
      assert_receive {:agent, :idle}, 5000
      assert Projects.get!(project.id).allowance_pause == nil
      assert File.read!(Path.join(project.dir, "holder.scad")) =~ "cube(22)"
      assert length(History.list(project)) == 3
    end
  end

  for state <- [:canceled, :trial_ended] do
    test "#{state} is read-only with downloads and blocks forged mutations", %{
      conn: conn,
      project: project,
      scope: scope
    } do
      now = DateTime.utc_now()

      {plan, start, finish} =
        case unquote(state) do
          :canceled ->
            {:free, DateTime.add(now, -10, :second), DateTime.shift(now, month: 1)}

          :trial_ended ->
            {:trial, DateTime.add(now, -100, :second), DateTime.add(now, -10, :second)}
        end

      {:ok, _} = Usage.configure_account(scope.tenant_id, plan, start, finish)
      {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
      assert has_element?(view, "#allowance-read-only")
      refute has_element?(view, "#composer-form")
      assert has_element?(view, "a[href*='holder.scad'][href*='download']")
      render_click(view, "send", %{"text" => "Do not start"})
      render_click(view, "delete", %{"id" => "main"})
      assert Clay.Scene.get(Clay.Scene.load(project), "main") != nil
      assert Agent.status(project.id) == :idle
      assert File.read!(Path.join(project.dir, "holder.scad")) == "cube(10);\n"
      {:ok, home, _} = live(conn, ~p"/")
      refute has_element?(home, "#make")
      render_click(home, "create", %{"text" => "Do not create"})
      assert length(Projects.list(scope)) == 1
      assert get(conn, "/files/#{project.id}/holder.scad?download=1").status == 200
    end
  end

  test "account canceled after mount blocks submission and updates the UI", %{
    conn: conn,
    project: project,
    scope: scope
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    now = DateTime.utc_now()
    {:ok, _} = Usage.configure_account(scope.tenant_id, :free, now, DateTime.shift(now, month: 1))
    view |> element("#composer-form") |> render_submit(%{"text" => "Do not start"})
    assert has_element?(view, "#allowance-read-only")
    assert Chat.history(project) == []
  end

  test "pack selection, cancel, unavailable state and payment return never add an allowance", %{
    conn: conn,
    scope: scope
  } do
    before = Usage.balance(scope.tenant_id)
    {:ok, view, _} = live(conn, ~p"/usage")
    view |> element("#buy-workshop") |> render_click()
    assert has_element?(view, "#pack-checkout input[name=offer][value=workshop]")
    assert has_element?(view, "#checkout-selection", "$25.00")
    assert has_element?(view, "#checkout-sheet[data-show=true]")
    assert has_element?(view, "#checkout-unavailable")
    assert has_element?(view, "#checkout-submit[disabled]")
    # Sheet dismissal comes from its JavaScript hook, not a phx-click button.
    view |> element("#checkout-sheet") |> render_hook("cancel_offer")
    refute has_element?(view, "#pack-checkout")
    {:ok, returned, _} = live(conn, ~p"/usage?payment=pending&paid=true")
    assert has_element?(returned, "#payment-pending")
    returned |> element("#payment-refresh") |> render_click()
    assert Decimal.equal?(Usage.balance(scope.tenant_id), before)
    conn = conn |> put_req_header("accept", "text/html") |> get("/billing/return?paid=true")
    assert redirected_to(conn) == "/usage?payment=pending"
    assert Decimal.equal?(Allowance.snapshot(scope).balance, before)
  end

  test "usage requires login and reads only the signed-in tenant", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(build_conn(), ~p"/usage")
    other = Clay.AccountsFixtures.user_fixture()
    now = DateTime.utc_now()
    {:ok, _} = Usage.configure_account(other.tenant_id, :free, now, DateTime.shift(now, month: 1))
    {:ok, view, _} = live(log_in_user(conn, other), ~p"/usage")
    assert has_element?(view, "#usage-balance", "0 credits")
    refute has_element?(view, "#usage-balance", "100 credits")
  end

  test "verified pack webhook updates the usage page once after returning", %{
    conn: conn,
    scope: scope
  } do
    fixture = Clay.BillingFixtures
    original = Clay.Billing.Stripe.config()
    state = start_supervised!({Elixir.Agent, fn -> %{requests: [], subscriptions: %{}} end})

    Application.put_env(
      :clay,
      :stripe,
      Keyword.merge(original,
        secret_key: "sk_test_local_fixture",
        webhook_secret: "whsec_local_fixture",
        plug: {fixture, state}
      )
    )

    on_exit(fn -> Application.put_env(:clay, :stripe, original) end)
    {:ok, returned, _} = live(conn, ~p"/usage?payment=pending")
    {:ok, %{id: id}} = Clay.Billing.checkout(scope, "workshop")
    checkout = Clay.Repo.get_by!(Clay.Billing.Checkout, stripe_id: id)
    customer = Clay.Repo.get!(Clay.Billing.Customer, scope.tenant_id)
    {:ok, tracked, _} = live(conn, ~p"/usage?payment=pending&checkout_id=#{checkout.id}")
    assert has_element?(tracked, "#payment-pending")

    body =
      Jason.encode!(
        fixture.event("checkout.session.completed", fixture.session(checkout, customer))
      )

    assert {:ok, :processed} = Clay.Billing.receive_webhook(body, fixture.sign(body))
    tracked |> element("#payment-refresh") |> render_click()
    refute has_element?(tracked, "#payment-pending")
    assert has_element?(tracked, "#payment-confirmed")
    returned |> element("#payment-refresh") |> render_click()
    assert has_element?(returned, "#usage-balance", "375 credits")
    assert has_element?(returned, "#usage-fit", "37.5 fit credits")
    refute has_element?(returned, "#payment-pending")
    assert has_element?(returned, "#payment-confirmed", "Payment confirmed")
    assert {:ok, :duplicate} = Clay.Billing.receive_webhook(body, fixture.sign(body))
    # Confirmation removes Refresh. A stale refresh must not duplicate the pack.
    render_click(returned, "refresh")
    assert has_element?(returned, "#usage-balance", "375 credits")
  end

  test "photo-driven agent work keeps uploads until explicit confirmation", %{
    conn: conn,
    project: project,
    tmp: tmp
  } do
    Projects.update(project, agent_usage: [%{"estimated_cost_usd" => 1.20}])
    fake_cli(tmp, "cube(12);", 0.2)
    Application.put_env(:clay, :py_project, Path.join(tmp, "missing-python"))
    Application.put_env(:clay, :local3d_project, Path.join(tmp, "missing-local3d"))
    Chat.subscribe(project.id)
    start_supervised!({Agent, project.id})
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#tab-objects") |> render_click()
    view |> element("#tab-media") |> render_click()

    upload =
      file_input(view, "#media-upload", :media, [
        %{name: "photo.png", content: :binary.copy(<<0>>, 1024), type: "image/png"}
      ])

    render_upload(upload, "photo.png")
    before = File.ls(Clay.Project.media_dir(project))
    view |> element("#media-upload") |> render_submit(%{"build" => "true", "agent" => "true"})
    assert has_element?(view, "#media-tab #allowance-estimate", "30 credits")
    assert Clay.Jobs.list(project.id) == []
    assert Agent.status(project.id) == :idle
    assert Chat.history(project) == []
    assert File.ls(Clay.Project.media_dir(project)) == before
    view |> element("#allowance-cancel") |> render_click()
    refute has_element?(view, "#allowance-estimate")
    assert has_element?(view, "#media-upload", "photo.png")
    view |> element("#media-upload") |> render_submit(%{"build" => "true", "agent" => "true"})
    view |> element("#allowance-confirm") |> render_click()
    refute has_element?(view, "#allowance-estimate")
    [%{id: id, kind: "photo to 3D"}] = Clay.Jobs.list(project.id)

    assert {:error, "exited with status 2 without a result"} =
             Clay.Jobs.take_callback(id).(fn _ -> :ok end)

    assert_receive {:agent, :idle}, 5000
    assert File.read!(Path.join(project.dir, "holder.scad")) =~ "cube(12)"
  end

  test "upload without an agent request does not ask for a model estimate", %{
    conn: conn,
    project: project
  } do
    Projects.update(project, agent_usage: [%{"estimated_cost_usd" => 1.20}])
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#tab-objects") |> render_click()
    view |> element("#tab-media") |> render_click()

    upload =
      file_input(view, "#media-upload", :media, [
        %{name: "photo.png", content: :binary.copy(<<0>>, 1024), type: "image/png"}
      ])

    render_upload(upload, "photo.png")
    view |> element("#media-upload") |> render_submit(%{"build" => "false", "agent" => "true"})
    refute has_element?(view, "#allowance-estimate")
    assert length(Clay.Studio.media(project)) == 1
    assert Clay.Jobs.list(project.id) == []
  end

  for {state, credential} <- [{:canceled, :project}, {:trial_ended, :user}] do
    test "#{state} refuses MCP writes with a #{credential} credential and retains reads", %{
      scope: scope,
      project: project
    } do
      actor =
        case unquote(credential) do
          :project ->
            {:ok, actor} = Clay.MCP.Auth.verify_project(Clay.MCP.Auth.token!(project))
            actor

          :user ->
            scope
        end

      now = DateTime.utc_now()

      {plan, start, finish} =
        case unquote(state) do
          :canceled ->
            {:free, DateTime.add(now, -10, :second), DateTime.shift(now, month: 1)}

          :trial_ended ->
            {:trial, DateTime.add(now, -100, :second), DateTime.add(now, -10, :second)}
        end

      {:ok, _} = Usage.configure_account(scope.tenant_id, plan, start, finish)
      before = File.read!(Path.join(project.dir, "holder.scad"))

      for {name, args} <- [
            {"add_object",
             %{
               "id" => "added",
               "role" => "part",
               "source" => %{"type" => "scad", "file" => "added.scad"},
               "code" => "cube(99);",
               "render" => false
             }},
            {"remove_object", %{"id" => "main", "render" => false}},
            {"history", %{"save" => "Denied revision"}},
            {"render", %{}},
            {"show_image", %{"path" => "holder.scad"}}
          ] do
        result = Clay.MCP.Tools.call(name, args, project.id, actor)
        assert result.isError
        assert Enum.any?(result.content, &String.contains?(&1.text, "read-only"))
      end

      refute File.exists?(Path.join(project.dir, "added.scad"))
      assert File.read!(Path.join(project.dir, "holder.scad")) == before
      assert Clay.Scene.get(Clay.Scene.load(project), "main") != nil
      assert History.list(project) == []
      assert Chat.history(project) == []

      for name <- ["project_status", "scene", "history"] do
        refute Clay.MCP.Tools.call(name, %{}, project.id, actor).isError
      end
    end
  end

  test "writable delete control targets the existing scene object", %{
    conn: conn,
    project: project
  } do
    assert Clay.Scene.get(Clay.Scene.load(project), "main") != nil
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#tab-objects") |> render_click()
    view |> element("#row-main [phx-click=select]") |> render_click()
    view |> element("#delete-main") |> render_click()
    assert Clay.Scene.get(Clay.Scene.load(project), "main") == nil
  end

  test "payment status is bound to this checkout and this tenant", %{conn: conn, scope: scope} do
    billing_fixture()
    checkout = checkout(scope)
    customer = Repo.get!(Clay.Billing.Customer, scope.tenant_id)

    body =
      Jason.encode!(
        Clay.BillingFixtures.event(
          "checkout.session.completed",
          Clay.BillingFixtures.session(checkout, customer)
        )
      )

    assert {:ok, :processed} = Clay.Billing.receive_webhook(body, Clay.BillingFixtures.sign(body))

    {:ok, paid, _} = live(conn, ~p"/usage?payment=pending&checkout_id=#{checkout.id}")
    assert has_element?(paid, "#payment-confirmed")
    refute has_element?(paid, "#payment-pending")
    other = Clay.AccountsFixtures.user_fixture()
    now = DateTime.utc_now()
    {:ok, _} = Usage.configure_account(other.tenant_id, :free, now, DateTime.shift(now, month: 1))

    {:ok, foreign, _} =
      live(log_in_user(conn, other), ~p"/usage?payment=pending&checkout_id=#{checkout.id}")

    assert has_element?(foreign, "#payment-pending")
    refute has_element?(foreign, "#payment-confirmed")
    {:ok, invalid, _} = live(conn, ~p"/usage?payment=pending&checkout_id=invalid&paid=true")
    assert has_element?(invalid, "#payment-pending")
    refute has_element?(invalid, "#payment-confirmed")

    pending = checkout(scope)

    {:ok, waiting, _} = live(conn, ~p"/usage?payment=pending&checkout_id=#{pending.id}")
    waiting |> element("#payment-refresh") |> render_click()
    assert has_element?(waiting, "#payment-pending")
    refute has_element?(waiting, "#payment-confirmed")

    response =
      conn
      |> put_req_header("accept", "text/html")
      |> get(~p"/billing/return?checkout_id=#{pending.id}&paid=true")

    assert URI.decode_query(URI.parse(redirected_to(response)).query) == %{
             "payment" => "pending",
             "checkout_id" => pending.id
           }
  end

  defp billing_fixture do
    original = Clay.Billing.Stripe.config()
    state = start_supervised!({Elixir.Agent, fn -> %{requests: [], subscriptions: %{}} end})

    Application.put_env(
      :clay,
      :stripe,
      Keyword.merge(original,
        secret_key: "sk_test_local_fixture",
        webhook_secret: "whsec_local_fixture",
        plug: {Clay.BillingFixtures, state}
      )
    )

    on_exit(fn -> Application.put_env(:clay, :stripe, original) end)
  end

  defp checkout(scope) do
    assert {:ok, %{id: id}} = Clay.Billing.checkout(scope, "workshop")
    Repo.get_by!(Clay.Billing.Checkout, stripe_id: id)
  end

  defp fake_cli(tmp, model, cost) do
    path = Path.join(tmp, "fake-claude")

    event =
      if cost do
        %{
          "type" => "result",
          "is_error" => false,
          "total_cost_usd" => cost,
          "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
        }
      else
        %{
          "type" => "assistant",
          "message" => %{"content" => [%{"type" => "text", "text" => "Working fixture"}]}
        }
      end

    fifo = Path.join(tmp, "wait")
    unless File.exists?(fifo), do: System.cmd("mkfifo", [fifo])

    File.write!(
      path,
      "#!/bin/sh\nprintf '%s\\n' '#{model}' > holder.scad\nprintf '%s\\n' '#{Jason.encode!(event)}'\n" <>
        if(cost, do: "", else: "read token < '#{fifo}'\n")
    )

    File.chmod!(path, 0o755)
    Application.put_env(:clay, :claude, path)
  end
end
