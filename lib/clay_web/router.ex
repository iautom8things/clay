defmodule ClayWeb.Router do
  use ClayWeb, :router

  import ClayWeb.UserAuth

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {ClayWeb.Layouts, :root}
    plug :protect_from_forgery
    plug ClayWeb.Plugs.SecurityHeaders, :app
    plug :fetch_current_scope_for_user
  end

  pipeline :project_files do
    plug :fetch_session
    plug :fetch_flash
    plug :fetch_current_scope_for_user
    plug :require_authenticated_user
    plug ClayWeb.Plugs.SecurityHeaders, :files
  end

  scope "/", ClayWeb do
    get "/gallery", GalleryController, :index
    get "/gallery/:slug", GalleryController, :show
    get "/fit-coupon", GalleryController, :coupon
  end

  scope "/", ClayWeb do
    pipe_through [:browser, :require_authenticated_user]

    post "/chatgpt/sign-in", ChatGPTController, :start
    # Sign in with ChatGPT's loopback callback, the same path its docs use.
    get "/auth/callback", ChatGPTController, :callback

    live_session :authenticated,
      on_mount: [
        {ClayWeb.UserAuth, :require_authenticated},
        {ClayWeb.Authorization, :live},
        {ClayWeb.LocalTime, :default}
      ] do
      live "/", ProjectsLive
      live "/comparisons", ComparisonsLive
      live "/usage", UsageLive
      live "/fit", FitLive
      live "/p/:slug", ProjectLive
    end

    live_session :local_settings,
      on_mount: [
        {ClayWeb.UserAuth, :require_authenticated},
        {ClayWeb.Authorization, :live},
        {ClayWeb.LocalTime, :default}
      ] do
      live "/settings/antigravity", AntigravityLive
    end
  end

  scope "/", ClayWeb do
    pipe_through :browser

    live_session :current_user,
      on_mount: [
        {ClayWeb.UserAuth, :mount_current_scope},
        {ClayWeb.Authorization, :live}
      ] do
      live "/design", DesignLive
      live "/users/log-in", UserLive.Login, :new
      live "/users/log-in/:token", UserLive.Confirmation, :new
    end

    post "/users/log-in", UserSessionController, :create
    delete "/users/log-out", UserSessionController, :delete
  end

  scope "/", ClayWeb do
    pipe_through :project_files
    get "/reels/:slug", ReelController, :index
    get "/reels/:slug/:turn", ReelController, :turn
    get "/reels/:slug/:turn/:seq", ReelController, :frame
    get "/files/:slug/stls.zip", FileController, :stls_zip
    get "/files/:slug/*path", FileController, :show
    get "/plugin-files/:plugin/*path", FileController, :plugin
  end

  # MCP authentication is enforced before body parsing by MCPSecurity.
  scope "/", ClayWeb do
    post "/mcp", MCPController, :handle
    post "/mcp/:slug", MCPController, :handle
    get "/mcp", MCPController, :not_allowed
    get "/mcp/:slug", MCPController, :not_allowed
    delete "/mcp", MCPController, :not_allowed
    delete "/mcp/:slug", MCPController, :not_allowed
  end

  # The OpenSCAD WebAssembly spike: dev and test only.
  scope "/dev", ClayWeb do
    pipe_through [:browser, :sketch_spike]

    live_session :sketch_spike,
      on_mount: [{ClayWeb.UserAuth, :mount_current_scope}, {ClayWeb.Authorization, :live}] do
      live "/sketch", SketchLive
    end
  end

  pipeline :sketch_spike do
    plug :require_sketch_spike
  end

  defp require_sketch_spike(conn, _opts) do
    if Application.get_env(:clay, :sketch_spike, false),
      do: conn,
      else: conn |> send_resp(404, "not found") |> halt()
  end

  if Application.compile_env(:clay, :dev_routes) do
    scope "/dev" do
      pipe_through :browser
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end

  # Pictures of the part templates, for the Add sheet.
  scope "/" do
    forward "/templates", Plug.Static, at: "/", from: {:clay, "priv/templates"}
  end
end
