defmodule Clay.StorageFixtures do
  @moduledoc false
  import Clay.AccountsFixtures

  def project_fixture(directory) do
    actor = user_scope_fixture()

    {:ok, project} = Clay.Projects.create(actor, "Storage test", workspace: directory)

    {actor, project}
  end

  def minio_config do
    %{
      endpoint: System.fetch_env!("CLAY_MINIO_ENDPOINT"),
      bucket: "clay-test-#{Ecto.UUID.generate()}",
      region: "us-east-1",
      access_key_id: System.get_env("CLAY_MINIO_ACCESS_KEY", "claylocal"),
      secret_access_key: System.get_env("CLAY_MINIO_SECRET_KEY", "claylocal-storage-test")
    }
  end

  def bucket_request(config, method, query \\ nil) do
    url = Clay.Storage.S3.url(config, "") <> if(query, do: "?" <> query, else: "")

    Req.request!(
      method: method,
      url: url,
      decode_body: false,
      retry: false,
      aws_sigv4: [
        access_key_id: config.access_key_id,
        secret_access_key: config.secret_access_key,
        region: config.region,
        service: :s3
      ]
    )
  end

  def delete_bucket(config) do
    response = bucket_request(config, :get, "list-type=2")

    for [_, key] <- Regex.scan(~r/<Key>([^<]+)<\/Key>/, response.body),
        do: Clay.Storage.S3.delete(config, key)

    bucket_request(config, :delete)
  end

  def post(post, data) do
    fields = Enum.to_list(post.fields) ++ [{"file", {data, filename: "checkpoint.tar.zst"}}]
    Req.post!(post.url, form_multipart: fields, decode_body: false, retry: false)
  end
end
