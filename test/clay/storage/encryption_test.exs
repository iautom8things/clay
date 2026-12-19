defmodule Clay.Storage.EncryptionTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage
  alias Clay.Storage.S3

  setup do
    listener =
      start_supervised!(
        {Bandit,
         plug: {Clay.StorageRequestPlug, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)

    %{
      config: %{
        endpoint: "http://127.0.0.1:#{port}",
        bucket: "clay-test",
        region: "us-east-1",
        access_key_id: "test-key",
        secret_access_key: "test-secret"
      }
    }
  end

  test "PUT and CopyObject send both configured KMS fields in signed headers", %{config: config} do
    key = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-4000-8000-000000000001"
    config = Map.put(config, :kms_key_id, key)
    assert :ok = S3.put(config, "staging/source", "checkpoint")

    assert_receive {:storage_request, "PUT", "/clay-test/staging/source", headers, "checkpoint"},
                   to_timeout(second: 5)

    assert_kms_headers(headers, key)

    checksum = :crypto.hash(:sha256, "checkpoint") |> Base.encode64()
    assert {"x-amz-checksum-sha256", checksum} in headers

    assert :ok =
             S3.copy(config, "staging/source", "checkpoints/destination", %{etag: "source-etag"})

    assert_receive {:storage_request, "PUT", "/clay-test/checkpoints/destination", headers, ""},
                   to_timeout(second: 5)

    assert_kms_headers(headers, key)
    assert {"x-amz-copy-source", "/clay-test/staging/source"} in headers
    assert {"x-amz-copy-source-if-match", "source-etag"} in headers
  end

  test "PUT and CopyObject omit KMS headers when local configuration leaves the key unset", %{
    config: config
  } do
    assert :ok = S3.put(config, "staging/source", "checkpoint")
    assert_receive {:storage_request, "PUT", _, headers, _}, to_timeout(second: 5)

    refute Enum.any?(headers, fn {name, _} ->
             String.starts_with?(name, "x-amz-server-side-encryption")
           end)

    assert :ok =
             S3.copy(config, "staging/source", "checkpoints/destination", %{etag: "source-etag"})

    assert_receive {:storage_request, "PUT", _, headers, _}, to_timeout(second: 5)

    refute Enum.any?(headers, fn {name, _} ->
             String.starts_with?(name, "x-amz-server-side-encryption")
           end)
  end

  test "conditional PUT signs the creation guard with the checksum and KMS fields", %{
    config: config
  } do
    config = Map.put(config, :kms_key_id, "test-kms-key")
    assert :ok = S3.put_new(config, "downloads/snapshot", "snapshot")
    assert_receive {:storage_request, "PUT", _, headers, "snapshot"}, to_timeout(second: 5)
    assert {"if-none-match", "*"} in headers
    assert_kms_headers(headers, config.kms_key_id)
    authorization = headers |> Map.new() |> Map.fetch!("authorization")
    [_, signed] = Regex.run(~r/SignedHeaders=([^,]+)/, authorization)
    assert "if-none-match" in String.split(signed, ";")
  end

  defp assert_kms_headers(headers, key) do
    assert {"x-amz-server-side-encryption", "aws:kms"} in headers
    assert {"x-amz-server-side-encryption-aws-kms-key-id", key} in headers
    authorization = headers |> Map.new() |> Map.fetch!("authorization")
    [_, signed] = Regex.run(~r/SignedHeaders=([^,]+)/, authorization)
    assert "x-amz-server-side-encryption" in String.split(signed, ";")
    assert "x-amz-server-side-encryption-aws-kms-key-id" in String.split(signed, ";")
  end
end
