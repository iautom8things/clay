defmodule Clay.ChatGPT.IdToken do
  @moduledoc """
  Validates a Sign in with ChatGPT ID token before Clay trusts the account it
  names: an RS256 signature by a key from the issuer's JWKS, then `iss`, `aud`
  and `azp` against the issued client, `exp`, and the `nonce` saved for the
  sign-in attempt (https://developers.openai.com/siwc/token-sharing-open-source/sign-in).
  """

  # Leeway for clock drift between this machine and the issuer.
  @skew 60

  @doc """
  The token's claims when it is valid for `expected`
  (`%{issuer:, client_id:, nonce:}`), with `sub` as the account identity.
  """
  def verify(token, jwks, expected) when is_binary(token) do
    with [header64, payload64, signature64] <- String.split(token, "."),
         {:ok, %{"alg" => "RS256"} = header} <- segment(header64),
         {:ok, claims} <- segment(payload64),
         {:ok, signature} <- Base.url_decode64(signature64, padding: false),
         {:ok, key} <- key(jwks, header["kid"]),
         true <- :public_key.verify(header64 <> "." <> payload64, :sha256, signature, key),
         true <- valid?(claims, expected, System.os_time(:second)) do
      {:ok, claims}
    else
      _ -> {:error, :invalid_id_token}
    end
  end

  def verify(_token, _jwks, _expected), do: {:error, :invalid_id_token}

  defp valid?(claims, %{issuer: issuer, client_id: client_id, nonce: nonce}, now) do
    claims["iss"] == issuer and audience?(claims, client_id) and
      is_integer(claims["exp"]) and claims["exp"] + @skew > now and
      is_binary(nonce) and claims["nonce"] == nonce and
      is_binary(claims["sub"]) and claims["sub"] != ""
  end

  # OpenID Connect Core 3.1.3.7: an `azp` must be this client, and a token with
  # several audiences must carry one.
  defp audience?(claims, client_id) do
    audiences = List.wrap(claims["aud"])

    client_id in audiences and
      (claims["azp"] == client_id or (is_nil(claims["azp"]) and length(audiences) == 1))
  end

  defp segment(part) do
    with {:ok, json} <- Base.url_decode64(part, padding: false),
         {:ok, %{} = map} <- Jason.decode(json) do
      {:ok, map}
    else
      _ -> :error
    end
  end

  # The header's `kid` picks the key; a JWKS with one signing key may omit it.
  defp key(%{"keys" => keys}, kid) when is_list(keys) do
    candidates =
      for %{"kty" => "RSA", "n" => n, "e" => e} = jwk <- keys,
          jwk["use"] in [nil, "sig"] and jwk["alg"] in [nil, "RS256"],
          kid == nil or jwk["kid"] == kid,
          {:ok, n} <- [Base.url_decode64(n, padding: false)],
          {:ok, e} <- [Base.url_decode64(e, padding: false)],
          do: {:RSAPublicKey, :binary.decode_unsigned(n), :binary.decode_unsigned(e)}

    case candidates do
      [key] -> {:ok, key}
      _ -> :error
    end
  end

  defp key(_jwks, _kid), do: :error
end
