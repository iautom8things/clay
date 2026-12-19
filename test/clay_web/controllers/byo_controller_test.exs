defmodule ClayWeb.ByoControllerTest do
  # shared: application config byo_kms is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  import Phoenix.LiveViewTest
  alias Clay.{Byo, Usage}
  alias Clay.Byo.OpenRouter

  @key "sk-or-v1-" <> String.duplicate("9e", 32)

  setup :register_and_log_in_user

  # A free account row makes the tenant metered, as every hosted tenant is.
  setup %{scope: scope} do
    now = DateTime.utc_now()
    {:ok, _} = Usage.configure_account(scope.tenant_id, :free, now, DateTime.shift(now, month: 1))
    :ok
  end

  test "the allowance page offers Connect, then Disconnect once a key is stored",
       %{conn: conn, scope: scope} do
    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#byo-connect[action='/byo/openrouter'][method='post']")
    assert has_element?(view, "#byo-openrouter", "Not connected")
    refute has_element?(view, "#byo-disconnect")

    Req.Test.stub(OpenRouter, &Req.Test.json(&1, %{key: @key}))
    {:ok, _} = Byo.connect(scope, "code", "verifier")

    {:ok, view, html} = live(conn, ~p"/usage")
    assert has_element?(view, "#byo-openrouter", "Pays for model use")
    assert has_element?(view, "#byo-disconnect-sheet", "Disconnect OpenRouter?")
    refute has_element?(view, "#byo-connect")
    refute html =~ @key
  end

  test "an unconfigured deployment shows no Connect button", %{conn: conn} do
    previous = Application.fetch_env!(:clay, :byo_kms)
    Application.put_env(:clay, :byo_kms, [])
    on_exit(fn -> Application.put_env(:clay, :byo_kms, previous) end)

    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#byo-openrouter", "Not available here yet")
    refute has_element?(view, "#byo-connect")
  end

  test "connect round trip: the callback must carry this browser's state", %{
    conn: conn,
    scope: scope
  } do
    conn = post(conn, ~p"/byo/openrouter")
    approval = URI.parse(redirected_to(conn, 302))
    assert approval.host == "openrouter.ai"
    query = URI.decode_query(approval.query)
    assert %URI{path: "/byo/openrouter/callback", query: nil} = URI.parse(query["callback_url"])
    assert is_binary(query["state"])
    test = self()

    Req.Test.stub(OpenRouter, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"code_verifier" => verifier} = Jason.decode!(body)
      send(test, {:verifier, verifier})
      Req.Test.json(conn, %{key: @key})
    end)

    forged = get(recycle(conn), ~p"/byo/openrouter/callback?code=abc&state=forged")
    assert redirected_to(forged) == ~p"/usage"
    assert Phoenix.Flash.get(forged.assigns.flash, :error) =~ "didn't connect"
    refute_received {:verifier, _}
    assert Byo.status(scope).provider == nil

    conn = post(recycle(conn), ~p"/byo/openrouter")
    approval = redirected_to(conn, 302)
    callback = openrouter_callback(approval, "abc")
    challenge = URI.decode_query(URI.parse(approval).query)["code_challenge"]
    conn = get(recycle(conn), callback)
    assert redirected_to(conn) == ~p"/usage"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) == "OpenRouter connected"
    assert_received {:verifier, verifier}
    assert OpenRouter.challenge(verifier) == challenge
    assert Byo.status(scope).provider == :openrouter

    replay = get(recycle(conn), callback)
    assert Phoenix.Flash.get(replay.assigns.flash, :error) =~ "didn't connect"

    {:ok, view, _} = live(recycle(conn), ~p"/usage")
    assert has_element?(view, "#byo-disconnect[popovertarget='byo-disconnect-sheet']")
    refute has_element?(view, "[data-confirm]")

    html = view |> element("#byo-disconnect-sheet-confirm") |> render_click()
    assert html =~ "OpenRouter disconnected"
    assert has_element?(view, "#byo-openrouter", "Not connected")
    assert Byo.status(scope).provider == nil
  end

  test "a pending approval belongs to the user who started it", %{conn: conn} do
    conn = post(conn, ~p"/byo/openrouter")
    callback = conn |> redirected_to(302) |> openrouter_callback("abc")
    pending = get_session(conn, :byo_openrouter)
    assert is_binary(pending)
    Req.Test.stub(OpenRouter, &Req.Test.json(&1, %{key: @key}))

    other = Clay.AccountsFixtures.user_fixture()

    conn =
      build_conn()
      |> log_in_user(other)
      |> Plug.Conn.put_session(:byo_openrouter, pending)
      |> get(callback)

    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "didn't connect"
    assert Byo.status(Clay.Accounts.Scope.for_user(other)).provider == nil
  end

  # What OpenRouter redirects to: the callback URL with `code` and the
  # authorize request's unchanged `state` added as query parameters.
  defp openrouter_callback(approval, code) do
    query = approval |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    query["callback_url"]
    |> URI.parse()
    |> URI.append_query(URI.encode_query(code: code, state: query["state"]))
    |> then(&"#{&1.path}?#{&1.query}")
  end
end
