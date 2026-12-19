defmodule Clay.Gateway.InputDelta do
  @moduledoc "Screens and hashes the same canonical request values using a durable capability prefix."

  alias Clay.Gateway.Shapes

  def extract(body, previous) do
    values = [Map.delete(body, "input") | Enum.map(body["input"], &screened/1)]
    serialized = Enum.map(values, &serialize/1)

    hashes =
      Enum.map(serialized, fn {text, _images} ->
        "sha256:" <> Base.encode16(:crypto.hash(:sha256, text), case: :lower)
      end)

    common =
      Enum.zip_with([values, hashes, previous], fn [value, current, old] ->
        current == old or tools?(value)
      end)
      |> Enum.take_while(& &1)
      |> length()

    {same, changed} = values |> Enum.zip(serialized) |> Enum.split(common)
    delta = for({value, part} <- same, tools?(value), do: part) ++ Enum.map(changed, &elem(&1, 1))

    %{
      text: Enum.map_join(delta, "\n", &elem(&1, 0)),
      images: Enum.flat_map(delta, &elem(&1, 1)),
      hashes: hashes
    }
  end

  # A worker's tools item is screened with every request, its tools as their
  # hash: they are registered and checked (Clay.Gateway.Request). So the
  # history after it lines up even when it changes, as in Codex's compaction
  # request, which lists no tools, and only new items are screened again.
  defp screened(%{"type" => "additional_tools", "tools" => tools} = item),
    do: %{item | "tools" => Shapes.hash(tools)}

  defp screened(item), do: item

  defp tools?(value), do: match?(%{"type" => "additional_tools"}, value)

  defp serialize(value) do
    {value, images} = image_bytes(value)
    {Shapes.serialize(value), images}
  end

  defp image_bytes(%{"type" => "input_image", "image_url" => "data:" <> data} = image) do
    [mime, encoded] = String.split(data, ";base64,", parts: 2)
    bytes = Base.decode64!(encoded)
    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    image = Map.put(image, "image_url", %{"mime" => mime, "sha256" => digest})
    {image, [{mime, bytes}]}
  end

  defp image_bytes(map) when is_map(map) do
    {entries, images} =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_reduce([], fn {key, value}, images ->
        {value, found} = image_bytes(value)
        {{key, value}, images ++ found}
      end)

    {Map.new(entries), images}
  end

  defp image_bytes(list) when is_list(list) do
    Enum.map_reduce(list, [], fn value, images ->
      {value, found} = image_bytes(value)
      {value, images ++ found}
    end)
  end

  defp image_bytes(value), do: {value, []}
end
