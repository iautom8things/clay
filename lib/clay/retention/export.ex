defmodule Clay.Retention.Export do
  @moduledoc "Owner-only ZIP export of durable JSON, project files including STL, and checkpoints."
  import Ecto.Query
  alias Clay.{Authz, Repo, Storage}
  alias Clay.Accounts.{Scope, Tenant, User}
  alias Clay.Projects.Record
  alias Clay.Retention.{Data, Files, Objects}

  def build(scope, backend \\ Storage.backend())

  def build(scope, backend), do: with_archive(scope, &File.read/1, backend)

  @doc """
  Creates a temporary archive under `dir`, calls the consumer, and removes it
  after the consumer returns.

  Only the account snapshot runs in a database transaction. Project files,
  uploads, artifacts and checkpoints are copied to disk one at a time
  afterwards, so a large tenant never holds a connection or a row lock while
  storage is read.
  """
  def with_archive(scope, consume, backend \\ Storage.backend(), dir \\ System.tmp_dir!()) do
    root = Path.join(dir, "clay-data-#{Ecto.UUID.generate()}")

    try do
      with :ok <- File.mkdir(root),
           :ok <- File.chmod(root, 0o700),
           {:ok, archive} <- create(scope, root, backend) do
        consume.(archive)
      end
    after
      File.rm_rf(root)
    end
  end

  defp create(%Scope{user: %User{}, tenant_id: tenant_id} = scope, root, backend) do
    with :ok <- Authz.authorize(scope, :read, {:tenant, tenant_id}),
         {:ok, {account, projects}} <- snapshot(scope),
         {:ok, files} <- project_files(projects, root, backend),
         :ok <- Authz.authorize(scope, :read, {:tenant, tenant_id}),
         account = Map.put(account, "files", Enum.map(files, &List.to_string/1)),
         :ok <- File.write(Path.join(root, "account.json"), Jason.encode!(account)) do
      archive = Path.join(root, "clay-data.zip")

      case :zip.create(String.to_charlist(archive), [~c"account.json" | files],
             cwd: String.to_charlist(root)
           ) do
        {:ok, _} -> {:ok, archive}
        {:error, _} -> {:error, :export_failed}
      end
    end
  end

  defp create(_, _, _), do: {:error, :forbidden}

  defp snapshot(%Scope{tenant_id: tenant_id} = scope) do
    Repo.transact(
      fn ->
        tenant = Repo.one!(from(t in Tenant, where: t.id == ^tenant_id, lock: "FOR SHARE"))
        user = Repo.get!(User, scope.user.id)

        with :ok <- Authz.authorize(scope, :read, {:tenant, tenant_id}) do
          projects = Repo.all(from(p in Record, where: p.tenant_id == ^tenant_id, order_by: p.id))

          account = %{
            "version" => 1,
            "exported_at" => DateTime.utc_now(),
            "user" =>
              user
              |> Map.from_struct()
              |> Map.take([:id, :email, :role, :confirmed_at, :inserted_at, :updated_at]),
            "settings" => tenant.settings,
            "projects" =>
              Enum.map(projects, fn project ->
                project
                |> Map.from_struct()
                |> Map.take([
                  :id,
                  :slug,
                  :storage_version,
                  :checkpoint_sha256,
                  :inserted_at,
                  :updated_at
                ])
                |> Map.put(:records, Data.project_data(project.id))
              end),
            "records" => Data.account_data(tenant_id)
          }

          {:ok, {account, projects}}
        end
      end,
      timeout: to_timeout(minute: 2)
    )
  end

  defp project_files(projects, root, backend) do
    Enum.reduce_while(projects, {:ok, []}, fn project, {:ok, files} ->
      with {:ok, local} <- local_files(project, root),
           {:ok, objects, printable?} <- Objects.collect(project, root, backend),
           :ok <- printable_export(project, local, printable?),
           {:ok, checkpoint} <- checkpoint_files(project, root, backend) do
        {:cont, {:ok, files ++ local ++ objects ++ checkpoint}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp local_files(project, root) do
    case File.lstat(project.dir) do
      {:error, :enoent} when not is_nil(project.checkpoint_sha256) ->
        {:ok, []}

      {:error, _} = error ->
        error

      {:ok, _} ->
        with {:ok, entries} <- Files.entries(project.dir) do
          Enum.reduce_while(entries, {:ok, []}, fn {name, path}, {:ok, files} ->
            destination = "projects/#{project.id}/#{name}"
            output = Path.join(root, destination)

            with :ok <- File.mkdir_p(Path.dirname(output)), :ok <- File.cp(path, output) do
              {:cont, {:ok, [String.to_charlist(destination) | files]}}
            else
              error -> {:halt, error}
            end
          end)
        end
    end
  end

  defp printable_export(%{checkpoint_sha256: nil}, _files, _printable?), do: :ok

  defp printable_export(_project, files, printable?) do
    local_printable? =
      Enum.any?(files, fn name ->
        name |> List.to_string() |> Path.extname() |> String.downcase() == ".stl"
      end)

    if local_printable? or printable?, do: :ok, else: {:error, :missing_printable_artifact}
  end

  defp checkpoint_file(%{checkpoint_sha256: nil}, _root, _backend), do: {:ok, []}

  defp checkpoint_file(project, root, backend) do
    checkpoint_object(
      project.id,
      project.checkpoint_sha256,
      "checkpoints/#{project.id}.tar.zst",
      root,
      backend
    )
  end

  defp checkpoint_files(project, root, backend) do
    previous =
      Repo.all(
        from(c in Clay.Storage.Checkpoint, where: c.project_id == ^project.id, select: c.sha256)
      )
      |> Enum.uniq()
      |> Enum.reject(&(&1 == project.checkpoint_sha256))

    with {:ok, current} <- checkpoint_file(project, root, backend) do
      Enum.reduce_while(previous, {:ok, current}, fn sha, {:ok, files} ->
        case checkpoint_object(
               project.id,
               sha,
               "checkpoints/#{project.id}/#{sha}.tar.zst",
               root,
               backend
             ) do
          {:ok, entries} -> {:cont, {:ok, files ++ entries}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp checkpoint_object(project_id, sha, name, root, backend) do
    key = Clay.Storage.Checkpoints.checkpoint_key(project_id, sha)

    with {:ok, data} <- Storage.call(backend, :get, [key]),
         true <- Storage.sha256(data) == sha,
         :ok <- File.mkdir_p(Path.dirname(Path.join(root, name))),
         :ok <- File.write(Path.join(root, name), data) do
      {:ok, [String.to_charlist(name)]}
    else
      false -> {:error, :checkpoint_mismatch}
      error -> error
    end
  end
end
