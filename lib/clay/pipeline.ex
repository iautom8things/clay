defmodule Clay.Pipeline do
  @moduledoc """
  Turns uploads into a reference mesh.

    * scan files (usdz, obj, ply, stl, glb) are imported as they are
    * a video is split into sharp frames, then reconstructed
    * 8+ photos go to Apple Object Capture on a Mac
    * fewer photos, or any photos in Clay Local, go to single-image 3D (Hugging Face spaces)

  Every path ends in `Clay.Studio.normalize_reference/3`, which writes
  `reference.stl`, `reference.glb` and `analysis.json`.
  Hosted Clay accepts mesh references that do not need Apple capture. Clay
  Local also takes photos and video, but USD scans need Clay on a Mac.
  """

  alias Clay.{Agent, Chat, Cli, Jobs, Project, Studio}

  require Logger

  @mesh ~w(.stl .obj .ply .glb .gltf .usdz .usd .off .3mf)
  @step ~w(.step .stp)
  @scad ~w(.scad)
  @video ~w(.mov .mp4 .m4v .webm)
  @image ~w(.jpg .jpeg .png .webp .heic .heif)
  @min_capture_photos 8

  def accept, do: @mesh ++ @step ++ @scad ++ @video ++ @image

  def kind(path) do
    ext = path |> Path.extname() |> String.downcase()

    cond do
      ext in @mesh -> :mesh
      ext in @step -> :step
      ext in @scad -> :scad
      ext in @video -> :video
      ext in @image -> :image
      true -> :unknown
    end
  end

  @doc """
  Moves an uploaded temp file into `.clay/media`, converting HEIC to JPEG so
  both the browser and the agent can read it; the HEIC itself stays in
  `.clay/media/originals`. Returns the stored path, or an error: a hosted
  validation error before storing, or a HEIC that couldn't be converted.
  """
  def store_upload(%Project{} = project, tmp_path, client_name) do
    with :ok <- Clay.Uploads.Validation.validate(tmp_path, client_name) do
      store_validated_upload(project, tmp_path, client_name)
    end
  end

  defp store_validated_upload(project, tmp_path, client_name) do
    dir = Project.media_dir(project)
    File.mkdir_p!(dir)
    base = client_name |> Path.basename() |> String.replace(~r/[^\w.\-]+/, "_")
    stamp = System.os_time(:millisecond) |> Integer.to_string() |> String.slice(-6..-1)
    seq = System.unique_integer([:positive, :monotonic])
    dest = Path.join(dir, "#{stamp}_#{seq}_#{base}")

    if heic?(base) do
      original = Path.join([dir, "originals", Path.basename(dest)])
      File.mkdir_p!(Path.dirname(original))
      File.cp!(tmp_path, original)

      case to_jpeg(original, Path.rootname(dest) <> ".jpg") do
        {:ok, jpg} ->
          jpg

        {:error, output} ->
          Logger.warning("sips couldn't convert #{base} to JPEG: #{output}")
          {:error, "Clay couldn't read #{client_name}. Try a JPEG or PNG."}
      end
    else
      File.cp!(tmp_path, dest)
      dest
    end
  end

  @doc "Whether `name` is a HEIC or HEIF photo, which Clay reads as JPEG."
  def heic?(name), do: String.downcase(Path.extname(name)) in ~w(.heic .heif)

  @doc "Converts the HEIC or HEIF photo at `src` to a JPEG at `jpg`, or says why it couldn't."
  def to_jpeg(src, jpg) do
    case Clay.Process.cmd("sips", ["-s", "format", "jpeg", src, "--out", jpg],
           stderr_to_stdout: true
         ) do
      {_, 0} -> {:ok, jpg}
      {output, _status} -> {:error, output}
    end
  end

  @doc "Starts a reference-building job for stored uploads. `opts[:agent]` kicks the agent when done."
  def build_reference(%Project{} = project, paths, opts \\ []) do
    groups = Enum.group_by(paths, &kind/1)

    with :ok <- reference_available(groups) do
      start_reference(project, paths, groups, opts)
    end
  end

  defp reference_available(groups) do
    meshes = groups[:mesh] || []

    cond do
      meshes != [] ->
        if Enum.any?(meshes, &(String.downcase(Path.extname(&1)) in ~w(.usd .usdz))),
          do: Clay.Hosted.mac_only(),
          else: :ok

      is_map_key(groups, :video) or is_map_key(groups, :image) ->
        Clay.Hosted.local_only()

      true ->
        :ok
    end
  end

  # Apple's Object Capture runs only on the owner's Mac.
  defp capture?(photos), do: length(photos) >= @min_capture_photos and Clay.Hosted.mac?()

  defp start_reference(project, paths, groups, opts) do
    meshes = groups[:mesh] || []
    videos = groups[:video] || []
    images = groups[:image] || []

    {label, fun} =
      cond do
        meshes != [] ->
          {"import scan", &import_meshes(project, meshes, &1)}

        videos != [] ->
          {"video to 3D", &from_videos(project, videos, &1)}

        capture?(images) ->
          {"photogrammetry", &from_photos(project, images, &1)}

        images != [] ->
          {"photo to 3D", &from_single_image(project, hd(images), &1)}

        true ->
          {nil, nil}
      end

    cond do
      fun != nil ->
        Jobs.start(Clay.Project.key(project), label, fn update ->
          case fun.(update) do
            {:ok, done} ->
              announce(project, label, done, paths, opts)
              {:ok, "reference ready"}

            {:error, reason} ->
              fallback(project, label, paths, reason, opts)
              {:error, reason}
          end
        end)

      paths != [] ->
        announce_files_only(project, paths, opts)
        :ok

      true ->
        nil
    end
  end

  # No mesh is not a dead end: the agent can still model from the photos and files themselves.
  defp fallback(project, label, paths, reason, opts) do
    short = reason |> to_string() |> String.split("\n") |> Enum.take(3) |> Enum.join(" ")

    Chat.append(project, :status,
      text: "Couldn't build a 3D reference (#{label}): #{short}",
      level: "error"
    )

    photos =
      case Enum.filter(paths, &(kind(&1) == :image)) do
        # A video leaves its frames behind; hand the agent a few of those instead.
        [] -> project |> Studio.media() |> Enum.take_every(8) |> Enum.take(4)
        images -> Enum.map(images, &Path.relative_to(&1, project.dir))
      end

    other_files =
      paths
      |> Enum.reject(&(kind(&1) == :image))
      |> Enum.map(&Path.relative_to(&1, project.dir))

    if opts[:agent] and (photos != [] or other_files != []) do
      notes = Enum.map(other_files, &"Uploaded file: #{&1}")

      body =
        Enum.join(
          [
            "The 3D reference couldn't be built, so work from the uploaded files and photos. Build a first parametric model and ask me for one real dimension."
            | notes
          ],
          "\n"
        )

      Agent.send_message(Clay.Project.key(project), body, photos)
    end
  end

  defp announce(project, label, done, paths, opts) do
    [x, y, z] = done["bbox_mm"] || [0, 0, 0]
    dims = "#{fmt(x)} × #{fmt(y)} × #{fmt(z)} mm"

    rel_paths = Enum.map(paths, &Path.relative_to(&1, project.dir))

    images =
      paths |> Enum.filter(&(kind(&1) == :image)) |> Enum.map(&Path.relative_to(&1, project.dir))

    extra_files = Enum.reject(rel_paths, &(&1 in images))

    extra_note =
      if length(paths) > 1 do
        " Saved all #{length(paths)} uploaded files in .clay/media."
      else
        ""
      end

    Chat.append(project, :status,
      text: "Reference mesh ready (#{label}): #{dims}.#{extra_note}",
      level: "info"
    )

    if opts[:agent] do
      file_lines =
        case extra_files do
          [] ->
            ""

          files ->
            "\nUploaded files in the batch (all preserved in the project):\n" <>
              Enum.map_join(files, "\n", &"- #{&1}") <> "\n"
        end

      Agent.send_message(
        Clay.Project.key(project),
        """
        A new reference mesh is ready from #{label} (#{dims} before any scale correction).
        Look at the reference photos and the analysis, then build a first parametric model of it.
        If the real size is unknown, ask me for one known dimension.#{file_lines}
        """,
        images
      )
    end
  end

  defp announce_files_only(project, paths, opts) do
    rel_paths = Enum.map(paths, &Path.relative_to(&1, project.dir))
    count = length(rel_paths)
    noun = if count == 1, do: "file", else: "files"

    Chat.append(project, :status,
      text: "Saved #{count} #{noun} to project media.",
      level: "info"
    )

    if opts[:agent] do
      listing = Enum.map_join(rel_paths, "\n", &"- #{&1}")

      Agent.send_message(
        Clay.Project.key(project),
        "Uploaded #{count} #{noun} to the project (inert in .clay/media until you use or import them):\n#{listing}"
      )
    end
  end

  defp fmt(n), do: :erlang.float_to_binary(n * 1.0, decimals: 1)

  defp import_meshes(project, [first | _rest], update), do: import_mesh(project, first, update)

  defp import_mesh(project, path, update) do
    update.(stage: "importing #{Path.basename(path)}")

    with {:ok, source} <- to_trimesh_format(project, path, update) do
      update.(stage: "normalizing")
      normalize(project, source)
    end
  end

  defp to_trimesh_format(project, path, update) do
    if String.downcase(Path.extname(path)) in ~w(.usdz .usd) do
      update.(stage: "converting USDZ")
      out = Path.join(recon_dir(project), "scan.obj")

      with {:ok, %{"output" => output}} <-
             observe(project, :convert, fn ->
               Cli.capture(["convert", "--input", path, "--output", out])
             end) do
        {:ok, output}
      end
    else
      {:ok, path}
    end
  end

  defp from_videos(project, videos, update) do
    per_video_max = max(div(60, max(length(videos), 1)), 10)

    extracted =
      Enum.reduce_while(videos, {:ok, []}, fn video, {:ok, acc} ->
        update.(stage: "extracting frames from #{Path.basename(video)}")
        seq = System.unique_integer([:positive, :monotonic])

        frames_dir =
          Path.join(
            Project.path(project, "frames"),
            "#{Path.rootname(Path.basename(video))}_#{seq}"
          )

        case Cli.py([
               "frames",
               "--video",
               video,
               "--out",
               frames_dir,
               "--max",
               Integer.to_string(per_video_max)
             ]) do
          {:ok, %{"frames" => frames}} -> {:cont, {:ok, acc ++ frames}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with {:ok, frames} <- extracted do
      cond do
        frames == [] -> {:error, "no frames extracted from uploaded videos"}
        capture?(frames) -> from_photos(project, frames, update, "sequential")
        true -> from_single_image(project, hd(frames), update)
      end
    end
  end

  defp from_photos(project, images, update, ordering \\ "unordered") do
    dir = recon_dir(project)
    input = Path.join(dir, "input")
    File.mkdir_p!(input)
    Enum.each(images, &File.ln_s(&1, Path.join(input, Path.basename(&1))))
    out = Path.join(dir, "model.obj")
    update.(stage: "photogrammetry (#{length(images)} photos)", fraction: 0.0)

    args = [
      "reconstruct",
      "--input",
      input,
      "--output",
      out,
      "--detail",
      "preview",
      "--ordering",
      ordering
    ]

    on_event = fn
      %{"event" => "progress", "fraction" => f} = e ->
        update.(fraction: f, stage: stage_label(e["stage"]))

      _ ->
        :ok
    end

    case observe(project, :photogrammetry, fn ->
           Cli.capture(args, on_event: on_event, timeout: to_timeout(hour: 1))
         end) do
      {:ok, %{"output" => output}} ->
        update.(stage: "normalizing", fraction: nil)
        normalize(project, output)

      {:error, reason} ->
        Chat.append(project, :status,
          text: "Photogrammetry failed (#{reason}). Trying the single-photo model instead.",
          level: "error"
        )

        from_single_image(project, hd(images), update)
    end
  end

  # Object Capture reports stages as API names like "imageAlignment".
  defp stage_label(nil), do: "photogrammetry"

  defp stage_label(stage) do
    words = stage |> String.replace(~r/([a-z])([A-Z])/, "\\1 \\2") |> String.downcase()
    "photogrammetry: #{words}"
  end

  defp from_single_image(project, image, update) do
    out = Path.join(recon_dir(project), "image3d.glb")

    with {:ok, %{"output" => output}} <- single_image_mesh(image, out, update) do
      update.(stage: "normalizing", fraction: nil)
      # Single-image 3D has no real scale; start at a sane size until the user gives one.
      normalize(project, output, ["--known-length", "100", "--axis", "longest"])
    end
  end

  # On this Mac first (free, no quota); Hugging Face spaces only if that fails.
  defp single_image_mesh(image, out, update) do
    local =
      if Clay.Local3D.available?() do
        update.(stage: "photo to 3D on this Mac", fraction: 0.0)

        Clay.Local3D.generate(image, out, fn
          %{"stage" => stage} = e -> update.(stage: stage, fraction: e["fraction"])
          _ -> :ok
        end)
      else
        {:error, "local 3D not installed"}
      end

    case local do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        update.(stage: "local 3D failed (#{reason}); trying Hugging Face", fraction: nil)
        Cli.py(["image3d", "--image", image, "--out", out], timeout: to_timeout(minute: 15))
    end
  end

  defp recon_dir(project) do
    dir = Project.path(project, "recon/#{System.os_time(:second)}")
    File.mkdir_p!(dir)
    dir
  end

  defp normalize(project, source, opts \\ []) do
    observe(project, :normalize, fn -> Studio.normalize_reference(project, source, opts) end)
  end

  defp observe(project, stage, fun) do
    Clay.Observability.stage(
      stage,
      %{tenant_id: project.tenant_id, project_id: Project.key(project)},
      fun
    )
  end
end
