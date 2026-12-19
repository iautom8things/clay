defmodule Clay.SessionsTest do
  # shared: application config session_signing_key is global
  use Clay.DataCase, async: false
  @moduletag area: :runner

  alias Clay.Sessions
  alias Clay.Sessions.Session
  alias Plug.Crypto.MessageVerifier

  setup do
    previous = Application.fetch_env(:clay, :session_signing_key)
    key = :crypto.strong_rand_bytes(32)
    Application.put_env(:clay, :session_signing_key, key)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :session_signing_key, value)
        :error -> Application.delete_env(:clay, :session_signing_key)
      end
    end)

    attrs = %{
      tenant_id: Ecto.UUID.generate(),
      project_id: Ecto.UUID.generate(),
      reservation_id: Ecto.UUID.generate(),
      task_arn: "arn:aws:ecs:us-east-1:123456789012:task/clay/#{Ecto.UUID.generate()}",
      source_ip: "10.0.1.7",
      image_digest: "sha256:" <> String.duplicate("a", 64),
      tool_profile: "design",
      lease_expires_at: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
    }

    {:ok, session} = Sessions.create(attrs)
    {:ok, token} = Sessions.mint(session.id)
    {:ok, payload} = MessageVerifier.verify(token, key)
    "clay-session-v1:" <> json = payload
    claims = Jason.decode!(json)

    %{attrs: attrs, session: session, token: token, key: key, claims: claims}
  end

  test "bootstrap refuses a malformed session identifier" do
    assert {:error, :invalid_session} = Clay.Sessions.Bootstrap.issue("not-a-uuid")
  end

  test "persists task identity, an attempt token, lease and active state", %{session: session} do
    assert Repo.get!(Session, session.id) == session
    assert {:ok, _} = Ecto.UUID.cast(session.attempt_token)
    assert session.state == :active
  end

  test "mints all nine architecture fields and accepts the bound transport peer", context do
    %{session: session, claims: claims, token: token} = context

    assert claims == %{
             "tenant_id" => session.tenant_id,
             "project_id" => session.project_id,
             "session_id" => session.id,
             "task_arn" => session.task_arn,
             "source_ip" => session.source_ip,
             "expires_at" => DateTime.to_unix(session.lease_expires_at),
             "reservation_id" => session.reservation_id,
             "image_digest" => session.image_digest,
             "tool_profile" => session.tool_profile
           }

    assert {:ok, ^session} = Sessions.verify(token, {10, 0, 1, 7})
  end

  test "rejects a capability replayed from another task IP", %{token: token, session: session} do
    assert {:ok, ^session} = Sessions.verify(token, session.source_ip)
    assert {:error, :source_ip_mismatch} = Sessions.verify(token, "10.0.1.8")
    assert {:ok, ^session} = Sessions.verify(token, session.source_ip)
  end

  test "rejects forged signatures and tampered payloads", %{
    token: token,
    key: key,
    claims: claims
  } do
    other_key = :crypto.strong_rand_bytes(32)
    forged = sign(claims, other_key)
    assert {:error, :invalid_signature} = Sessions.verify(forged, "10.0.1.7")

    [header, _payload, signature] = String.split(token, ".")

    payload =
      Base.url_encode64(
        "clay-session-v1:" <> Jason.encode!(Map.put(claims, "tool_profile", "admin")),
        padding: false
      )

    tampered = Enum.join([header, payload, signature], ".")
    assert {:error, :invalid_signature} = Sessions.verify(tampered, "10.0.1.7")
    assert {:ok, _} = MessageVerifier.verify(token, key)
  end

  test "rejects malformed, absent and oversized tokens" do
    for token <- [nil, 42, "", "not-a-token", "SFMyNTY.!.!", String.duplicate("a", 8193)] do
      assert {:error, :invalid_signature} = Sessions.verify(token, "10.0.1.7")
    end
  end

  test "rejects signed payloads with missing, extra or wrongly typed claims", context do
    %{claims: claims, key: key} = context

    invalid =
      Enum.map(Map.keys(claims), &Map.delete(claims, &1)) ++
        Enum.map(Map.keys(claims), &Map.put(claims, &1, nil)) ++
        [
          Map.put(claims, "session_id", "bad-uuid"),
          Map.put(claims, "expires_at", "later"),
          Map.put(claims, "unexpected", true),
          Map.put(claims, "tool_profile", "")
        ]

    for claims <- invalid do
      assert {:error, :invalid_claims} = Sessions.verify(sign(claims, key), "10.0.1.7")
    end

    for payload <- ["clay-session-v1:[]", "clay-session-v1:{", "another-purpose:{}"] do
      token = MessageVerifier.sign(payload, key)
      assert {:error, :invalid_claims} = Sessions.verify(token, "10.0.1.7")
    end
  end

  test "rejects expired claims, including the exact expiry second", %{claims: claims, key: key} do
    for expires_at <- [System.system_time(:second), System.system_time(:second) - 1] do
      token = sign(Map.put(claims, "expires_at", expires_at), key)
      assert {:error, :expired} = Sessions.verify(token, "10.0.1.7")
    end
  end

  test "checks the current lease even when a signed capability still has time left", context do
    %{session: session, token: token} = context
    expired = DateTime.utc_now() |> DateTime.add(-1) |> DateTime.truncate(:second)
    session |> Ecto.Changeset.change(lease_expires_at: expired) |> Repo.update!()

    assert {:error, :expired} = Sessions.verify(token, session.source_ip)
    assert {:error, :expired} = Sessions.mint(session.id)
  end

  test "rejects missing and deleted session rows", context do
    %{claims: claims, key: key, token: token, session: session} = context
    missing = sign(Map.put(claims, "session_id", Ecto.UUID.generate()), key)
    assert {:error, :session_not_found} = Sessions.verify(missing, session.source_ip)

    Repo.delete!(session)
    assert {:error, :session_not_found} = Sessions.verify(token, session.source_ip)
    assert {:error, :session_not_found} = Sessions.mint(session.id)
    assert {:error, :session_not_found} = Sessions.mint("invalid")
    assert {:error, :session_not_found} = Sessions.set_state(session.id, :inactive)
  end

  for state <- [:inactive, :stopped, :quarantined] do
    test "#{state} state immediately revokes a minted capability", %{
      session: session,
      token: token
    } do
      assert {:ok, _} = Sessions.verify(token, session.source_ip)
      assert {:ok, changed} = Sessions.set_state(session.id, unquote(state))
      assert changed.state == unquote(state)
      assert Repo.get!(Session, session.id).state == unquote(state)
      assert {:error, :inactive_session} = Sessions.verify(token, session.source_ip)
      assert {:error, :inactive_session} = Sessions.mint(session.id)
    end
  end

  test "rejects a changed or invalid source IP in signed claims or durable state", context do
    %{session: session, claims: claims, key: key, token: token} = context

    for ip <- ["10.0.1.8", "not-an-ip"] do
      assert {:error, :source_ip_mismatch} =
               Sessions.verify(sign(Map.put(claims, "source_ip", ip), key), session.source_ip)
    end

    for ip <- [nil, "bad-peer", <<255>>, {999, 0, 0, 1}] do
      assert {:error, :source_ip_mismatch} = Sessions.verify(token, ip)
    end

    session |> Ecto.Changeset.change(source_ip: "10.0.1.8") |> Repo.update!()
    assert {:error, :source_ip_mismatch} = Sessions.verify(token, "10.0.1.8")
  end

  test "canonicalizes IPv6 without rejecting the same transport address", %{attrs: attrs} do
    attrs = %{attrs | source_ip: "2001:0db8:0000:0000:0000:0000:0000:0001", task_arn: "ipv6-task"}
    assert {:ok, session} = Sessions.create(attrs)
    assert session.source_ip == "2001:db8::1"
    assert {:ok, token} = Sessions.mint(session.id)
    assert {:ok, ^session} = Sessions.verify(token, "2001:db8::1")
    assert {:ok, ^session} = Sessions.verify(token, {8193, 3512, 0, 0, 0, 0, 0, 1})
  end

  test "rejects an image digest differing from the trusted session row", context do
    %{session: session, claims: claims, key: key, token: token} = context
    digest = "sha256:" <> String.duplicate("b", 64)

    assert {:error, :image_digest_mismatch} =
             Sessions.verify(
               sign(Map.put(claims, "image_digest", digest), key),
               session.source_ip
             )

    session |> Ecto.Changeset.change(image_digest: digest) |> Repo.update!()
    assert {:error, :image_digest_mismatch} = Sessions.verify(token, session.source_ip)
  end

  test "binds tenant, project, task, reservation, profile and lease to the session row",
       context do
    %{session: session, claims: claims, key: key} = context

    for {field, value} <- [
          {"tenant_id", Ecto.UUID.generate()},
          {"project_id", Ecto.UUID.generate()},
          {"task_arn", "another-task"},
          {"reservation_id", Ecto.UUID.generate()},
          {"tool_profile", "admin"},
          {"expires_at", claims["expires_at"] + 3600}
        ] do
      token = sign(Map.put(claims, field, value), key)
      assert {:error, :session_mismatch} = Sessions.verify(token, session.source_ip)
    end
  end

  test "mint reads the row again after revocation", %{session: session} do
    assert {:ok, _} = Sessions.set_state(session.id, :inactive)
    assert session.state == :active
    assert {:error, :inactive_session} = Sessions.mint(session.id)
  end

  test "rejects invalid admission data and duplicate task or attempt identity", context do
    %{attrs: attrs, session: session} = context

    for changes <- [
          %{source_ip: "host.example"},
          %{image_digest: "latest"},
          %{tenant_id: "bad-uuid"},
          %{tool_profile: ""}
        ] do
      assert {:error, %Ecto.Changeset{valid?: false}} = Sessions.create(Map.merge(attrs, changes))
    end

    assert {:error, changeset} = Sessions.create(attrs)

    assert {_, [constraint: :unique, constraint_name: _]} =
             Keyword.fetch!(changeset.errors, :task_arn)

    assert {:error, changeset} =
             Sessions.create(
               %{attrs | task_arn: "another-task"}
               |> Map.put(:attempt_token, session.attempt_token)
             )

    assert {_, [constraint: :unique, constraint_name: _]} =
             Keyword.fetch!(changeset.errors, :attempt_token)

    assert {:error, %Ecto.Changeset{valid?: false}} = Sessions.set_state(session.id, :unknown)
    assert Repo.get!(Session, session.id).state == :active
  end

  test "minting and verification fail closed without a valid dedicated key", context do
    %{session: session, token: token} = context

    for key <- [nil, "", :crypto.strong_rand_bytes(16)] do
      Application.put_env(:clay, :session_signing_key, key)
      assert {:error, :signing_key_unavailable} = Sessions.mint(session.id)
      assert {:error, :signing_key_unavailable} = Sessions.verify(token, session.source_ip)
    end

    Application.delete_env(:clay, :session_signing_key)
    assert {:error, :signing_key_unavailable} = Sessions.verify(token, session.source_ip)
  end

  defp sign(claims, key) do
    MessageVerifier.sign("clay-session-v1:" <> Jason.encode!(claims), key)
  end
end
