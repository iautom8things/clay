defmodule Clay.Gateway.Provider do
  @moduledoc """
  Resolves a session's payer to a provider. Clay-paid sessions use the
  operator-selected route; OpenRouter BYO sessions use only their own sealed key.
  """

  def fetch(%{"payer" => "clay"}) do
    fetch_route(selected())
  end

  def fetch(%{"payer" => "openrouter", "session_id" => session_id}) do
    config = Application.get_env(:clay, :gateway_byo_openrouter, [])
    url = Keyword.get(config, :url, "https://openrouter.ai/api/v1/responses")

    with true <- safety_key?(),
         model when is_binary(model) and model != "" <- config[:model],
         true <- endpoint?(url),
         {:ok, key} <- byo_key(session_id) do
      {:ok,
       %{
         kind: :openrouter,
         billing: :byo,
         url: url,
         headers: [{"authorization", "Bearer " <> key}],
         body: %{
           "model" => model,
           "provider" => %{"zdr" => true, "require_parameters" => true}
         },
         request_id_header: "x-request-id"
       }}
    else
      _ -> {:error, :payer_unavailable}
    end
  end

  def fetch(_), do: {:error, :payer_unavailable}

  @doc "Returns the node's selected route without exposing credentials."
  def selected, do: Application.get_env(:clay, :gateway_provider_route, :openai)

  @doc "Validates and selects a route for new submissions. Active streams retain their provider."
  def switch(route) when route in [:openai, :fallback] do
    with {:ok, _provider} <- fetch_route(route) do
      Application.put_env(:clay, :gateway_provider_route, route, persistent: true)
    end
  end

  def switch(_), do: {:error, :invalid_route}

  defp fetch_route(route) do
    if safety_key?(), do: route(route), else: {:error, :provider_unavailable}
  end

  defp route(:openai) do
    base = Application.get_env(:clay, :gateway_openai_url, "https://api.openai.com/v1")

    if is_binary(base) do
      provider(String.trim_trailing(base, "/") <> "/responses", :openai, %{})
    else
      {:error, :provider_unavailable}
    end
  end

  defp route(:fallback) do
    config = Application.get_env(:clay, :gateway_fallback, [])

    with true <- config[:approved] == true,
         model when is_binary(model) and model != "" <- config[:model] do
      case config[:provider] do
        :azure ->
          provider(config[:url], :azure, %{"model" => model})

        :openrouter ->
          provider(config[:url], :openrouter, %{
            "model" => model,
            "provider" => %{"zdr" => true, "require_parameters" => true}
          })

        _ ->
          {:error, :provider_unavailable}
      end
    else
      _ -> {:error, :provider_unavailable}
    end
  end

  defp route(_), do: {:error, :provider_unavailable}

  defp provider(url, kind, body) do
    key_name = if kind == :openai, do: :openai, else: :fallback
    key = Application.get_env(:clay, :gateway_model_keys, [])[key_name]

    if is_binary(key) and key != "" and endpoint?(url) do
      headers =
        case kind do
          :azure -> [{"api-key", key}]
          _ -> [{"authorization", "Bearer " <> key}]
        end

      request_id_header = if kind == :azure, do: "apim-request-id", else: "x-request-id"

      {:ok,
       %{
         kind: kind,
         billing: :clay,
         url: url,
         headers: headers,
         body: body,
         request_id_header: request_id_header
       }}
    else
      {:error, :provider_unavailable}
    end
  end

  defp endpoint?(url) when is_binary(url) do
    uri = URI.parse(url)
    local? = uri.host in ["localhost", "127.0.0.1", "::1"]

    transport? =
      uri.scheme == "https" or
        (uri.scheme == "http" and local? and not Application.get_env(:clay, :hosted, false))

    transport? and is_binary(uri.host) and uri.host != "" and is_nil(uri.userinfo) and
      is_nil(uri.query) and is_nil(uri.fragment) and is_binary(uri.path) and
      String.ends_with?(uri.path, "/responses")
  end

  defp endpoint?(_), do: false

  defp byo_key(session_id) do
    with {:ok, id} <- Ecto.UUID.dump(session_id),
         {:ok, %{rows: [[sealed]]}} when is_binary(sealed) <-
           Clay.Gateway.Repo.query("SELECT public.session_credential($1)", [id], log: false) do
      Clay.Byo.Seal.open(sealed, session_id)
    else
      _ -> {:error, :credential_unavailable}
    end
  rescue
    DBConnection.ConnectionError -> {:error, :credential_unavailable}
  end

  defp safety_key? do
    key = Application.get_env(:clay, :gateway_safety_key)
    is_binary(key) and byte_size(key) >= 32
  end
end
