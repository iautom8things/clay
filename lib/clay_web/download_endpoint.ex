defmodule ClayWeb.DownloadEndpoint do
  @moduledoc "Download-only loopback listener. No app sockets, sessions or router."
  use Phoenix.Endpoint, otp_app: :clay

  plug ClayWeb.Plugs.DownloadOrigin, download_only: true
end
