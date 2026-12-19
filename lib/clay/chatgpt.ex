defmodule Clay.ChatGPT do
  @moduledoc """
  The owner's ChatGPT plan, Clay Local's `chatgpt_plan` payer. One process
  owns the token file, so refreshes of a rotating refresh token never race.

  The file, readable only by Clay's user, holds this host's stable
  `ext_agent_host_id`, the account registration (the issued `client_id` with
  the verified `subject` and `email`), and while the owner is signed in the
  session: access, refresh and ID tokens, expiry and granted scope. Signing
  out, or a renewal ChatGPT refuses, ends the session but keeps the
  registration, so the next sign-in reuses the issued client for the same
  account. Only an issuer that no longer knows the client, or a sign-in with
  another account, replaces it. Pending sign-ins live in memory for ten
  minutes, keyed by their `state`; only the newest few are kept.

  Status reads the file directly: writes replace it atomically, and a renewal
  in progress must not hold up a page mount. Network calls for a sign-in or
  sign-out run in the caller, so a slow issuer never holds up a turn's renewal.
  Only a renewal runs here: one request, within the call's timeout.
  """

  use GenServer

  alias Clay.ChatGPT.OAuth

  @pending_ttl to_timeout(minute: 10)
  @max_pending 8
  # Renew once the token has less than this left, so a turn starts with most of an hour.
  @renew_within 15 * 60
  @registration ~w(host_id client_id subject email)
  @session ~w(access_token refresh_token expires_at earliest_refresh_at scope)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Whether this deployment offers the sign-in; whether the owner is signed in,
  meaning a turn can get a token from a renewable session or one with time
  left; and the saved account registration, with its email when ChatGPT
  shared one.
  """
  def status do
    if available?() do
      stored = read()

      %{
        available?: true,
        signed_in?: signed_in?(stored, System.os_time(:second)),
        account: if(is_binary(stored["client_id"]), do: %{email: stored["email"]})
      }
    else
      %{available?: false, signed_in?: false, account: nil}
    end
  end

  def available?, do: Clay.Local.enabled?() and is_binary(file())

  @doc """
  Starts a sign-in and returns the URL to open in the browser. `:saved` signs
  in again with the saved registration when there is one; `:new` registers a
  new client, to use another account or workspace.
  """
  def authorize(redirect_uri, account \\ :saved) when account in [:saved, :new] do
    call({:authorize, redirect_uri, account})
  end

  @doc """
  Completes a sign-in from the loopback callback's query parameters. A sign-in
  again must come back with the same client and account; a grant Clay refuses
  is revoked.
  """
  def complete(%{"state" => state} = params) when is_binary(state) do
    with {:ok, attempt} <- call({:take, state}),
         :ok <- consented(params),
         {:ok, client_id} <- OAuth.callback_client(attempt.client_id, params["client_id"]),
         {:ok, grant} <- OAuth.exchange(params["code"], attempt, client_id),
         :ok <- same_account(attempt, grant, client_id),
         {:ok, replaced} <- call({:signed_in, client_id, grant}) do
      revoke(replaced)
      :ok
    end
  end

  def complete(_params), do: {:error, :invalid_state}

  @doc """
  A current access token for one model turn, renewed first when it is close
  to expiry. `{:error, :signed_out}` asks the owner to sign in again;
  `{:error, :unavailable}` means ChatGPT didn't answer the renewal.
  """
  def access_token, do: call(:access_token)

  @doc """
  Reports that the Responses API refused `token`, the one a turn was given.
  If it is still the stored token, Clay renews the session at once, or ends it
  when ChatGPT refuses the renewal too. A token another turn already replaced
  needs nothing.
  """
  def refused(token) when is_binary(token) do
    if available?(), do: GenServer.cast(__MODULE__, {:refused, token}), else: :ok
  end

  @doc """
  Ends the session, keeping the account registration, then revokes the
  refresh token. `{:ok, :not_revoked}` means the tokens are forgotten here but
  the issuer did not confirm the revocation.
  """
  def sign_out do
    with {:ok, stored} <- call(:sign_out), do: {:ok, revoke(stored)}
  end

  defp call(message) do
    if available?() do
      try do
        GenServer.call(__MODULE__, message, to_timeout(second: 30))
      catch
        :exit, _ -> {:error, :unavailable}
      end
    else
      {:error, :not_offered}
    end
  end

  @impl GenServer
  def init(_opts), do: {:ok, %{pending: %{}}}

  @impl GenServer
  def handle_call({:authorize, redirect_uri, account}, _from, state) do
    stored = read()
    host_id = stored["host_id"] || "urn:uuid:" <> Ecto.UUID.generate()
    if stored["host_id"] != host_id, do: write(Map.put(stored, "host_id", host_id))

    saved = if account == :saved and is_binary(stored["client_id"]), do: stored
    attempt = OAuth.attempt()
    url = OAuth.authorize_url(attempt, redirect_uri, saved, host_id)

    pending =
      state.pending
      |> expire()
      |> newest(@max_pending - 1)
      |> Map.put(
        attempt.state,
        Map.merge(attempt, %{
          redirect_uri: redirect_uri,
          client_id: saved && saved["client_id"],
          subject: saved && saved["subject"],
          at: System.monotonic_time(:millisecond),
          seq: System.unique_integer([:monotonic])
        })
      )

    {:reply, {:ok, url}, %{state | pending: pending}}
  end

  def handle_call({:take, key}, _from, state) do
    {attempt, pending} = Map.pop(expire(state.pending), key)
    reply = if attempt, do: {:ok, attempt}, else: {:error, :invalid_state}
    {:reply, reply, %{state | pending: pending}}
  end

  # A new session replaces the stored one; the caller revokes a different live one.
  def handle_call({:signed_in, client_id, grant}, _from, state) do
    stored = read()

    stored
    |> Map.take(["host_id"])
    |> Map.merge(grant)
    |> Map.put("client_id", client_id)
    |> write()

    replaced = if stored["refresh_token"] != grant["refresh_token"], do: stored, else: %{}
    {:reply, {:ok, replaced}, state}
  end

  def handle_call(:access_token, _from, state) do
    {:reply, current(read(), System.os_time(:second)), state}
  end

  def handle_call(:sign_out, _from, state) do
    stored = read()
    write(Map.take(stored, @registration))
    {:reply, {:ok, stored}, state}
  end

  @impl GenServer
  def handle_cast({:refused, token}, state) do
    stored = read()
    if stored["access_token"] == token, do: revive(stored, System.os_time(:second))
    {:noreply, state}
  end

  defp consented(%{"error" => error}) when is_binary(error), do: {:error, :denied}
  defp consented(%{"code" => code}) when is_binary(code), do: :ok
  defp consented(_params), do: {:error, :denied}

  # Signing in again must not swap in another account's tokens under this registration.
  defp same_account(%{subject: subject}, %{"subject" => other} = grant, client_id)
       when is_binary(subject) and subject != other do
    OAuth.discard(grant, client_id)
    {:error, :account_mismatch}
  end

  defp same_account(_attempt, _grant, _client_id), do: :ok

  defp revoke(%{"refresh_token" => token, "client_id" => client_id})
       when is_binary(token) and is_binary(client_id) do
    case OAuth.revoke(token, client_id) do
      :ok -> :revoked
      {:error, _} -> :not_revoked
    end
  end

  defp revoke(_stored), do: :nothing_to_revoke

  # `earliest_refresh_at` defers a renewal only while the token still works.
  defp current(%{"access_token" => token, "expires_at" => expires_at} = stored, now)
       when is_binary(token) and is_integer(expires_at) do
    earliest = stored["earliest_refresh_at"]

    cond do
      expires_at - now > @renew_within -> {:ok, token}
      is_integer(earliest) and now < earliest and usable?(stored, now) -> {:ok, token}
      true -> renew(stored, now)
    end
  end

  defp current(_stored, _now), do: {:error, :signed_out}

  defp renew(%{"refresh_token" => refresh, "client_id" => client_id} = stored, now)
       when is_binary(refresh) and is_binary(client_id) do
    case OAuth.refresh(refresh, client_id) do
      {:ok, tokens} ->
        # A refresh may leave out the rotated token or the scope it keeps; its
        # ID token is not validated, so the sign-in's stays as the hint.
        tokens = tokens |> Map.delete("id_token") |> Map.reject(fn {_, v} -> is_nil(v) end)
        write(Map.merge(stored, tokens))
        {:ok, tokens["access_token"]}

      {:error, :unavailable} ->
        if usable?(stored, now), do: {:ok, stored["access_token"]}, else: {:error, :unavailable}

      # ChatGPT no longer knows the client: the next sign-in registers again.
      {:error, :invalid_client} ->
        write(Map.take(stored, ["host_id"]))
        {:error, :signed_out}

      # Refused, or renewed without plan usage, which OAuth revoked: the session is over.
      # The next sign-in uses the saved client, the ID token as a hint.
      {:error, _refused} ->
        write(Map.drop(stored, @session))
        {:error, :signed_out}
    end
  end

  defp renew(stored, now) do
    if usable?(stored, now), do: {:ok, stored["access_token"]}, else: {:error, :signed_out}
  end

  # The API refused the stored token: renew it whatever its expiry, or end the session.
  defp revive(%{"refresh_token" => refresh} = stored, now) when is_binary(refresh),
    do: renew(Map.put(stored, "expires_at", now), now)

  defp revive(stored, _now), do: write(Map.drop(stored, @session))

  defp signed_in?(%{"access_token" => token} = stored, now) when is_binary(token),
    do: is_binary(stored["refresh_token"]) or usable?(stored, now)

  defp signed_in?(_stored, _now), do: false

  defp usable?(stored, now),
    do: is_integer(stored["expires_at"]) and stored["expires_at"] > now + 60

  defp newest(pending, keep) do
    pending |> Enum.sort_by(fn {_, %{seq: seq}} -> seq end, :desc) |> Enum.take(keep) |> Map.new()
  end

  defp expire(pending) do
    now = System.monotonic_time(:millisecond)
    Map.reject(pending, fn {_, %{at: at}} -> now - at > @pending_ttl end)
  end

  defp read do
    with {:ok, json} <- File.read(file()),
         {:ok, %{} = stored} <- Jason.decode(json) do
      stored
    else
      _ -> %{}
    end
  end

  # A turn's agent can write the folder: a link left at the temporary name is
  # removed, never followed, and a directory left at the file's name, which
  # rename can't replace, gives way, locked or not.
  defp write(stored) do
    path = file()
    tmp = path <> ".tmp"
    File.mkdir_p!(Path.dirname(path))
    Clay.Leftovers.remove!(tmp)

    File.open!(tmp, [:write, :exclusive], fn device ->
      File.chmod!(tmp, 0o600)
      IO.binwrite(device, Jason.encode!(stored))
    end)

    with {:ok, %File.Stat{type: :directory}} <- File.lstat(path), do: Clay.Leftovers.remove!(path)
    File.rename!(tmp, path)
  end

  defp file, do: Application.get_env(:clay, :chatgpt, [])[:file]
end
