defmodule ClayWeb.StripeBodyReader do
  @moduledoc false

  def read_body(conn, opts) do
    {status, body, conn} = Plug.Conn.read_body(conn, opts)

    conn =
      if conn.request_path == "/webhooks/stripe",
        do:
          Plug.Conn.put_private(conn, :stripe_raw_body, [
            conn.private[:stripe_raw_body] || [],
            body
          ]),
        else: conn

    {status, body, conn}
  end
end
