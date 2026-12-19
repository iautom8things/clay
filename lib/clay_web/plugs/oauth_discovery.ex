defmodule ClayWeb.Plugs.OAuthDiscovery do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{method: "GET", path_info: [".well-known", name | _]} = conn, _opts)
      when name in ~w(oauth-protected-resource oauth-authorization-server openid-configuration) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, ~s({"error":"not_found"}))
    |> halt()
  end

  def call(conn, _opts), do: conn
end
