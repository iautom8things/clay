defmodule ClayWeb.ChatGPTControllerTest do
  # shared: application config chatgpt, local, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  import Phoenix.LiveViewTest

  alias Clay.ChatGPT.OAuth
  alias Clay.ChatGPTTokens
  alias Clay.Projects

  @moduletag :tmp_dir

  setup :register_and_log_in_user

  setup %{conn: conn, tmp_dir: tmp_dir} do
    original = Map.new([:local, :chatgpt], &{&1, Application.fetch_env(:clay, &1)})
    Application.put_env(:clay, :local, true)

    Application.put_env(
      :clay,
      :chatgpt,
      Keyword.put(
        Application.get_env(:clay, :chatgpt, []),
        :file,
        Path.join(tmp_dir, "chatgpt.json")
      )
    )

    Req.Test.set_req_test_to_shared()

    on_exit(fn ->
      Req.Test.set_req_test_to_private()

      for {key, value} <- original do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    # Clay Local answers only loopback names.
    %{conn: %{conn | host: "localhost"}}
  end

  test "Clay Local asks for a ChatGPT sign-in, completes it, then offers sign-out", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/")
    assert has_element?(view, "#chatgpt-needed a[href='/usage']")

    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#chatgpt-plan", "Not signed in")
    assert has_element?(view, "#chatgpt-sign-in[action='/chatgpt/sign-in'][method='post']")
    refute has_element?(view, "#usage-offers")

    conn = post(conn, ~p"/chatgpt/sign-in")
    approval = URI.parse(redirected_to(conn, 302))
    assert approval.host == "auth.openai.com"
    query = URI.decode_query(approval.query)
    assert URI.parse(query["redirect_uri"]).path == "/auth/callback"

    forged = get(recycle(conn), ~p"/auth/callback?code=abc&state=forged&client_id=app_1")
    assert redirected_to(forged) == ~p"/usage"
    assert Phoenix.Flash.get(forged.assigns.flash, :error) =~ "didn't finish"

    issuer(query["nonce"])
    callback = ~p"/auth/callback?code=abc&state=#{query["state"]}&client_id=app_1"
    conn = get(recycle(conn), callback)
    assert redirected_to(conn) == ~p"/usage"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) == "Signed in with ChatGPT"

    {:ok, view, html} = live(recycle(conn), ~p"/usage")
    assert has_element?(view, "#chatgpt-plan", "Signed in as owner@example.com")
    assert has_element?(view, "#chatgpt-sign-out[popovertarget='chatgpt-sign-out-sheet']")
    refute has_element?(view, "#chatgpt-new-account")
    refute html =~ "access-1"

    {:ok, projects, _} = live(recycle(conn), ~p"/")
    refute has_element?(projects, "#chatgpt-needed")

    assert view |> element("#chatgpt-sign-out-sheet-confirm") |> render_click() =~
             "Signed out of ChatGPT"

    assert has_element?(view, "#chatgpt-plan", "Sign in again as owner@example.com")

    # Signing in again keeps the account; another account registers a new client.
    again = conn |> recycle() |> post(~p"/chatgpt/sign-in") |> redirected_to(302)
    assert %{"client_id" => "app_1", "login_hint" => "owner@example.com"} = query(again)

    assert has_element?(
             view,
             "#chatgpt-new-account[action='/chatgpt/sign-in?account=new'][method='post']"
           )

    other = conn |> recycle() |> post(~p"/chatgpt/sign-in?account=new") |> redirected_to(302)
    assert %{"client_id" => "dynamic_agent_client"} = query(other)
  end

  test "a sign-in again that comes back as another account says how to switch", %{conn: conn} do
    conn = post(conn, ~p"/chatgpt/sign-in")
    first = query(redirected_to(conn, 302))
    issuer(first["nonce"])
    get(recycle(conn), ~p"/auth/callback?code=abc&state=#{first["state"]}&client_id=app_1")
    {:ok, _} = Clay.ChatGPT.sign_out()

    again = conn |> recycle() |> post(~p"/chatgpt/sign-in") |> redirected_to(302) |> query()
    issuer(again["nonce"], "user-2")
    conn = get(recycle(conn), ~p"/auth/callback?code=abc&state=#{again["state"]}")
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Use a different account"
  end

  # ChatGPT's issuer: a code exchange for app_1 whose ID token names `subject`.
  defp issuer(nonce, subject \\ "user-1") do
    Req.Test.stub(OAuth, fn conn ->
      case conn.request_path do
        "/.well-known/openid-configuration" ->
          Req.Test.json(conn, ChatGPTTokens.discovery("https://auth.openai.com"))

        "/.well-known/jwks.json" ->
          Req.Test.json(conn, ChatGPTTokens.jwks())

        "/oauth/revoke" ->
          Plug.Conn.send_resp(conn, 200, "")

        "/api/accounts/oauth/token" ->
          id_token =
            ChatGPTTokens.id_token(%{
              "iss" => "https://auth.openai.com",
              "aud" => "app_1",
              "sub" => subject,
              "email" => "owner@example.com",
              "nonce" => nonce
            })

          Req.Test.json(conn, %{
            "access_token" => "access-1",
            "refresh_token" => "refresh-1",
            "id_token" => id_token,
            "expires_in" => 3600,
            "scope" => "openid offline_access chatgpt.tokens.use.direct"
          })
      end
    end)
  end

  defp query(url), do: URI.decode_query(URI.parse(url).query)

  test "outside Clay Local there is no ChatGPT sign-in", %{conn: conn} do
    Application.put_env(:clay, :local, false)

    conn = post(conn, ~p"/chatgpt/sign-in")
    assert redirected_to(conn) == ~p"/usage"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "isn't available"

    {:ok, view, _} = live(recycle(conn), ~p"/usage")
    refute has_element?(view, "#chatgpt-plan")
    assert has_element?(view, "#usage-page")
  end

  test "without a sign-in, a design request stays where it was typed and starts no turn", %{
    conn: conn,
    scope: scope,
    tmp_dir: tmp_dir
  } do
    previous = Application.fetch_env(:clay, :workspace)
    Application.put_env(:clay, :workspace, Path.join(tmp_dir, "projects"))

    on_exit(fn ->
      with {:ok, value} <- previous, do: Application.put_env(:clay, :workspace, value)
    end)

    {:ok, home, _} = live(conn, ~p"/")
    assert has_element?(home, "#settings-allowance")

    assert home |> form("#make", text: "A 10 mm cube") |> render_submit() =~
             "Sign in with ChatGPT"

    assert has_element?(home, "#make-text[value='A 10 mm cube']")
    assert Projects.list(scope) == []

    {:ok, project} = Projects.create(scope, "Waiting box")
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")

    assert view |> form("#composer-form", text: "Make it taller") |> render_submit() =~
             "Sign in with ChatGPT"

    assert has_element?(view, "textarea", "Make it taller")
    assert Clay.Agent.status(project.id) == :idle
    refute Enum.any?(Clay.Chat.history(project, 50), &(&1["kind"] == "user"))
  end
end
