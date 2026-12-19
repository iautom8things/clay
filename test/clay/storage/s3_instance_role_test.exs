defmodule Clay.Storage.S3InstanceRoleTest do
  # The default-named Clay.AWS.InstanceRole is the one every S3 config reads.
  # shared: the default-named AWS.InstanceRole process used by S3
  use Clay.TestCase, async: false
  @moduletag area: :storage
  @moduletag :integration

  import Clay.StorageFixtures
  alias Clay.AWS.InstanceRole
  alias Clay.FakeIMDS
  alias Clay.Storage.S3

  @moduletag :minio

  setup do
    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)
    on_exit(fn -> delete_bucket(config) end)

    role_config =
      config
      |> Map.drop([:access_key_id, :secret_access_key])
      |> Map.put(:credentials, :instance_role)

    %{config: config, role_config: role_config}
  end

  # MinIO's STS hands out temporary keys that only work with their session
  # token, as an instance role's do.
  defp assume_role(config) do
    %{status: 200, body: body} =
      Req.post!(config.endpoint,
        form: [Action: "AssumeRole", Version: "2011-06-15", DurationSeconds: "3600"],
        aws_sigv4: [
          access_key_id: config.access_key_id,
          secret_access_key: config.secret_access_key,
          region: config.region,
          service: :sts
        ],
        decode_body: false,
        retry: false
      )

    [id, secret, token] =
      for field <- ~w(AccessKeyId SecretAccessKey SessionToken),
          do: Regex.run(~r/<#{field}>([^<]+)</, body, capture: :all_but_first) |> hd()

    FakeIMDS.keys(id, secret, token, 3600)
  end

  defp refresh do
    send(InstanceRole, :refresh)
    :sys.get_state(InstanceRole)
  end

  test "every S3 call signs with the instance role's keys and follows their rotation", %{
    config: config,
    role_config: role
  } do
    first = assume_role(config)
    second = assume_role(config)
    {agent, url} = FakeIMDS.start!(first)
    start_supervised!({InstanceRole, endpoint: url})

    project = Ecto.UUID.generate()
    key = "checkpoints/#{project}/#{Clay.Storage.sha256("one")}"
    copy = "checkpoints/#{project}/copy"

    assert :ok = S3.put(role, key, "one")
    assert {:error, :already_exists} = S3.put_new(role, key, "two")
    assert {:ok, "one"} = S3.get(role, key)
    assert {:ok, %{size: 3} = metadata} = S3.head(role, key)
    assert :ok = S3.copy(role, key, copy, metadata)

    assert {:ok, url} = S3.presign_get(role, key)
    assert url =~ "X-Amz-Security-Token="
    assert url =~ first["AccessKeyId"]
    assert %{status: 200, body: "one"} = Req.get!(url, decode_body: false, retry: false)

    posted = "posted"
    staged = "staging/#{project}/#{Ecto.UUID.generate()}"

    assert {:ok, policy} =
             S3.presign_post(role, staged, 100, Clay.Storage.sha256(posted))

    assert policy.fields["x-amz-security-token"] == first["Token"]
    assert %{status: 204} = post(policy, posted)

    FakeIMDS.set(agent, second)
    refresh()

    assert {:ok, url} = S3.presign_attachment(role, copy, "copy.stl")
    assert url =~ second["AccessKeyId"]
    assert %{status: 200, body: "one"} = Req.get!(url, decode_body: false, retry: false)
    assert {:ok, "posted"} = S3.get(role, staged)
    assert :ok = S3.delete(role, copy)
    assert {:error, :not_found} = S3.head(config, copy)
    assert :ok = S3.purge_project(role, project)
    assert {:error, :not_found} = S3.head(config, key)
    assert {:error, :not_found} = S3.head(config, staged)

    # IMDS has nothing but keys at their expiry: nothing is signed or sent.
    FakeIMDS.set(agent, %{second | "Expiration" => DateTime.to_iso8601(DateTime.utc_now())})
    refresh()

    for result <- [
          S3.put(role, key, "one"),
          S3.get(role, key),
          S3.head(role, key),
          S3.delete(role, key),
          S3.purge_project(role, project),
          S3.presign_get(role, key),
          S3.presign_post(role, staged, 100, Clay.Storage.sha256(posted))
        ],
        do: assert(result == {:error, :aws_credentials_unavailable})
  end
end
