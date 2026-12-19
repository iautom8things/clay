defmodule Clay.ChatGPT.OAuth do
  @moduledoc """
  Sign in with ChatGPT for open-source, locally hosted apps
  (https://developers.openai.com/siwc/token-sharing-open-source/sign-in).
  A public client with PKCE and a loopback callback; the first sign-in
  registers a client dynamically. Nothing here logs requests or responses.
  """

  alias Clay.ChatGPT.IdToken

  @scope "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
  @plan_scope "chatgpt.tokens.use.direct"
  @registration "dynamic_agent_client"

  def issuer, do: config()[:issuer] || "https://auth.openai.com"

  @doc "The Responses API base URL a plan token is good for. It is also the token's resource."
  def api_url, do: config()[:api_url] || "https://api.openai.com/v1"

  @doc "Fresh `state`, `nonce` and PKCE verifier with its S256 challenge."
  def attempt do
    verifier = random(48)

    %{
      state: random(24),
      nonce: random(24),
      verifier: verifier,
      challenge: :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
    }
  end

  @doc """
  The browser authorization URL. `account` is the saved registration to sign
  in again with (its issued `client_id`, and `id_token`/`email` as hints), or
  `nil` to register a new client. Both carry this host's `ext_agent_host_id`.
  """
  def authorize_url(attempt, redirect_uri, account, host_id) do
    client =
      case account do
        %{"client_id" => client_id} ->
          Map.reject(
            %{
              "client_id" => client_id,
              "id_token_hint" => account["id_token"],
              "login_hint" => account["email"]
            },
            fn {_, value} -> is_nil(value) end
          )

        nil ->
          %{"client_id" => @registration, "agent_name_hint" => "Clay"}
      end

    query =
      Map.merge(client, %{
        "ext_agent_host_id" => host_id,
        "response_type" => "code",
        "redirect_uri" => redirect_uri,
        "scope" => @scope,
        "resource" => api_url(),
        "state" => attempt.state,
        "nonce" => attempt.nonce,
        "code_challenge_method" => "S256",
        "code_challenge" => attempt.challenge
      })

    issuer() <> "/api/accounts/authorize?" <> URI.encode_query(query)
  end

  @doc """
  The client a callback completes. A new registration returns its issued
  client; signing in again may omit it, and must not change it.
  """
  def callback_client(nil = _requested, issued)
      when is_binary(issued) and issued not in ["", @registration],
      do: {:ok, issued}

  def callback_client(requested, issued) when is_binary(requested) and issued in [nil, requested],
    do: {:ok, requested}

  def callback_client(requested, _issued) when is_binary(requested),
    do: {:error, :client_mismatch}

  def callback_client(_requested, _issued), do: {:error, :denied}

  @doc """
  Exchanges the callback code, then validates the ID token against this
  attempt. A grant without plan usage, or one that fails validation, is
  refused and revoked; the first in the background, as `refresh/2` does.
  """
  def exchange(code, attempt, client_id)
      when is_binary(code) and byte_size(code) in 1..2048 do
    form = %{
      "grant_type" => "authorization_code",
      "client_id" => client_id,
      "code" => code,
      "code_verifier" => attempt.verifier,
      "redirect_uri" => attempt.redirect_uri,
      "resource" => api_url()
    }

    with {:ok, tokens} <- token_request(form) do
      case identity(tokens["id_token"], client_id, attempt.nonce) do
        {:ok, claims} ->
          {:ok, Map.merge(tokens, %{"subject" => claims["sub"], "email" => email(claims)})}

        error ->
          discard(tokens, client_id)
          error
      end
    end
  end

  def exchange(_code, _attempt, _client_id), do: {:error, :exchange_refused}

  @doc "Revokes, as far as the issuer allows, a grant Clay won't keep."
  def discard(%{"refresh_token" => token}, client_id) when is_binary(token),
    do: revoke(token, client_id)

  def discard(_tokens, _client_id), do: :ok

  @doc """
  Renews the access token. `{:error, :unavailable}` means the issuer didn't
  answer; `{:error, :invalid_client}` that it no longer knows the client;
  `{:error, :no_plan_usage}` that the renewal dropped plan usage, and its
  grant is being revoked in the background, so a renewal waits on one request
  at most; any other error that it refused the refresh token.
  """
  def refresh(refresh_token, client_id) do
    token_request(%{
      "grant_type" => "refresh_token",
      "client_id" => client_id,
      "refresh_token" => refresh_token,
      "resource" => api_url()
    })
  end

  @doc "Revokes the renewable session at the issuer's published revocation endpoint."
  def revoke(refresh_token, client_id) do
    with {:ok, %{"revocation_endpoint" => url}} <- discovery(),
         true <- same_origin?(url),
         {:ok, %{status: 200}} <-
           request(:post, url,
             form: %{
               "token" => refresh_token,
               "token_type_hint" => "refresh_token",
               "client_id" => client_id
             }
           ) do
      :ok
    else
      _ -> {:error, :revoke_failed}
    end
  end

  defp identity(id_token, client_id, nonce) do
    with {:ok, %{"jwks_uri" => url}} <- discovery(),
         true <- same_origin?(url),
         {:ok, %{status: 200, body: body}} <- request(:get, url, []),
         {:ok, jwks} <- Jason.decode(body) do
      IdToken.verify(id_token, jwks, %{issuer: issuer(), client_id: client_id, nonce: nonce})
    else
      _ -> {:error, :unavailable}
    end
  end

  defp email(%{"email" => email}) when is_binary(email), do: email
  defp email(_claims), do: nil

  # The OpenID configuration of the configured issuer, and of no other.
  defp discovery do
    with {:ok, %{status: 200, body: body}} <-
           request(:get, issuer() <> "/.well-known/openid-configuration", []),
         {:ok, %{"issuer" => issuer} = configuration} <- Jason.decode(body),
         true <- issuer == issuer() do
      {:ok, configuration}
    else
      _ -> :error
    end
  end

  defp token_request(form) do
    case request(:post, issuer() <> "/api/accounts/oauth/token", form: form) do
      {:ok, %{status: 200, body: body}} ->
        with {:ok, tokens} <- tokens(body), do: plan_usage(tokens, form)

      # A timeout or rate limit says nothing about the grant.
      {:ok, %{status: status, body: body}} when status in 400..499 and status not in [408, 429] ->
        case Jason.decode(body) do
          {:ok, %{"error" => "invalid_client"}} -> {:error, :invalid_client}
          _ -> {:error, :refused}
        end

      _ ->
        {:error, :unavailable}
    end
  end

  defp tokens(body) do
    case Jason.decode(body) do
      {:ok, %{"access_token" => access, "expires_in" => expires_in} = tokens}
      when is_binary(access) and is_integer(expires_in) ->
        now = System.os_time(:second)

        {:ok,
         %{
           "access_token" => access,
           "refresh_token" => tokens["refresh_token"],
           "id_token" => tokens["id_token"],
           "scope" => tokens["scope"],
           "expires_at" => now + expires_in,
           "earliest_refresh_at" => timestamp(tokens["earliest_refresh_at"]) || now
         }}

      _ ->
        {:error, :unavailable}
    end
  end

  # A grant without plan usage is no use to Clay, so it is revoked, not just
  # forgotten: its refresh token, or the one a renewal sent when it didn't rotate.
  defp plan_usage(tokens, form) do
    if plan_usage?(tokens["scope"]) do
      {:ok, tokens}
    else
      grant = %{"refresh_token" => tokens["refresh_token"] || form["refresh_token"]}
      Task.Supervisor.start_child(Clay.TaskSup, fn -> discard(grant, form["client_id"]) end)
      {:error, :no_plan_usage}
    end
  end

  # RFC 6749 section 5.1: a response omits `scope` when it grants the requested scope.
  defp plan_usage?(nil), do: true
  defp plan_usage?(scope) when is_binary(scope), do: @plan_scope in String.split(scope)
  defp plan_usage?(_scope), do: false

  defp timestamp(value) when is_integer(value), do: value

  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} -> DateTime.to_unix(at)
      _ -> nil
    end
  end

  defp timestamp(_), do: nil

  defp same_origin?(url) when is_binary(url) do
    %URI{scheme: scheme, host: host, port: port} = URI.parse(issuer())
    match?(%URI{scheme: ^scheme, host: ^host, port: ^port}, URI.parse(url))
  end

  defp same_origin?(_url), do: false

  defp request(method, url, options) do
    Req.request(
      Keyword.take(config()[:request_options] || [], [:plug]) ++
        [
          method: method,
          url: url,
          retry: false,
          redirect: false,
          decode_body: false,
          receive_timeout: to_timeout(second: 10),
          connect_options: [timeout: to_timeout(second: 5)]
        ] ++ options
    )
  end

  defp random(bytes), do: Base.url_encode64(:crypto.strong_rand_bytes(bytes), padding: false)

  defp config, do: Application.get_env(:clay, :chatgpt, [])
end
