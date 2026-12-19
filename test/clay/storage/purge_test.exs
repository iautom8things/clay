defmodule Clay.Storage.PurgeTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage
  alias Clay.Storage.{S3, VersionPage}

  test "purge follows both pagination markers and deletes current, old, null and marker versions" do
    id = Ecto.UUID.generate()
    other = Ecto.UUID.generate()
    key = "checkpoints/#{id}/digest"
    stage = "staging/#{id}/photo.stl"
    session_stage = "staging/session/#{id}/lease/object"
    download = "downloads/#{id}/snapshot"

    replies = [
      {200, page([{key, "v/old+=&", "Version"}], {key, "v/old+=&"})},
      {200, page([{key, "new", "Version"}, {key, "marker", "DeleteMarker"}])},
      {204, ""},
      {204, ""},
      {204, ""},
      {200,
       page([
         {stage, "null", "Version"},
         {session_stage, "stage-v", "Version"},
         {"staging/#{other}/other.stl", "keep", "Version"}
       ])},
      {204, ""},
      {204, ""},
      {200,
       page([
         {download, "download-v", "Version"},
         {download, "download-marker", "DeleteMarker"},
         {"downloads/#{other}/snapshot", "keep", "Version"}
       ])},
      {204, ""},
      {204, ""}
    ]

    config = server(replies)
    assert :ok = S3.purge_project(config, id)

    assert_receive {:version_request, "GET", "/bucket/", %{"versions" => "", "prefix" => prefix},
                    headers}

    assert prefix == "checkpoints/#{id}/"
    assert {"authorization", authorization} = List.keyfind(headers, "authorization", 0)
    assert String.starts_with?(authorization, "AWS4-HMAC-SHA256 ")
    assert_receive {:version_request, "DELETE", path, %{"versionId" => "v/old+=&"}, _}
    assert path == "/bucket/#{key}"

    assert_receive {:version_request, "GET", _,
                    %{"key-marker" => ^key, "version-id-marker" => "v/old+=&"}, _}

    assert_receive {:version_request, "DELETE", _, %{"versionId" => "new"}, _}
    assert_receive {:version_request, "DELETE", _, %{"versionId" => "marker"}, _}
    assert_receive {:version_request, "GET", _, %{"prefix" => "staging/"}, _}
    assert_receive {:version_request, "DELETE", stage_path, %{"versionId" => "null"}, _}
    assert stage_path == "/bucket/#{stage}"
    assert_receive {:version_request, "DELETE", _, %{"versionId" => "stage-v"}, _}
    assert_receive {:version_request, "GET", _, %{"prefix" => download_prefix}, _}
    assert download_prefix == "downloads/#{id}/"
    assert_receive {:version_request, "DELETE", download_path, %{"versionId" => "download-v"}, _}
    assert download_path == "/bucket/#{download}"
    assert_receive {:version_request, "DELETE", _, %{"versionId" => "download-marker"}, _}
    refute_receive {:version_request, "DELETE", _, %{"versionId" => "keep"}, _}
  end

  test "a denied delete stops the purge with an error" do
    id = Ecto.UUID.generate()

    config =
      server([{200, page([{"checkpoints/#{id}/digest", "v1", "Version"}])}, {403, "denied"}])

    assert {:error, {:s3, 403}} = S3.purge_project(config, id)
  end

  test "malformed version listings cannot report successful erasure" do
    id = Ecto.UUID.generate()

    for body <- [
          "not XML",
          "<ListVersionsResult><IsTruncated>true</IsTruncated></ListVersionsResult>",
          "<ListVersionsResult><IsTruncated>false</IsTruncated><Version><Key>key</Key></Version></ListVersionsResult>",
          "<!DOCTYPE foo><ListVersionsResult/>"
        ] do
      assert {:error, :invalid_version_page} = VersionPage.parse(body)
    end

    config = server([{200, "not XML"}])
    assert {:error, :invalid_version_page} = S3.purge_project(config, id)
    assert {:error, :invalid_project} = S3.purge_project(%{}, "not-a-uuid")
  end

  defp server(replies) do
    agent = start_supervised!({Agent, fn -> replies end})

    http =
      start_supervised!(
        {Bandit, plug: {Clay.VersionStoragePlug, {self(), agent}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(http)

    %{
      endpoint: "http://127.0.0.1:#{port}",
      bucket: "bucket",
      region: "us-east-1",
      access_key_id: "test-key",
      secret_access_key: "test-secret"
    }
  end

  defp page(versions, next \\ nil) do
    records =
      Enum.map_join(versions, fn {key, version, tag} ->
        "<#{tag}><Key>#{URI.encode(key, &URI.char_unreserved?/1)}</Key><VersionId>#{escape(version)}</VersionId></#{tag}>"
      end)

    markers =
      case next do
        nil ->
          "<IsTruncated>false</IsTruncated>"

        {key, version} ->
          "<IsTruncated>true</IsTruncated><NextKeyMarker>#{URI.encode(key, &URI.char_unreserved?/1)}</NextKeyMarker><NextVersionIdMarker>#{escape(version)}</NextVersionIdMarker>"
      end

    "<ListVersionsResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">#{records}#{markers}</ListVersionsResult>"
  end

  defp escape(value), do: value |> String.replace("&", "&amp;") |> String.replace("<", "&lt;")
end
