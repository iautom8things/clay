defmodule Clay.Gateway.Shapes do
  @moduledoc "Reads the deploy-owned Codex registry keyed by immutable worker image digest."

  def fetch(digest) when is_binary(digest) do
    path = Application.get_env(:clay, :gateway_shapes_file, "/etc/clay/shapes.json")

    with {:ok, contents} <- File.read(path),
         {:ok, registry} when is_map(registry) <- Jason.decode(contents),
         {:ok, shape} <- Map.fetch(registry, digest),
         true <- valid?(shape, digest) and valid_formats?(Map.get(shape, "text_formats", [])) do
      {:ok, shape}
    else
      _ -> {:error, :unregistered_shape}
    end
  end

  def fetch(_), do: {:error, :unregistered_shape}

  @doc "Matches the deploy registry's recursively sorted, compact UTF-8 JSON hash."
  def hash(value) do
    "sha256:" <> Base.encode16(:crypto.hash(:sha256, canonical(value)), case: :lower)
  end

  @doc "Serializes model-visible values with the same canonical JSON used by registry hashes."
  def serialize(value), do: value |> canonical() |> IO.iodata_to_binary()

  @doc "Hashes the CLI's ordered privileged input, excluding generated item IDs."
  def input_hash(items), do: items |> Enum.map(&Map.delete(&1, "id")) |> hash()

  defp canonical(map) when is_map(map) do
    entries =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, value} -> [Jason.encode!(key), ":", canonical(value)] end)

    ["{", Enum.intersperse(entries, ","), "}"]
  end

  defp canonical(list) when is_list(list),
    do: ["[", Enum.intersperse(Enum.map(list, &canonical/1), ","), "]"]

  defp canonical(value) when is_float(value) do
    [mantissa | power] = value |> Float.to_string() |> String.split("e")
    sign = if String.starts_with?(mantissa, "-"), do: "-", else: ""
    [whole, fraction] = mantissa |> String.trim_leading("-") |> String.split(".")
    raw = whole <> fraction
    digits = raw |> String.trim_leading("0") |> String.trim_trailing("0")
    power = if power == [], do: 0, else: power |> hd() |> String.to_integer()

    exponent =
      byte_size(whole) + power - 1 - (byte_size(raw) - byte_size(String.trim_leading(raw, "0")))

    cond do
      digits == "" ->
        sign <> "0.0"

      exponent < -4 or exponent >= 16 ->
        <<first::binary-size(1), rest::binary>> = digits
        mantissa = if rest == "", do: first, else: first <> "." <> rest
        power_sign = if exponent < 0, do: "-", else: "+"

        sign <>
          mantissa <>
          "e" <> power_sign <> String.pad_leading(Integer.to_string(abs(exponent)), 2, "0")

      exponent < 0 ->
        sign <> "0." <> String.duplicate("0", -exponent - 1) <> digits

      exponent + 1 >= byte_size(digits) ->
        sign <> digits <> String.duplicate("0", exponent + 1 - byte_size(digits)) <> ".0"

      true ->
        {whole, fraction} = String.split_at(digits, exponent + 1)
        sign <> whole <> "." <> fraction
    end
  end

  defp canonical(value), do: Jason.encode!(value)

  # A shape with `compaction_input_prefix_sha256` also admits Codex's compaction
  # request, which carries the prefix with no tools (Clay.Gateway.Request).
  defp valid?(
         %{
           "request_format" => "codex_input",
           "image_digest" => digest,
           "input_prefix_sha256" => prefix,
           "tools_sha256" => tools,
           "codex_version" => version
         } = shape,
         digest
       ),
       do:
         hash?(digest) and hash?(prefix) and hash?(tools) and version == "0.160.0" and
           hash?(Map.get(shape, "compaction_input_prefix_sha256", prefix))

  defp valid?(
         %{
           "image_digest" => digest,
           "instruction_prefix" => prefix,
           "instruction_sha256" => instructions,
           "tools_sha256" => tools,
           "codex_version" => version
         },
         digest
       ) do
    is_binary(prefix) and byte_size(prefix) > 0 and is_binary(version) and byte_size(version) > 0 and
      hash?(digest) and hash?(instructions) and hash?(tools) and
      instructions == "sha256:" <> Base.encode16(:crypto.hash(:sha256, prefix), case: :lower)
  end

  defp valid?(_, _), do: false

  defp valid_formats?(formats) when is_list(formats) do
    Enum.all?(formats, fn
      %{"type" => "json_schema", "name" => name, "schema" => schema, "strict" => true} ->
        is_binary(name) and name != "" and is_map(schema)

      %{"type" => "json_object"} = format ->
        map_size(format) == 1

      _ ->
        false
    end)
  end

  defp valid_formats?(_), do: false
  defp hash?(hash), do: is_binary(hash) and Regex.match?(~r/\Asha256:[a-f0-9]{64}\z/, hash)
end
