defmodule ClayWeb.SketchLive do
  @moduledoc """
  `/dev/sketch`: the OpenSCAD WebAssembly spike. It renders a part template in
  the browser, with the Tune panel's sliders and an STL download, and shows
  how long each render took and how much memory it used.

  The server only picks the template: it sends the source and the generated
  library (`sketch:template`), and the `Sketch` hook renders it in a worker
  and reports back (`sketch_rendered`); `?thread=main` renders on the page
  instead, where DevTools CPU throttling reaches it. Behind the `:sketch_spike` flag (dev
  and test) and never in hosted mode.
  """
  use ClayWeb, :live_view

  on_mount {ClayWeb.Plugs.HostedRoutes, :default}

  alias Clay.{OpenscadWasm, Scad, ScadLib, Templates}
  alias ClayWeb.Project.TunePanel

  @numbers ~w(render_ms total_ms memory bytes triangles)
  @texts ~w(template log)

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    templates = Templates.list()

    socket =
      assign(socket,
        page_title: "Sketch",
        templates: templates,
        installed: OpenscadWasm.installed?(),
        thread: if(params["thread"] == "main", do: "main", else: "worker"),
        state: "loading",
        report: %{},
        load_ms: nil,
        renders: 0,
        stl_template: nil
      )

    {:ok, pick(socket, templates |> List.first(%{}) |> Map.get("name"))}
  end

  @impl Phoenix.LiveView
  def handle_event("sketch_template", %{"name" => name}, socket) do
    if Enum.any?(socket.assigns.templates, &(&1["name"] == name)),
      do: {:noreply, pick(socket, name)},
      else: {:noreply, socket}
  end

  def handle_event("sketch_rendered", %{"state" => state} = params, socket)
      when state in ~w(ready rendering done error failed) do
    report = report(params)

    socket =
      case state do
        "ready" ->
          assign(socket, load_ms: number(params["load_ms"]), state: "ready")

        "rendering" ->
          assign(socket, state: "rendering")

        "done" ->
          assign(socket,
            state: "done",
            report: report,
            renders: socket.assigns.renders + 1,
            stl_template: report["template"]
          )

        _ ->
          assign(socket, state: state, report: report)
      end

    {:noreply, socket}
  end

  # The browser is untrusted: anything else it sends is dropped.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # The browser's numbers are untrusted: keep only well-typed fields.
  defp report(params) do
    for {key, value} <- params,
        (key in @numbers and is_number(value)) or (key in @texts and is_binary(value)),
        into: %{},
        do: {key, value}
  end

  defp number(n) when is_number(n), do: n
  defp number(_), do: nil

  defp pick(socket, nil), do: assign(socket, template: nil, params: [])

  defp pick(socket, name) do
    {:ok, source} = Templates.source(name)
    params = Enum.reject(Scad.params(source), &(&1.name == "holds"))
    types = Map.new(params, &{&1.name, &1.type})

    socket = assign(socket, template: name, params: params)

    if connected?(socket),
      do:
        push_event(socket, "sketch:template", %{
          name: name,
          source: source,
          library: ScadLib.blank(),
          types: types
        }),
      else: socket
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} class="sketch">
      <%!-- Runs before the deferred app.js, which registers the hook from window.clayDevHooks. --%>
      <script src={~p"/assets/js/sketch_page.js"}>
      </script>
      <div
        id="sketch"
        phx-hook={@installed && "Sketch"}
        data-form={"sketch-params-#{@template}"}
        data-thread={@thread}
        data-worker={~p"/assets/js/openscad_worker.js"}
        data-openscad-js={~p"/vendor/openscad/openscad.js"}
        data-openscad-wasm={~p"/vendor/openscad/openscad.wasm"}
        class="sketch-page"
      >
        <header class="sketch-head">
          <h1 class="text-title-1 font-display">Sketch</h1>
          <p class="text-subhead text-label-2">
            Dev spike: the template renders in this browser with OpenSCAD {OpenscadWasm.version()} (WebAssembly). Nothing goes to the server.
          </p>
        </header>

        <div class="sketch-stage">
          <div id="sketch-viewer" phx-update="ignore" data-sketch-viewer class="sketch-canvas"></div>
          <.empty_state
            :if={!@installed}
            id="sketch-missing"
            icon="hero-cube-transparent"
            title="OpenSCAD isn't installed"
            class="sketch-missing"
          >
            Run <code class="font-mono">mix openscad_wasm.fetch</code> and reload.
          </.empty_state>
        </div>

        <aside class="sketch-panel">
          <div id="sketch-templates" class="sketch-strip" role="radiogroup" aria-label="Template">
            <button
              :for={t <- @templates}
              type="button"
              id={"sketch-template-#{t["name"]}"}
              role="radio"
              aria-checked={to_string(t["name"] == @template)}
              class="sketch-tile"
              phx-click="sketch_template"
              phx-value-name={t["name"]}
            >
              <.thumbnail
                src={t["image"] && "/templates/#{t["image"]}"}
                alt=""
                size="tile"
                aspect="4:3"
              />
              <span class="sketch-tile-title">{t["title"]}</span>
            </button>
          </div>

          <div
            id="sketch-status"
            class="sketch-status"
            data-state={@state}
            data-template={@report["template"]}
            data-render-ms={@report["render_ms"]}
            data-total-ms={@report["total_ms"]}
            data-memory={@report["memory"]}
            data-load-ms={@load_ms}
            data-renders={@renders}
            aria-live="polite"
          >
            <.stat_group>
              <.stat value={ms(@load_ms)} unit="ms" label="first load" />
              <.stat value={ms(@report["render_ms"])} unit="ms" label="render" />
              <.stat value={mb(@report["memory"])} unit="MB" label="memory" />
              <.stat value={count(@report["triangles"])} label="triangles" />
            </.stat_group>
            <div class="sketch-actions">
              <.status_text tone={tone(@state)} glyph={status_glyph(@state)}>
                {status(@state, @installed)}
              </.status_text>
              <.button
                id="sketch-download"
                icon="hero-arrow-down-tray"
                variant="tinted"
                disabled={is_nil(@template) or @stl_template != @template}
                phx-click={JS.dispatch("sketch:download", to: "#sketch")}
              >
                STL
              </.button>
            </div>
            <pre
              :if={@state in ~w(error failed) and @report["log"] not in [nil, ""]}
              id="sketch-log"
              class="sketch-log"
            >{@report["log"]}</pre>
          </div>

          <div id={"sketch-params-#{@template}"} class="space-y-6">
            <.form
              :for={{group, i} <- Enum.with_index(TunePanel.groups(@params))}
              for={%{}}
              id={"sketch-form-#{i}"}
            >
              <.group header={hd(group).group}>
                <TunePanel.param_input :for={p <- group} param={p} />
              </.group>
            </.form>
          </div>
        </aside>
      </div>
    </Layouts.app>
    """
  end

  defp status(_state, false), do: "Not installed"
  defp status("loading", _), do: "Loading OpenSCAD"
  defp status("ready", _), do: "Ready"
  defp status("rendering", _), do: "Rendering in your browser"
  defp status("done", _), do: "Rendered"
  defp status("error", _), do: "Didn't render"
  defp status("failed", _), do: "OpenSCAD didn't load"

  defp tone(state) when state in ~w(error failed), do: "fail"
  defp tone("done"), do: "pass"
  defp tone(_), do: "neutral"

  defp status_glyph(state) when state in ~w(error failed), do: "cross"
  defp status_glyph("done"), do: "check"
  defp status_glyph(_), do: "clock"

  defp ms(nil), do: "–"
  defp ms(n), do: n

  defp mb(nil), do: "–"
  defp mb(bytes), do: round(bytes / 1_048_576)

  defp count(nil), do: "–"
  defp count(n), do: n |> round() |> Integer.to_string() |> group_digits()

  defp group_digits(digits),
    do:
      digits |> String.reverse() |> String.replace(~r/(\d{3})(?=\d)/, "\\1,") |> String.reverse()
end
