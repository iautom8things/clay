defmodule ClayWeb.Authorization do
  @moduledoc "Controller and LiveView authorization at the request boundary."
  @behaviour Plug
  import Plug.Conn
  alias Clay.{Authz, Projects}
  alias Phoenix.LiveView

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    actor = conn.assigns[:current_scope] || conn.assigns[:mcp_actor]

    result =
      case conn.private.phoenix_controller do
        ClayWeb.ReelController ->
          with false <- Clay.Hosted.enabled?(),
               {:ok, project} <- Projects.get(actor, conn.path_params["slug"]),
               :ok <- Authz.authorize(actor, :read, project),
               do: {:ok, project}

        ClayWeb.FileController ->
          case conn.private.phoenix_action do
            action when action in [:show, :prepare, :fetch, :stls_zip] ->
              with {:ok, project} <- file_project(actor, conn.path_params["slug"]),
                   :ok <- Authz.authorize(actor, :read, project),
                   do: {:ok, project}

            :plugin ->
              Authz.authorize(actor, :read, {:tenant, actor && actor.tenant_id})
          end

        ClayWeb.MCPController ->
          Authz.authorize(actor, :read, {:tenant, actor && actor.tenant_id})

        ClayWeb.GalleryController ->
          Authz.authorize(actor, :read, :public)

        ClayWeb.BillingController ->
          if conn.private.phoenix_action == :webhook,
            do: Authz.authorize(nil, :write, :public),
            else: Authz.authorize(actor, :write, {:tenant, actor && actor.tenant_id})

        controller when controller in [ClayWeb.ByoController, ClayWeb.ChatGPTController] ->
          Authz.authorize(actor, :write, {:tenant, actor && actor.tenant_id})

        ClayWeb.UserSessionController ->
          Authz.authorize(actor, :write, :public)

        ClayWeb.AccountDataController ->
          action = if conn.private.phoenix_action == :export, do: :read, else: :write
          Authz.authorize(actor, action, {:tenant, actor && actor.tenant_id})

        ClayWeb.OpenPagesController ->
          action = if conn.private.phoenix_action == :show, do: :read, else: :write
          Authz.authorize(actor, action, {:tenant, actor && actor.tenant_id})

        ClayWeb.PageLoadsController ->
          Authz.authorize(actor, :read, {:tenant, actor && actor.tenant_id})

        ClayWeb.KillSwitchController ->
          Authz.authorize(actor, :write, :kill_switch)

        _ ->
          {:error, :forbidden}
      end

    case result do
      :ok -> conn
      {:ok, project} -> assign(conn, :authorized_project, project)
      _ -> conn |> send_resp(404, "not found") |> halt()
    end
  end

  defp file_project(actor, id) do
    if Clay.Hosted.enabled?(),
      do: Clay.Downloads.project(actor, id),
      else: Projects.get(actor, id)
  end

  def on_mount(:live, params, session, socket) do
    actor = socket.assigns[:current_scope]

    {actor, resource, action} =
      case socket.view do
        ClayWeb.ProjectLive ->
          case Projects.get(actor, params["slug"]) do
            {:ok, project} -> {actor, project, :open}
            _ -> {actor, nil, :open}
          end

        view
        when view in [
               ClayWeb.ProjectsLive,
               ClayWeb.ComparisonsLive,
               ClayWeb.UsageLive,
               ClayWeb.FitLive,
               ClayWeb.AntigravityLive
             ] ->
          {actor, {:tenant, actor && actor.tenant_id}, :read}

        ClayWeb.ScreeningLive ->
          {{:operator, session["screening_operator"]}, :screening, :write}

        view
        when view in [
               ClayWeb.FoundersLive,
               ClayWeb.DesignLive,
               ClayWeb.SketchLive,
               ClayWeb.UserLive.Registration,
               ClayWeb.UserLive.Login,
               ClayWeb.UserLive.Confirmation
             ] ->
          {actor, :public, :read}

        _ ->
          {actor, nil, :read}
      end

    if Authz.authorize(actor, action, resource) == :ok do
      socket = Phoenix.Component.assign(socket, :authorized_resource, resource)

      socket =
        LiveView.attach_hook(socket, :authorization, :handle_event, fn _event, _params, socket ->
          case authorize_live(actor, :write, socket) do
            {:cont, socket} -> {:cont, mark_event_authorized(socket)}
            halt -> halt
          end
        end)

      socket = attach_project_hooks(socket, actor, resource)

      {:cont, socket}
    else
      {:halt, LiveView.redirect(socket, to: "/")}
    end
  end

  # High-frequency streaming, job, viewer, timer and cue messages do not run a
  # Postgres ownership query on every tick. Sensitive boundaries (mount, events,
  # private chat delivery, project reloads, URL patches, async completions, and
  # explicit tenant revocation broadcasts) enforce persisted ownership.
  defp attach_project_hooks(socket, actor, %Clay.Project{}) do
    tenant_id = actor_tenant_id(actor)

    if is_binary(tenant_id) and LiveView.connected?(socket),
      do: Authz.subscribe_revocations(tenant_id)

    socket
    |> LiveView.attach_hook(:authorization, :handle_info, fn
      {:authz_revoked, id}, socket when is_binary(tenant_id) and id == tenant_id ->
        {:halt, LiveView.redirect(socket, to: "/")}

      {:chat, _}, socket ->
        authorize_live(actor, :read, socket)

      {:project, _}, socket ->
        authorize_live(actor, :read, socket)

      _message, socket ->
        {:cont, socket}
    end)
    |> LiveView.attach_hook(:authorization, :handle_params, fn _params, _uri, socket ->
      authorize_live(actor, :read, socket)
    end)
    |> LiveView.attach_hook(:authorization, :handle_async, fn _name, _result, socket ->
      authorize_live(actor, :read, socket)
    end)
  end

  defp attach_project_hooks(socket, _actor, _resource), do: socket

  defp actor_tenant_id(%{tenant_id: tenant_id}) when is_binary(tenant_id), do: tenant_id
  defp actor_tenant_id(_), do: nil

  defp mark_event_authorized(%{private: private} = socket),
    do: %{socket | private: Map.put(private, :clay_event_authorized, true)}

  defp authorize_live(actor, action, socket) do
    if Authz.authorize(actor, action, socket.assigns.authorized_resource) == :ok,
      do: {:cont, socket},
      else: {:halt, LiveView.redirect(socket, to: "/")}
  end
end
