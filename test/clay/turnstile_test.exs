defmodule Clay.TurnstileTest do
  # shared: application config Turnstile is global
  use Clay.TestCase, async: false
  @moduletag area: :runner

  alias Clay.Turnstile

  setup do
    original = Application.get_env(:clay, Turnstile)

    Application.put_env(:clay, Turnstile,
      site_key: "test-site",
      secret_key: "test-secret",
      hostname: "clay.example"
    )

    on_exit(fn -> Application.put_env(:clay, Turnstile, original) end)
    :ok
  end

  test "verification posts the token and secret and requires the action and hostname" do
    Req.Test.expect(Turnstile, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert URI.decode_query(body) == %{"secret" => "test-secret", "response" => "test-token"}
      assert conn.method == "POST"

      Req.Test.json(conn, %{
        success: true,
        action: "founder_reservation",
        hostname: "clay.example"
      })
    end)

    assert :ok = Turnstile.verify("test-token", plug: {Req.Test, Turnstile})
    Req.Test.verify!(Turnstile)
  end

  test "rejected, replayed, wrong-action and wrong-host tokens fail closed" do
    for body <- [
          %{success: false, "error-codes": ["timeout-or-duplicate"]},
          %{success: true, action: "signup", hostname: "clay.example"},
          %{success: true, action: "founder_reservation", hostname: "other.example"},
          %{success: true},
          "invalid response"
        ] do
      Req.Test.stub(Turnstile, &Req.Test.json(&1, body))
      assert {:error, :challenge} = Turnstile.verify("token", plug: {Req.Test, Turnstile})
    end
  end

  test "Cloudflare's always-pass testing response requires its secret and development policy" do
    Req.Test.stub(Turnstile, fn conn ->
      Req.Test.json(conn, %{success: true, metadata: %{result_with_testing_key: true}})
    end)

    assert {:error, :challenge} = Turnstile.verify("token", plug: {Req.Test, Turnstile})

    Application.put_env(:clay, Turnstile,
      site_key: "1x00000000000000000000AA",
      secret_key: "1x0000000000000000000000000000000AA",
      allow_test_keys: true
    )

    assert :ok = Turnstile.verify("token", plug: {Req.Test, Turnstile})
  end

  test "network errors and HTTP errors fail closed" do
    Req.Test.stub(Turnstile, &Req.Test.transport_error(&1, :timeout))
    assert {:error, :challenge} = Turnstile.verify("token", plug: {Req.Test, Turnstile})
    Req.Test.stub(Turnstile, &Plug.Conn.send_resp(&1, 503, "unavailable"))
    assert {:error, :challenge} = Turnstile.verify("token", plug: {Req.Test, Turnstile})
  end

  test "incomplete configuration cannot verify even a successful provider response" do
    Req.Test.stub(Turnstile, fn _conn -> flunk("unavailable verification reached HTTP") end)

    for settings <- [
          [],
          [secret_key: "test-secret"],
          [site_key: "test-site"],
          [site_key: "test-site", secret_key: "test-secret"],
          [site_key: " ", secret_key: "test-secret", hostname: "clay.example"]
        ] do
      Application.put_env(:clay, Turnstile, settings)
      refute Turnstile.available?()
      assert {:error, :challenge} = Turnstile.verify("token", plug: {Req.Test, Turnstile})
    end
  end

  test "production policy rejects testing keys before HTTP even with a matching action and host" do
    Req.Test.stub(Turnstile, fn _conn -> flunk("production testing key reached HTTP") end)

    for {site, secret} <- [
          {"1x00000000000000000000AA", "real-secret"},
          {"real-site", "1x0000000000000000000000000000000AA"}
        ] do
      Application.put_env(:clay, Turnstile,
        site_key: site,
        secret_key: secret,
        hostname: "clay.example",
        allow_test_keys: false
      )

      refute Turnstile.available?()
      assert {:error, :challenge} = Turnstile.verify("token", plug: {Req.Test, Turnstile})
    end
  end

  test "token boundaries reject invalid inputs before HTTP and accept 2048 bytes" do
    owner = self()

    Req.Test.stub(Turnstile, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(owner, {:posted_token, URI.decode_query(body)["response"]})

      Req.Test.json(conn, %{
        success: true,
        action: "founder_reservation",
        hostname: "clay.example"
      })
    end)

    for token <- [nil, "", String.duplicate("t", 2049)] do
      assert {:error, :challenge} = Turnstile.verify(token, plug: {Req.Test, Turnstile})
    end

    refute_received {:posted_token, _}

    boundary = String.duplicate("t", 2048)
    assert :ok = Turnstile.verify(boundary, plug: {Req.Test, Turnstile})
    assert_received {:posted_token, ^boundary}
  end

  test "each protected action verifies its action and sends the client IP" do
    for action <- ~w(signup trial checkout) do
      Req.Test.stub(Turnstile, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert URI.decode_query(body)["remoteip"] == "192.0.2.1"
        Req.Test.json(conn, %{success: true, action: action, hostname: "clay.example"})
      end)

      assert :ok =
               Turnstile.verify("token",
                 action: action,
                 remote_ip: {192, 0, 2, 1},
                 plug: {Req.Test, Turnstile}
               )
    end
  end

  test "the published failure and spent-token testing keys reject admission" do
    for {key, error} <- [
          {"2x0000000000000000000000000000000AA", "invalid-input-response"},
          {"3x0000000000000000000000000000000AA", "timeout-or-duplicate"}
        ] do
      Application.put_env(:clay, Turnstile,
        site_key: "1x00000000000000000000AA",
        secret_key: key,
        allow_test_keys: true
      )

      Req.Test.stub(Turnstile, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert URI.decode_query(body)["secret"] == key
        Req.Test.json(conn, %{"success" => false, "error-codes" => [error]})
      end)

      assert {:error, :challenge} =
               Turnstile.verify("XXXX.DUMMY.TOKEN.XXXX",
                 action: "signup",
                 plug: {Req.Test, Turnstile}
               )
    end
  end
end
