defmodule Clay.TurnstileFixtures do
  @moduledoc false

  def setup_turnstile do
    previous = Application.get_env(:clay, Clay.Turnstile)

    Application.put_env(:clay, Clay.Turnstile,
      site_key: "1x00000000000000000000AA",
      secret_key: "1x0000000000000000000000000000000AA",
      allow_test_keys: true,
      request_options: [plug: {Req.Test, Clay.Turnstile}]
    )

    Req.Test.stub(Clay.Turnstile, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(body)
      assert_secret = form["secret"] == "1x0000000000000000000000000000000AA"
      success = assert_secret and form["response"] == "XXXX.DUMMY.TOKEN.XXXX"
      Req.Test.json(conn, %{success: success, action: "test", hostname: "localhost"})
    end)

    Req.Test.set_req_test_to_shared()
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:clay, Clay.Turnstile, previous) end)
  end
end
