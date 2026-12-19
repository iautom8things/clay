defmodule Clay.Sessions do
  @moduledoc "Sandbox sessions and signed capabilities, checked against durable state on every call."

  alias Clay.Repo
  alias Clay.Sessions.{Capability, Session}

  @doc "Creates a session from trusted admission data. Bootstrap binds an initially absent source IP."
  def create(attrs) do
    Repo.transact(fn ->
      Clay.KillSwitch.admit!()
      %Session{} |> Session.changeset(attrs) |> Repo.insert()
    end)
  end

  @doc "Mints a capability from the current active session and its absolute lease."
  def mint(session_id) do
    with {:ok, session} <- fetch(session_id),
         :ok <- active(session),
         :ok <- unexpired(session.lease_expires_at),
         {:ok, _} <- Session.normalize_ip(session.source_ip) do
      Capability.mint(session)
    else
      :error -> {:error, :source_ip_unbound}
      error -> error
    end
  end

  @doc "Verifies a capability against the actual transport peer IP and the current session row."
  def verify(token, source_ip) do
    with {:ok, claims} <- Capability.verify(token),
         :ok <- unexpired(claims["expires_at"]),
         {:ok, session} <- fetch(claims["session_id"]),
         :ok <- active(session),
         :ok <- unexpired(session.lease_expires_at),
         :ok <- source_matches(session, claims, source_ip),
         :ok <- image_matches(session, claims),
         :ok <- bindings_match(session, claims) do
      {:ok, session}
    end
  end

  @doc "Changes durable session state. Any state other than active revokes existing capabilities."
  def set_state(session_id, state) do
    Repo.transact(fn ->
      with {:ok, session} <- fetch(session_id) do
        changeset = Session.state_changeset(session, state)
        if Ecto.Changeset.get_field(changeset, :state) == :active, do: Clay.KillSwitch.admit!()
        Repo.update(changeset)
      end
    end)
  end

  defp fetch(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Session{} = session <- Repo.get(Session, id) do
      {:ok, session}
    else
      _ -> {:error, :session_not_found}
    end
  end

  defp active(%Session{state: :active}), do: :ok
  defp active(_), do: {:error, :inactive_session}

  defp unexpired(%DateTime{} = expires_at), do: unexpired(DateTime.to_unix(expires_at))

  defp unexpired(expires_at) do
    if expires_at > System.system_time(:second), do: :ok, else: {:error, :expired}
  end

  defp source_matches(session, claims, source_ip) do
    with {:ok, peer} <- Session.normalize_ip(source_ip),
         {:ok, claimed} <- Session.normalize_ip(claims["source_ip"]),
         true <- peer == session.source_ip and claimed == session.source_ip do
      :ok
    else
      _ -> {:error, :source_ip_mismatch}
    end
  end

  defp image_matches(session, claims) do
    if claims["image_digest"] == session.image_digest,
      do: :ok,
      else: {:error, :image_digest_mismatch}
  end

  defp bindings_match(session, claims) do
    if claims == Capability.claims(session), do: :ok, else: {:error, :session_mismatch}
  end
end
