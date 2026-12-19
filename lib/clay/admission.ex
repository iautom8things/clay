defmodule Clay.Admission do
  @moduledoc "Checks abuse limits before signup, trial or checkout side effects."
  alias Clay.{Accounts.Scope, RateLimiter, Turnstile}

  def authorize(action, scope, ip, token) when action in [:signup, :trial, :checkout] do
    with :ok <- authenticated(action, scope),
         :ok <- check(if(action == :signup, do: :auth, else: :checkout), scope, ip),
         :ok <- Turnstile.verify(token, action: Atom.to_string(action), remote_ip: ip) do
      :ok
    end
  end

  def check(action, scope, ip) do
    if Clay.Hosted.owner_mode?(), do: :ok, else: RateLimiter.check(action, account(scope), ip)
  end

  def check_auth_ip(ip) do
    if Clay.Hosted.owner_mode?(), do: :ok, else: RateLimiter.check_ip(:auth, ip)
  end

  def check_auth_account(scope) do
    if Clay.Hosted.owner_mode?(), do: :ok, else: RateLimiter.check_account(:auth, account(scope))
  end

  def request_login(email, ip) do
    if Clay.Hosted.owner_mode?() do
      :ok
    else
      with :ok <- check_auth_ip(ip) do
        identity =
          if is_binary(email),
            do: :crypto.hash(:sha256, email |> String.trim() |> String.downcase()),
            else: :unknown

        RateLimiter.check_account(:email_links, identity)
      end
    end
  end

  @doc """
  Charges a registered user's hourly and daily sign-in email quota.

  Only registered users are charged, so random addresses cannot fill the limiter
  with day-long buckets. Past the quota a solved human check still sends, so
  someone holding an address at its cap cannot lock its owner out of sign-in.
  """
  def check_login_email(%Clay.Accounts.User{id: id}, ip, token) do
    if Clay.Hosted.owner_mode?() do
      :ok
    else
      case RateLimiter.check_account(:login_emails, id) do
        {:error, {:rate_limited, _}} = limited ->
          if Turnstile.verify(token, action: "login", remote_ip: ip) == :ok,
            do: :ok,
            else: limited

        result ->
          result
      end
    end
  end

  def message({:rate_limited, seconds}), do: "Too many attempts. Wait #{wait(seconds)}."
  def message(:challenge), do: "Complete the human check, then try again."
  def message(:unauthenticated), do: "Sign in to continue."

  defp wait(seconds) when seconds < 120, do: "#{seconds}s"
  defp wait(seconds) when seconds < 7200, do: "#{div(seconds + 59, 60)} min"
  defp wait(seconds), do: "#{div(seconds + 3599, 3600)} h"

  defp authenticated(:signup, _), do: :ok

  defp authenticated(_, %Scope{user: %{id: id}, tenant_id: tenant})
       when not is_nil(id) and not is_nil(tenant), do: :ok

  defp authenticated(_, _), do: {:error, :unauthenticated}

  defp account(%Scope{tenant_id: tenant}), do: tenant
  defp account(_), do: nil
end
