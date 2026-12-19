defmodule Clay.Studio.Reel do
  @moduledoc "Ordered Local cue JSONL and immutable, hard-linked replay frames."
  alias Clay.{Assembly, Projects}
  alias Clay.Studio.{Cue, ReelRetention}
  alias Clay.Workpad.Drafts

  @lease_ms to_timeout(minute: 1)

  @doc """
  Appends one cue to its turn. `Clay.Studio.ReelWriter` calls this in admission
  order, off the cue delivery path. Retention sweeps when
  `ReelRetention.sweep_due?/1` says so; between sweeps a new turn only makes
  room under its project's turn limit.
  """
  def record(project, %Cue{} = cue, opts \\ []) do
    unless Clay.Hosted.enabled?() do
      ReelRetention.locked(fn -> record_locked(project, cue, opts) end)
    end
  rescue
    _ -> {:error, :recording_unavailable}
  catch
    _, _ -> {:error, :recording_unavailable}
  end

  def index(project) do
    local(fn ->
      turns =
        ReelRetention.entries(project)
        |> Enum.map(&Map.put_new(&1.meta, "started", &1.meta["accessed"]))
        |> Enum.sort_by(& &1["started"], :desc)
        |> Enum.map(&Map.take(&1, ~w(turn_id closed started accessed truncated)))

      {:ok, %{turns: turns}}
    end)
  end

  def turn(project, turn, after_seq \\ 0) do
    local(fn ->
      with {:ok, dir} <- turn_dir(project, turn),
           %{} = meta <- ReelRetention.read_json(Path.join(dir, "meta.json")),
           :ok <- touch(dir, meta) do
        rows = rows(dir) |> Enum.filter(&(&1["seq"] > after_seq)) |> Enum.take(64)

        {:ok,
         %{
           turn_id: turn,
           cues: rows,
           through_seq: get_in(List.last(rows) || %{}, ["seq"]),
           truncated: meta["truncated"] == true
         }}
      else
        _ -> {:error, :unavailable}
      end
    end)
  end

  @doc "Pins the turn for a short byte-route handoff; readers may also hold the pruning lock."
  def frame(project, turn, seq), do: with_frame(project, turn, seq, & &1)

  def with_frame(project, turn, seq, fun) do
    local(fn ->
      with {:ok, dir} <- turn_dir(project, turn),
           %{} = meta <- ReelRetention.read_json(Path.join(dir, "meta.json")),
           rows = rows(dir),
           %{"objects" => objects} = row <- Enum.find(rows, &(&1["seq"] == seq)),
           true <- objects != [] and Enum.all?(objects, &available?(project, &1)),
           :ok <- touch(dir, meta) do
        final =
          Enum.find(Enum.reverse(rows), fn candidate ->
            candidate["kind"] == "render_completed" and candidate["feed_id"] == row["feed_id"] and
              candidate["generation"] == row["generation"]
          end)

        objects =
          Enum.map(objects, fn object ->
            settled =
              final &&
                Enum.find(final["objects"], fn other ->
                  other["id"] == object["id"] and other["h"] == object["h"]
                end)

            Map.merge(object, Map.take(settled || %{}, ~w(matrix anchors frames)))
          end)

        {:ok, fun.(Map.merge(row, %{"objects" => objects, "settled" => final != nil}))}
      else
        _ -> {:error, :unavailable}
      end
    end)
  end

  defp record_locked(project, cue, opts) do
    # A cue can reach the writer after its project's folder is gone.
    with true <- File.dir?(project.dir),
         {:ok, dir} <- turn_dir(project, cue.turn_id),
         previous = ReelRetention.read_json(Path.join(dir, "meta.json")),
         new? = is_nil(previous),
         :ok <- sequence(previous || %{}, cue.seq),
         :ok <- recording(previous, dir, cue),
         :ok <- File.mkdir_p(dir) do
      frame_dir = Path.join([dir, "frames", Integer.to_string(cue.seq)])

      meta_file = Path.join(dir, "meta.json")

      meta =
        (previous || %{})
        |> Map.put_new("registered", registered?(project.id, cue.turn_id))
        |> Map.put_new("truncated", false)
        |> Map.put_new("started", System.system_time(:microsecond))
        |> Map.put_new("lease_until", System.system_time(:millisecond))
        |> Map.merge(%{
          "project_id" => project.id,
          "turn_id" => cue.turn_id,
          "through_seq" => cue.seq,
          "closed" => Cue.terminal?(cue.kind),
          "accessed" => System.system_time(:microsecond),
          "owner" => Base.encode64(:erlang.term_to_binary(self()))
        })

      journal = Path.join(dir, "events.jsonl")

      previous_size =
        case File.stat(journal, [:raw]) do
          {:ok, stat} -> stat.size
          _ -> 0
        end

      result =
        try do
          row = cue |> Jason.encode!() |> Jason.decode!()
          objects = capture(project, cue, frame_dir, opts)
          row = Map.put(row, "objects", objects)

          bytes = Jason.encode!(row) <> "\n"

          with :ok <- admission(dir, new?, meta, bytes, objects, project, opts),
               :ok <- ReelRetention.write_json(meta_file, meta),
               :ok <-
                 Keyword.get(opts, :append, &append/2).(
                   journal,
                   bytes
                 ),
               do: :ok
        rescue
          _ -> {:error, :recording_unavailable}
        catch
          _, _ -> {:error, :recording_unavailable}
        end

      case result do
        :ok ->
          :ok

        error ->
          truncate(journal, previous_size)
          with {:ok, safe} <- Projects.safe_path(project, frame_dir), do: File.rm_rf(safe)

          if new? do
            File.rm_rf(dir)
          else
            meta =
              if error == {:error, :busy} do
                previous
                |> Map.put("truncated", true)
                |> Map.put("closed", previous["closed"] == true or Cue.terminal?(cue.kind))
              else
                previous
              end

            ReelRetention.write_json(meta_file, meta)
          end

          error
      end
    end
  end

  defp sequence(meta, seq) do
    if seq > Map.get(meta, "through_seq", 0), do: :ok, else: {:error, :stale_sequence}
  end

  defp registered?(project_id, turn_id) do
    Enum.any?(Registry.lookup(Clay.AgentRegistry, {:studio_turn, project_id}), fn {_, turn} ->
      turn == turn_id
    end)
  end

  defp recording(%{"truncated" => true} = meta, dir, cue) do
    if Cue.terminal?(cue.kind),
      do: ReelRetention.write_json(Path.join(dir, "meta.json"), Map.put(meta, "closed", true))

    {:error, :truncated}
  end

  defp recording(_, _, _), do: :ok

  # A sweep walks the whole workspace, so it runs only once its interval has
  # passed. Between sweeps a new turn still keeps its project's turn limit.
  defp admission(dir, new?, meta, bytes, objects, project, opts) do
    cond do
      ReelRetention.sweep_due?(opts) -> sweep(dir, new?, meta, bytes, objects, project, opts)
      new? -> ReelRetention.make_room_locked(Path.dirname(dir), opts)
      true -> :ok
    end
  end

  defp sweep(dir, new?, meta, bytes, objects, project, opts) do
    meta_size =
      case File.stat(Path.join(dir, "meta.json"), [:raw]) do
        {:ok, stat} -> stat.size
        _ -> 0
      end

    files =
      for %{"available" => true, "url" => url} <- objects,
          {:ok, file} <- [source_path(project, url)],
          do: file

    opts =
      opts
      |> Keyword.put(:protect_dir, dir)
      |> Keyword.put(
        :reserve_bytes,
        byte_size(bytes) + byte_size(Jason.encode!(meta)) - meta_size
      )
      |> Keyword.put(:reserve_files, files)
      |> Keyword.put(:reserve_shared, true)

    opts = if new?, do: Keyword.put(opts, :reserve_root, Path.dirname(dir)), else: opts

    case ReelRetention.sweep_locked(opts) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp capture(project, cue, frame_dir, opts) do
    objects =
      case cue.kind do
        :part_completed -> [cue.result]
        kind when kind in [:render_started, :render_completed] -> manifest_objects(project, cue)
        _ -> []
      end

    objects =
      objects
      |> Enum.filter(&is_map/1)
      |> Enum.map(&(&1 |> Jason.encode!() |> Jason.decode!()))

    objects
    |> Enum.with_index()
    |> Enum.map(fn {object, index} ->
      destination = Path.join(frame_dir, "#{index}.stl")

      with url when is_binary(url) <- object["url"],
           {:ok, source} <- source_path(project, url),
           {:ok, %{type: :regular}} <- File.lstat(source, [:raw]),
           {:ok, _} <- Projects.safe_path(project, frame_dir),
           :ok <- File.mkdir_p(frame_dir),
           :ok <- Keyword.get(opts, :link, &File.ln/2).(source, destination),
           {:ok, h} <- hash_file(destination),
           true <- object["h"] in [nil, h] do
        object
        |> Map.put("h", h)
        |> Map.put("url", Clay.Project.url(project, destination))
        |> Map.put("available", true)
      else
        _ ->
          with {:ok, safe} <- Projects.safe_path(project, destination), do: File.rm(safe)
          object |> Map.put("url", nil) |> Map.put("available", false)
      end
    end)
  end

  defp manifest_objects(project, cue) do
    source =
      case cue.feed_id do
        "main" -> {:ok, project}
        "draft:" <> id -> Drafts.project(project, id)
      end

    # The writer runs after the cue was admitted. A manifest that any later write
    # has replaced (a render's partials, a fit check, the next render) is not
    # this cue's scene, so the frame stays unavailable.
    with {:ok, source} <- source,
         %{"objects" => objects} = manifest <- Assembly.manifest(source),
         true <- manifest["version"] == version(cue.result) do
      Enum.map(objects, fn object ->
        if is_binary(object["url"]) and cue.feed_id != "main" do
          Map.update!(object, "url", fn url ->
            String.replace_prefix(
              url,
              "/files/#{Clay.Project.key(source)}/",
              "/files/#{project.id}/.clay/drafts/#{String.replace_prefix(cue.feed_id, "draft:", "")}/"
            )
          end)
        else
          object
        end
      end)
    else
      _ -> []
    end
  end

  defp version(%{} = result), do: result[:version] || result["version"]
  defp version(_result), do: nil

  defp source_path(project, url) do
    uri = URI.parse(url)
    prefix = "/files/#{project.id}/"

    if is_nil(uri.host) and is_nil(uri.scheme) and is_binary(uri.path) and
         String.starts_with?(uri.path, prefix) do
      Projects.safe_path(project, uri.path |> String.replace_prefix(prefix, "") |> URI.decode())
    else
      :error
    end
  end

  defp append(file, bytes), do: File.write(file, bytes, [:raw, :append])

  defp truncate(file, size) do
    File.open(file, [:read, :write, :binary], fn io ->
      with {:ok, _} <- :file.position(io, size), do: :file.truncate(io)
    end)
  end

  defp hash_file(file) do
    hash =
      file
      |> File.stream!(64 * 1024)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    {:ok, hash}
  rescue
    _ -> {:error, :unavailable}
  end

  defp available?(project, %{"available" => true, "url" => url}) do
    with {:ok, file} <- source_path(project, url),
         do: File.regular?(file, [:raw]),
         else: (_ -> false)
  end

  defp available?(_, _), do: false

  defp touch(dir, meta) do
    ReelRetention.write_json(
      Path.join(dir, "meta.json"),
      Map.merge(meta, %{
        "accessed" => System.system_time(:microsecond),
        "lease_until" => System.system_time(:millisecond) + @lease_ms
      })
    )
  end

  defp turn_dir(project, turn) when is_binary(turn) and byte_size(turn) in 1..128 do
    id = Base.encode16(:crypto.hash(:sha256, turn), case: :lower)

    with {:ok, dir} <- Projects.safe_path(project, ".clay/reel/#{id}"),
         :ok <- regular_entry(dir, "meta.json"),
         :ok <- regular_entry(dir, "events.jsonl") do
      {:ok, dir}
    end
  end

  defp turn_dir(_, _), do: :error

  defp regular_entry(dir, name) do
    case File.lstat(Path.join(dir, name), [:raw]) do
      {:ok, %{type: :regular}} -> :ok
      {:error, :enoent} -> :ok
      _ -> :error
    end
  end

  defp rows(dir) do
    case :file.read_file(Path.join(dir, "events.jsonl"), [:raw]) do
      {:ok, bytes} ->
        for line <- String.split(bytes, "\n", trim: true),
            {:ok, %{} = row} <- [Jason.decode(line)],
            do: row

      _ ->
        []
    end
  end

  # Readers wait for queued cues first, so a page can open a frame it was just sent.
  defp local(fun) do
    if Clay.Hosted.enabled?() do
      {:error, :unavailable}
    else
      Clay.Studio.ReelWriter.sync()
      ReelRetention.locked(fun)
    end
  end
end
