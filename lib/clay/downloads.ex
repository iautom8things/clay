defmodule Clay.Downloads do
  @moduledoc "Short-lived, session-bound handoff to the isolated download origin."

  alias Clay.{Accounts, Authz, Project, Repo, Storage}
  alias Clay.Accounts.Scope
  alias Clay.Projects.Record
  alias Clay.Sessions.Session

  @salt "download-handoff-v1"
  @fetch_salt "fetch-handoff-v1"
  @max_age 60
  @max_file_bytes 300_000_000

  def origin do
    if value = Application.get_env(:clay, :download_origin) do
      uri = URI.parse(value)
      URI.to_string(%{uri | host: normalize_host(uri.host)})
    end
  end

  def download_host?(host) do
    case origin() do
      nil -> false
      origin -> normalize_host(host) == URI.parse(origin).host
    end
  end

  defp normalize_host(host), do: host |> String.downcase() |> String.trim_trailing(".")

  def file_url(project, relative, name \\ nil) do
    route = if Clay.Hosted.enabled?(), do: "downloads", else: "files"

    path =
      relative
      |> String.split("/")
      |> Enum.map_join("/", fn segment -> URI.encode(segment, &URI.char_unreserved?/1) end)

    "/#{route}/#{Project.key(project)}/#{path}?download=" <>
      URI.encode_www_form(name || Path.basename(relative))
  end

  def fetch_url(project, relative, version) do
    route = if Clay.Hosted.enabled?(), do: "project-assets", else: "files"

    path =
      relative
      |> String.split("/")
      |> Enum.map_join("/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))

    "/#{route}/#{Project.key(project)}/#{path}?v=#{URI.encode_www_form(to_string(version))}"
  end

  def prepare(actor, project, relative, mode \\ :download) do
    backend = Storage.backend()

    with :ok <- Authz.authorize(actor, :read, project),
         true <- is_binary(origin()),
         {Storage.S3, _} <- backend,
         {:ok, path} <- Clay.Projects.safe_path(project, relative),
         {:ok, %{type: :regular, size: size} = stat} when size <= @max_file_bytes <-
           File.stat(path),
         {:ok, key} <-
           Clay.Downloads.Preparation.run(
             project.tenant_id,
             size + 1,
             fn ->
               with {:ok, data} <- Clay.Downloads.Reader.read(path, stat) do
                 :erlang.garbage_collect()
                 Clay.Downloads.Snapshots.publish(backend, project, data)
               end
             end,
             Clay.Downloads.Preparation,
             mode
           ) do
      {:ok, key}
    else
      _ -> {:error, :not_found}
    end
  end

  def project(actor, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Record{} = record <- Repo.get(Record, id),
         project = %Project{
           id: record.id,
           tenant_id: record.tenant_id,
           slug: record.slug,
           dir: record.dir
         },
         :ok <- Authz.authorize(actor, :read, project) do
      {:ok, project}
    else
      _ -> {:error, :not_found}
    end
  end

  def handoff(actor, session_token, project, key, name, mode \\ :download) do
    with true <- is_binary(origin()) and is_binary(session_token) and is_binary(name),
         :ok <- authorize(actor, project, key),
         {:ok, _} <- Storage.call(Storage.backend(), :head, [key]) do
      token =
        Phoenix.Token.encrypt(
          ClayWeb.Endpoint,
          salt(mode),
          {session_token, project.id, key, name}
        )

      route = if mode == :fetch, do: "fetch", else: "download"
      {:ok, origin() <> "/#{route}/" <> token}
    else
      _ -> {:error, :not_found}
    end
  end

  def redeem(token, mode \\ :download) do
    with {:ok, {session_token, project_id, key, name}} <-
           Phoenix.Token.decrypt(ClayWeb.Endpoint, salt(mode), token, max_age: @max_age),
         {user, _inserted_at} <- Accounts.get_user_by_session_token(session_token),
         {:ok, project} <- project(Scope.for_user(user), project_id),
         :ok <- authorize(Scope.for_user(user), project, key),
         {:ok, _} <- Storage.call(Storage.backend(), :head, [key]),
         {:ok, url} <- Storage.call(Storage.backend(), :presign_attachment, [key, name]),
         true <-
           normalize_host(URI.parse(url).host) !=
             normalize_host(ClayWeb.Endpoint.config(:url)[:host]) do
      {:ok, url, disposition(name)}
    else
      _ -> {:error, :not_found}
    end
  end

  defp salt(:download), do: @salt
  defp salt(:fetch), do: @fetch_salt

  def disposition(name) do
    name = name |> String.replace("\\", "/") |> Path.basename()
    name = String.replace(name, ~r/[\x00-\x1f\x7f";]/u, "_") |> String.slice(0, 180)
    name = if name in ["", ".", ".."], do: "download", else: name
    "attachment; filename*=UTF-8''" <> URI.encode(name, &URI.char_unreserved?/1)
  end

  defp authorize(actor, project, key) do
    with :ok <- Authz.authorize(actor, :read, project),
         true <- Storage.valid_key?(key),
         true <- owned_key?(project, String.split(key, "/")) do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  defp owned_key?(%Project{id: id}, ["checkpoints", id, sha]),
    do: Regex.match?(~r/\A[0-9a-f]{64}\z/, sha)

  defp owned_key?(%Project{id: id}, ["downloads", id, sha]),
    do: Regex.match?(~r/\A[0-9a-f]{64}\z/, sha)

  defp owned_key?(%Project{id: id, tenant_id: tenant}, ["staging", session_id, id, lease, object]) do
    with {:ok, _} <- Ecto.UUID.cast(session_id),
         {:ok, _} <- Ecto.UUID.cast(lease),
         {:ok, _} <- Ecto.UUID.cast(object),
         %Session{project_id: ^id, tenant_id: ^tenant} <- Repo.get(Session, session_id) do
      true
    else
      _ -> false
    end
  end

  defp owned_key?(_project, _parts), do: false
end
