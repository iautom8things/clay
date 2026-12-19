defmodule Clay.Gateway.Deploy do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{method: "POST", path_info: ["internal", action]} = conn, _opts)
      when action in ["drain", "resume"] do
    if operator?(conn) do
      result =
        if action == "drain" do
          result = Clay.Gateway.Streams.drain_all()
          if result != :ok, do: Clay.Gateway.Streams.resume()
          result
        else
          Clay.Gateway.Streams.resume()
        end

      status = if result == :ok, do: 200, else: 409
      conn |> send_resp(status, if(result == :ok, do: "ok", else: "drain refused")) |> halt()
    else
      conn |> send_resp(404, "not found") |> halt()
    end
  end

  def call(%{method: "GET", path_info: ["internal", "provider"]} = conn, _opts) do
    if operator?(conn),
      do: route_response(conn, 200),
      else: conn |> send_resp(404, "not found") |> halt()
  end

  def call(%{method: "POST", path_info: ["internal", "provider", route]} = conn, _opts)
      when route in ["openai", "fallback"] do
    if operator?(conn) do
      selected = if route == "openai", do: :openai, else: :fallback

      case Clay.Gateway.Provider.switch(selected) do
        :ok -> route_response(conn, 200)
        {:error, reason} -> route_response(conn, 409, %{error: reason})
      end
    else
      conn |> send_resp(404, "not found") |> halt()
    end
  end

  def call(conn, _opts), do: conn

  defp route_response(conn, status, extra \\ %{}) do
    body = Map.put(extra, :route, Clay.Gateway.Provider.selected())

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end

  defp operator?(conn) do
    token = Application.get_env(:clay, :gateway_deploy_token)

    conn.remote_ip in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}] and
      is_binary(token) and byte_size(token) >= 32 and authorized?(conn, token)
  end

  defp authorized?(conn, token) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> supplied] -> Plug.Crypto.secure_compare(supplied, token)
      _ -> false
    end
  end
end
