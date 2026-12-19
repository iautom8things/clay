defmodule Clay.Uploads.Validation do
  @moduledoc "Worker-only upload preflight before image, mesh, archive, or plugin parsing."

  def validate(path, client_name \\ nil) do
    if Clay.Hosted.enabled?() do
      with :ok <- Clay.Uploads.worker_only(),
           {:ok, limit} <- Clay.Uploads.byte_limit(client_name || path),
           {:ok, %{type: :regular, size: size}} when size > 0 and size <= limit <-
             File.lstat(path) do
        inspect_file(path, client_name || path)
      else
        {:error, reason} when is_binary(reason) -> {:error, reason}
        _ -> {:error, "Upload is missing, linked, empty, or exceeds its byte limit"}
      end
    else
      :ok
    end
  end

  def validate_image(path) do
    if Clay.Hosted.enabled?() do
      with :ok <- Clay.Uploads.worker_only(),
           true <- Clay.Uploads.image_type?(path) do
        validate(path)
      else
        false -> {:error, "That image type is not available in hosted Clay"}
        error -> error
      end
    else
      :ok
    end
  end

  def validate_tree(value) when is_map(value), do: validate_tree(Map.values(value))

  def validate_tree(values) when is_list(values) do
    Enum.reduce_while(values, :ok, fn value, :ok ->
      case validate_tree(value) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # A plugin reads the copies Clay made in its run's in/ folder, by absolute
  # path; a project-relative name, such as a mesh object's source file, is
  # only a record of where the copy came from.
  def validate_tree(value) when is_binary(value) do
    if String.downcase(Path.extname(value)) in Clay.Uploads.accept() and
         Path.type(value) == :absolute,
       do: validate(value),
       else: :ok
  end

  def validate_tree(_), do: :ok

  defp inspect_file(path, name) do
    script =
      Application.fetch_env!(:clay, :py_project)
      |> Path.join("src/clay_py/upload_validation.py")

    case Clay.Process.cmd("python3", ["-I", script, path, name],
           env: Clay.Hosted.env(),
           timeout: to_timeout(second: 30),
           max_output: 4096
         ) do
      {_, 0} -> :ok
      {message, _} -> {:error, "Upload rejected: #{String.trim(message)}"}
    end
  end
end
