defmodule Clay.Gateway.Body do
  @moduledoc "Bounds JSON allocation and decoding work before decoding an authenticated request."

  # Sized with the body budget in Clay.Gateway.Streams.
  @max_bytes 8 * 1_048_576
  def max_bytes, do: @max_bytes

  # The scan jumps over string contents, but it and Jason step through escapes and
  # bytes outside strings one at a time, which costs seconds for a body of them
  # at the cap. Codex sends compact JSON, and the input bound allows under 272,000
  # bytes of text besides images, so a real request stays well below this.
  @max_steps 300_000

  def decode(json) when byte_size(json) <= @max_bytes do
    with :ok <- scan(json, false, 0, 0, 0, :binary.compile_pattern(["\"", "\\"])),
         {:ok, body} when is_map(body) <- Jason.decode(json) do
      {:ok, body}
    else
      {:error, :body_too_complex} = error -> error
      _ -> {:error, :invalid_request}
    end
  end

  def decode(_), do: {:error, :body_too_large}

  defp scan(_, _, depth, nodes, steps, _)
       when depth > 32 or nodes > 4096 or steps > @max_steps,
       do: {:error, :body_too_complex}

  defp scan(<<>>, _, _, _, _, _), do: :ok

  defp scan(<<?\\, _, rest::binary>>, true, depth, nodes, steps, special),
    do: scan(rest, true, depth, nodes, steps + 1, special)

  defp scan(<<?\\>>, true, _, _, _, _), do: :ok

  defp scan(<<?", rest::binary>>, true, depth, nodes, steps, special),
    do: scan(rest, false, depth, nodes, steps, special)

  # Elsewhere in a string only the next quote or backslash matters, so jump to it.
  # Base64 pictures make up most of a large body.
  defp scan(json, true, depth, nodes, steps, special) do
    case :binary.match(json, special) do
      {at, 1} ->
        rest = binary_part(json, at, byte_size(json) - at)
        scan(rest, true, depth, nodes, steps, special)

      :nomatch ->
        :ok
    end
  end

  defp scan(<<?", rest::binary>>, false, depth, nodes, steps, special),
    do: scan(rest, true, depth, nodes + 1, steps + 1, special)

  defp scan(<<char, rest::binary>>, false, depth, nodes, steps, special) when char in [?[, ?{],
    do: scan(rest, false, depth + 1, nodes + 1, steps + 1, special)

  defp scan(<<char, rest::binary>>, false, depth, nodes, steps, special) when char in [?], ?}],
    do: scan(rest, false, depth - 1, nodes, steps + 1, special)

  defp scan(<<?,, rest::binary>>, false, depth, nodes, steps, special),
    do: scan(rest, false, depth, nodes + 1, steps + 1, special)

  defp scan(<<_, rest::binary>>, false, depth, nodes, steps, special),
    do: scan(rest, false, depth, nodes, steps + 1, special)
end
