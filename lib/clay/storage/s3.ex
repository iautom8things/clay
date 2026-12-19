defmodule Clay.Storage.S3 do
  @moduledoc """
  S3 and MinIO object operations using Req and Signature V4. A config signs
  with its own keys or, with `credentials: :instance_role`, the EC2 instance
  role's (`Clay.AWS.InstanceRole`).
  """
  @behaviour Clay.Storage

  alias Clay.AWS.InstanceRole

  @impl Clay.Storage
  def put(config, key, data), do: put(config, key, data, [])

  @impl Clay.Storage
  def put_new(config, key, data) do
    case put(config, key, data, [{"if-none-match", "*"}]) do
      {:error, :object_changed} -> {:error, :already_exists}
      result -> result
    end
  end

  defp put(config, key, data, conditions) do
    checksum = :crypto.hash(:sha256, data) |> Base.encode64()
    headers = conditions ++ [{"x-amz-checksum-sha256", checksum}] ++ encryption_headers(config)

    request(config, :put, key, body: data, headers: headers)
    |> success()
  end

  @impl Clay.Storage
  def get(config, key) do
    with {:ok, response} <- request(config, :get, key), do: {:ok, response.body}
  end

  @impl Clay.Storage
  def head(config, key) do
    with {:ok, response} <-
           request(config, :head, key, headers: [{"x-amz-checksum-mode", "ENABLED"}]),
         [size] <- Req.Response.get_header(response, "content-length"),
         [checksum] <- Req.Response.get_header(response, "x-amz-checksum-sha256"),
         {:ok, digest} when byte_size(digest) == 32 <- Base.decode64(checksum),
         [etag] <- Req.Response.get_header(response, "etag") do
      {:ok,
       %{size: String.to_integer(size), sha256: Base.encode16(digest, case: :lower), etag: etag}}
    else
      {:error, _} = error -> error
      _ -> {:error, :missing_checksum}
    end
  end

  @impl Clay.Storage
  def copy(config, source, destination, expected) do
    headers =
      [
        {"x-amz-copy-source", "/#{config.bucket}/#{source}"},
        {"x-amz-copy-source-if-match", expected.etag},
        {"x-amz-checksum-algorithm", "SHA256"}
      ] ++ encryption_headers(config)

    with {:ok, response} <- request(config, :put, destination, headers: headers, body: "") do
      if String.contains?(response.body, "<Error>"),
        do: {:error, :copy_failed},
        else: :ok
    end
  end

  @impl Clay.Storage
  def delete(config, key), do: request(config, :delete, key) |> success()

  @impl Clay.Storage
  def purge_project(config, project_id) do
    with {:ok, _} <- Ecto.UUID.cast(project_id),
         :ok <- purge_versions(config, "checkpoints/#{project_id}/", project_id, []),
         :ok <- purge_versions(config, "staging/", project_id, []),
         :ok <- purge_versions(config, "downloads/#{project_id}/", project_id, []) do
      :ok
    else
      :error -> {:error, :invalid_project}
      error -> error
    end
  end

  defp purge_versions(config, prefix, project_id, markers) do
    # Read every page before deleting the versions used as pagination cursors.
    with {:ok, versions} <- collect_versions(config, prefix, project_id, markers, []) do
      delete_versions(config, versions, project_id)
    end
  end

  defp collect_versions(config, prefix, project_id, markers, versions) do
    params = [{"versions", ""}, {"prefix", prefix}, {"encoding-type", "url"}] ++ markers

    with {:ok, response} <- send_request(config, :get, "", params: params),
         {:ok, page} <- Clay.Storage.VersionPage.parse(response.body) do
      versions =
        Enum.reduce(page.versions, versions, fn {key, _} = version, acc ->
          if Clay.Storage.project_key?(key, project_id), do: [version | acc], else: acc
        end)

      case page.next do
        nil -> {:ok, Enum.reverse(versions)}
        ^markers -> {:error, :invalid_version_page}
        next -> collect_versions(config, prefix, project_id, next, versions)
      end
    end
  end

  defp delete_versions(config, versions, project_id) do
    Enum.reduce_while(versions, :ok, fn {key, version}, :ok ->
      if Clay.Storage.project_key?(key, project_id) do
        case send_request(config, :delete, key, params: [{"versionId", version}]) |> success() do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  @impl Clay.Storage
  def presign_get(config, key), do: presign(config, key, [])

  @impl Clay.Storage
  def presign_attachment(config, key, name) do
    presign(config, key, [
      {"response-content-disposition", Clay.Downloads.disposition(name)},
      {"response-content-type", "application/octet-stream"},
      {"response-cache-control", "private, no-store"}
    ])
  end

  defp presign(config, key, query) do
    with true <- Clay.Storage.valid_key?(key),
         {:ok, config} <- InstanceRole.put_credentials(config) do
      options = [
        access_key_id: config.access_key_id,
        secret_access_key: config.secret_access_key,
        region: config.region,
        service: :s3,
        datetime: DateTime.utc_now(),
        method: :get,
        url: url(config, key),
        expires: 300,
        query:
          query ++
            if(config[:session_token],
              do: [{"X-Amz-Security-Token", config.session_token}],
              else: []
            )
      ]

      {:ok, options |> Req.Utils.aws_sigv4_url() |> URI.to_string()}
    else
      false -> {:error, :invalid_key}
      error -> error
    end
  end

  @impl Clay.Storage
  def presign_post(config, key, limit, sha) do
    with {:ok, config} <- InstanceRole.put_credentials(config),
         do: Clay.Storage.PostPolicy.sign(config, key, limit, sha, url(config, ""))
  end

  def url(config, key) do
    key =
      key
      |> String.split("/")
      |> Enum.map(fn part -> URI.encode(part, &URI.char_unreserved?/1) end)
      |> Enum.join("/")

    case config[:endpoint] do
      nil -> "https://#{config.bucket}.s3.#{config.region}.amazonaws.com/#{key}"
      endpoint -> "#{String.trim_trailing(endpoint, "/")}/#{config.bucket}/#{key}"
    end
  end

  defp request(config, method, key, opts \\ []) do
    if Clay.Storage.valid_key?(key) do
      send_request(config, method, key, opts)
    else
      {:error, :invalid_key}
    end
  end

  defp send_request(config, method, key, opts) do
    with {:ok, config} <- InstanceRole.put_credentials(config) do
      signing = [
        access_key_id: config.access_key_id,
        secret_access_key: config.secret_access_key,
        region: config.region,
        service: :s3,
        token: config[:session_token]
      ]

      case Req.request(
             [
               method: method,
               url: url(config, key),
               aws_sigv4: signing,
               decode_body: false,
               retry: false,
               redirect: false,
               receive_timeout: to_timeout(second: 30)
             ] ++ opts ++ (config[:request_options] || [])
           ) do
        {:ok, %{status: status} = response} when status in 200..299 -> {:ok, response}
        {:ok, %{status: 404}} -> {:error, :not_found}
        {:ok, %{status: 412}} -> {:error, :object_changed}
        {:ok, %{status: status}} -> {:error, {:s3, status}}
        {:error, _} = error -> error
      end
    end
  end

  defp success({:ok, _}), do: :ok
  defp success(error), do: error

  defp encryption_headers(config),
    do: config |> Clay.Storage.Encryption.fields() |> Enum.to_list()
end
