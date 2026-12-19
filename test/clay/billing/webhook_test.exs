defmodule Clay.Billing.WebhookTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Billing.Webhook

  @fixture_dir Path.expand("../../fixtures/stripe", __DIR__)

  test "an independently signed fixture verifies with multiple v1 signatures and raw whitespace" do
    body = File.read!(Path.join(@fixture_dir, "signed_event.json"))
    signature = File.read!(Path.join(@fixture_dir, "signed_event.signature")) |> String.trim()
    header = signature <> ",v1=" <> String.duplicate("0", 64)

    assert {:ok, %{"id" => "evt_signed_fixture"}} =
             Webhook.verify(body, header, "whsec_fixture", 1_700_000_000)

    normalized = body |> Jason.decode!() |> Jason.encode!()

    assert {:error, :invalid_webhook} =
             Webhook.verify(normalized, header, "whsec_fixture", 1_700_000_000)
  end

  test "the timestamp tolerance has a strict bound and missing secrets fail closed" do
    body = File.read!(Path.join(@fixture_dir, "signed_event.json"))
    signature = File.read!(Path.join(@fixture_dir, "signed_event.signature")) |> String.trim()
    assert {:ok, _} = Webhook.verify(body, signature, "whsec_fixture", 1_700_000_300)

    assert {:error, :invalid_webhook} =
             Webhook.verify(body, signature, "whsec_fixture", 1_700_000_301)

    assert {:error, :invalid_webhook} =
             Webhook.verify(body, signature <> ",t=1700000000", "whsec_fixture", 1_700_000_000)

    assert {:error, :invalid_webhook} = Webhook.verify(body, signature, nil, 1_700_000_000)
  end
end
