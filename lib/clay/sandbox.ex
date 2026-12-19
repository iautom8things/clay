defmodule Clay.Sandbox do
  @moduledoc "Task lifecycle adapters. Configuration and profiles come only from the control plane."

  @type task :: %{id: String.t(), status: String.t(), started_by: String.t()}
  @callback prepare(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  @callback start(map(), map(), String.t()) :: {:ok, [task()]} | {:error, term()}
  @callback observe(map(), map(), [String.t()]) :: {:ok, [task()]} | {:error, term()}
  @callback stop(map(), map(), String.t()) :: :ok | {:error, term()}

  def configured do
    case Application.get_env(:clay, :sandbox) do
      %{adapter: adapter, profiles: profiles} = config
      when adapter in [:ecs, :docker] and is_map(profiles) ->
        {:ok, config}

      _ ->
        {:error, :sandbox_unconfigured}
    end
  end

  def adapter(:ecs), do: Clay.Sandbox.ECS
  def adapter(:docker), do: Clay.Sandbox.Docker

  def environment(identity, profile) do
    environment = %{
      "CLAY_ROLE" => "worker",
      "CLAY_ATTEMPT_ID" => identity.id,
      "CLAY_SESSION_ID" => identity.session_id,
      "CLAY_EXPIRES_AT" => Integer.to_string(DateTime.to_unix(identity.lease_expires_at))
    }

    # The reviewed gateway and the CA its TLS listener's certificate chains to.
    for {name, key} <- [
          {"CLAY_GATEWAY_URL", :gateway_url},
          {"CLAY_GATEWAY_CA_PEM", :gateway_ca_pem}
        ],
        value = profile[key],
        is_binary(value),
        into: environment,
        do: {name, value}
  end

  def labels(identity) do
    %{
      "clay:managed" => "true",
      "clay:attempt-id" => identity.id,
      "clay:expires-at" => Integer.to_string(DateTime.to_unix(identity.lease_expires_at))
    }
  end

  def timestamp(value) when is_number(value), do: round(value * 1_000_000)

  def timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _} -> DateTime.to_unix(datetime, :microsecond)
      _ -> nil
    end
  end

  def timestamp(_), do: nil
end
