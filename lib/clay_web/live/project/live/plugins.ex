defmodule ClayWeb.Project.Live.Plugins do
  @moduledoc false
  require Logger
  import Phoenix.Component
  import Phoenix.LiveView
  use Phoenix.VerifiedRoutes, endpoint: ClayWeb.Endpoint, router: ClayWeb.Router
  alias Clay.History
  alias ClayWeb.Project.Live.Editing
  alias ClayWeb.Project.Live.ToolPanels
  alias ClayWeb.Project.Live.Shared

  # ---- plugins (docs/PLUGINS.md 6) ---------------------------------------------

  def init(socket) do
    assign(socket,
      plugin_data: Phoenix.LiveView.AsyncResult.ok(empty_plugins()),
      plugin_pick: nil,
      plugin_confirm: false
    )
  end

  # Catalog reads remain lazy and asynchronous, when the sheet opens.
  def load(socket), do: load_plugins(socket)
  def refresh(socket, job), do: refresh_plugins(socket, job)

  def handle_project_event("plugin_open", _, socket),
    do: {:noreply, open_plugins(socket, nil)}

  def handle_project_event("plugin_details", %{"run" => run}, socket),
    do: {:noreply, open_plugins(socket, run)}

  def handle_project_event("plugin_pick", %{"run" => run}, socket),
    do:
      {:noreply,
       assign(socket, plugin_pick: if(run == "", do: nil, else: run), plugin_confirm: false)}

  def handle_project_event("plugin_confirm", params, socket),
    do: {:noreply, assign(socket, plugin_confirm: params["cancel"] != "true")}

  def handle_project_event("plugin_rerun", %{"id" => id}, socket),
    do: {:noreply, plugin_job(socket, %{"rerun" => id}, "Re-ran")}

  def handle_project_event("plugin_revert", %{"id" => id}, socket),
    do: {:noreply, plugin_job(socket, %{"revert" => id}, "Removed")}

  # An example goes to the composer to be edited ("the grip" -> "the handle") and sent.
  def handle_project_event("plugin_example", %{"say" => say} = params, socket) do
    socket =
      socket
      |> ToolPanels.close_texture()
      |> ToolPanels.close_coloring()
      |> ToolPanels.close_curve_split()
      |> assign(composer: to_form(%{"text" => say}), sheet: nil, tab: "chat")
      |> push_event("composer:focus", %{detent: "medium"})
      |> Shared.show_toast("Edit and send to run #{params["plugin"] || "plugin"}")

    {:noreply, socket}
  end

  def handle_project_event("plugin_cancel", _, socket) do
    Clay.Plugins.cancel(socket.assigns.project)
    {:noreply, socket}
  end

  def handle_project_event(event, _params, socket) do
    Logger.warning("unhandled Plugins event #{inspect(event)}")
    {:noreply, socket}
  end

  def async({:plugin, done}, result, socket) do
    socket =
      socket
      |> assign(toast: nil)
      |> Editing.load_scene()
      |> Editing.load_params()
      |> refresh_plugins(%{kind: "plugin", status: :done})

    case result do
      {:ok, {:ok, run}} ->
        what =
          if run["reverted"],
            do: "#{run["title"]} from #{run["reverted"]}",
            else: "#{run["title"]} on #{Editing.object_name(socket.assigns.scene, run["object"])}"

        {:noreply, Shared.show_toast(socket, "#{done} #{what}", run["before"])}

      {:ok, {:error, msg}} ->
        {:noreply, put_flash(socket, :error, msg)}

      {:exit, reason} ->
        {:noreply,
         put_flash(socket, :error, "The plugin stopped: #{Exception.format_exit(reason)}")}
    end
  end

  def open_plugins(socket, pick) do
    socket
    |> assign(sheet: "plugins", plugin_pick: pick, plugin_confirm: false)
    |> load()
  end

  def empty_plugins do
    %{runs: [], plugins: [], broken: [], stale: %{}, revisions: MapSet.new(), running: nil}
  end

  defp load_plugins(socket) do
    %{project: project, scene: scene} = socket.assigns

    assign_async(
      socket,
      :plugin_data,
      fn ->
        {:ok,
         %{
           plugin_data: %{
             runs: Clay.Plugins.runs(project),
             plugins: Clay.Plugins.list(),
             broken: Clay.Plugins.broken(),
             stale: Clay.Plugins.stale(project, scene),
             revisions: MapSet.new(History.list(project), & &1["n"]),
             running: Clay.Plugins.running(project)
           }
         }}
      end,
      reset: true
    )
  end

  def refresh_plugins(%{assigns: %{sheet: "plugins"}} = socket, %{kind: "plugin", status: status})
      when status in [:done, :error], do: load_plugins(socket)

  def refresh_plugins(socket, _job), do: socket

  # Reruns and reverts from the app run like the agent's, as a job the banner shows, and
  # end in the History toast with Undo.
  defp plugin_job(socket, args, done) do
    project = socket.assigns.project

    socket
    |> assign(sheet: nil, plugin_confirm: false)
    |> Shared.show_toast("Running plugin", nil, true)
    |> start_async({:plugin, done}, fn -> Clay.Plugins.run(project, args, source: :user) end)
  end
end
