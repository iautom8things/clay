defmodule Clay.Accounts do
  @moduledoc "Accounts, personal tenants, and email-link sessions."

  import Ecto.Query
  alias Clay.Repo
  alias Clay.Accounts.{Tenant, User, UserNotifier, UserToken}

  def get_user_by_email(email) when is_binary(email) do
    Repo.get_by(User, email: email |> String.trim() |> String.downcase())
  end

  def get_user!(id), do: Repo.get!(User, id)

  @doc "Registers a member and their personal tenant in one transaction."
  def register_user(attrs) do
    changeset = User.email_changeset(%User{}, attrs)

    Repo.transact(fn ->
      with {:ok, tenant} <- Repo.insert(%Tenant{}),
           {:ok, user} <-
             changeset |> Ecto.Changeset.put_change(:tenant_id, tenant.id) |> Repo.insert() do
        {:ok, user}
      end
    end)
  end

  @local_owner "owner@clay.local"

  @doc """
  The single owner of a local, non-hosted Clay, created on first use with the
  admin role. Local Clay signs everyone in as this user (`:local_owner` config).
  """
  def local_owner! do
    user =
      get_user_by_email(@local_owner) ||
        case register_user(%{email: @local_owner}) do
          {:ok, user} -> user
          {:error, _} -> get_user_by_email(@local_owner)
        end

    if user.role == :admin, do: user, else: user |> set_user_role(:admin) |> elem(1)
  end

  @doc "Changes a role from trusted application code. Registration never casts roles."
  def set_user_role(%User{} = user, role) when role in [:member, :admin] do
    user |> Ecto.Changeset.change(role: role) |> Repo.update()
  end

  def change_user_email(user, attrs \\ %{}, opts \\ []) do
    User.email_changeset(user, attrs, opts)
  end

  def generate_user_session_token(user) do
    {token, user_token} = UserToken.build_session_token(user)
    Repo.insert!(user_token)
    token
  end

  def get_user_by_session_token(token) do
    {:ok, query} = UserToken.verify_session_token_query(token)

    case Repo.one(query) do
      {user, _} = result -> if active?(user), do: result
      nil -> nil
    end
  end

  @doc "Reissues a valid credential within its original browser session."
  def reissue_user_session_token(token) do
    with_session_token(token, fn stored ->
      with %UserToken{} <- stored,
           {user, _} <- get_user_by_session_token(token) do
        {token, replacement} = UserToken.build_session_token(user, stored.session_id)
        Repo.insert!(replacement)
        {:ok, token}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  @doc "Revokes all credentials belonging to this browser session, returning their socket tokens."
  def revoke_user_session(token) when is_binary(token) do
    with_session_token(token, fn
      nil ->
        {:ok, []}

      stored ->
        {_count, tokens} =
          Repo.delete_all(
            from(t in UserToken,
              where:
                t.context == "session" and t.user_id == ^stored.user_id and
                  t.session_id == ^stored.session_id,
              select: t
            )
          )

        {:ok, tokens}
    end)
  end

  def revoke_user_session(nil), do: {:ok, []}

  defp with_session_token(token, fun) do
    Repo.transact(fn ->
      case Repo.get_by(UserToken, token: token, context: "session") do
        nil ->
          fun.(nil)

        stored ->
          Repo.one(from(u in User, where: u.id == ^stored.user_id, lock: "FOR UPDATE"))
          fun.(Repo.get_by(UserToken, token: token, context: "session"))
      end
    end)
  end

  def get_user_by_magic_link_token(token) do
    with {:ok, query} <- UserToken.verify_magic_link_token_query(token),
         {user, _token} <- Repo.one(query) do
      if active?(user), do: user
    else
      _ -> nil
    end
  end

  @doc "Consumes a single-use link, confirming the email and revoking prior access on first login."
  def login_user_by_magic_link(token) do
    Repo.transact(fn ->
      with {:ok, query} <- UserToken.verify_magic_link_token_query(token),
           {user, _token} <- Repo.one(query),
           %User{} <- Repo.one(from(u in User, where: u.id == ^user.id, lock: "FOR UPDATE")),
           {user, user_token} <- Repo.one(query) do
        if not active?(user), do: Repo.rollback(:not_found)
        Clay.Billing.record_login(user, DateTime.utc_now())

        if user.confirmed_at do
          Repo.delete!(user_token)
          {:ok, {user, []}}
        else
          user = user |> User.confirm_changeset() |> Repo.update!()
          expired = Repo.all_by(UserToken, user_id: user.id)
          Repo.delete_all(from(t in UserToken, where: t.user_id == ^user.id))
          {:ok, {user, expired}}
        end
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  def deliver_login_instructions(%User{} = user, url_fun) when is_function(url_fun, 1) do
    if active?(user),
      do: deliver_active_login_instructions(user, url_fun),
      else: {:error, :not_found}
  end

  defp deliver_active_login_instructions(user, url_fun) do
    {encoded, user_token} = UserToken.build_email_token(user, "login")
    user_token = Repo.insert!(user_token)

    case UserNotifier.deliver_login_instructions(user, url_fun.(encoded)) do
      {:ok, email} ->
        {:ok, email}

      {:error, _} = error ->
        Repo.delete!(user_token)
        error
    end
  end

  def delete_user_session_token(token) do
    {:ok, _tokens} = revoke_user_session(token)
    :ok
  end

  defp active?(user), do: Clay.Authz.authorize(user, :read, {:tenant, user.tenant_id}) == :ok

  def delete_account(scope), do: Clay.Retention.request_deletion(scope)
  def export_data(scope), do: Clay.Retention.Export.build(scope)
end
