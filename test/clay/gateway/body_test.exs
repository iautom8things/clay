defmodule Clay.Gateway.BodyTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Gateway.Body

  test "escaped quotes, backslashes and punctuation inside strings do not count as structure" do
    body = %{"text" => String.duplicate("\"\\[{,}]", 5000), "values" => [true, false, nil, 1]}
    assert {:ok, ^body} = Body.decode(Jason.encode!(body))
  end

  test "nesting and collection limits apply before decoding discarded fields" do
    assert {:error, :body_too_complex} =
             Body.decode(Jason.encode!(%{"ignored" => List.duplicate(nil, 4097)}))

    long = String.duplicate("A", 1_000)

    assert {:error, :body_too_complex} =
             Body.decode(Jason.encode!(%{"a" => long, "b" => List.duplicate(long, 4097)}))

    nested = Enum.reduce(1..32, 0, fn _, value -> [value] end)
    assert {:error, :body_too_complex} = Body.decode(Jason.encode!(%{"ignored" => nested}))
    nested = Enum.reduce(1..31, 0, fn _, value -> [value] end)
    body = %{"ignored" => nested}
    assert {:ok, ^body} = Body.decode(Jason.encode!(body))
  end

  test "escapes and bytes outside strings are bounded, but plain string contents are not" do
    picture = String.duplicate("QUJD", 1_000_000)

    for over <- [
          ~s({"text":") <> String.duplicate("\\\\", 300_001) <> ~s("}),
          ~s({"text":") <> String.duplicate("\\u00e9", 300_001) <> ~s("}),
          ~s({"text":"x") <> String.duplicate(" ", 300_001) <> "}",
          ~s({"n":) <> String.duplicate("1", 300_001) <> "}"
        ] do
      assert {:error, :body_too_complex} = Body.decode(over)
    end

    body = %{"text" => String.duplicate("\\", 290_000), "image" => picture}
    assert {:ok, ^body} = Body.decode(Jason.encode!(body))
  end

  test "invalid JSON and non-object requests fail closed" do
    for json <- [
          "{",
          "[1]",
          "null",
          ~s({"text":"unterminated}),
          ~s({"text":"\\q"}),
          ~s({"t":"a\\)
        ] do
      assert {:error, :invalid_request} = Body.decode(json)
    end

    assert {:error, :body_too_large} = Body.decode(String.duplicate(" ", Body.max_bytes() + 1))
  end
end
