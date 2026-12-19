defmodule ClayWeb.FileController do
  use ClayWeb, :controller

  alias Clay.Projects

  def fetch(conn, params), do: prepare(conn, params, :fetch)

  def prepare(conn, %{"path" => parts}) do
    prepare(conn, %{"path" => parts}, :download)
  end

  defp prepare(conn, %{"path" => parts}, mode) do
    if Clay.Hosted.enabled?() do
      with {:ok, key} <-
             Clay.Downloads.prepare(
               conn.assigns.current_scope,
               conn.assigns.authorized_project,
               Enum.join(parts, "/"),
               mode
             ) do
        download(conn, String.split(key, "/"), List.last(parts), mode)
      else
        _ -> send_resp(conn, 404, "not found")
      end
    else
      local_file(conn, parts)
    end
  end

  def show(conn, %{"path" => parts}) do
    if Clay.Hosted.enabled?() do
      download(conn, parts)
    else
      local_file(conn, parts)
    end
  end

  def stls_zip(conn, params) do
    if Clay.Hosted.enabled?() do
      send_resp(conn, 404, "not found")
    else
      project = conn.assigns.authorized_project
      source = params["source"]

      with {:ok, target, _name} <- Clay.Export.source(project, source),
           entries when entries != [] <- collect_stls(project, target, source),
           {:ok, {_name, zip_bytes}} <- :zip.create(~c"stls.zip", entries, [:memory]) do
        filename = "#{Clay.Project.stem(project)}-stls.zip"

        conn
        |> put_resp_content_type("application/zip", nil)
        |> put_resp_header("cache-control", "private, no-store")
        |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
        |> send_resp(200, zip_bytes)
      else
        _ -> send_resp(conn, 404, "not found")
      end
    end
  end

  defp collect_stls(project, target, source) do
    from_scene =
      for o <- Clay.Scene.load(target).objects,
          o.role == "part" and not Clay.Laser.part?(o),
          stl = Clay.Assembly.stl_path(target, o.id),
          {:ok, path} <- [Projects.safe_path(target, stl)],
          File.regular?(path),
          {:ok, bytes} <- [File.read(path)],
          do: {"#{o.id}.stl", bytes}

    seen = MapSet.new(from_scene, &elem(&1, 0))

    from_dir =
      case Projects.safe_path(target, ".clay/out/objects") do
        {:ok, dir} ->
          dir
          |> Path.join("*.stl")
          |> Path.wildcard()
          |> Enum.sort()
          |> Enum.reject(&Regex.match?(~r/\.[0-9a-f]{64}\.stl$/i, &1))
          |> Enum.flat_map(fn file ->
            name = Path.basename(file)

            with false <- MapSet.member?(seen, name),
                 {:ok, safe} <- Projects.safe_path(target, file),
                 true <- File.regular?(safe),
                 {:ok, bytes} <- File.read(safe) do
              [{name, bytes}]
            else
              _ -> []
            end
          end)

        :error ->
          []
      end

    files = from_scene ++ from_dir

    files =
      if files != [] do
        files
      else
        with {:ok, model} <- Projects.safe_path(target, ".clay/out/model.stl"),
             true <- File.regular?(model),
             {:ok, bytes} <- File.read(model) do
          [{"#{Clay.Project.stem(target)}.stl", bytes}]
        else
          _ -> fallback_report_stls(project, source)
        end
      end

    Enum.map(files, fn {name, bytes} -> {String.to_charlist(name), bytes} end)
  end

  defp fallback_report_stls(project, source) do
    case Clay.Export.last_source(project, source) do
      %{} = report ->
        rels =
          for(plate <- report["plates"] || [], o <- plate["objects"] || [], do: o["stl"]) ++
            Map.values(report["recovery"] || %{})

        rels
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()
        |> Enum.flat_map(fn rel ->
          with {:ok, path} <- Projects.safe_path(project, rel),
               true <- File.regular?(path),
               {:ok, bytes} <- File.read(path) do
            [{Path.basename(rel), bytes}]
          else
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  defp download(conn, parts, default_name \\ nil, mode \\ :download) do
    key = Enum.join(parts, "/")
    name = conn.params["download"]

    name =
      if name in [nil, "", "1"], do: default_name || List.last(parts) || "download", else: name

    with {:ok, url} <-
           Clay.Downloads.handoff(
             conn.assigns.current_scope,
             get_session(conn, :user_token),
             conn.assigns.authorized_project,
             key,
             name,
             mode
           ) do
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("referrer-policy", "no-referrer")
      |> redirect(external: url)
    else
      _ -> send_resp(conn, 404, "not found")
    end
  end

  # Routed on the path as resolved inside the project, so no spelling of a package
  # file (a "..", an encoded "/" or another case on a case-blind disk) skips its check.
  # An export in progress is no package yet.
  defp local_file(conn, parts) do
    project = conn.assigns.authorized_project

    with {:ok, rel} <- Projects.relative_path(project, Path.join(parts)) do
      pieces = Path.split(rel)

      if Enum.map(Enum.take(pieces, 3), &String.downcase/1) == [".clay", "out", "drafts"] do
        case Enum.drop(pieces, 3) do
          [id | [_ | _] = rest] ->
            if Clay.Export.id?(String.downcase(id)),
              do: package_file(conn, String.downcase(id), Path.join(rest)),
              else: send_resp(conn, 404, "not found")

          _ ->
            send_resp(conn, 404, "not found")
        end
      else
        local_project_file(conn, rel)
      end
    else
      _ -> send_resp(conn, 404, "not found")
    end
  end

  defp local_project_file(conn, rel) do
    case Path.split(rel) do
      [top, "." <> _ | _] ->
        if export?(top), do: send_resp(conn, 404, "not found"), else: plain_file(conn, rel)

      [top, id | [_ | _] = rest] ->
        if export?(top) and Clay.Export.id?(String.downcase(id)),
          do: package_file(conn, String.downcase(id), Path.join(rest)),
          else: plain_file(conn, rel)

      _ ->
        plain_file(conn, rel)
    end
  end

  defp export?(top), do: String.downcase(top) == "export"

  # A package file goes out as the bytes just checked against its manifest. One that
  # is gone or changed refuses in its own scope, and nothing stands in for it.
  defp package_file(conn, id, rel) do
    project = conn.assigns.authorized_project

    case Clay.Export.package_file(project, id, rel) do
      {:ok, bytes} ->
        conn
        |> put_resp_content_type(MIME.from_path(rel), nil)
        |> put_resp_header("cache-control", "private, max-age=31536000, immutable")
        |> disposition(rel, conn.params["download"])
        |> send_resp(200, bytes)

      {:error, :unknown} ->
        send_resp(conn, 404, "not found")

      {:error, reason} ->
        if Clay.Hosted.owner_mode?() do
          serve_package_file_on_disk(conn, project, id, rel)
        else
          conn
          |> put_resp_content_type("text/plain")
          |> put_resp_header("cache-control", "private, no-store")
          |> send_resp(409, Clay.Export.refusal(project, id, reason))
        end
    end
  end

  defp serve_package_file_on_disk(conn, project, id, rel) do
    pkg_rel = Path.relative_to(Clay.Export.package_dir(project, id), project.dir)

    with {:ok, path} <- Clay.SafePath.resolve(project.dir, Path.join(pkg_rel, rel)),
         true <- File.regular?(path),
         {:ok, bytes} <- File.read(path) do
      conn
      |> put_resp_content_type(MIME.from_path(rel), nil)
      |> put_resp_header("cache-control", "private, no-store")
      |> disposition(rel, conn.params["download"])
      |> send_resp(200, bytes)
    else
      _ -> send_resp(conn, 404, "not found")
    end
  end

  @inline_mesh_limit 8 * 1024 * 1024

  defp plain_file(conn, rel) do
    with project = conn.assigns.authorized_project,
         {:ok, path} <- Projects.safe_path(project, rel),
         true <- File.regular?(path) do
      conn
      |> put_resp_content_type(MIME.from_path(path), nil)
      |> put_resp_header("cache-control", "private, max-age=31536000")
      |> disposition(path, conn.params["download"])
      |> send_project_file(path)
    else
      _ -> send_resp(conn, 404, "not found")
    end
  end

  defp send_project_file(conn, path) do
    if Path.basename(path) == "scene.json" do
      send_scene(conn, path)
    else
      send_asset(conn, path)
    end
  end

  # A render can replace scene.json between send_file's stat and open.
  # Read one version through a single handle, even for large scenes.
  defp send_scene(conn, path) do
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    case File.open(path, [:read, :binary], &stream_scene(conn, &1)) do
      {:ok, conn} -> conn
      {:error, _} -> send_resp(conn, 404, "not found")
    end
  end

  defp stream_scene(conn, file) do
    file
    |> IO.binstream(64 * 1024)
    |> Enum.reduce_while(send_chunked(conn, 200), fn bytes, conn ->
      case chunk(conn, bytes) do
        {:ok, conn} -> {:cont, conn}
        {:error, _} -> {:halt, conn}
      end
    end)
  end

  # send_file bypasses Bandit's response compression. Bound the in-memory path
  # to inline viewer STLs; downloads and larger files keep the file transport.
  defp send_asset(conn, path) do
    case precompressed(conn, path) do
      {:ok, gzip} ->
        conn
        |> put_resp_header("content-encoding", "gzip")
        |> put_resp_header("vary", "accept-encoding")
        |> send_file(200, gzip)

      :none ->
        send_raw_file(conn, path)
    end
  end

  defp precompressed(conn, path) do
    with true <- String.downcase(Path.extname(path)) == ".stl" and is_nil(conn.params["download"]),
         true <- accepts_gzip?(conn),
         {:ok, gzip} <- Projects.safe_path(conn.assigns.authorized_project, path <> ".gz"),
         true <- File.regular?(gzip),
         {:ok, bytes} <- File.read(path),
         {:ok, h} <- mesh_hash(conn.assigns.authorized_project, path),
         ^h <- Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) do
      {:ok, gzip}
    else
      _ -> :none
    end
  end

  defp mesh_hash(project, path) do
    case Regex.run(~r/\.([a-f0-9]{64})\.stl$/, path) do
      [_, h] ->
        {:ok, h}

      _ ->
        with {:ok, json} <- Projects.safe_path(project, Path.rootname(path) <> ".json"),
             {:ok, meta} <- File.read(json),
             {:ok, %{"h" => h}} <- Jason.decode(meta),
             do: {:ok, h}
    end
  end

  defp accepts_gzip?(conn) do
    conn
    |> get_req_header("accept-encoding")
    |> Enum.join(",")
    |> String.split(",")
    |> Enum.any?(fn entry ->
      case String.split(String.trim(entry), ";") do
        ["gzip" | params] -> not Enum.any?(params, &Regex.match?(~r/^\s*q=0(?:\.0*)?\s*$/, &1))
        _ -> false
      end
    end)
  end

  defp send_raw_file(conn, path) do
    conn =
      if String.downcase(Path.extname(path)) == ".stl",
        do: put_resp_header(conn, "vary", "accept-encoding"),
        else: conn

    with true <- String.downcase(Path.extname(path)) == ".stl" and is_nil(conn.params["download"]),
         %{size: size} when size <= @inline_mesh_limit <- File.stat!(path),
         bytes when is_binary(bytes) and byte_size(bytes) <= @inline_mesh_limit <-
           File.open!(path, [:read, :binary], &IO.binread(&1, @inline_mesh_limit + 1)) do
      send_resp(conn, 200, bytes)
    else
      :eof -> send_resp(conn, 200, "")
      _ -> send_file(conn, 200, path)
    end
  end

  # Pictures and data a plugin ships for the app (the texture plugin's swatches and
  # preview heightmaps), never its code.
  @plugin_exts ~w(.png .jpg .jpeg .webp .svg .json)

  def plugin(conn, %{"plugin" => id, "path" => parts}) do
    with false <- Clay.Hosted.enabled?(),
         %{"dir" => dir} <- Clay.Plugins.get(id),
         {:ok, path} <- Projects.safe_path(dir, Path.join(parts)),
         true <- String.downcase(Path.extname(path)) in @plugin_exts,
         true <- File.regular?(path) do
      conn
      |> put_resp_content_type(MIME.from_path(path), nil)
      |> put_resp_header("cache-control", "public, max-age=3600")
      |> send_file(200, path)
    else
      _ -> send_resp(conn, 404, "not found")
    end
  end

  # Agents write project files, so only types a browser shows without running
  # anything open in a tab; HTML, SVG and the rest download.
  @inline_exts ~w(.png .jpg .jpeg .webp .gif .stl .glb .pdf)

  defp disposition(conn, path, nil) do
    if String.downcase(Path.extname(path)) in @inline_exts,
      do: conn,
      else: disposition(conn, path, "")
  end

  defp disposition(conn, path, name) do
    name = if name in ["", "1"], do: Path.basename(path), else: name
    put_resp_header(conn, "content-disposition", ~s(attachment; filename="#{name}"))
  end
end
