defmodule Clay.AWS.RoleSigningTest do
  # BYO KMS, SES and CloudWatch read the default-named Clay.AWS.InstanceRole.
  # shared: application config api_client, mail_from, Clay.Mailer is global
  use Clay.TestCase, async: false
  @moduletag area: :runner

  alias Clay.AWS.InstanceRole
  alias Clay.Byo.Kms
  alias Clay.FakeIMDS
  alias Clay.Observability.CloudWatch.ReqClient

  defp role_keys(id), do: FakeIMDS.keys(id, "secret-#{id}", "token-#{id}", 3600)

  defp start_instance_role(id) do
    {agent, url} = FakeIMDS.start!(role_keys(id))
    start_supervised!({InstanceRole, endpoint: url})
    agent
  end

  defp rotate(agent, id) do
    FakeIMDS.set(agent, role_keys(id))
    send(InstanceRole, :refresh)
    :sys.get_state(InstanceRole)
  end

  # Req.Test runs a stub in the calling test, which gets {:signed, key id, session token}.
  defp signed(conn) do
    [authorization] = Plug.Conn.get_req_header(conn, "authorization")
    [_, id] = Regex.run(~r"Credential=([^/]+)/", authorization)
    token = List.first(Plug.Conn.get_req_header(conn, "x-amz-security-token"))
    send(self(), {:signed, id, token})
  end

  describe "Clay.AWS.sigv4/1" do
    test "swaps the named credentials for keys, and refuses without usable ones" do
      static = [access_key_id: "AKIDSTATIC", secret_access_key: "static"]

      assert Clay.AWS.sigv4(service: :kms, credentials: static) ==
               {:ok, [service: :kms, access_key_id: "AKIDSTATIC", secret_access_key: "static"]}

      assert {:ok, signing} =
               Clay.AWS.sigv4(credentials: fn -> static ++ [token: "session"] end)

      assert signing[:token] == "session"

      for source <- [
            :instance_role,
            {:assume_role, "arn:aws:iam::333333333333:role/launch"},
            nil,
            [],
            [access_key_id: "", secret_access_key: "static"]
          ] do
        assert Clay.AWS.sigv4(credentials: source) == {:error, :aws_credentials_unavailable}
      end

      start_instance_role("ROLEKEY1")

      assert Clay.AWS.sigv4(region: "us-east-1", credentials: :instance_role) ==
               {:ok,
                [
                  region: "us-east-1",
                  access_key_id: "ROLEKEY1",
                  secret_access_key: "secret-ROLEKEY1",
                  token: "token-ROLEKEY1"
                ]}
    end
  end

  test "BYO KMS signs with the instance role's keys and follows their rotation" do
    plaintext = :crypto.strong_rand_bytes(32)

    Req.Test.stub(Kms.Aws, fn conn ->
      signed(conn)

      Req.Test.json(conn, %{
        "Plaintext" => Base.encode64(plaintext),
        "CiphertextBlob" => Base.encode64("wrapped"),
        "KeyId" => "arn:aws:kms:us-east-1:222222222222:key/fixture"
      })
    end)

    options = [
      key_id: "alias/clay-byo",
      region: "us-east-1",
      credentials: :instance_role,
      request_options: [plug: {Req.Test, Kms.Aws}]
    ]

    context = %{"tenant_id" => "t", "provider" => "openrouter"}
    assert {:error, :kms_unavailable} = Kms.Aws.generate_data_key(context, options)
    refute_received {:signed, _, _}

    agent = start_instance_role("ROLEKEY1")
    assert {:ok, %{plaintext: ^plaintext}} = Kms.Aws.generate_data_key(context, options)
    assert_received {:signed, "ROLEKEY1", "token-ROLEKEY1"}

    rotate(agent, "ROLEKEY2")
    assert {:ok, ^plaintext} = Kms.Aws.decrypt("wrapped", context, options)
    assert_received {:signed, "ROLEKEY2", "token-ROLEKEY2"}
  end

  test "CloudWatch signs with the instance role's keys and follows their rotation" do
    Req.Test.stub(ReqClient, fn conn ->
      signed(conn)
      Plug.Conn.send_resp(conn, 200, "<PutMetricDataResponse/>")
    end)

    payload = %{
      "Namespace" => "Clay/Operations",
      "MetricData" => [%{"MetricName" => "TaskStartLatency", "Unit" => "Count", "Value" => 1}]
    }

    options = [
      region: "us-east-1",
      credentials: :instance_role,
      request_options: [plug: {Req.Test, ReqClient}]
    ]

    assert ReqClient.put_metric_data(payload, options) == {:error, :aws_credentials_unavailable}
    refute_received {:signed, _, _}

    agent = start_instance_role("ROLEKEY1")
    assert :ok = ReqClient.put_metric_data(payload, options)
    assert_received {:signed, "ROLEKEY1", "token-ROLEKEY1"}

    rotate(agent, "ROLEKEY2")
    assert :ok = ReqClient.put_metric_data(payload, options)
    assert_received {:signed, "ROLEKEY2", "token-ROLEKEY2"}
  end

  test "SES mail signs with the instance role's keys and session token, never the environment's" do
    env = Application.get_all_env(:clay) |> Keyword.take([Clay.Mailer, :mail_from])
    api_client = Application.fetch_env!(:swoosh, :api_client)
    token = System.get_env("AWS_SESSION_TOKEN")

    on_exit(fn ->
      Application.delete_env(:clay, :mail_from)
      for {key, value} <- env, do: Application.put_env(:clay, key, value)
      Application.put_env(:swoosh, :api_client, api_client)

      if token,
        do: System.put_env("AWS_SESSION_TOKEN", token),
        else: System.delete_env("AWS_SESSION_TOKEN")
    end)

    # Production's configuration, as config/runtime.exs writes it, with Req.Test as SES.
    Application.put_env(:clay, Clay.Mailer,
      adapter: Clay.Mailer.SES,
      region: "us-east-1",
      request_options: [plug: {Req.Test, Clay.Mailer}]
    )

    Application.put_env(:clay, :mail_from, "clay@example.com")
    Application.put_env(:swoosh, :api_client, Swoosh.ApiClient.Req)
    System.put_env("AWS_SESSION_TOKEN", "environment-token")

    test = self()
    handler = "role-signing-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:swoosh, :deliver, :start],
      fn _event, _measurements, metadata, _config -> send(test, {:telemetry, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    Req.Test.stub(Clay.Mailer, fn conn ->
      assert conn.host == "email.us-east-1.amazonaws.com"
      assert conn.query_string == ""
      signed(conn)

      Plug.Conn.send_resp(
        conn,
        200,
        "<SendRawEmailResponse><SendRawEmailResult><MessageId>local-test</MessageId></SendRawEmailResult></SendRawEmailResponse>"
      )
    end)

    email =
      "maker@example.com"
      |> Clay.Mailer.email("Sign in to Clay")
      |> Swoosh.Email.text_body("Open your email link")

    assert Clay.Mailer.deliver(email) == {:error, :aws_credentials_unavailable}
    refute_received {:signed, _, _}

    start_instance_role("ROLEKEY1")
    assert {:ok, %{id: "local-test"}} = Clay.Mailer.deliver(email)
    assert_received {:signed, "ROLEKEY1", "token-ROLEKEY1"}

    # Swoosh's telemetry never carries the role's keys.
    assert_received {:telemetry, _}
    assert_received {:telemetry, metadata}
    refute inspect(metadata, limit: :infinity, printable_limit: :infinity) =~ "ROLEKEY1"

    # Only the plug reaches Req, as for BYO KMS and CloudWatch.
    Application.put_env(:clay, Clay.Mailer,
      adapter: Clay.Mailer.SES,
      region: "us-east-1",
      request_options: [plug: {Req.Test, Clay.Mailer}, params: [unchecked: "option"]]
    )

    assert {:ok, %{id: "local-test"}} = Clay.Mailer.deliver(email)
    assert_received {:signed, "ROLEKEY1", "token-ROLEKEY1"}
  end
end
