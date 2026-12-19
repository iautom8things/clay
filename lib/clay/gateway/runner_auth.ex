defmodule Clay.Gateway.RunnerAuth do
  @moduledoc false

  alias Clay.Sessions.{Capability, Session}

  def verify(token, peer) do
    with {:ok, claims} <- claims(token, peer), do: session(claims)
  end

  def claims(token, peer) do
    with {:ok, claims} <- Capability.verify(token),
         {:ok, ip} <- Session.normalize_ip(peer),
         true <- claims["source_ip"] == ip,
         true <- claims["expires_at"] > System.system_time(:second) do
      {:ok, claims}
    else
      _ -> {:error, :unauthorized}
    end
  end

  def session(claims) do
    with {:ok, state} <- Clay.Runner.session_state(Clay.Gateway.Repo, claims["session_id"]),
         true <- Map.take(state, Map.keys(claims)) == claims do
      {:ok, state}
    else
      _ -> {:error, :unauthorized}
    end
  end
end
