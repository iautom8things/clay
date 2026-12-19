defmodule Clay.Byo do
  @moduledoc """
  Maker BYO: a tenant connects an OpenRouter key through PKCE and its sessions
  bill model use to that key. Strict BYOK: a connected tenant's sessions never
  fall back to Clay's key or model credits. The key lives envelope-encrypted in
  Postgres and reaches the gateway only sealed to one session.
  """

  import Ecto.Query
  alias Clay.{Authz, Repo}
  alias Clay.Accounts.{Scope, Tenant}
  alias Clay.Byo.{Credential, Envelope, Kms, OpenRouter, Seal}

  @doc "Whether this deployment can store keys and what the tenant has connected."
  def status(%Scope{} = scope) do
    :ok = Authz.authorize(scope, :read, {:tenant, scope.tenant_id})

    credential =
      Repo.one(
        from c in Credential,
          where: c.tenant_id == ^scope.tenant_id,
          select: %{provider: c.provider, connected_at: c.inserted_at}
      ) || %{provider: nil, connected_at: nil}

    Map.put(credential, :available?, available?())
  end

  def available?, do: Kms.configured?() and match?(<<_::binary-32>>, gateway_public_key())

  @doc """
  Starts PKCE. Returns the OpenRouter approval URL, plus the verifier and state
  the caller keeps server-side for the callback.
  """
  def authorize(%Scope{} = scope, callback_url) do
    with :ok <- Authz.authorize(scope, :write, {:tenant, scope.tenant_id}),
         true <- available?() || {:error, :byo_unavailable} do
      {verifier, challenge} = OpenRouter.pkce()
      state = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
      url = OpenRouter.authorize_url(callback_url, challenge, state)
      {:ok, %{url: url, verifier: verifier, state: state}}
    end
  end

  @doc "Exchanges the callback code and stores the key. Replaces an earlier key and revokes it."
  def connect(%Scope{} = scope, code, verifier) do
    with :ok <- Authz.authorize(scope, :write, {:tenant, scope.tenant_id}),
         true <- available?() || {:error, :byo_unavailable},
         {:ok, key} <- OpenRouter.exchange(code, verifier),
         {:ok, sealed} <- Envelope.encrypt(key, scope.tenant_id, :openrouter) do
      now = DateTime.utc_now()

      Repo.transact(fn ->
        lock_tenant!(scope.tenant_id, :update)

        credential =
          %Credential{
            tenant_id: scope.tenant_id,
            provider: :openrouter,
            connected_by: scope.user.id,
            inserted_at: now,
            updated_at: now
          }
          |> struct(sealed)
          |> Repo.insert!(
            on_conflict: {:replace_all_except, [:tenant_id]},
            conflict_target: :tenant_id,
            log: false
          )

        revoke_sessions(scope.tenant_id)
        {:ok, credential}
      end)
    end
  end

  @doc "Deletes the stored key and revokes it from every running session."
  def disconnect(%Scope{} = scope) do
    with :ok <- Authz.authorize(scope, :write, {:tenant, scope.tenant_id}),
         {:ok, _} <- forget(scope.tenant_id) do
      {:ok, :disconnected}
    end
  end

  @doc "Trusted erasure path: deletes a tenant's key and every sealed session copy."
  def forget(tenant_id) do
    Repo.transact(fn ->
      lock_tenant!(tenant_id, :update)
      {keys, _} = Repo.delete_all(from c in Credential, where: c.tenant_id == ^tenant_id)
      revoke_sessions(tenant_id)
      {:ok, keys}
    end)
  end

  @doc """
  Chooses the payer for a new session. A connected tenant gets `:openrouter` with
  its key sealed to this session; a key that cannot be opened refuses the session
  rather than falling back to Clay's key. `credential_version` identifies the
  credential the choice came from, for `current?/2`.
  """
  def session_payer(tenant_id, session_id) do
    case Repo.get(Credential, tenant_id) do
      nil ->
        {:ok, %{payer: :clay, credential_version: nil}}

      credential ->
        with {:ok, key} <- Envelope.decrypt(credential),
             {:ok, sealed} <- Seal.seal(key, session_id) do
          {:ok,
           %{
             payer: credential.provider,
             sealed_credential: sealed,
             credential_version: credential.updated_at
           }}
        else
          _ -> {:error, :byo_unavailable}
        end
    end
  end

  @doc """
  Runs inside the transaction that creates a session, before it locks anything
  else. Holds off `connect/3` and `forget/1` until that transaction ends and says
  whether `credential_version` is still the tenant's credential.
  """
  def current?(tenant_id, credential_version) do
    lock_tenant!(tenant_id, :share)

    credential_version ==
      Repo.one(from c in Credential, where: c.tenant_id == ^tenant_id, select: c.updated_at)
  end

  # The tenant row orders key changes against session creation. Account
  # deletion already holds it before it stops attempts, so the order matches.
  defp lock_tenant!(tenant_id, :share),
    do: Repo.one!(from t in Tenant, where: t.id == ^tenant_id, select: t.id, lock: "FOR SHARE")

  defp lock_tenant!(tenant_id, :update) do
    Repo.one!(
      from t in Tenant, where: t.id == ^tenant_id, select: t.id, lock: "FOR NO KEY UPDATE"
    )
  end

  defp revoke_sessions(tenant_id) do
    Repo.update_all(
      from(s in "sessions",
        where: s.tenant_id == type(^tenant_id, Ecto.UUID),
        where: not is_nil(s.sealed_credential)
      ),
      set: [sealed_credential: nil]
    )
  end

  defp gateway_public_key, do: Application.get_env(:clay, :byo_gateway_public_key)
end
