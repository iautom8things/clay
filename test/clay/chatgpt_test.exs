defmodule Clay.ChatGPTTest do
  # shared: application config chatgpt, local is global
  use Clay.TestCase, async: false
  @moduletag area: :agent

  alias Clay.ChatGPT
  alias Clay.ChatGPT.OAuth
  alias Clay.ChatGPTTokens

  @moduletag :tmp_dir
  @issuer "https://auth.openai.com"
  @redirect "http://127.0.0.1:4747/auth/callback"
  @plan_scope "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"

  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_all_env(:clay) |> Keyword.take([:local, :chatgpt])
    file = Path.join(tmp_dir, "local/chatgpt.json")
    Application.put_env(:clay, :local, true)

    Application.put_env(
      :clay,
      :chatgpt,
      Keyword.put(Application.get_env(:clay, :chatgpt, []), :file, file)
    )

    # The stubs are read by the ChatGPT process, not the test.
    Req.Test.set_req_test_to_shared()

    on_exit(fn ->
      Req.Test.set_req_test_to_private()

      for key <- [:local, :chatgpt] do
        case previous[key] do
          nil -> Application.delete_env(:clay, key)
          value -> Application.put_env(:clay, key, value)
        end
      end
    end)

    %{token_file: file}
  end

  test "first sign-in registers a client for this host, exchanges the code with PKCE and verifies the account",
       %{token_file: file} do
    assert ChatGPT.status() == %{available?: true, signed_in?: false, account: nil}
    assert {:error, :signed_out} = ChatGPT.access_token()

    {:ok, url} = ChatGPT.authorize(@redirect)
    query = query(url)
    assert String.starts_with?(url, @issuer <> "/api/accounts/authorize?")
    assert query["client_id"] == "dynamic_agent_client"
    assert query["agent_name_hint"] == "Clay"
    assert "urn:uuid:" <> _ = host_id = query["ext_agent_host_id"]
    assert query["redirect_uri"] == @redirect
    assert query["scope"] == @plan_scope
    assert query["resource"] == "https://api.openai.com/v1"
    assert query["code_challenge_method"] == "S256"
    assert is_binary(query["nonce"]) and is_binary(query["state"])

    issuer(grant("access-1", "refresh-1", query["nonce"]))

    assert {:error, :invalid_state} =
             ChatGPT.complete(%{"state" => "forged", "code" => "c", "client_id" => "app_1"})

    refute_received {:issuer, _, _}

    params = %{"state" => query["state"], "code" => "code-1", "client_id" => "app_1"}
    assert :ok = ChatGPT.complete(params)
    assert_received {:issuer, "/api/accounts/oauth/token", form}
    assert form["grant_type"] == "authorization_code"
    assert form["client_id"] == "app_1"
    assert form["redirect_uri"] == @redirect
    assert form["resource"] == "https://api.openai.com/v1"
    challenge = :crypto.hash(:sha256, form["code_verifier"]) |> Base.url_encode64(padding: false)
    assert challenge == query["code_challenge"]
    assert_received {:issuer, "/.well-known/jwks.json", _}

    assert {:error, :invalid_state} = ChatGPT.complete(params)

    assert ChatGPT.status() == %{
             available?: true,
             signed_in?: true,
             account: %{email: "owner@example.com"}
           }

    assert {:ok, "access-1"} = ChatGPT.access_token()
    assert File.stat!(file).mode |> Bitwise.band(0o777) == 0o600

    assert %{
             "host_id" => ^host_id,
             "client_id" => "app_1",
             "subject" => "user-1",
             "email" => "owner@example.com",
             "scope" => @plan_scope,
             "id_token" => "ey" <> _
           } = Jason.decode!(File.read!(file))
  end

  test "signing in again reuses the issued client and host, and refuses a different client",
       %{token_file: file} do
    registered(file)

    {:ok, url} = ChatGPT.authorize(@redirect)
    query = query(url)

    assert Map.take(query, ~w(client_id ext_agent_host_id id_token_hint login_hint)) == %{
             "client_id" => "app_1",
             "ext_agent_host_id" => "urn:uuid:host",
             "id_token_hint" => "previous-id-token",
             "login_hint" => "owner@example.com"
           }

    refute Map.has_key?(query, "agent_name_hint")

    issuer(grant("access-2", "refresh-2", query["nonce"]))

    assert {:error, :client_mismatch} =
             ChatGPT.complete(%{"state" => query["state"], "code" => "c", "client_id" => "app_2"})

    refute_received {:issuer, "/api/accounts/oauth/token", _}

    {:ok, url} = ChatGPT.authorize(@redirect)
    query = query(url)
    issuer(grant("access-2", "refresh-2", query["nonce"]))

    # The callback may leave the client out when signing in again.
    assert :ok = ChatGPT.complete(%{"state" => query["state"], "code" => "c"})
    assert_received {:issuer, "/api/accounts/oauth/token", %{"client_id" => "app_1"}}
    assert {:ok, "access-2"} = ChatGPT.access_token()
  end

  test "signing in on top of a live session saves the new one, then revokes the old", %{
    token_file: file
  } do
    sign_in(file, expires_in: 3600)
    test = self()

    for {account, client_id, access, refresh} <- [
          {:saved, "app_1", "access-2", "refresh-2"},
          {:new, "app_2", "access-3", "refresh-3"}
        ] do
      old = Jason.decode!(File.read!(file))
      {:ok, url} = ChatGPT.authorize(@redirect, account)
      query = query(url)

      # The old session is revoked only once the new one is on disk.
      issuer(grant(access, refresh, query["nonce"]),
        revoke: fn conn ->
          send(test, {:stored_at_revoke, Jason.decode!(File.read!(file))["refresh_token"]})
          Plug.Conn.send_resp(conn, 200, "")
        end
      )

      params = %{"state" => query["state"], "code" => "c", "client_id" => client_id}
      assert :ok = ChatGPT.complete(params)

      assert_received {:issuer, "/oauth/revoke", form}

      # Each session is revoked with the client it was issued to.
      assert form == %{
               "token" => old["refresh_token"],
               "token_type_hint" => "refresh_token",
               "client_id" => old["client_id"]
             }

      assert_received {:stored_at_revoke, ^refresh}
      assert {:ok, ^access} = ChatGPT.access_token()
    end
  end

  test "signing in again with the refresh token already stored revokes nothing", %{
    token_file: file
  } do
    sign_in(file, expires_in: 3600)
    {:ok, url} = ChatGPT.authorize(@redirect)
    query = query(url)
    issuer(grant("access-2", "refresh-1", query["nonce"]))

    assert :ok = ChatGPT.complete(%{"state" => query["state"], "code" => "c"})
    refute_received {:issuer, "/oauth/revoke", _}
    assert {:ok, "access-2"} = ChatGPT.access_token()
  end

  test "signing in again as another account is refused and its grant revoked", %{
    token_file: file
  } do
    registered(file)
    {:ok, url} = ChatGPT.authorize(@redirect)
    query = query(url)
    issuer(grant("access-2", "refresh-2", query["nonce"], %{"sub" => "user-2"}))

    assert {:error, :account_mismatch} =
             ChatGPT.complete(%{"state" => query["state"], "code" => "c", "client_id" => "app_1"})

    assert_received {:issuer, "/oauth/revoke", %{"token" => "refresh-2", "client_id" => "app_1"}}
    refute ChatGPT.status().signed_in?
    assert %{"subject" => "user-1"} = stored = Jason.decode!(File.read!(file))
    refute Map.has_key?(stored, "access_token")

    # Another account registers a new client, which replaces the saved one.
    {:ok, url} = ChatGPT.authorize(@redirect, :new)
    query = query(url)
    assert query["client_id"] == "dynamic_agent_client"
    assert query["ext_agent_host_id"] == "urn:uuid:host"
    issuer(grant("access-3", "refresh-3", query["nonce"], %{"sub" => "user-2"}))

    assert :ok =
             ChatGPT.complete(%{"state" => query["state"], "code" => "c", "client_id" => "app_2"})

    assert %{"client_id" => "app_2", "subject" => "user-2"} = Jason.decode!(File.read!(file))
  end

  test "an ID token the issuer's JWKS doesn't verify for this attempt is refused and revoked" do
    for claims <- [
          %{"nonce" => "replayed"},
          %{"aud" => "app_other"},
          %{"iss" => "https://issuer.example"},
          %{"exp" => System.os_time(:second) - 120}
        ] do
      {:ok, url} = ChatGPT.authorize(@redirect)
      query = query(url)
      issuer(grant("access-1", "refresh-1", query["nonce"], claims))

      assert {:error, :invalid_id_token} =
               ChatGPT.complete(%{
                 "state" => query["state"],
                 "code" => "c",
                 "client_id" => "app_1"
               })

      assert_received {:issuer, "/oauth/revoke", %{"token" => "refresh-1"}}
      refute ChatGPT.status().signed_in?
    end
  end

  test "the token file is written through a fresh temporary file, never a link left there", %{
    token_file: file
  } do
    elsewhere = Path.join(Path.dirname(file), "elsewhere")
    File.mkdir_p!(Path.dirname(file))
    File.write!(elsewhere, "")
    File.ln_s!(elsewhere, file <> ".tmp")

    {:ok, _url} = ChatGPT.authorize(@redirect)

    assert File.read!(elsewhere) == ""
    assert %{"host_id" => "urn:uuid:" <> _} = Jason.decode!(File.read!(file))
    assert File.stat!(file).mode |> Bitwise.band(0o777) == 0o600
  end

  test "a directory left at the token file's name gives way to the file", %{token_file: file} do
    File.mkdir_p!(Path.join(file, "planted"))

    assert {:ok, _url} = ChatGPT.authorize(@redirect)
    assert %{"host_id" => "urn:uuid:" <> _} = Jason.decode!(File.read!(file))
  end

  test "a locked folder left at the token file's name or its temporary name gives way",
       %{token_file: file} do
    for path <- [file, file <> ".tmp"], do: lock_folder(path)

    assert {:ok, _url} = ChatGPT.authorize(@redirect)
    assert %{"host_id" => "urn:uuid:" <> _} = Jason.decode!(File.read!(file))
    refute File.exists?(file <> ".tmp")
  end

  test "a grant without plan usage is refused and revoked; a denied consent signs nobody in" do
    {:ok, url} = ChatGPT.authorize(@redirect)
    query = query(url)

    issuer(fn conn, params ->
      grant(conn, params, "access-1", "refresh-1", query["nonce"], %{}, "openid profile")
    end)

    assert {:error, :no_plan_usage} =
             ChatGPT.complete(%{"state" => query["state"], "code" => "c", "client_id" => "app_1"})

    assert_receive {:issuer, "/oauth/revoke", %{"token" => "refresh-1", "client_id" => "app_1"}}
    refute ChatGPT.status().signed_in?

    {:ok, url} = ChatGPT.authorize(@redirect)

    assert {:error, :denied} =
             ChatGPT.complete(%{"state" => query(url)["state"], "error" => "access_denied"})

    refute ChatGPT.status().signed_in?
  end

  test "a token close to expiry renews once, even for concurrent turns, and rotates", %{
    token_file: file
  } do
    sign_in(file, expires_in: 60)
    test = self()

    Req.Test.stub(OAuth, fn conn ->
      send(test, {:refresh, form(conn)})
      Req.Test.json(conn, token("access-2", "refresh-2"))
    end)

    results =
      1..4
      |> Task.async_stream(fn _ -> ChatGPT.access_token() end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert results == List.duplicate({:ok, "access-2"}, 4)
    assert_received {:refresh, form}
    refute_received {:refresh, _}
    assert form["grant_type"] == "refresh_token"
    assert form["refresh_token"] == "refresh-1"
    assert form["client_id"] == "app_1"
    assert %{"refresh_token" => "refresh-2"} = Jason.decode!(File.read!(file))
  end

  test "a refresh response without scope keeps the granted plan usage and the sign-in's ID token",
       %{token_file: file} do
    sign_in(file, expires_in: 60)

    Req.Test.stub(OAuth, fn conn ->
      Req.Test.json(conn, Map.delete(token("access-2", "refresh-2"), "scope"))
    end)

    assert {:ok, "access-2"} = ChatGPT.access_token()
    assert ChatGPT.status().signed_in?

    assert %{"scope" => @plan_scope, "id_token" => "previous-id-token"} =
             Jason.decode!(File.read!(file))
  end

  test "a malformed token file reads as signed out or due for renewal, never a crash", %{
    token_file: file
  } do
    sign_in(file, expires_in: 3600)
    stored = Jason.decode!(File.read!(file))

    File.write!(file, Jason.encode!(Map.delete(stored, "expires_at")))
    assert {:error, :signed_out} = ChatGPT.access_token()

    File.write!(file, Jason.encode!(%{stored | "expires_at" => 0, "earliest_refresh_at" => nil}))
    Req.Test.stub(OAuth, &Req.Test.json(&1, token("access-2", "refresh-2")))
    assert {:ok, "access-2"} = ChatGPT.access_token()
  end

  test "only the newest pending sign-ins are kept" do
    {:ok, first} = ChatGPT.authorize(@redirect)
    for _ <- 1..8, do: {:ok, _} = ChatGPT.authorize(@redirect)
    Req.Test.stub(OAuth, fn _conn -> flunk("exchanged an evicted sign-in") end)

    assert {:error, :invalid_state} =
             ChatGPT.complete(%{
               "state" => query(first)["state"],
               "code" => "c",
               "client_id" => "a"
             })
  end

  test "a token renews only after earliest_refresh_at", %{token_file: file} do
    sign_in(file, expires_in: 600, earliest_refresh_at: System.os_time(:second) + 300)
    Req.Test.stub(OAuth, fn _conn -> flunk("refreshed before earliest_refresh_at") end)
    assert {:ok, "access-1"} = ChatGPT.access_token()
  end

  test "a refused renewal ends the session but keeps the registration for the next sign-in", %{
    token_file: file
  } do
    for error <- ~w(refresh_token_reused invalid_grant) do
      sign_in(file, expires_in: 0)

      Req.Test.stub(OAuth, fn conn ->
        conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"error" => error})
      end)

      assert {:error, :signed_out} = ChatGPT.access_token()
      refute ChatGPT.status().signed_in?

      assert Jason.decode!(File.read!(file)) == %{
               "host_id" => "urn:uuid:host",
               "client_id" => "app_1",
               "subject" => "user-1",
               "email" => "owner@example.com",
               "id_token" => "previous-id-token"
             }

      {:ok, url} = ChatGPT.authorize(@redirect)
      assert %{"client_id" => "app_1", "id_token_hint" => "previous-id-token"} = query(url)
    end
  end

  test "a renewal that drops plan usage ends the session at once and revokes its grant", %{
    token_file: file
  } do
    test = self()

    # Rotated: the new refresh token is revoked. Not rotated: the one Clay sent.
    for {refresh, revoked} <- [{"refresh-2", "refresh-2"}, {nil, "refresh-1"}] do
      sign_in(file, expires_in: 0)

      # The revocation answers only once the turn has its answer: it runs on its own.
      issuer(
        fn conn, _params ->
          Req.Test.json(conn, %{token("access-2", refresh) | "scope" => "openid profile"})
        end,
        revoke: fn conn ->
          send(test, {:revoking, self()})

          receive do
            :answer ->
              Plug.Conn.send_resp(conn, 200, "")
          after
            to_timeout(second: 5) ->
              send(test, :renewal_waited_on_the_revocation)
              Plug.Conn.send_resp(conn, 503, "")
          end
        end
      )

      assert {:error, :signed_out} = ChatGPT.access_token()
      assert_received {:issuer, "/api/accounts/oauth/token", %{"refresh_token" => "refresh-1"}}
      assert_receive {:revoking, revocation}
      send(revocation, :answer)
      assert_received {:issuer, "/oauth/revoke", %{"token" => ^revoked, "client_id" => "app_1"}}
      refute_received :renewal_waited_on_the_revocation
      refute ChatGPT.status().signed_in?
      assert %{"client_id" => "app_1"} = stored = Jason.decode!(File.read!(file))
      refute Map.has_key?(stored, "access_token")
      refute Map.has_key?(stored, "refresh_token")
    end
  end

  test "an issuer that no longer knows the client gets a new registration next time", %{
    token_file: file
  } do
    sign_in(file, expires_in: 0)

    Req.Test.stub(OAuth, fn conn ->
      conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{"error" => "invalid_client"})
    end)

    assert {:error, :signed_out} = ChatGPT.access_token()
    assert Jason.decode!(File.read!(file)) == %{"host_id" => "urn:uuid:host"}

    {:ok, url} = ChatGPT.authorize(@redirect)
    assert %{"client_id" => "dynamic_agent_client"} = query(url)
  end

  test "an unreachable or rate-limiting issuer keeps the session: a valid token stays in use",
       %{token_file: file} do
    for stub <- [
          &Req.Test.transport_error(&1, :econnrefused),
          &(&1 |> Plug.Conn.put_status(429) |> Req.Test.json(%{"error" => "slow_down"}))
        ] do
      Req.Test.stub(OAuth, stub)

      sign_in(file, expires_in: 300)
      assert {:ok, "access-1"} = ChatGPT.access_token()

      # An expired token can't be used, but the session can still renew later.
      sign_in(file, expires_in: 0)
      assert {:error, :unavailable} = ChatGPT.access_token()
      assert ChatGPT.status().signed_in?
      assert %{"refresh_token" => "refresh-1"} = Jason.decode!(File.read!(file))
    end
  end

  test "signed in means a turn can get a token: renewable, or with time left", %{
    token_file: file
  } do
    sign_in(file, expires_in: 0)
    assert ChatGPT.status().signed_in?

    stored = Jason.decode!(File.read!(file))
    File.write!(file, Jason.encode!(Map.delete(stored, "refresh_token")))
    refute ChatGPT.status().signed_in?

    later = System.os_time(:second) + 600

    File.write!(
      file,
      Jason.encode!(%{Map.delete(stored, "refresh_token") | "expires_at" => later})
    )

    assert ChatGPT.status().signed_in?
  end

  test "a refused token is renewed at once, unless another turn already replaced it", %{
    token_file: file
  } do
    test = self()

    stub = fn reply ->
      Req.Test.stub(OAuth, fn conn ->
        send(test, {:refresh, form(conn)})
        reply.(conn)
      end)
    end

    refuse = fn token ->
      ChatGPT.refused(token)
      _ = :sys.get_state(ChatGPT)
      Jason.decode!(File.read!(file))
    end

    # A turn's token that a renewal already replaced: nothing to do.
    sign_in(file, expires_in: 3600)
    stub.(&Plug.Conn.send_resp(&1, 500, ""))
    assert %{"access_token" => "access-1"} = refuse.("access-0")
    refute_received {:refresh, _}

    # The stored token, refused: renewed, even before earliest_refresh_at.
    sign_in(file, expires_in: 3600, earliest_refresh_at: System.os_time(:second) + 1800)
    stub.(&Req.Test.json(&1, token("access-2", "refresh-2")))
    assert %{"access_token" => "access-2"} = refuse.("access-1")
    assert_received {:refresh, %{"refresh_token" => "refresh-1"}}

    # Refused with its session: signed out, registration kept.
    sign_in(file, expires_in: 3600)
    stub.(&(&1 |> Plug.Conn.put_status(400) |> Req.Test.json(%{"error" => "invalid_grant"})))
    assert %{"client_id" => "app_1"} = stored = refuse.("access-1")
    refute Map.has_key?(stored, "access_token")
    refute ChatGPT.status().signed_in?
  end

  test "sign-out revokes at the published endpoint and keeps only the registration", %{
    token_file: file
  } do
    sign_in(file, expires_in: 3600)
    issuer(fn conn, _params -> flunk("token request #{conn.request_path}") end)

    assert {:ok, :revoked} = ChatGPT.sign_out()
    assert_received {:issuer, "/oauth/revoke", form}

    assert form == %{
             "token" => "refresh-1",
             "token_type_hint" => "refresh_token",
             "client_id" => "app_1"
           }

    assert Jason.decode!(File.read!(file)) == %{
             "host_id" => "urn:uuid:host",
             "client_id" => "app_1",
             "subject" => "user-1",
             "email" => "owner@example.com"
           }

    assert %{signed_in?: false, account: %{email: "owner@example.com"}} = ChatGPT.status()
  end

  test "a refused revocation, or one at another origin, still forgets the tokens and says so", %{
    token_file: file
  } do
    test = self()

    for {revocation_endpoint, status} <- [
          {@issuer <> "/oauth/revoke", 503},
          {"https://revoke.example/oauth/revoke", 200}
        ] do
      sign_in(file, expires_in: 3600)

      Req.Test.stub(OAuth, fn
        %{request_path: "/.well-known/openid-configuration"} = conn ->
          configuration = ChatGPTTokens.discovery(@issuer)
          Req.Test.json(conn, %{configuration | "revocation_endpoint" => revocation_endpoint})

        conn ->
          send(test, {:revoke, conn.host})
          Plug.Conn.send_resp(conn, status, "")
      end)

      assert {:ok, :not_revoked} = ChatGPT.sign_out()
      refute Map.has_key?(Jason.decode!(File.read!(file)), "refresh_token")
    end

    assert_received {:revoke, "auth.openai.com"}
    refute_received {:revoke, "revoke.example"}
  end

  test "signing out with nothing stored says there was nothing to revoke" do
    Req.Test.stub(OAuth, &flunk("revoked through #{&1.request_path}"))
    assert {:ok, :nothing_to_revoke} = ChatGPT.sign_out()
  end

  test "Clay on the Mac and an unconfigured file offer no sign-in" do
    configured = Application.get_env(:clay, :chatgpt)

    for {local?, chatgpt} <- [{false, configured}, {true, Keyword.delete(configured, :file)}] do
      Application.put_env(:clay, :local, local?)
      Application.put_env(:clay, :chatgpt, chatgpt)
      assert ChatGPT.status() == %{available?: false, signed_in?: false, account: nil}
      assert {:error, :not_offered} = ChatGPT.authorize(@redirect)
      assert {:error, :not_offered} = ChatGPT.access_token()
      assert {:error, :not_offered} = ChatGPT.sign_out()
    end
  end

  test "refused and cross-origin revocations return revoke_failed" do
    for {endpoint, status} <- [
          {@issuer <> "/oauth/revoke", 503},
          {"https://other.test/revoke", 200}
        ] do
      Req.Test.stub(OAuth, fn conn ->
        case conn.request_path do
          "/.well-known/openid-configuration" ->
            Req.Test.json(conn, %{"revocation_endpoint" => endpoint})

          "/oauth/revoke" ->
            Plug.Conn.send_resp(conn, status, "")
        end
      end)

      assert {:error, :revoke_failed} = OAuth.revoke("refresh", "client")
    end
  end

  # The issuer at auth.openai.com: discovery, JWKS and revocation (`:revoke`
  # answers it), and `token` at the token endpoint. Every request reaches the
  # test as {:issuer, path, params}.
  defp issuer(token, opts \\ []) do
    test = self()
    revoke = Keyword.get(opts, :revoke, &Plug.Conn.send_resp(&1, 200, ""))

    Req.Test.stub(OAuth, fn conn ->
      params = form(conn)
      send(test, {:issuer, conn.request_path, params})

      case conn.request_path do
        "/.well-known/openid-configuration" ->
          Req.Test.json(conn, ChatGPTTokens.discovery(@issuer))

        "/.well-known/jwks.json" ->
          Req.Test.json(conn, ChatGPTTokens.jwks())

        "/oauth/revoke" ->
          revoke.(conn)

        "/api/accounts/oauth/token" ->
          token.(conn, params)
      end
    end)
  end

  # A token response for a code exchange, with an ID token for `nonce`.
  defp grant(access, refresh, nonce, claims \\ %{}),
    do: &grant(&1, &2, access, refresh, nonce, claims, @plan_scope)

  defp grant(conn, params, access, refresh, nonce, claims, scope) do
    id_token =
      %{
        "iss" => @issuer,
        "aud" => params["client_id"],
        "sub" => "user-1",
        "email" => "owner@example.com",
        "nonce" => nonce
      }
      |> Map.merge(claims)
      |> ChatGPTTokens.id_token()

    Req.Test.json(conn, %{token(access, refresh) | "id_token" => id_token, "scope" => scope})
  end

  # The registration a first sign-in saved, signed out since.
  defp registered(file) do
    File.mkdir_p!(Path.dirname(file))

    File.write!(
      file,
      Jason.encode!(%{
        "host_id" => "urn:uuid:host",
        "client_id" => "app_1",
        "subject" => "user-1",
        "email" => "owner@example.com",
        "id_token" => "previous-id-token"
      })
    )
  end

  defp sign_in(file, opts) do
    now = System.os_time(:second)
    registered(file)
    stored = file |> File.read!() |> Jason.decode!()

    File.write!(
      file,
      Jason.encode!(
        Map.merge(stored, %{
          "access_token" => "access-1",
          "refresh_token" => "refresh-1",
          "scope" => @plan_scope,
          "expires_at" => now + opts[:expires_in],
          "earliest_refresh_at" => opts[:earliest_refresh_at] || now
        })
      )
    )
  end

  defp token(access, refresh) do
    %{
      "access_token" => access,
      "refresh_token" => refresh,
      "id_token" => "refreshed-id-token",
      "token_type" => "Bearer",
      "expires_in" => 3600,
      "scope" => @plan_scope
    }
  end

  defp form(conn) do
    {:ok, body, _conn} = Plug.Conn.read_body(conn)
    URI.decode_query(body)
  end

  defp query(url), do: URI.decode_query(URI.parse(url).query)

  # What a turn's `mkdir -p path/nested; chmod 0 path/nested path` leaves.
  defp lock_folder(path) do
    nested = Path.join(path, "nested")
    File.mkdir_p!(nested)
    for folder <- [nested, path], do: File.chmod!(folder, 0)
    on_exit(fn -> for folder <- [path, nested], do: File.chmod(folder, 0o700) end)
  end
end
