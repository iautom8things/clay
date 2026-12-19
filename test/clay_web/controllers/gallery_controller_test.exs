defmodule ClayWeb.GalleryControllerTest do
  # shared: Registry.count(Clay.AgentRegistry) observes agents from every test in this VM.
  use Clay.TestCase, async: false
  @moduletag area: :ui
  import Phoenix.ConnTest

  @endpoint ClayWeb.Endpoint

  test "anonymous visitors receive all four replays, cached frames and downloads without compute" do
    caller = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:clay, :repo, :query],
      fn event, _, _, _ ->
        if self() == caller, do: send(caller, {:database_query, event})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    agents = Registry.count(Clay.AgentRegistry)
    gallery = build_conn() |> get("/gallery")
    assert gallery.status == 200
    assert Plug.Conn.get_resp_header(gallery, "cache-control") == ["public, max-age=3600"]
    assert gallery.resp_cookies == %{}
    document = LazyHTML.from_document(response(gallery, 200))

    links =
      document |> LazyHTML.query("#seed-gallery a[id^=watch-]") |> LazyHTML.attribute("href")

    assert length(links) == 4

    for path <- links do
      conn = build_conn() |> get(path)
      assert conn.status == 200
      document = LazyHTML.from_document(response(conn, 200))
      assert document |> LazyHTML.query("#seed-replay[data-replay]") |> Enum.count() == 1
      assert document |> LazyHTML.query("[data-frame]") |> Enum.count() == 3
      assert document |> LazyHTML.query("[data-step]") |> Enum.count() == 3
      assert document |> LazyHTML.query("[data-phx-session], [phx-hook]") |> Enum.empty?()

      assert document
             |> LazyHTML.query("#download-stl[download], #download-source[download]")
             |> Enum.count() == 2

      for asset <-
            LazyHTML.attribute(
              LazyHTML.query(document, "[data-frame], #download-stl, #download-source"),
              "src"
            ) ++
              LazyHTML.attribute(
                LazyHTML.query(document, "#download-stl, #download-source"),
                "href"
              ) do
        result = build_conn() |> get(asset)
        assert result.status == 200, asset
        assert byte_size(response(result, 200)) > 0
      end
    end

    assert Registry.count(Clay.AgentRegistry) == agents
    refute_received {:database_query, _}
  end

  test "coupon and both correctly sized mat PDFs are available without signup" do
    conn = build_conn() |> get("/fit-coupon")
    assert conn.status == 200
    document = LazyHTML.from_document(response(conn, 200))
    assert document |> LazyHTML.query("#coupon-title, #clay-mat") |> Enum.count() == 2

    for asset <- document |> LazyHTML.query("a[download]") |> LazyHTML.attribute("href") do
      conn = build_conn() |> get(asset)
      assert conn.status == 200
      assert byte_size(response(conn, 200)) > 0

      if String.ends_with?(asset, ".pdf") do
        pdf = response(conn, 200)
        assert String.starts_with?(pdf, "%PDF-")
        [_, width, height] = Regex.run(~r{/MediaBox \[ 0 0 ([\d.]+) ([\d.]+) \]}, pdf)

        {expected_width, expected_height} =
          if String.contains?(asset, "letter"), do: {612, 792}, else: {595.2756, 841.8898}

        assert_in_delta String.to_float(width), expected_width, 0.001
        assert_in_delta String.to_float(height), expected_height, 0.001
      end
    end
  end

  test "unknown walkthroughs cannot serve arbitrary files" do
    assert (build_conn() |> get("/gallery/not-a-seed")).status == 404
    assert (build_conn() |> get("/gallery/secrets.json")).status == 404
  end

  test "checked-in public pages match the Kiln templates and omit debug source locations" do
    for {path, rendered} <- ClayWeb.GalleryPages.pages() do
      expected = ClayWeb.GalleryPages.static_html(rendered)
      actual = File.read!(Application.app_dir(:clay, "priv/static/gallery/#{path}"))

      assert LazyHTML.to_tree(LazyHTML.from_document(actual), sort_attributes: true) ==
               LazyHTML.to_tree(LazyHTML.from_document(expected), sort_attributes: true)

      refute String.contains?(actual, "data-phx-loc")
      refute String.contains?(actual, "@caller")
      refute String.contains?(expected, "data-phx-loc")
      refute String.contains?(expected, "@caller")
    end
  end
end
