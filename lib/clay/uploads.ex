defmodule Clay.Uploads do
  @moduledoc "Hosted upload policy and browser POST metadata. File bytes belong in S3 staging."

  alias Clay.Hosted

  # The upload bucket's lifecycle rule deletes
  # staged objects this long after upload.
  @expiry_days 7

  @images ~w(.jpg .jpeg .png .webp .heic .heif)
  @meshes ~w(.stl .obj .ply .glb .gltf .usdz .usd .off .3mf)
  @steps ~w(.step .stp)

  # Phoenix LiveView requires positive integer caps for max_entries and max_file_size.
  # Owner-local mode (dev service and packaged Clay Local) sets practical unbounded caps
  # and bypasses upload rate limiting, while hosted mode enforces strict tenant limits.
  @local_max_entries 10_000
  @local_max_file_size 100_000_000_000
  @hosted_parser_length 8_000_000
  @local_parser_length 1_000_000_000

  def accept, do: @images ++ @meshes ++ @steps

  def local_max_entries, do: @local_max_entries
  def local_max_file_size, do: @local_max_file_size
  def hosted_parser_length, do: @hosted_parser_length
  def local_parser_length, do: @local_parser_length

  @doc "Per-surface entry cap: hosted keeps its cap; owner-local mode is practically unbounded."
  def max_entries(hosted_max) when is_integer(hosted_max) and hosted_max > 0 do
    if Hosted.enabled?(), do: hosted_max, else: @local_max_entries
  end

  @doc "Per-surface file byte cap: hosted stays <= 100 MB; owner-local mode is practically unbounded."
  def max_file_size(hosted_max) when is_integer(hosted_max) and hosted_max > 0 do
    if Hosted.enabled?(), do: min(hosted_max, 100_000_000), else: @local_max_file_size
  end

  def image_type?(name), do: String.downcase(Path.extname(name)) in @images

  def byte_limit(name) do
    case String.downcase(Path.extname(name)) do
      ext when ext in @images -> {:ok, 25_000_000}
      ext when ext in @meshes -> {:ok, 50_000_000}
      ext when ext in @steps -> {:ok, 100_000_000}
      _ -> {:error, "That file type is not available in hosted Clay"}
    end
  end

  def worker_only do
    if not Hosted.enabled?() or Hosted.role() == :worker,
      do: :ok,
      else: {:error, "File processing requires the Clay worker"}
  end

  def options(opts) do
    if Hosted.enabled?() do
      opts
      |> Keyword.put(:accept, hosted_accept(opts[:accept]))
      |> Keyword.put(:max_file_size, min(opts[:max_file_size] || 100_000_000, 100_000_000))
      |> Keyword.put(:external, &presign/2)
    else
      # Owner-local mode bypasses RateLimitedUploadWriter so multi-file batches never hit 20/min.
      opts
    end
  end

  defp hosted_accept(nil), do: accept()
  defp hosted_accept(:any), do: accept()

  defp hosted_accept(items),
    do: Enum.filter(accept(), &(&1 in items or (&1 in @images and "image/*" in items)))

  def presign(entry, socket) do
    project = socket.assigns.project
    scope = Clay.Project.key(project)
    now = DateTime.utc_now()

    with :ok <- Clay.Authz.authorize(socket.assigns[:current_scope], :write, project),
         :ok <-
           Clay.Admission.check(:uploads, socket.assigns.current_scope, socket.assigns.client_ip),
         {:ok, limit} <- byte_limit(entry.client_name),
         true <- entry.client_size in 1..limit,
         {:ok, config} <- s3_config(),
         {:ok, post} <- Clay.Uploads.PostPolicy.sign(config, scope, entry.client_name, now) do
      metadata = %{
        uploader: "ClayS3",
        url: post.url,
        fields: post.fields,
        key: post.fields["key"],
        client_name: entry.client_name,
        client_size: entry.client_size,
        signed_at: DateTime.to_iso8601(now)
      }

      {:ok, metadata, socket}
    else
      false ->
        {:error, %{reason: "That file is too large"}, socket}

      {:error, {:rate_limited, _} = reason} ->
        {:error, %{reason: Clay.Admission.message(reason)}, socket}

      {:error, reason} ->
        {:error, %{reason: reason}, socket}
    end
  end

  @doc "Where browser uploads are staged: the upload bucket, or project storage without one."
  def backend do
    case Application.get_env(:clay, :upload_s3) do
      nil -> Clay.Storage.backend()
      config -> {Clay.Storage.S3, config}
    end
  end

  @doc "The upload bucket's browser origin, for the app's Content-Security-Policy."
  def origin do
    case Application.get_env(:clay, :upload_s3) do
      %{bucket: bucket, region: region} = config when is_binary(bucket) and is_binary(region) ->
        Clay.Uploads.PostPolicy.url(config)

      _ ->
        nil
    end
  end

  @doc """
  Whether the upload bucket may already have deleted a staged upload. Its
  lifecycle counts from the upload, which lands within five minutes of
  `signed_at`, when control signed the POST; an upload recorded without one
  counts from `at`, its chat entry's time. Project storage, used without an
  upload bucket, expires nothing. A time that isn't ISO 8601 text counts as
  recent.
  """
  def expired?(upload, at) do
    with %{} <- Application.get_env(:clay, :upload_s3),
         time when is_binary(time) <- upload["signed_at"] || at,
         {:ok, signed, _offset} <- DateTime.from_iso8601(time) do
      DateTime.diff(DateTime.utc_now(), signed, :day) >= @expiry_days
    else
      _ -> false
    end
  end

  defp s3_config do
    case Application.get_env(:clay, :upload_s3) do
      %{} = config ->
        case Clay.AWS.InstanceRole.put_credentials(config) do
          {:ok, config} -> {:ok, config}
          {:error, _} -> {:error, "Uploads are unavailable right now. Try again in a minute."}
        end

      _ ->
        {:error, "Hosted upload storage is not configured"}
    end
  end

  @doc "Records an untrusted staged claim for the later worker handoff; never reads file bytes."
  def record(project, metadata, entry, purpose) do
    with {:ok, fields} <- staged_entry(project, metadata, entry, purpose) do
      Clay.Chat.append(project, :status, fields)
      :ok
    end
  end

  @doc "The chat entry fields `record/4` appends, for a caller that saves them in its own transaction."
  def staged_entry(project, metadata, entry, purpose) do
    expected_prefix = "staging/#{Clay.Project.key(project)}/"

    with %{key: key} when is_binary(key) <- metadata,
         true <- String.starts_with?(key, expected_prefix),
         true <- Path.basename(key) == String.replace_prefix(key, expected_prefix, ""),
         {:ok, limit} <- byte_limit(entry.client_name),
         true <- entry.client_size in 1..limit do
      {:ok,
       [
         text: "Upload received. Waiting for file processing.",
         level: "info",
         staged_upload: %{
           key: key,
           client_name: entry.client_name,
           client_size: entry.client_size,
           purpose: purpose,
           signed_at: metadata[:signed_at]
         }
       ]}
    else
      _ -> {:error, "Invalid staged upload"}
    end
  end
end
