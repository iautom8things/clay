defmodule Clay.ChatGPTTokens do
  @moduledoc """
  A Sign in with ChatGPT issuer's signing side for tests: ID tokens signed
  with a test RSA key, the JWKS that verifies them, and the OpenID
  configuration that points at both.
  """

  @key :public_key.generate_key({:rsa, 2048, 65_537})
  @kid "clay-test"

  def discovery(issuer) do
    %{
      "issuer" => issuer,
      "jwks_uri" => issuer <> "/.well-known/jwks.json",
      "revocation_endpoint" => issuer <> "/oauth/revoke"
    }
  end

  @doc "The test key's JWKS. `key:` swaps in another private key."
  def jwks(opts \\ []) do
    {:RSAPrivateKey, _, n, e, _, _, _, _, _, _, _} = opts[:key] || @key

    %{
      "keys" => [
        %{
          "kty" => "RSA",
          "kid" => @kid,
          "alg" => "RS256",
          "use" => "sig",
          "n" => b64(n),
          "e" => b64(e)
        }
      ]
    }
  end

  @doc "A fresh RSA key, for a token the JWKS doesn't vouch for."
  def other_key, do: :public_key.generate_key({:rsa, 2048, 65_537})

  @doc """
  An ID token for `claims` over `iss`, `aud`, `sub`, `nonce` and a `exp` an
  hour away. `key:` and `header:` sign it some other way.
  """
  def id_token(claims, opts \\ []) do
    now = System.os_time(:second)
    claims = Map.merge(%{"iat" => now, "exp" => now + 3600}, claims)
    header = Map.merge(%{"alg" => "RS256", "kid" => @kid, "typ" => "JWT"}, opts[:header] || %{})
    input = encode(header) <> "." <> encode(claims)

    input <>
      "." <>
      Base.url_encode64(:public_key.sign(input, :sha256, opts[:key] || @key), padding: false)
  end

  defp encode(map), do: map |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp b64(integer), do: integer |> :binary.encode_unsigned() |> Base.url_encode64(padding: false)
end
