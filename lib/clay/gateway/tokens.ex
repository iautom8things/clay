defmodule Clay.Gateway.Tokens do
  @moduledoc "Conservative local input bound and Sol prices. One credit is $0.04."

  alias Clay.Gateway.Image

  # An image is charged from its header, so only this much base64 is decoded. A
  # JPEG frame header behind longer metadata gets the 2,048-pixel ceiling.
  @header_base64 8_192

  # A cut stream's output bound: Sol's output rate ceiling, reasoning included,
  # and how long the provider may take to stop once its connection closes.
  # Neither is measured yet.
  @cut_rate 500
  @cut_margin to_timeout(second: 5)

  @doc """
  Bounds the input tokens of a body that `Clay.Gateway.Request.rewrite/3` has
  validated, so every image URL is already a well-formed base64 data URL. Any
  other URL is charged the 2,048-pixel ceiling rather than parsed strictly.
  """
  def count(body) do
    {input, images} = split_images(body)
    tokens = byte_size(Jason.encode!(input)) + 256 * nodes(input) + images
    if tokens <= 272_000, do: {:ok, tokens}, else: {:error, :context_limit}
  end

  def credits(input, output, cached \\ 0) do
    Decimal.new(input - cached)
    |> Decimal.mult("2.50")
    |> Decimal.add(Decimal.mult(Decimal.new(cached), "0.10"))
    |> Decimal.add(Decimal.mult(Decimal.new(output), "10"))
    |> Decimal.div("40000")
    |> Decimal.round(9, :ceiling)
  end

  @doc """
  Bounds the bill of a stream cut `elapsed` ms after its request was sent: the
  counted input at the uncached price, and the output generated until the
  margin after the cut at the rate ceiling, up to `max_output`.
  """
  def cut_credits(input, max_output, elapsed) when elapsed >= 0 do
    output = min(max_output, div(@cut_rate * (elapsed + @cut_margin) + 999, 1000))
    credits(input, output)
  end

  def usage_credits(input, output, cached, writes) do
    Decimal.new(input - cached - writes)
    |> Decimal.mult("2")
    |> Decimal.add(Decimal.mult(Decimal.new(cached), "0.10"))
    |> Decimal.add(Decimal.mult(Decimal.new(writes), "2.50"))
    |> Decimal.add(Decimal.mult(Decimal.new(output), "10"))
    |> Decimal.div("40000")
    |> Decimal.round(9, :ceiling)
  end

  defp image("data:" <> _ = url) do
    with [_, encoded] <- String.split(url, ",", parts: 2),
         {:ok, bytes} <-
           Base.decode64(binary_part(encoded, 0, min(byte_size(encoded), @header_base64))),
         {width, height} <- Image.dimensions(bytes) do
      256 + 2 * patches(width) * patches(height)
    else
      _ -> image_ceiling()
    end
  end

  defp image(_), do: image_ceiling()

  defp image_ceiling, do: 256 + 2 * patches(2048) * patches(2048)

  defp patches(pixels), do: div(pixels + 31, 32)

  defp split_images(%{"type" => "input_image", "image_url" => url} = part),
    do: {%{part | "image_url" => ""}, image(url)}

  defp split_images(map) when is_map(map) do
    {pairs, tokens} =
      Enum.map_reduce(map, 0, fn {key, value}, sum ->
        {value, tokens} = split_images(value)
        {{key, value}, sum + tokens}
      end)

    {Map.new(pairs), tokens}
  end

  defp split_images(list) when is_list(list) do
    Enum.map_reduce(list, 0, fn value, sum ->
      {value, tokens} = split_images(value)
      {value, sum + tokens}
    end)
  end

  defp split_images(value), do: {value, 0}

  defp nodes(map) when is_map(map), do: 1 + Enum.sum(Enum.map(Map.values(map), &nodes/1))
  defp nodes(list) when is_list(list), do: 1 + Enum.sum(Enum.map(list, &nodes/1))
  defp nodes(_), do: 1
end
