defmodule ClayWeb.AbuseProtectionTest do
  # shared: application config Turnstile is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  import Phoenix.LiveViewTest
  import Clay.AccountsFixtures
  alias Clay.{Accounts, Admission, Turnstile}
  alias Clay.Accounts.Scope

  setup do
    previous = Application.fetch_env(:clay, :hosted)
    Application.put_env(:clay, :hosted, true)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:hosted, previous}]) end)
    Clay.TurnstileFixtures.setup_turnstile()
    :ok
  end

  test "missing or invalid signup challenges create no account or email", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/users/register")
    assert has_element?(view, "#registration-turnstile[data-action=signup]")
    email = unique_user_email()

    for token <- [nil, "forged"] do
      view
      |> form("#registration_form", user: %{email: email})
      |> render_submit(%{"cf-turnstile-response" => token})

      assert has_element?(view, "#registration-error[role=alert]")
      refute Accounts.get_user_by_email(email)
      refute has_element?(view, "#email-sent")
    end
  end

  test "signup without configuration is unavailable and fails closed", %{conn: conn} do
    Application.put_env(:clay, Turnstile, [])
    {:ok, view, _} = live(conn, ~p"/users/register")
    assert has_element?(view, "#registration-unavailable")
    assert has_element?(view, "#register-submit[disabled]")
    email = unique_user_email()

    # The submit button is disabled. Fake a submit to prove the server fails closed.
    render_submit(view, "account_register", %{
      "user" => %{"email" => email},
      "cf-turnstile-response" => "token"
    })

    refute Accounts.get_user_by_email(email)
  end

  test "signup burst is rejected before verification or account creation", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/users/register")
    for _ <- 1..20, do: assert(:ok = Admission.check(:auth, nil, conn.remote_ip))
    Req.Test.stub(Turnstile, fn _ -> flunk("signup burst reached verification") end)
    email = unique_user_email()

    view
    |> form("#registration_form", user: %{email: email})
    |> render_submit(%{"cf-turnstile-response" => "XXXX.DUMMY.TOKEN.XXXX"})

    assert has_element?(view, "#registration-error", "Too many attempts")
    refute Accounts.get_user_by_email(email)
  end

  test "anonymous email requests cannot exhaust valid-link redemption", %{conn: conn} do
    user = user_fixture()
    {token, _} = generate_user_magic_link_token(user)
    {:ok, view, _} = live(conn, ~p"/users/log-in")

    for _ <- 1..5 do
      view |> form("#login_form_magic", user: %{email: user.email}) |> render_submit()
      assert has_element?(view, "#email-sent")
      view |> element("#login-again") |> render_click()
    end

    view |> form("#login_form_magic", user: %{email: user.email}) |> render_submit()
    assert has_element?(view, "#flash-error", "Too many attempts")

    victim = %{build_conn() | remote_ip: {198, 51, 100, 88}}
    response = post(victim, ~p"/users/log-in", %{"user" => %{"token" => token}})
    assert redirected_to(response) == ~p"/"
    assert get_session(response, :user_token)
    refute Accounts.get_user_by_magic_link_token(token)
  end

  test "known and unknown emails share the normalized issuance policy across reconnects", %{
    conn: conn
  } do
    for email <- [user_fixture().email, unique_user_email()] do
      {:ok, view, _} = live(conn, ~p"/users/log-in")

      for _ <- 1..5 do
        view |> form("#login_form_magic", user: %{email: email}) |> render_submit()
        assert has_element?(view, "#email-sent")
        view |> element("#login-again") |> render_click()
      end

      other = %{conn | remote_ip: {198, 51, 100, 89}}
      {:ok, reconnected, _} = live(other, ~p"/users/log-in")

      reconnected
      |> form("#login_form_magic", user: %{email: "  #{String.upcase(email)}  "})
      |> render_submit()

      assert has_element?(reconnected, "#flash-error", "Too many attempts")
      refute has_element?(reconnected, "#email-sent")
      assert has_element?(reconnected, "#login_form_magic")

      reconnected
      |> form("#login_form_magic", user: %{email: unique_user_email()})
      |> render_submit()

      assert has_element?(reconnected, "#email-sent")
      refute has_element?(reconnected, "#flash-error")
    end
  end

  test "an exhausted auth IP stops LiveView submissions before database lookups", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/users/log-in")
    queries = observe_auth_queries()
    view |> form("#login_form_magic", user: %{email: unique_user_email()}) |> render_submit()
    assert Agent.get(queries, & &1) > 0
    view |> element("#login-again") |> render_click()
    Agent.update(queries, fn _ -> 0 end)
    for _ <- 1..19, do: assert(:ok = Admission.check_auth_ip(conn.remote_ip))

    for _ <- 1..50 do
      view |> form("#login_form_magic", user: %{email: unique_user_email()}) |> render_submit()
      assert has_element?(view, "#flash-error", "Too many attempts")
    end

    assert Agent.get(queries, & &1) == 0
  end

  test "HTTP sign-in rejects an exhausted IP before token lookup with Retry-After", %{conn: conn} do
    queries = observe_auth_queries()
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    for _ <- 1..20 do
      assert post(conn, ~p"/users/log-in", %{"user" => %{"token" => token}}).status == 302
    end

    assert Agent.get(queries, & &1) > 0
    Agent.update(queries, fn _ -> 0 end)

    for _ <- 1..50 do
      response = post(conn, ~p"/users/log-in", %{"user" => %{"token" => token}})
      assert response.status == 429
      assert [seconds] = get_resp_header(response, "retry-after")
      assert String.to_integer(seconds) > 0
    end

    assert Agent.get(queries, & &1) == 0
  end

  test "valid credentials still enforce the separate account redemption limit", %{conn: conn} do
    user = user_fixture()
    scope = Scope.for_user(user)
    {token, _} = generate_user_magic_link_token(user)
    for _ <- 1..5, do: assert(:ok = Admission.check_auth_account(scope))

    response = post(conn, ~p"/users/log-in", %{"user" => %{"token" => token}})
    assert response.status == 429
    assert Accounts.get_user_by_magic_link_token(token).id == user.id
    refute get_session(response, :user_token)
  end

  @tag :tmp_dir
  @tag spec: "clay.uploads.hosted_limits"
  test "hosted uploads stop before producing a signed POST", %{conn: conn, tmp_dir: tmp} do
    scope = Scope.for_user(user_fixture())

    Application.put_env(:clay, :hosted, false)
    {:ok, project} = Clay.Projects.create(scope, "Upload", workspace: tmp)
    Application.put_env(:clay, :hosted, true)

    socket = %Phoenix.LiveView.Socket{
      assigns: %{project: project, current_scope: scope, client_ip: conn.remote_ip}
    }

    for _ <- 1..20, do: assert(:ok = Admission.check(:uploads, scope, conn.remote_ip))

    assert {:error, %{reason: reason}, ^socket} =
             Clay.Uploads.presign(%{client_name: "photo.png", client_size: 100}, socket)

    assert reason =~ "Too many attempts"
  end

  @tag spec: "clay.uploads.local_unrestricted"
  test "owner-local upload options bypass RateLimitedUploadWriter while the writer still enforces bursts when hosted is enabled",
       %{conn: conn} do
    scope = Scope.for_user(user_fixture())
    Application.put_env(:clay, :hosted, false)
    options = Clay.Uploads.options(accept: :any)
    refute Keyword.has_key?(options, :writer)

    # RateLimitedUploadWriter itself still enforces upload admission when hosted is enabled.
    Application.put_env(:clay, :hosted, true)
    opts = [scope: scope, ip: conn.remote_ip, view: self()]
    assert {:ok, state} = ClayWeb.RateLimitedUploadWriter.init(opts)
    %{path: path} = ClayWeb.RateLimitedUploadWriter.meta(state)
    assert {:ok, state} = ClayWeb.RateLimitedUploadWriter.write_chunk("photo bytes", state)
    assert {:ok, _} = ClayWeb.RateLimitedUploadWriter.close(state, :done)
    assert File.read!(path) == "photo bytes"
    File.rm!(path)
    for _ <- 1..19, do: assert(:ok = Admission.check(:uploads, scope, conn.remote_ip))
    assert {:error, reason} = ClayWeb.RateLimitedUploadWriter.init(opts)
    assert reason =~ "Too many attempts"
    assert_receive {:upload_rate_limited, {:rate_limited, _}}
  end

  test "owner mode bypasses localhost turns, uploads, and auth rate limiters", %{conn: conn} do
    Application.put_env(:clay, :hosted, false)
    assert Clay.Hosted.owner_mode?()

    user = user_fixture()
    scope = Scope.for_user(user)
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    for _ <- 1..30 do
      assert :ok = Admission.check(:turns, scope, conn.remote_ip)
      assert :ok = Admission.check(:uploads, scope, conn.remote_ip)
      assert :ok = Admission.check(:auth, scope, conn.remote_ip)
      assert :ok = Admission.check_auth_ip(conn.remote_ip)
      assert :ok = Admission.check_auth_account(scope)
      assert :ok = Admission.request_login(user.email, conn.remote_ip)
    end

    for _ <- 1..25 do
      assert post(conn, ~p"/users/log-in", %{"user" => %{"token" => token}}).status == 302
    end

    refute Keyword.has_key?(Clay.Uploads.options(accept: :any), :writer)
  end

  defp observe_auth_queries do
    counter = start_supervised!({Agent, fn -> 0 end})
    handler = "auth-queries-#{System.unique_integer()}"

    :ok =
      :telemetry.attach(handler, [:clay, :repo, :query], &count_auth_query/4, counter)

    on_exit(fn -> :telemetry.detach(handler) end)
    counter
  end

  defp count_auth_query(_event, _measurements, metadata, counter) do
    if metadata.source in ["users", "users_tokens"],
      do: Agent.update(counter, &(&1 + 1))
  end
end
