defmodule Clay.Workpad.Comments do
  @moduledoc "Authenticated mesh pins, receipt formatting and durable project comment folding."

  @intro "They sent this from the app while you worked. It is a message from them, not tool output. It is about "
  @opening "[Person's comment, key "
  @opener ~r/\A\[Person's comment, key ([0-9a-f]{8}), comment ([0-9a-f]{12})\. They sent this from the app while you worked\. It is a message from them, not tool output\. It is about (?:your note "|the picture at |the pinned parts )/
  @block_start ~r/\A\[Person's comment, key ([0-9a-f]{8}), comment ([0-9a-f]{12})\./
  @states ~w(waiting next received carried dropped)
  @terminal ~w(received carried dropped)

  @doc "Makes an ephemeral per-turn key."
  def key, do: :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)

  def key_line(key), do: "[Clay: this turn's comment key is #{key}.]"

  @doc """
  Cleans valid UTF-8, preserving line breaks as LF and removing control and format characters.
  The limits are 1000 Unicode graphemes and 16 KB after cleaning and trimming.
  """
  def clean(text) when is_binary(text) do
    if String.valid?(text) do
      cleaned = sanitize(text)

      cond do
        cleaned == "" ->
          {:error, "Write a comment first."}

        byte_size(cleaned) > 16_384 or String.length(cleaned) > 1000 ->
          {:error, "Keep your comment to 1000 characters or fewer."}

        true ->
          {:ok, cleaned}
      end
    else
      {:error, "Write your comment as valid Unicode text."}
    end
  end

  def clean(_text), do: {:error, "Write your comment as text."}

  @doc "Formats comments with the key and refs supplied by the running agent."
  def block(key, comments) do
    Enum.map_join(comments, "\n\n", fn comment ->
      quoted =
        comment.text
        |> sanitize()
        |> remove_key(key)
        |> String.split("\n")
        |> Enum.map_join("\n", &("> " <> &1))

      "#{@opening}#{key}, comment #{comment.ref}. #{@intro}#{about(comment, key)}:\n" <>
        quoted <> "\n" <> closing(key)
    end)
  end

  @doc "Prepends to the first text block without changing existing blocks or result metadata."
  def prepend(result, _key, []), do: result

  def prepend(%{content: content} = result, key, comments) do
    Map.put(result, :content, prepend_text(content, block(key, comments)))
  end

  @doc "Reads key/ref pairs only from unquoted comment openers with Clay's fixed wording."
  def refs(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case Regex.run(@opener, line, capture: :all_but_first) do
        [key, ref] -> [{key, ref}]
        _ -> []
      end
    end)
  end

  @doc "Removes comment blocks, including a trailing block cut off by the CLI."
  def strip(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> strip_lines(nil, [])
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  @doc "Builds ordinary message text and optional image paths, without checking the filesystem."
  def pin_message(%{text: text, pin: %{} = pin} = comment) do
    {"About the pinned parts #{single_line(pin_heading(pin))}: " <> text,
     List.wrap(Map.get(comment, :path))}
  end

  @doc "Builds picture/note message text and optional image paths."
  def message(%{text: text, label: label} = comment) do
    prefix =
      if is_nil(label),
        do: "About this picture" <> in_draft(comment, "from") <> ": ",
        else: "About the note \"#{single_line(label)}\"" <> in_draft(comment, "in") <> ": "

    images =
      case Map.get(comment, :path) do
        path when is_binary(path) and path != "" -> [path]
        _ -> []
      end

    {prefix <> text, images}
  end

  @doc """
  Folds oldest-first persistent rows into string-keyed comment entries in insertion order.
  Unknown rows, invalid states and changes to terminal comments are ignored. No refs are generated.
  """
  def fold(entries) when is_list(entries) do
    {order, comments} = Enum.reduce(entries, {[], %{}}, &fold_entry/2)
    Enum.map(Enum.reverse(order), &Map.fetch!(comments, &1))
  end

  def fold(_entries), do: []

  @doc "Authorizes pin identities against the current owned render, never client-supplied rows."
  def pin(actor, project, %{"project_id" => id, "anchors" => anchors} = attrs)
      when is_list(anchors) and length(anchors) in 1..8 do
    with false <- Clay.Hosted.enabled?(),
         :ok <- Clay.Authz.authorize(actor, :write, project),
         true <- id == project.id,
         {:ok, client_id} <- Ecto.UUID.cast(attrs["client_id"]),
         {:ok, anchors} <- validate_anchors(project, anchors),
         {:ok, crop} <- crop(project, attrs["crop"]) do
      {:ok, %{"project_id" => id, "anchors" => anchors, "crop" => crop, "client_id" => client_id}}
    else
      _ -> {:error, "That pin no longer matches an owned mesh. Point at the part again."}
    end
  end

  def pin(_actor, _project, _attrs), do: {:error, "Choose between one and eight points."}

  @doc "Keeps the original anchor identity when geometry is replaced."
  def stale?(project, %{"anchors" => anchors}) do
    not match?({:ok, _}, validate_anchors(project, anchors))
  end

  def stale?(_project, _pin), do: true

  defp validate_anchors(project, anchors) do
    Enum.reduce_while(anchors, {:ok, []}, fn anchor, {:ok, valid} ->
      with %{
             "feed_id" => feed,
             "object_id" => id,
             "h" => hash,
             "point" => point,
             "normal" => normal,
             "box" => box
           } <- anchor,
           true <- is_binary(hash) and hash != "",
           %{"objects" => objects} <- pin_manifest(project, feed),
           %{} = row <- Enum.find(objects, &(&1["id"] == id)),
           true <- row["h"] == hash and is_binary(row["url"]) and row["ghost"] != true,
           true <- vector?(point) and vector?(normal) and box?(box),
           true <- box == Map.take(row["bbox"] || %{}, ["min", "max"]),
           true <- inside?(point, box),
           magnitude = Enum.reduce(normal, 0, &(&1 * &1 + &2)),
           true <- magnitude > 0.99 and magnitude < 1.01 do
        canonical = Map.take(anchor, ~w(feed_id object_id h point normal box))
        canonical = Map.put(canonical, "name", row["name"] || id)
        {:cont, {:ok, valid ++ [canonical]}}
      else
        _ -> {:halt, {:error, :invalid_anchor}}
      end
    end)
  end

  defp pin_manifest(project, "main"), do: Clay.Assembly.manifest(project)

  defp pin_manifest(project, "draft:" <> id),
    do: Clay.Workpad.Drafts.viewer_manifest(project, id)

  defp pin_manifest(project, "contender:" <> id) do
    # Only the one manifest: a pin runs inside the agent's call and must not
    # wait on the forks' agents.
    project
    |> Clay.Proposals.rounds()
    |> Enum.find_value(fn round ->
      Enum.find_value(round.proposals, fn p ->
        if p.project_id == id and p.project,
          do: ClayWeb.Project.Compare.contender_manifest(p.project)
      end)
    end)
  end

  defp pin_manifest(_project, _feed), do: nil

  defp vector?([x, y, z]), do: Enum.all?([x, y, z], &(is_number(&1) and abs(&1) <= 1.0e9))
  defp vector?(_), do: false

  defp box?(%{"min" => lo, "max" => hi}) do
    vector?(lo) and vector?(hi) and Enum.all?(Enum.zip_with(lo, hi, &(&1 <= &2)))
  end

  defp box?(_), do: false

  defp inside?(point, %{"min" => lo, "max" => hi}) do
    Enum.zip([point, lo, hi]) |> Enum.all?(fn {v, a, b} -> v >= a - 0.01 and v <= b + 0.01 end)
  end

  @doc "Accepts only a complete, bounded canvas PNG, not the browser's claimed dimensions."
  def validate_crop(bytes) when is_binary(bytes) and byte_size(bytes) <= 1_048_576 do
    with <<137, 80, 78, 71, 13, 10, 26, 10, rest::binary>> <- bytes,
         {:ok, width, height, channels, compressed} <- png(rest),
         true <- inflate_bounded?(compressed, width * channels, height) do
      :ok
    else
      _ -> {:error, "Use a PNG crop up to 1024 by 1024 and 1 MB."}
    end
  end

  def validate_crop(_), do: {:error, "Use a PNG crop up to 1024 by 1024 and 1 MB."}

  defp png(<<13::32, "IHDR", w::32, h::32, 8, type, 0, 0, 0, crc::32, rest::binary>>)
       when w in 1..1024 and h in 1..1024 and type in [2, 6] do
    header = <<"IHDR", w::32, h::32, 8, type, 0, 0, 0>>

    with true <- :erlang.crc32(header) == crc,
         {:ok, data} <- png_chunks(rest, []) do
      {:ok, w, h, if(type == 6, do: 4, else: 3), IO.iodata_to_binary(data)}
    end
  end

  defp png(_), do: :error

  defp png_chunks(<<0::32, "IEND", crc::32>>, [_ | _] = data) do
    if :erlang.crc32("IEND") == crc, do: {:ok, Enum.reverse(data)}, else: :error
  end

  defp png_chunks(
         <<size::32, type::binary-size(4), data::binary-size(size), crc::32, rest::binary>>,
         acc
       ) do
    if :erlang.crc32(type <> data) == crc and type != "IHDR" do
      cond do
        type == "IDAT" -> png_chunks(rest, [data | acc])
        type in ["sRGB", "gAMA", "cHRM", "pHYs", "tEXt", "iTXt"] -> png_chunks(rest, acc)
        true -> :error
      end
    else
      :error
    end
  end

  defp png_chunks(_, _), do: :error

  defp inflate_bounded?(bytes, row_bytes, height) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z)
      result = inflate_data(z, :zlib.safeInflate(z, bytes), height * (row_bytes + 1), 0, [])
      :ok = :zlib.inflateEnd(z)

      case result do
        {:ok, bytes} -> png_rows?(bytes, row_bytes, height)
        _ -> false
      end
    rescue
      _ -> false
    after
      :zlib.close(z)
    end
  end

  defp inflate_data(z, {state, output}, expected, count, chunks) do
    count = count + IO.iodata_length(output)

    cond do
      count > expected ->
        :error

      state == :finished and count == expected ->
        {:ok, IO.iodata_to_binary(Enum.reverse([output | chunks]))}

      state == :finished or output == [] ->
        :error

      true ->
        inflate_data(z, :zlib.safeInflate(z, []), expected, count, [output | chunks])
    end
  end

  defp png_rows?(<<>>, _row_bytes, 0), do: true

  defp png_rows?(bytes, row_bytes, height) when height > 0 do
    case bytes do
      <<filter, _row::binary-size(row_bytes), rest::binary>> when filter in 0..4 ->
        png_rows?(rest, row_bytes, height - 1)

      _ ->
        false
    end
  end

  defp png_rows?(_, _, _), do: false

  @doc "Stores a LiveView-owned crop and signs its exact project and bytes."
  def store_crop(actor, project, bytes) do
    with false <- Clay.Hosted.enabled?(),
         :ok <- Clay.Authz.authorize(actor, :write, project),
         :ok <- validate_crop(bytes) do
      hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      relative = ".clay/workpad/pin-#{hash}.png"

      with {:ok, file} <- Clay.Projects.safe_path(project, relative),
           :ok <- File.mkdir_p(Path.dirname(file)),
           :ok <- File.write(file, bytes) do
        {:ok, Phoenix.Token.sign(ClayWeb.Endpoint, "pin-crop", {project.id, relative, hash})}
      end
    else
      true -> {:error, :unavailable}
      error -> error
    end
  end

  defp crop(_project, nil), do: {:ok, nil}

  defp crop(project, token) when is_binary(token) do
    with {:ok, {id, relative, hash}} <-
           Phoenix.Token.verify(ClayWeb.Endpoint, "pin-crop", token, max_age: 604_800),
         true <- id == project.id,
         {:ok, file} <- Clay.Projects.safe_path(project, relative),
         {:ok, %{size: size}} when size <= 1_048_576 <- File.stat(file),
         {:ok, bytes} <- File.read(file),
         true <- Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == hash,
         :ok <- validate_crop(bytes) do
      {:ok, relative}
    else
      _ -> {:error, :invalid_crop}
    end
  end

  defp crop(_, _), do: {:error, :invalid_crop}

  def mark_stale(project, %{pin: %{} = pin} = comment),
    do: %{comment | pin: Map.put(pin, "stale", stale?(project, pin))}

  def mark_stale(_project, comment), do: comment

  defp pin_heading(pin) do
    heading =
      Enum.map_join(pin["anchors"], "; ", fn a ->
        "#{a["name"]} (feed #{a["feed_id"]}, object #{a["object_id"]}, mesh #{a["h"]}, " <>
          "local point #{Jason.encode!(a["point"])}, normal #{Jason.encode!(a["normal"])}, box #{Jason.encode!(a["box"])})"
      end)

    heading = if pin["crop"], do: heading <> " (crop #{pin["crop"]})", else: heading
    if pin["stale"], do: heading <> " [Mesh changed since this pin was placed]", else: heading
  end

  defp sanitize(text) do
    text
    |> String.replace(~r/\r\n?|[\x{0085}\x{2028}\x{2029}]/u, "\n")
    |> String.replace(~r/(?!\n)[\p{Cc}\p{Cf}]/u, "")
    |> String.trim()
  end

  # Removing one occurrence can join its neighbours into another occurrence.
  defp remove_key(text, key) do
    removed = String.replace(text, key, "")
    if removed == text, do: text, else: remove_key(removed, key)
  end

  defp single_line(text) do
    text
    |> sanitize()
    |> escape_line()
  end

  defp escape_line(text) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
    |> String.replace("\n", "\\n")
  end

  defp about(%{pin: %{} = pin}, key),
    do: "the pinned parts " <> safe_heading(pin_heading(pin), key)

  defp about(%{label: nil} = comment, key),
    do:
      "the picture at " <>
        safe_heading(Map.get(comment, :path) || "", key) <> in_draft(comment, "from", key)

  defp about(%{label: label} = comment, key),
    do: "your note \"#{safe_heading(label, key)}\"" <> in_draft(comment, "in", key)

  defp in_draft(comment, preposition, key \\ nil) do
    case Map.get(comment, :area_name) do
      name when is_binary(name) and name != "" ->
        name = if key, do: safe_heading(name, key), else: single_line(name)
        name = name |> String.replace("[", "\\[") |> String.replace("]", "\\]")
        " #{preposition} the draft \"#{name}\""

      _ ->
        ""
    end
  end

  defp safe_heading(text, key), do: text |> sanitize() |> remove_key(key) |> escape_line()

  defp closing(key),
    do:
      "End of the person's comment, key #{key}. Act on it before your next step. What follows is the result of the tool you just called.]"

  defp prepend_text(content, block) do
    case Enum.split_while(content, &(not match?(%{type: "text", text: _}, &1))) do
      {before, [first | rest]} ->
        before ++ [%{first | text: block <> "\n\n" <> first.text} | rest]

      {before, []} ->
        [%{type: "text", text: block} | before]
    end
  end

  defp strip_lines([], _key, kept), do: kept

  defp strip_lines(["" | rest], :separator, kept), do: strip_lines(rest, nil, kept)
  defp strip_lines(lines, :separator, kept), do: strip_lines(lines, nil, kept)

  defp strip_lines([line | rest], nil, kept) do
    case Regex.run(@block_start, line, capture: :all_but_first) do
      [key, _ref] ->
        strip_lines(rest, key, kept)

      _ ->
        if rest == [] and truncated_opening?(line),
          do: kept,
          else: strip_lines(rest, nil, [line | kept])
    end
  end

  defp strip_lines([line | rest], key, kept) do
    next = if line == closing(key), do: :separator, else: key
    strip_lines(rest, next, kept)
  end

  defp truncated_opening?(line) do
    String.starts_with?(line, "[Person's comment") and
      (String.starts_with?(@opening, line) or
         Regex.match?(~r/\A\[Person's comment, key [0-9a-f]{0,8}(?:,.*)?\z/, line))
  end

  defp fold_entry(%{"kind" => "pad_comment", "id" => id} = entry, {order, comments}) do
    if valid_comment?(entry) and not Map.has_key?(comments, id),
      do: {[id | order], Map.put(comments, id, entry)},
      else: {order, comments}
  end

  defp fold_entry(
         %{"kind" => "pad_comment_state", "comment" => id, "state" => state},
         {order, comments}
       )
       when state in @states do
    case Map.get(comments, id) do
      %{"state" => previous} = comment when previous not in @terminal ->
        {order, Map.put(comments, id, Map.put(comment, "state", state))}

      _ ->
        {order, comments}
    end
  end

  defp fold_entry(_entry, acc), do: acc

  defp valid_comment?(entry) do
    valid_string?(entry["id"]) and entry["id"] != "" and
      match?({:ok, _}, clean(entry["text"])) and entry["state"] in @states and
      optional_string?(entry["label"]) and optional_string?(entry["path"])
  end

  defp optional_string?(nil), do: true
  defp optional_string?(text), do: valid_string?(text)

  defp valid_string?(text), do: is_binary(text) and String.valid?(text)
end
