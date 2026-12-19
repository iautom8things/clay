defmodule Clay.Storage.SigningTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage
  alias Clay.Storage.{PostPolicy, S3}

  test "attachment GET signs response overrides and safely encodes the filename" do
    config = %{
      bucket: "clay-test",
      region: "us-east-1",
      access_key_id: "test",
      secret_access_key: "secret"
    }

    {:ok, url} = S3.presign_attachment(config, "staging/session/object", "../evil\";\r\n.svg")
    query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["response-content-type"] == "application/octet-stream"
    assert query["response-content-disposition"] == "attachment; filename*=UTF-8''evil____.svg"
    assert query["response-cache-control"] == "private, no-store"
    assert byte_size(query["X-Amz-Signature"]) == 64
    assert {:error, :invalid_key} = S3.presign_attachment(config, "../escape", "file")
  end

  test "POST policy pins the bucket's KMS algorithm and exact key" do
    key = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-4000-8000-000000000001"

    config = %{
      bucket: "clay-test",
      region: "us-east-1",
      access_key_id: "test-key",
      secret_access_key: "test-secret",
      kms_key_id: key
    }

    {:ok, post} =
      S3.presign_post(config, "staging/session/object", 25, Clay.Storage.sha256("contents"))

    assert post.fields["x-amz-server-side-encryption"] == "aws:kms"
    assert post.fields["x-amz-server-side-encryption-aws-kms-key-id"] == key
    policy = post.fields["policy"] |> Base.decode64!() |> Jason.decode!()
    assert %{"x-amz-server-side-encryption" => "aws:kms"} in policy["conditions"]
    assert %{"x-amz-server-side-encryption-aws-kms-key-id" => key} in policy["conditions"]
    assert ["content-length-range", 1, 25] in policy["conditions"]
  end

  test "temporary credentials bind the token in GET and POST signatures" do
    config = %{
      bucket: "clay-test",
      region: "us-east-1",
      access_key_id: "test-key",
      secret_access_key: "test-secret",
      session_token: "temporary-token"
    }

    {:ok, url} = S3.presign_get(config, "checkpoints/project/digest")
    query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["X-Amz-Security-Token"] == config.session_token
    assert query["X-Amz-Expires"] == "300"

    {:ok, post} =
      S3.presign_post(config, "staging/session/object", 25, Clay.Storage.sha256("contents"))

    assert post.fields["x-amz-security-token"] == config.session_token
    policy = post.fields["policy"] |> Base.decode64!() |> Jason.decode!()
    assert %{"x-amz-security-token" => config.session_token} in policy["conditions"]
    assert ["content-length-range", 1, 25] in policy["conditions"]
    refute Map.has_key?(post.fields, "x-amz-server-side-encryption")
    refute Map.has_key?(post.fields, "x-amz-server-side-encryption-aws-kms-key-id")

    refute Enum.any?(policy["conditions"], fn
             %{"x-amz-server-side-encryption" => _} -> true
             %{"x-amz-server-side-encryption-aws-kms-key-id" => _} -> true
             _ -> false
           end)
  end

  test "invalid staging keys and checksums cannot produce policies" do
    assert {:error, :invalid_policy} = PostPolicy.sign(%{}, "../escape", 5, "invalid", "unused")

    assert {:error, :invalid_policy} =
             PostPolicy.sign(%{}, "staging/object", 5, "invalid", "unused")
  end
end
