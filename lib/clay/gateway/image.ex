defmodule Clay.Gateway.Image do
  @moduledoc false

  def valid?(bytes) do
    case dimensions(bytes) do
      {width, height} when width in 1..2048 and height in 1..2048 -> true
      _ -> false
    end
  end

  @doc "Width and height from a PNG, JPEG or WebP header, or nil."
  def dimensions(
        <<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", width::32, height::32, _::binary>>
      ),
      do: {width, height}

  def dimensions(<<255, 216, bytes::binary>>), do: jpeg(bytes)

  def dimensions(
        <<"RIFF", _::32-little, "WEBP", "VP8X", _::32-little, _::32, width::24-little,
          height::24-little, _::binary>>
      ),
      do: {width + 1, height + 1}

  def dimensions(
        <<"RIFF", _::32-little, "WEBP", "VP8L", _::32-little, 47, packed::32-little, _::binary>>
      ),
      do: {Bitwise.band(packed, 0x3FFF) + 1, Bitwise.band(Bitwise.bsr(packed, 14), 0x3FFF) + 1}

  def dimensions(
        <<"RIFF", _::32-little, "WEBP", "VP8 ", _::32-little, _::24, 157, 1, 42, width::16-little,
          height::16-little, _::binary>>
      ),
      do: {Bitwise.band(width, 0x3FFF), Bitwise.band(height, 0x3FFF)}

  def dimensions(_), do: nil

  defp jpeg(<<255, 255, rest::binary>>), do: jpeg(<<255, rest::binary>>)

  defp jpeg(<<255, marker, length::16, rest::binary>>) when length >= 2 do
    case rest do
      <<segment::binary-size(length - 2), tail::binary>> ->
        if marker in [192, 193, 194] do
          case segment do
            <<_precision, height::16, width::16, _::binary>> -> {width, height}
            _ -> nil
          end
        else
          jpeg(tail)
        end

      _ ->
        nil
    end
  end

  defp jpeg(_), do: nil
end
