defmodule ClayWeb.Project.Live.Shared do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: ClayWeb.Endpoint, router: ClayWeb.Router
  alias Clay.Project
  alias Clay.Templates
  alias ClayWeb.SceneActions
  alias ClayWeb.Project.Live.Printing
  alias ClayWeb.Project.Live.Checks
  alias ClayWeb.Project.Live.Editing
  alias ClayWeb.Project.Live.Plugins
  alias ClayWeb.ProjectLive

  require Logger

  @undo_toast_for to_timeout(second: 30)
  @toast_for to_timeout(second: 4)
  @tabs ~w(chat objects area tune media checks assemble print)
  @url_sheets ~w(history plugins add export laser)

  def init(socket) do
    assign(socket,
      tab: "chat",
      sheet: nil,
      url_state: %{},
      toast: nil,
      allowance_estimate: nil,
      allowance_pending: nil,
      allowance_confirmed: false
    )
  end

  def load(socket) do
    allowance = Clay.Allowance.snapshot(socket.assigns.current_scope)

    assign(socket,
      allowance: allowance,
      allowance_managed: allowance.managed?,
      allowance_pause: socket.assigns.project.allowance_pause
    )
  end

  def put_project(socket, %Project{} = project) do
    assign(socket, project: project, page_title: project.title)
  end

  def refresh(socket) do
    case Clay.Projects.get(socket.assigns.project.id) do
      {:ok, project} ->
        socket
        |> put_project(project)
        |> assign(
          allowance: Clay.Allowance.snapshot(socket.assigns.current_scope),
          allowance_pause: project.allowance_pause
        )

      _ ->
        assign(socket,
          allowance: Clay.Allowance.snapshot(socket.assigns.current_scope),
          allowance_pause: socket.assigns.project.allowance_pause
        )
    end
  end

  def handle_project_event("tab", %{"tab" => tab}, %{assigns: %{print_view: source}} = socket)
      when source != nil and tab in @tabs,
      do: {:noreply, set_tab(socket, tab)}

  def handle_project_event("tab", %{"tab" => tab}, %{assigns: %{area: area}} = socket)
      when area != nil and tab in ~w(chat area tune checks),
      do: {:noreply, assign(socket, tab: tab)}

  def handle_project_event("tab", %{"tab" => "objects"}, %{assigns: %{area: area}} = socket)
      when area != nil,
      do: {:noreply, assign(socket, tab: "area")}

  def handle_project_event("tab", %{"tab" => tab}, socket) when tab in @tabs,
    do:
      {:noreply,
       socket
       |> ClayWeb.Project.Live.ToolPanels.close_texture()
       |> ClayWeb.Project.Live.ToolPanels.close_coloring()
       |> ClayWeb.Project.Live.ToolPanels.close_curve_split()
       |> set_tab(tab, async_checks: true)}

  def handle_project_event("tab", _, socket), do: {:noreply, socket}

  # ---- scene: adding objects -------------------------------------------------

  def handle_project_event("sheet", params, socket) do
    case params["sheet"] do
      "add" ->
        {:noreply,
         assign(socket,
           sheet: "add",
           library: SceneActions.library(),
           library_query: "",
           templates: Templates.list(),
           template_pick: nil
         )}

      "history" ->
        limit =
          case Integer.parse(to_string(params["limit"] || "")) do
            {n, ""} when n > 0 -> min(n, 500)
            _ -> socket.assigns[:history_limit] || 25
          end

        reset? = is_nil(params["limit"]) and socket.assigns.history.result in [nil, []]

        {:noreply,
         socket
         |> assign(sheet: "history", history_pick: nil, history_confirm: false)
         |> Editing.load_history(limit: limit, reset: reset?)}

      _ ->
        {:noreply,
         assign(socket, sheet: nil, library_pick: nil, trace_open: false, fit_claim: nil)}
    end
  end

  def handle_project_event("toast_close", _, socket), do: {:noreply, assign(socket, toast: nil)}

  def handle_project_event(event, _params, socket) do
    Logger.warning("unhandled Shared event #{inspect(event)}")
    {:noreply, socket}
  end

  def info({:sync_url, state}, socket) do
    if state == url_state(socket.assigns) and state != socket.assigns.url_state,
      do: {:noreply, push_patch(socket, to: project_path(socket, state), replace: true)},
      else: {:noreply, socket}
  end

  def info({:toast_expired, ref}, socket) do
    case socket.assigns.toast do
      %{ref: ^ref, busy: false} -> {:noreply, assign(socket, toast: nil)}
      _ -> {:noreply, socket}
    end
  end

  def upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  def upcase_first(other), do: other

  def show_toast(socket, text, undo \\ nil, busy \\ false, undo_label \\ "Undo") do
    ref = make_ref()

    unless busy,
      do:
        Process.send_after(
          self(),
          {:toast_expired, ref},
          if(undo, do: @undo_toast_for, else: @toast_for)
        )

    # A new toast replaces an info flash, never an error, which stays until
    # dismissed and stacks above it (DESIGN.md 5.5).
    socket
    |> assign(toast: %{text: text, undo: undo, undo_label: undo_label, busy: busy, ref: ref})
    |> clear_flash(:info)
  end

  # Manifests and reports can arrive as Elixir maps with atom keys; the UI reads JSON-shaped data.
  # Avoid double Jason encode/decode when keys are already strings (e.g. loaded from JSON on disk).
  def string_keys(data) when is_map(data) and not is_struct(data) do
    if string_keyed?(data) do
      data
    else
      Map.new(data, fn
        {k, v} when is_atom(k) -> {Atom.to_string(k), string_keys(v)}
        {k, v} -> {k, string_keys(v)}
      end)
    end
  end

  def string_keys(data) when is_list(data) do
    if Enum.all?(data, &string_keyed?/1), do: data, else: Enum.map(data, &string_keys/1)
  end

  def string_keys(data) when is_struct(data), do: data |> Jason.encode!() |> Jason.decode!()
  def string_keys(data), do: data

  defp string_keyed?(data) when is_map(data) and not is_struct(data),
    do: Enum.all?(data, fn {k, v} -> is_binary(k) and string_keyed?(v) end)

  defp string_keyed?(data) when is_list(data), do: Enum.all?(data, &string_keyed?/1)
  defp string_keyed?(data) when is_struct(data), do: false
  defp string_keyed?(_data), do: true

  # ---- the shell: tabs and the URL --------------------------------------------

  # The Assemble tab turns the viewer's guide mode on, Print its plates; leaving
  # either turns it off. Every way into Print comes through here: hosted, print
  # files are made on Clay Local, so there is no Print mode. A change that can
  # leave Print or Assemble belongs here, not in a bare tab write. leave/2 also
  # ends a print source still on under another tab.
  def set_tab(socket, tab, opts \\ [])

  def set_tab(%{assigns: %{tab: was}} = socket, "print", _opts) when was != "print" do
    if Clay.Hosted.enabled?(),
      do: ProjectLive.refuse_hosted(socket, "export_open"),
      else: socket |> leave("print") |> Printing.load()
  end

  def set_tab(socket, tab, opts), do: socket |> leave(tab) |> assign(tab: tab) |> enter(tab, opts)

  defp leave(%{assigns: %{tab: was, print_view: view}} = socket, tab)
       when tab != "print" and (was == "print" or not is_nil(view)),
       do: socket |> Printing.leave_source() |> push_event("viewer:plates", %{on: false})

  defp leave(%{assigns: %{tab: "assemble"}} = socket, tab) when tab != "assemble",
    do: push_event(socket, "viewer:guide", %{on: false})

  defp leave(socket, _tab), do: socket

  defp enter(socket, "checks", opts) do
    if Keyword.get(opts, :async_checks, false),
      do: Checks.load_checks_async(socket),
      else:
        socket
        |> Checks.load_guide()
        |> assign(export: Clay.Export.last(socket.assigns.project), checks_loading: false)
  end

  defp enter(socket, "assemble", _opts), do: socket |> Checks.load_guide() |> Checks.push_guide()

  defp enter(socket, _tab, _opts), do: socket

  def open_sheet(socket, "export"),
    do: socket |> then(&ProjectLive.handle_event("export_open", %{}, &1)) |> elem(1)

  def open_sheet(socket, "laser"),
    do: socket |> then(&ProjectLive.handle_event("laser_open", %{}, &1)) |> elem(1)

  def open_sheet(socket, "plugins"), do: Plugins.open_plugins(socket, nil)

  def open_sheet(socket, sheet),
    do: socket |> then(&ProjectLive.handle_event("sheet", %{"sheet" => sheet}, &1)) |> elem(1)

  # What the URL says, from the screen's assigns or from the query; defaults drop out.
  def url_state(%{tab: "print", print_source: source} = assigns) when source != "main" do
    %{"tab" => "print", "source" => source}
    |> then(fn state ->
      id = assigns.print_package || (assigns.export && assigns.export["export_id"])
      if id, do: Map.put(state, "export", id), else: state
    end)
  end

  def url_state(%{tab: "print", print_package: id} = assigns) when is_binary(id),
    do: compact_state(assigns.tab, assigns.selected, assigns.sheet) |> Map.put("export", id)

  def url_state(%{tab: "print"} = assigns),
    do: compact_state(assigns.tab, assigns.selected, assigns.sheet)

  def url_state(%{area: area, url_state: state}) when area != nil, do: state

  def url_state(%{project: _} = assigns),
    do: compact_state(assigns.tab, assigns.selected, assigns.sheet)

  def url_state(params) do
    state = compact_state(params["tab"], params["sel"], params["sheet"])

    if params["tab"] == "print" and (is_binary(params["source"]) or is_binary(params["export"])),
      do: Map.merge(state, Map.take(params, ~w(source export))),
      else: state
  end

  defp compact_state(tab, sel, sheet) do
    [
      {"tab", tab in @tabs and tab != "chat" and tab},
      {"sel", is_binary(sel) and sel != "" and sel},
      {"sheet", sheet in @url_sheets and sheet}
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Map.new()
  end

  # After a render whose state differs from the URL, patch the URL to match.
  def sync_url(socket) do
    state = url_state(socket.assigns)

    if connected?(socket) and state != socket.assigns.url_state,
      do: send(self(), {:sync_url, state})

    socket
  end

  def project_path(socket, state) when map_size(state) == 0,
    do: ~p"/p/#{socket.assigns.project.id}"

  def project_path(socket, state) do
    query = for key <- ~w(tab sel sheet source export), state[key], do: {key, state[key]}
    ~p"/p/#{socket.assigns.project.id}?#{query}"
  end

  def file_url(project, rel), do: Project.url(project, Path.join(project.dir, rel))

  def fmt(n) when is_number(n), do: :erlang.float_to_binary(n * 1.0, decimals: 1)
end
