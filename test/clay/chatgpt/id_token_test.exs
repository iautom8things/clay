defmodule Clay.ChatGPT.IdTokenTest do
  use Clay.TestCase, async: true
  @moduletag area: :agent

  alias Clay.ChatGPT.IdToken
  alias Clay.ChatGPTTokens

  @expected %{issuer: "https://auth.openai.com", client_id: "app_1", nonce: "nonce-1"}
  @claims %{
    "iss" => "https://auth.openai.com",
    "aud" => "app_1",
    "sub" => "user-1",
    "nonce" => "nonce-1"
  }

  test "a token signed by the JWKS key for this issuer, client and nonce gives its claims" do
    assert {:ok, %{"sub" => "user-1"}} =
             IdToken.verify(ChatGPTTokens.id_token(@claims), ChatGPTTokens.jwks(), @expected)

    # An audience list that names the client with it as `azp`, and a JWKS key found
    # without a `kid`.
    token =
      ChatGPTTokens.id_token(
        Map.merge(@claims, %{"aud" => ["app_1", "other"], "azp" => "app_1"}),
        header: %{"kid" => nil}
      )

    assert {:ok, _} = IdToken.verify(token, ChatGPTTokens.jwks(), @expected)
  end

  test "a claim that doesn't match the attempt is refused" do
    for claims <- [
          %{"iss" => "https://issuer.example"},
          %{"aud" => "app_2"},
          %{"aud" => ["app_1", "other"]},
          %{"aud" => ["app_1", "other"], "azp" => "other"},
          %{"azp" => "other"},
          %{"nonce" => "nonce-2"},
          %{"nonce" => nil},
          %{"sub" => ""},
          %{"exp" => System.os_time(:second) - 61}
        ] do
      token = ChatGPTTokens.id_token(Map.merge(@claims, claims))

      assert {:error, :invalid_id_token} =
               IdToken.verify(token, ChatGPTTokens.jwks(), @expected),
             inspect(claims)
    end
  end

  test "a signature the JWKS doesn't vouch for is refused" do
    token = ChatGPTTokens.id_token(@claims)
    [header, payload, signature] = String.split(token, ".")
    forged = Base.url_encode64(Jason.encode!(%{@claims | "sub" => "user-2"}), padding: false)
    unsigned = Base.url_encode64(Jason.encode!(%{"alg" => "none"}), padding: false)

    for token <- [
          ChatGPTTokens.id_token(@claims, key: ChatGPTTokens.other_key()),
          ChatGPTTokens.id_token(@claims, header: %{"kid" => "rotated"}),
          ChatGPTTokens.id_token(@claims, header: %{"alg" => "HS256"}),
          Enum.join([header, forged, signature], "."),
          Enum.join([unsigned, payload, ""], "."),
          Enum.join([header, payload], "."),
          "not a token",
          nil
        ] do
      assert {:error, :invalid_id_token} = IdToken.verify(token, ChatGPTTokens.jwks(), @expected)
    end

    assert {:error, :invalid_id_token} = IdToken.verify(token, %{"keys" => []}, @expected)
    assert {:error, :invalid_id_token} = IdToken.verify(token, %{}, @expected)
  end
end
