defmodule Clay.Storage.S3ErrorsTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage
  alias Clay.Storage.S3

  test "CopyObject's embedded error in a 200 response is a failed copy" do
    config = %{
      endpoint: "https://s3.test",
      bucket: "fixture",
      region: "us-east-1",
      access_key_id: "fixture",
      secret_access_key: "fixture",
      request_options: [
        plug: fn conn ->
          Plug.Conn.send_resp(conn, 200, "<Error><Code>InternalError</Code></Error>")
        end
      ]
    }

    assert {:error, :copy_failed} = S3.copy(config, "from", "to", %{etag: "etag"})

    config = %{
      config
      | request_options: [
          plug: fn conn ->
            Plug.Conn.send_resp(conn, 200, "<CopyObjectResult/>")
          end
        ]
    }

    assert :ok = S3.copy(config, "from", "to", %{etag: "etag"})
  end
end
