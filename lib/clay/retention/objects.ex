defmodule Clay.Retention.Objects do
  @moduledoc false
  import Ecto.Query
  alias Clay.{Repo, Storage, Uploads}
  alias Clay.Retention.Data

  def collect(project, root, backend) do
    with {:ok, uploads} <- uploads(project, root, upload_backend(backend)),
         {:ok, artifacts} <- artifacts(project, root, backend) do
      {:ok, uploads ++ artifacts, Enum.any?(artifacts, &stl?/1)}
    end
  end

  defp uploads(project, root, backend) do
    entries =
      Data.rows(Data.project_query("chat_events", [project.id])) ++
        Data.rows(Data.history_query("private_chat_entries", [project.id]))

    entries
    |> Enum.flat_map(fn row ->
      case row["entry"]["staged_upload"] do
        nil -> []
        upload -> [{upload, row["entry"]["at"]}]
      end
    end)
    |> Enum.uniq_by(fn {upload, _at} -> upload end)
    |> collect(fn {upload, at} ->
      with %{"key" => key, "client_name" => name} <- upload,
           true <- filename?(name) and Storage.valid_key?(key),
           ["staging", id, object] when id == project.id <- String.split(key, "/"),
           {:ok, limit} <- Uploads.byte_limit(name),
           {:ok, bytes} <- Storage.call(backend, :get, [key]),
           true <- byte_size(bytes) in 1..limit,
           true <- is_nil(upload["client_size"]) or upload["client_size"] == byte_size(bytes) do
        write(root, "uploads/#{project.id}/#{object}/#{name}", bytes)
      else
        {:error, reason} when reason in [:not_found, :enoent] ->
          if Uploads.expired?(upload, at), do: :skip, else: {:error, :invalid_upload}

        _ ->
          {:error, :invalid_upload}
      end
    end)
  end

  defp artifacts(project, root, backend) do
    events =
      Repo.all(
        from(e in "worker_events",
          join: s in Clay.Sessions.Session,
          on: e.session_id == s.id,
          where:
            s.project_id == ^project.id and s.tenant_id == ^project.tenant_id and
              e.kind == "artifact",
          order_by: [e.session_id, e.seq],
          select: {s.id, e.payload}
        ),
        log: false
      )

    events
    |> Enum.uniq()
    |> collect(fn {session_id, claim} ->
      name = claim["name"] || Path.basename(claim["key"] || "artifact")

      with true <- filename?(name),
           {:ok, bytes} <- Clay.Runner.Artifacts.fetch(session_id, claim, backend) do
        ["staging", ^session_id, _, lease, object] = String.split(claim["key"], "/")
        write(root, "artifacts/#{project.id}/#{session_id}/#{lease}/#{object}/#{name}", bytes)
      else
        _ -> {:error, :invalid_artifact}
      end
    end)
  end

  defp collect(items, fetch) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, files} ->
      case fetch.(item) do
        {:ok, file} -> {:cont, {:ok, [file | files]}}
        :skip -> {:cont, {:ok, files}}
        error -> {:halt, error}
      end
    end)
  end

  defp write(root, name, bytes) do
    path = Path.join(root, name)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, bytes, [:binary, :exclusive]),
         do: {:ok, String.to_charlist(name)}
  end

  defp filename?(name),
    do:
      is_binary(name) and name not in ["", ".", ".."] and String.valid?(name) and
        not String.contains?(name, ["/", "\\", ":", <<0>>])

  defp stl?(name), do: name |> List.to_string() |> Path.extname() |> String.downcase() == ".stl"

  defp upload_backend(fallback) do
    case Application.get_env(:clay, :upload_s3) do
      nil -> fallback
      config -> {Storage.S3, config}
    end
  end
end
