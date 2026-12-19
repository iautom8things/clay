defmodule ClayWeb.SketchLiveTest do
  # shared: application config sketch_spike is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  import Phoenix.LiveViewTest

  alias Clay.{OpenscadWasm, Templates}

  test "offers every template and the first one's parameters", %{conn: conn} do
    html = conn |> get(~p"/dev/sketch") |> html_response(200)
    assert LazyHTML.from_fragment(html) |> LazyHTML.query("#sketch") |> LazyHTML.to_tree() != []
    {:ok, view, _html} = live(conn, ~p"/dev/sketch")

    [first | _] = templates = Templates.list()
    for t <- templates, do: assert(has_element?(view, "#sketch-template-#{t["name"]}"))
    assert has_element?(view, "#sketch-template-#{first["name"]}[aria-checked=true]")
    assert has_element?(view, "#sketch-params-#{first["name"]} input[type=range]")
    refute has_element?(view, "[name=holds]")
    assert has_element?(view, "#sketch-missing") == not OpenscadWasm.installed?()
    assert has_element?(view, "#sketch[data-thread=worker]")
    assert has_element?(view, ~s(script[src="/assets/js/sketch_page.js"]))
  end

  test "a picked template goes to the browser with its source, the library and its types",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/dev/sketch")

    view |> element("#sketch-template-gridfinity_bin") |> render_click()

    assert_push_event(view, "sketch:template", %{
      name: "gridfinity_bin",
      source: source,
      library: library,
      types: types
    })

    assert {:ok, ^source} = Templates.source("gridfinity_bin")
    assert library =~ "module clay_negative(id)"
    assert types["fill"] == :string
    assert types["units_x"] == :number
    assert has_element?(view, "#sketch-template-gridfinity_bin[aria-checked=true]")
    assert has_element?(view, "#sketch-params-gridfinity_bin [name=fill]")
  end

  test "an unknown template or a malformed event changes nothing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/dev/sketch")
    [first | _] = Templates.list()
    # The initial push from mount.
    assert_push_event(view, "sketch:template", %{name: _})

    render_hook(view, "sketch_template", %{"name" => "../../etc/passwd"})
    render_hook(view, "sketch_template", %{})
    render_hook(view, "sketch_rendered", %{"state" => "exploded"})
    render_hook(view, "sketch_rendered", %{})

    refute_push_event(view, "sketch:template", _)
    assert has_element?(view, "#sketch-template-#{first["name"]}[aria-checked=true]")
    assert has_element?(view, ~s(#sketch-status[data-state=loading][data-renders="0"]))
  end

  test "STL waits for the picked template's own render", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/dev/sketch")
    render_hook(view, "sketch_rendered", %{"state" => "done", "template" => "cleat_holder"})
    refute has_element?(view, "#sketch-download[disabled]")

    view |> element("#sketch-template-hook") |> render_click()
    assert has_element?(view, "#sketch-download[disabled]")

    render_hook(view, "sketch_rendered", %{"state" => "error", "template" => "hook"})
    assert has_element?(view, "#sketch-download[disabled]")

    render_hook(view, "sketch_rendered", %{"state" => "done", "template" => "hook"})
    refute has_element?(view, "#sketch-download[disabled]")
  end

  test "the browser's report shows as the render's numbers", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/dev/sketch?thread=main")
    assert has_element?(view, "#sketch[data-thread=main]")
    assert has_element?(view, "#sketch-download[disabled]")

    render_hook(view, "sketch_rendered", %{"state" => "ready", "load_ms" => 41})

    render_hook(view, "sketch_rendered", %{
      "state" => "done",
      "template" => "cleat_holder",
      "render_ms" => 12,
      "total_ms" => 20,
      "memory" => 16_777_216,
      "triangles" => 1324
    })

    assert has_element?(
             view,
             ~s(#sketch-status[data-state=done][data-render-ms="12"][data-load-ms="41"][data-renders="1"])
           )

    assert render(element(view, "#sketch-status")) =~ "1,324"
    refute has_element?(view, "#sketch-download[disabled]")

    render_hook(view, "sketch_rendered", %{
      "state" => "done",
      "template" => "cleat_holder",
      "render_ms" => "12",
      "memory" => "lots",
      "triangles" => %{"n" => 1}
    })

    assert has_element?(view, ~s(#sketch-status[data-state=done][data-renders="2"]))
    refute has_element?(view, "#sketch-status[data-render-ms]")
    refute has_element?(view, "#sketch-status[data-memory]")

    render_hook(view, "sketch_rendered", %{"state" => "error", "log" => "ERROR: Parser error"})
    assert has_element?(view, "#sketch-log", "ERROR: Parser error")
  end

  test "is a 404 without the sketch_spike flag", %{conn: conn} do
    Application.put_env(:clay, :sketch_spike, false)
    on_exit(fn -> Application.put_env(:clay, :sketch_spike, true) end)

    assert conn |> get(~p"/dev/sketch") |> response(404)
  end
end
