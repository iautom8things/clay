defmodule Clay.AccountsTest do
  use Clay.DataCase, async: true
  @moduletag area: :runner

  import Clay.AccountsFixtures
  alias Clay.Accounts
  alias Clay.Accounts.{Scope, Tenant, User, UserToken}

  test "registration creates a personal tenant and cannot assign an admin role" do
    n = System.unique_integer([:positive])

    user =
      unconfirmed_user_fixture(%{
        email: "  Maker-#{n}@Example.com  ",
        role: "admin",
        tenant_id: Ecto.UUID.generate()
      })

    assert user.email == "maker-#{n}@example.com"
    assert user.role == :member
    refute User.admin?(user)
    assert Repo.get!(Tenant, user.tenant_id)
    assert Scope.for_user(user).tenant_id == user.tenant_id
    assert unconfirmed_user_fixture().tenant_id != user.tenant_id

    assert {:ok, admin} = Accounts.set_user_role(user, :admin)
    assert User.admin?(Accounts.get_user!(admin.id))
  end

  test "invalid and duplicate signup roll back their tenants" do
    user = unconfirmed_user_fixture()
    tenants = Repo.aggregate(Tenant, :count)
    assert {:error, changeset} = Accounts.register_user(%{email: "bad address"})
    assert changeset.errors[:email]
    assert {:error, changeset} = Accounts.register_user(%{email: String.upcase(user.email)})
    assert changeset.errors[:email]
    assert Repo.aggregate(Tenant, :count) == tenants
  end

  test "the database enforces one user per tenant" do
    user = unconfirmed_user_fixture()

    assert {:error, changeset} =
             %User{}
             |> Accounts.change_user_email(%{email: unique_user_email()})
             |> Ecto.Changeset.put_change(:tenant_id, user.tenant_id)
             |> Ecto.Changeset.unique_constraint(:tenant_id)
             |> Repo.insert()

    assert changeset.errors[:tenant_id]
  end

  test "email delivery hashes the magic link and includes expiry instructions" do
    user = unconfirmed_user_fixture()
    token = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
    assert {:ok, raw} = Base.url_decode64(token, padding: false)
    assert stored = Repo.get_by(UserToken, user_id: user.id, context: "login")
    assert stored.token == :crypto.hash(:sha256, raw)
    refute stored.token == raw
    assert Accounts.get_user_by_magic_link_token(token).id == user.id
  end

  test "first sign-in confirms email and invalidates all earlier tokens" do
    user = unconfirmed_user_fixture()
    session = Accounts.generate_user_session_token(user)
    {token, _} = generate_user_magic_link_token(user)
    {other, _} = generate_user_magic_link_token(user)
    assert {:ok, {confirmed, expired}} = Accounts.login_user_by_magic_link(token)
    assert confirmed.confirmed_at
    assert length(expired) == 3
    refute Accounts.get_user_by_session_token(session)
    refute Accounts.get_user_by_magic_link_token(other)
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)
  end

  test "returning users consume only the link and retain other sessions" do
    user = user_fixture()
    session = Accounts.generate_user_session_token(user)
    {token, _} = generate_user_magic_link_token(user)
    assert {:ok, {signed_in, []}} = Accounts.login_user_by_magic_link(token)
    assert signed_in.id == user.id
    assert Accounts.get_user_by_session_token(session)
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)
  end

  test "expired, malformed, and wrong-recipient magic links are rejected" do
    user = user_fixture()
    {token, hash} = generate_user_magic_link_token(user)
    offset_user_token(hash, -16, :minute)

    for invalid <- [
          token,
          "%%%",
          "",
          Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        ] do
      assert {:error, :not_found} = Accounts.login_user_by_magic_link(invalid)
      refute Accounts.get_user_by_magic_link_token(invalid)
    end

    {token, hash} = generate_user_magic_link_token(user)

    Repo.update_all(from(t in UserToken, where: t.token == ^hash),
      set: [sent_to: "other@example.com"]
    )

    assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)
  end

  test "sessions expire after fourteen days and can be revoked" do
    user = user_fixture()
    token = Accounts.generate_user_session_token(user)
    assert {found, _} = Accounts.get_user_by_session_token(token)
    assert found.id == user.id
    offset_user_token(token, -15, :day)
    refute Accounts.get_user_by_session_token(token)
    token = Accounts.generate_user_session_token(user)
    assert :ok = Accounts.delete_user_session_token(token)
    refute Accounts.get_user_by_session_token(token)
  end

  test "revoking an expired original credential also revokes its active reissues" do
    user = user_fixture()
    original = Accounts.generate_user_session_token(user)
    independent = Accounts.generate_user_session_token(user)
    assert {:ok, replacement} = Accounts.reissue_user_session_token(original)
    offset_user_token(original, -15, :day)
    assert {:error, :not_found} = Accounts.reissue_user_session_token(original)
    assert Accounts.get_user_by_session_token(replacement)
    assert {:ok, removed} = Accounts.revoke_user_session(original)
    assert length(removed) == 2
    refute Accounts.get_user_by_session_token(replacement)
    assert {:error, :not_found} = Accounts.reissue_user_session_token(replacement)
    assert Accounts.get_user_by_session_token(independent)
    assert {:ok, []} = Accounts.revoke_user_session(original)
  end
end
