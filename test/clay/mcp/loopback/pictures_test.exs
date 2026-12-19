defmodule Clay.MCP.Loopback.PicturesTest do
  # Runs the real clay-py helper as the hosted worker does. Not async, so the
  # only clay-pictures directories made meanwhile are this test's.
  # shared: the worker role config and clay-pictures temporary directory inventory
  use Clay.TestCase, async: false
  @moduletag area: :mcp

  alias Clay.MCP.Loopback.Pictures

  @moduletag :tmp_dir

  setup do
    for {key, value} <- [hosted: true, role: :worker] do
      previous = Application.fetch_env(:clay, key)
      Application.put_env(:clay, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:clay, key, old)
          :error -> Application.delete_env(:clay, key)
        end
      end)
    end

    :ok
  end

  @tag :capture_log
  test "each picture gets its own answer: shrunk, kept smaller as it was, or kept unreadable" do
    noisy = image(png(1000, 750, &noise/2))
    line_art = image(png(600, 400, &grid/2))
    broken = %{type: "image", data: "not base64!", mimeType: "image/png"}
    text = %{type: "text", text: "Three views."}
    before = leftovers()

    assert %{content: [^text, shrunk, ^broken, ^line_art]} =
             Pictures.shrink(%{content: [text, noisy, broken, line_art]})

    assert %{type: "image", mimeType: "image/jpeg", data: data} = shrunk
    assert data |> Base.decode64!() |> Clay.Gateway.Image.dimensions() == {768, 576}
    assert leftovers() == before
  end

  test "a call killed while the helper runs leaves no directory behind" do
    pictures = for _ <- 1..3, do: image(png(1000, 750, &noise/2))
    before = leftovers()
    caller = spawn(fn -> Pictures.shrink(%{content: pictures}) end)

    [dir] = eventually(fn -> with [_] = made <- leftovers() -- before, do: made end)
    Process.exit(caller, :kill)
    assert eventually(fn -> not File.exists?(dir) end)
  end

  defp leftovers, do: Path.wildcard(Path.join(System.tmp_dir!(), "clay-pictures-*"))

  defp eventually(check, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    result = check.()

    cond do
      result not in [nil, false, []] ->
        result

      System.monotonic_time(:millisecond) > deadline ->
        flunk("never happened")

      true ->
        # sleep-ok: polls filesystem cleanup by an anonymous janitor with no exposed pid or completion message
        Process.sleep(5)
        eventually(check, deadline)
    end
  end

  defp noise(width, _y), do: :crypto.strong_rand_bytes(width * 3)

  defp image(png), do: %{type: "image", data: Base.encode64(png), mimeType: "image/png"}

  # Black lines every 10 px on white: far smaller as a PNG than as a JPEG.
  defp grid(width, y) when rem(y, 10) == 9, do: :binary.copy(<<0, 0, 0>>, width)
  defp grid(width, _y), do: :binary.copy(:binary.copy(<<255>>, 27) <> <<0, 0, 0>>, div(width, 10))

  # An RGB PNG whose row y is `row.(width, y)`.
  defp png(width, height, row) do
    chunk = fn type, data ->
      <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>
    end

    rows = for y <- 0..(height - 1), into: <<>>, do: <<0>> <> row.(width, y)

    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      chunk.("IHDR", <<width::32, height::32, 8, 2, 0, 0, 0>>) <>
      chunk.("IDAT", :zlib.compress(rows)) <> chunk.("IEND", "")
  end
end
