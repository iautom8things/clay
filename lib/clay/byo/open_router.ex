defmodule Clay.Byo.OpenRouter do
  @moduledoc """
  OpenRouter's PKCE key flow (https://openrouter.ai/docs/use-cases/oauth-pkce).
  The user approves a key on openrouter.ai; Clay exchanges the returned code with
  its verifier. Nothing here logs requests or responses.
  """

  @key ~r/\Ask-or-[A-Za-z0-9_-]{16,240}\z/

  @doc "A fresh verifier and its S256 challenge."
  def pkce do
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(48), padding: false)
    {verifier, challenge(verifier)}
  end

  def challenge(verifier),
    do: :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)

  @doc "OpenRouter returns `state` unchanged on the callback, beside `code`."
  def authorize_url(callback_url, challenge, state) do
    query =
      URI.encode_query(%{
        "callback_url" => callback_url,
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "state" => state
      })

    config()[:auth_url] <> "?" <> query
  end

  def exchange(code, verifier)
      when is_binary(code) and byte_size(code) in 1..512 and is_binary(verifier) do
    config = config()

    with true <- endpoint?(config[:keys_url]),
         {:ok, %{status: 200, body: body}} <- post(config, code, verifier),
         {:ok, %{"key" => key}} <- Jason.decode(body),
         true <- is_binary(key) and Regex.match?(@key, key) do
      {:ok, key}
    else
      {:ok, %{status: status}} when status in 400..499 -> {:error, :exchange_refused}
      _ -> {:error, :exchange_failed}
    end
  end

  def exchange(_, _), do: {:error, :exchange_refused}

  defp post(config, code, verifier) do
    Req.post(
      config[:keys_url],
      Keyword.take(config[:request_options] || [], [:plug]) ++
        [
          json: %{"code" => code, "code_verifier" => verifier, "code_challenge_method" => "S256"},
          retry: false,
          redirect: false,
          decode_body: false,
          receive_timeout: to_timeout(second: 10),
          connect_options: [timeout: to_timeout(second: 5)]
        ]
    )
  end

  defp endpoint?(url) do
    uri = URI.parse(url || "")

    uri.scheme == "https" or
      (uri.scheme == "http" and uri.host in ["localhost", "127.0.0.1"] and
         not Clay.Hosted.enabled?())
  end

  defp config do
    Keyword.merge(
      [
        auth_url: "https://openrouter.ai/auth",
        keys_url: "https://openrouter.ai/api/v1/auth/keys"
      ],
      Application.get_env(:clay, :openrouter_pkce, [])
    )
  end
end
