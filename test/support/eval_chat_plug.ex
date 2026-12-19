defmodule Clay.EvalChatPlug do
  @moduledoc false
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    [dir] = Plug.Conn.get_req_header(conn, "x-project-dir")
    project = Clay.Projects.get!(Path.basename(dir))
    fields = body |> Jason.decode!() |> Map.drop(["id", "kind"])
    Clay.Chat.append(project, :question, fields)
    Plug.Conn.send_resp(conn, 200, "saved")
  end
end
