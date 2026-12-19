defmodule Clay.MailerTest do
  # shared: application config api_client is global
  use Clay.TestCase, async: false
  @moduletag area: :runner

  test "SES signs and sends an email through Req without contacting AWS" do
    previous = Application.fetch_env!(:swoosh, :api_client)
    Application.put_env(:swoosh, :api_client, Swoosh.ApiClient.Req)
    on_exit(fn -> Application.put_env(:swoosh, :api_client, previous) end)

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "email.us-east-1.amazonaws.com"
      assert conn.method == "POST"
      assert [signature] = Plug.Conn.get_req_header(conn, "authorization")
      assert signature =~ "AWS4-HMAC-SHA256"
      assert signature =~ "test-access"
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert URI.decode_query(body)["Action"] == "SendRawEmail"

      Plug.Conn.send_resp(
        conn,
        200,
        "<SendRawEmailResponse><SendRawEmailResult><MessageId>local-test</MessageId></SendRawEmailResult></SendRawEmailResponse>"
      )
    end)

    email =
      Swoosh.Email.new()
      |> Swoosh.Email.from({"Clay", "clay@example.com"})
      |> Swoosh.Email.to("maker@example.com")
      |> Swoosh.Email.subject("Sign in to Clay")
      |> Swoosh.Email.text_body("Open your email link")
      |> Swoosh.Email.put_private(:client_options, plug: {Req.Test, __MODULE__})

    assert {:ok, %{id: "local-test"}} =
             Clay.Mailer.deliver(email,
               adapter: Swoosh.Adapters.AmazonSES,
               region: "us-east-1",
               access_key: "test-access",
               secret: "test-secret"
             )
  end

  test "production uses SES signed by the instance role and a required sender, while dev uses the local mailbox" do
    vars =
      ~w(DATABASE_URL SECRET_KEY_BASE CLAY_MAIL_FROM AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY)

    previous = Map.new(vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)

    System.put_env(%{
      "DATABASE_URL" => "ecto://local@localhost/prod_p8_accounts",
      "SECRET_KEY_BASE" => String.duplicate("a", 64),
      "CLAY_MAIL_FROM" => "clay@example.com",
      "AWS_REGION" => "us-east-2",
      "AWS_ACCESS_KEY_ID" => "test-access",
      "AWS_SECRET_ACCESS_KEY" => "test-secret"
    })

    config = Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)[:clay]
    assert config[Clay.Mailer] == [adapter: Clay.Mailer.SES, region: "us-east-2"]
    assert config[:mail_from] == "clay@example.com"

    assert Config.Reader.read!("config/dev.exs", env: :dev, target: :host)[:clay][Clay.Mailer][
             :adapter
           ] == Swoosh.Adapters.Local

    System.delete_env("CLAY_MAIL_FROM")

    assert_raise System.EnvError, ~r/CLAY_MAIL_FROM/, fn ->
      Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)
    end
  end
end
