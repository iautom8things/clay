defmodule Clay.ByoTest do
  # shared: application config byo_kms, hosted is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  import Clay.AccountsFixtures
  import ExUnit.CaptureLog
  alias Clay.Accounts.Scope
  alias Clay.Byo
  alias Clay.Byo.{Credential, Envelope, Kms, OpenRouter, Seal}

  @key "sk-or-v1-" <> String.duplicate("3c", 32)

  setup do
    %{scope: Scope.for_user(user_fixture())}
  end

  describe "PKCE exchange" do
    test "posts the code with its verifier and S256, then stores only ciphertext", %{scope: scope} do
      {:ok, %{url: url, verifier: verifier, state: state}} =
        Byo.authorize(scope, "https://clay.test/callback")

      query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert String.starts_with?(url, "https://openrouter.ai/auth?")
      assert query["code_challenge"] == OpenRouter.challenge(verifier)
      assert query["code_challenge_method"] == "S256"
      assert query["callback_url"] == "https://clay.test/callback"
      assert query["state"] == state
      assert byte_size(state) >= 32
      refute url =~ verifier

      test = self()

      Req.Test.stub(OpenRouter, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:exchange, conn.request_path, Jason.decode!(body)})
        Req.Test.json(conn, %{key: @key, user_id: "user_fixture"})
      end)

      log =
        with_debug_log(fn ->
          assert {:ok, %Credential{}} = Byo.connect(scope, "code-123", verifier)
        end)

      assert_received {:exchange, "/api/v1/auth/keys",
                       %{
                         "code" => "code-123",
                         "code_verifier" => ^verifier,
                         "code_challenge_method" => "S256"
                       }}

      refute log =~ @key
      refute log =~ verifier

      %{rows: [[ciphertext, wrapped]]} =
        Repo.query!("SELECT ciphertext, wrapped_key FROM byo_credentials WHERE tenant_id = $1", [
          Ecto.UUID.dump!(scope.tenant_id)
        ])

      refute :binary.match(ciphertext <> wrapped, @key) != :nomatch
      refute :binary.match(ciphertext, "sk-or-") != :nomatch
      assert %{provider: :openrouter, connected_at: %DateTime{}} = Byo.status(scope)
    end

    test "refused codes and malformed keys store nothing", %{scope: scope} do
      for {response, reason} <- [
            {fn conn -> conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{error: "bad"}) end,
             :exchange_refused},
            {fn conn -> Req.Test.json(conn, %{key: "not-an-openrouter-key"}) end,
             :exchange_failed},
            {fn conn -> Req.Test.transport_error(conn, :econnrefused) end, :exchange_failed}
          ] do
        Req.Test.stub(OpenRouter, response)
        assert {:error, ^reason} = Byo.connect(scope, "code", "verifier")
      end

      assert Byo.status(scope).provider == nil
    end

    test "an unconfigured key service or gateway key refuses before contacting OpenRouter",
         %{scope: scope} do
      for {key, value} <- [byo_kms: [], byo_gateway_public_key: nil] do
        previous = Application.fetch_env!(:clay, key)
        Application.put_env(:clay, key, value)

        try do
          refute Byo.available?()
          assert {:error, :byo_unavailable} = Byo.authorize(scope, "https://clay.test/cb")
          assert {:error, :byo_unavailable} = Byo.connect(scope, "code", "verifier")
        after
          Application.put_env(:clay, key, previous)
        end
      end
    end
  end

  describe "envelope encryption" do
    test "binds the ciphertext to its tenant" do
      tenant = Ecto.UUID.generate()
      {:ok, sealed} = Envelope.encrypt(@key, tenant, :openrouter)

      credential =
        struct(Credential, Map.merge(sealed, %{tenant_id: tenant, provider: :openrouter}))

      assert {:ok, @key} = Envelope.decrypt(credential)
      <<first, rest::binary>> = credential.ciphertext
      tampered = <<Bitwise.bxor(first, 1), rest::binary>>

      assert {:error, :credential_corrupt} =
               Envelope.decrypt(%{credential | ciphertext: tampered})

      assert {:error, :credential_corrupt} =
               Envelope.decrypt(%{credential | ciphertext: <<0, 1>>})

      assert {:error, :kms_denied} =
               Envelope.decrypt(%{credential | tenant_id: Ecto.UUID.generate()})
    end

    test "the local key service is refused in hosted mode" do
      Application.put_env(:clay, :hosted, true)
      on_exit(fn -> Application.put_env(:clay, :hosted, false) end)
      refute Kms.configured?()

      assert {:error, :kms_unavailable} =
               Envelope.encrypt(@key, Ecto.UUID.generate(), :openrouter)
    end

    test "AWS KMS refuses malformed key generation and decryption responses" do
      options = [
        key_id: "alias/clay-byo",
        region: "us-east-1",
        credentials: [access_key_id: "AKIDFIXTURE", secret_access_key: "fixture"],
        request_options: [plug: {Req.Test, Clay.Byo.Kms.Aws}]
      ]

      for body <- [
            %{},
            %{"Plaintext" => "not base64", "CiphertextBlob" => "wrapped", "KeyId" => "arn"}
          ] do
        Req.Test.stub(Clay.Byo.Kms.Aws, fn conn -> Req.Test.json(conn, body) end)
        assert {:error, :kms_invalid_response} = Clay.Byo.Kms.Aws.generate_data_key(%{}, options)
        assert {:error, :kms_invalid_response} = Clay.Byo.Kms.Aws.decrypt("wrapped", %{}, options)
      end
    end

    test "AWS KMS requests are signed, carry the encryption context and decode data keys" do
      test = self()
      plaintext = :crypto.strong_rand_bytes(32)

      Req.Test.stub(Clay.Byo.Kms.Aws, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        [target] = Plug.Conn.get_req_header(conn, "x-amz-target")
        [authorization] = Plug.Conn.get_req_header(conn, "authorization")
        send(test, {:kms, target, authorization, Jason.decode!(body)})

        Req.Test.json(conn, %{
          "Plaintext" => Base.encode64(plaintext),
          "CiphertextBlob" => Base.encode64("wrapped"),
          "KeyId" => "arn:aws:kms:us-east-1:000000000000:key/fixture"
        })
      end)

      options = [
        key_id: "alias/clay-byo",
        region: "us-east-1",
        credentials: [access_key_id: "AKIDFIXTURE", secret_access_key: "fixture"],
        request_options: [plug: {Req.Test, Clay.Byo.Kms.Aws}]
      ]

      context = %{"tenant_id" => "t"}

      assert {:ok, %{plaintext: ^plaintext, wrapped: "wrapped"}} =
               Kms.Aws.generate_data_key(context, options)

      assert_received {:kms, "TrentService.GenerateDataKey", "AWS4-HMAC-SHA256 " <> signed,
                       %{"KeySpec" => "AES_256", "EncryptionContext" => ^context}}

      assert signed =~ "/us-east-1/kms/aws4_request"
      assert {:ok, ^plaintext} = Kms.Aws.decrypt("wrapped", context, options)

      assert_received {:kms, "TrentService.Decrypt", _,
                       %{"CiphertextBlob" => "d3JhcHBlZA==", "EncryptionContext" => ^context}}

      Req.Test.stub(Clay.Byo.Kms.Aws, &Plug.Conn.send_resp(&1, 400, "{}"))
      assert {:error, :kms_denied} = Kms.Aws.decrypt("wrapped", context, options)
    end

    test "decrypts under the key that wrapped the row after the configured key changes" do
      test = self()
      data_key = :crypto.strong_rand_bytes(32)
      old = "arn:aws:kms:us-east-1:000000000000:key/old"

      Req.Test.stub(Clay.Byo.Kms.Aws, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:key_id, Jason.decode!(body)["KeyId"]})

        Req.Test.json(conn, %{
          "Plaintext" => Base.encode64(data_key),
          "CiphertextBlob" => Base.encode64("wrapped"),
          "KeyId" => old
        })
      end)

      aws = [
        adapter: Clay.Byo.Kms.Aws,
        key_id: "alias/clay-byo",
        region: "us-east-1",
        credentials: [access_key_id: "AKIDFIXTURE", secret_access_key: "fixture"],
        request_options: [plug: {Req.Test, Clay.Byo.Kms.Aws}]
      ]

      previous = Application.fetch_env!(:clay, :byo_kms)
      on_exit(fn -> Application.put_env(:clay, :byo_kms, previous) end)
      Application.put_env(:clay, :byo_kms, aws)

      tenant = Ecto.UUID.generate()
      {:ok, sealed} = Envelope.encrypt(@key, tenant, :openrouter)
      assert sealed.kms_key_id == old

      Application.put_env(:clay, :byo_kms, Keyword.put(aws, :key_id, "alias/rotated"))

      credential =
        struct(Credential, Map.merge(sealed, %{tenant_id: tenant, provider: :openrouter}))

      assert {:ok, @key} = Envelope.decrypt(credential)
      <<first, rest::binary>> = credential.ciphertext
      tampered = <<Bitwise.bxor(first, 1), rest::binary>>

      assert {:error, :credential_corrupt} =
               Envelope.decrypt(%{credential | ciphertext: tampered})

      assert {:error, :credential_corrupt} =
               Envelope.decrypt(%{credential | ciphertext: <<0, 1>>})

      assert_received {:key_id, "alias/clay-byo"}
      assert_received {:key_id, ^old}
    end
  end

  describe "session delivery" do
    test "seals to one session and opens only with the gateway's key" do
      session = Ecto.UUID.generate()
      {:ok, sealed} = Seal.seal(@key, session)

      refute :binary.match(sealed, @key) != :nomatch
      assert {:ok, @key} = Seal.open(sealed, session)
      assert {:error, :credential_unavailable} = Seal.open(sealed, Ecto.UUID.generate())

      {_public, other_private} = :crypto.generate_key(:ecdh, :x25519)
      assert {:error, :credential_unavailable} = Seal.open(sealed, session, other_private)
      assert {:error, :credential_unavailable} = Seal.open("truncated", session)
    end

    test "unconnected tenants pay with Clay; connected tenants get a sealed key", %{scope: scope} do
      session = Ecto.UUID.generate()
      assert {:ok, %{payer: :clay}} = Byo.session_payer(scope.tenant_id, session)

      connect!(scope)

      assert {:ok, %{payer: :openrouter, sealed_credential: sealed}} =
               Byo.session_payer(scope.tenant_id, session)

      assert {:ok, @key} = Seal.open(sealed, session)
    end

    test "a key that cannot be decrypted refuses the session instead of using Clay's key",
         %{scope: scope} do
      connect!(scope)
      Repo.update_all(Credential, set: [wrapped_key: "tampered"])
      assert {:error, :byo_unavailable} = Byo.session_payer(scope.tenant_id, Ecto.UUID.generate())
    end

    test "disconnect deletes the key and revokes it from running sessions", %{scope: scope} do
      connect!(scope)
      session = insert_session!(scope)
      assert session.payer == :openrouter

      assert {:ok, :disconnected} = Byo.disconnect(scope)
      assert Repo.get(Credential, scope.tenant_id) == nil
      assert Repo.reload!(session).sealed_credential == nil
      assert {:ok, %{payer: :clay}} = Byo.session_payer(scope.tenant_id, Ecto.UUID.generate())
    end

    test "reconnecting revokes the replaced key from running sessions", %{scope: scope} do
      connect!(scope)
      session = insert_session!(scope)

      Req.Test.stub(
        OpenRouter,
        &Req.Test.json(&1, %{key: "sk-or-v1-" <> String.duplicate("7d", 32)})
      )

      assert {:ok, _} = Byo.connect(scope, "code", "verifier")
      assert Repo.reload!(session).sealed_credential == nil
    end

    test "a payer read before a connect or disconnect is no longer current", %{scope: scope} do
      {:ok, %{credential_version: unconnected}} =
        Byo.session_payer(scope.tenant_id, Ecto.UUID.generate())

      connect!(scope)
      refute Byo.current?(scope.tenant_id, unconnected)

      {:ok, %{credential_version: first}} =
        Byo.session_payer(scope.tenant_id, Ecto.UUID.generate())

      assert Byo.current?(scope.tenant_id, first)
      connect!(scope)
      refute Byo.current?(scope.tenant_id, first)

      {:ok, %{credential_version: second}} =
        Byo.session_payer(scope.tenant_id, Ecto.UUID.generate())

      {:ok, :disconnected} = Byo.disconnect(scope)
      refute Byo.current?(scope.tenant_id, second)
      assert Byo.current?(scope.tenant_id, nil)
    end

    test "data exports omit key material and account deletion forgets the key at once",
         %{scope: scope} do
      connect!(scope)
      insert_session!(scope)

      export = Clay.Retention.Data.account_data(scope.tenant_id)
      assert [%{"provider" => "openrouter"} = row] = export["byo_credentials"]
      refute Map.has_key?(row, "ciphertext") or Map.has_key?(row, "wrapped_key")
      assert Enum.all?(export["sessions"], &(not Map.has_key?(&1, "sealed_credential")))

      assert {:ok, _} = Clay.Accounts.delete_account(scope)
      assert Repo.get(Credential, scope.tenant_id) == nil

      assert Repo.all(
               from s in Clay.Sessions.Session,
                 where: s.tenant_id == ^scope.tenant_id and not is_nil(s.sealed_credential)
             ) == []
    end

    test "every way a session leaves active drops its sealed key", %{scope: scope} do
      connect!(scope)

      stopped = insert_session!(scope)
      assert {:ok, _} = Clay.Sessions.set_state(stopped.id, :stopped)
      assert Repo.reload!(stopped).sealed_credential == nil

      for state <- ["inactive", "quarantined"] do
        session = insert_session!(scope)
        assert session.sealed_credential

        Repo.query!("UPDATE sessions SET state = $1 WHERE id = $2", [
          state,
          Ecto.UUID.dump!(session.id)
        ])

        assert Repo.reload!(session).sealed_credential == nil
      end
    end
  end

  defp connect!(scope) do
    Req.Test.stub(OpenRouter, &Req.Test.json(&1, %{key: @key}))
    {:ok, _} = Byo.connect(scope, "code", "verifier")
  end

  defp insert_session!(scope) do
    id = Ecto.UUID.generate()
    {:ok, payer} = Byo.session_payer(scope.tenant_id, id)

    {:ok, session} =
      Clay.Sessions.create(
        Map.merge(Map.delete(payer, :credential_version), %{
          id: id,
          tenant_id: scope.tenant_id,
          project_id: Ecto.UUID.generate(),
          reservation_id: Ecto.UUID.generate(),
          task_arn: "arn:local:task/#{id}",
          source_ip: "127.0.0.1",
          image_digest: "sha256:" <> String.duplicate("a", 64),
          tool_profile: "design",
          lease_expires_at: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
        })
      )

    session
  end

  defp with_debug_log(fun) do
    level = Logger.level()
    Logger.configure(level: :debug)

    try do
      capture_log([level: :debug], fun)
    after
      Logger.configure(level: level)
    end
  end

  test "sealing refuses an unavailable or malformed gateway public key" do
    for public_key <- [nil, <<0>>, "not a public key"] do
      assert {:error, :seal_unavailable} = Seal.seal(@key, Ecto.UUID.generate(), public_key)
    end
  end
end
