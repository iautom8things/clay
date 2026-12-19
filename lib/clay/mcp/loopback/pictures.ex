defmodule Clay.MCP.Loopback.Pictures do
  @moduledoc """
  The pictures in a loopback tool result, made small for the hosted model.
  Codex resends every picture in a thread with each request, so each PNG
  block goes out as a JPEG with a long side of at most 768 px (`clay-py
  pictures`): about a third of the PNG's bytes, and a smaller charge against
  the gateway's input bound. A picture that already fits stays a PNG when that is no bigger.
  One helper run covers a result. A picture it can't convert goes out as it
  was, and so does the whole result if the run fails.
  """

  require Logger

  alias Clay.MCP.ToolGroup

  @spec shrink(ToolGroup.result()) :: ToolGroup.result()
  def shrink(%{content: content} = result) when is_list(content) do
    case Enum.count(content, &png?/1) do
      0 -> result
      count -> shrink(result, count, System.tmp_dir())
    end
  end

  def shrink(result), do: result

  defp shrink(result, _count, nil), do: not_shrunk(result, :no_tmp_dir)

  defp shrink(result, count, tmp) do
    dir = Path.join(tmp, "clay-pictures-#{System.unique_integer([:positive])}")
    janitor = remove_if_killed(dir)
    out = Path.join(dir, "out")

    try do
      with :ok <- File.mkdir_p(out),
           {:ok, paths} <- write(result.content, dir),
           {:ok, %{"pictures" => made}} when length(made) == count <-
             Clay.Cli.py(["pictures", "--out-dir", out | paths], timeout: to_timeout(minute: 1)) do
        jpegs = for {picture, n} <- Enum.with_index(made), do: jpeg(picture, out, n)
        {content, []} = Enum.map_reduce(result.content, jpegs, &replace/2)
        %{result | content: content}
      else
        error -> not_shrunk(result, error)
      end
    after
      File.rm_rf(dir)
      send(janitor, :done)
    end
  end

  # A call killed at its deadline skips `after`: this removes the directory
  # then. Writes still landing from the call or its helper, which can outlive
  # it by a moment, name the old path once the directory is moved, and the
  # helper never makes its out directory's parent.
  defp remove_if_killed(dir) do
    owner = self()

    spawn(fn ->
      ref = Process.monitor(owner)

      receive do
        :done ->
          :ok

        {:DOWN, ^ref, :process, _owner, _reason} ->
          gone = dir <> "-gone"
          File.rm_rf(if File.rename(dir, gone) == :ok, do: gone, else: dir)
      end
    end)
  end

  defp not_shrunk(result, reason) do
    Logger.warning(%{event: :worker_pictures_not_shrunk, reason: inspect(reason)})
    result
  end

  defp write(content, dir) do
    files =
      for {%{data: data}, n} <- content |> Enum.filter(&png?/1) |> Enum.with_index(),
          do: {Path.join(dir, "#{n}.png"), decoded(data)}

    with :ok <- write_all(files), do: {:ok, Enum.map(files, &elem(&1, 0))}
  end

  defp write_all([]), do: :ok

  defp write_all([{path, bytes} | files]) do
    with :ok <- File.write(path, bytes), do: write_all(files)
  end

  # A block that isn't base64 is written empty, which the helper can't read either.
  defp decoded(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> bytes
      :error -> ""
    end
  end

  defp jpeg(%{}, out, n) do
    case File.read(Path.join(out, "#{n}.jpg")) do
      {:ok, jpeg} -> jpeg
      {:error, _} -> nil
    end
  end

  defp jpeg(_kept, _out, _n), do: nil

  defp replace(item, [jpeg | rest] = jpegs) do
    cond do
      not png?(item) ->
        {item, jpegs}

      is_binary(jpeg) ->
        {%{type: "image", data: Base.encode64(jpeg), mimeType: "image/jpeg"}, rest}

      true ->
        {item, rest}
    end
  end

  defp replace(item, []), do: {item, []}

  defp png?(%{type: "image", data: data, mimeType: "image/png"}), do: is_binary(data)
  defp png?(_item), do: false
end
