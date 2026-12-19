defmodule Clay.Observability.CloudWatch.ReqClientTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Observability.CloudWatch.ReqClient

  @payload %{
    "Namespace" => "Clay/Operations",
    "MetricData" => [
      %{
        "MetricName" => "TaskStartLatency",
        "Unit" => "Milliseconds",
        "Values" => [10, 20],
        "Counts" => [2, 1],
        "Dimensions" => [%{"Name" => "Environment", "Value" => "production"}]
      },
      %{
        "MetricName" => "GatewayRejections",
        "Unit" => "Count",
        "Value" => 4,
        "Dimensions" => [
          %{"Name" => "Environment", "Value" => "production"},
          %{"Name" => "Reason", "Value" => "unauthorized"}
        ]
      }
    ]
  }

  test "production transport signs and encodes scalar, dimension and distribution Query parameters offline" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.scheme == :https
      assert conn.host == "monitoring.us-east-1.amazonaws.com"
      assert conn.request_path == "/"
      assert [authorization] = Plug.Conn.get_req_header(conn, "authorization")
      assert authorization =~ "AWS4-HMAC-SHA256 Credential=test-access/"
      assert authorization =~ "/us-east-1/monitoring/aws4_request"
      assert authorization =~ "Signature="
      assert Plug.Conn.get_req_header(conn, "x-amz-security-token") == ["test-session"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      assert Plug.Conn.get_req_header(conn, "x-amz-content-sha256") == [
               :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
             ]

      form = URI.decode_query(body)
      assert form["Action"] == "PutMetricData"
      assert form["Version"] == "2010-08-01"
      assert form["Namespace"] == "Clay/Operations"
      assert form["MetricData.member.1.MetricName"] == "TaskStartLatency"
      assert form["MetricData.member.1.Values.member.1"] == "10"
      assert form["MetricData.member.1.Values.member.2"] == "20"
      assert form["MetricData.member.1.Counts.member.1"] == "2"
      assert form["MetricData.member.1.Counts.member.2"] == "1"
      assert form["MetricData.member.1.Unit"] == "Milliseconds"
      assert form["MetricData.member.1.Dimensions.member.1.Name"] == "Environment"
      assert form["MetricData.member.1.Dimensions.member.1.Value"] == "production"
      assert form["MetricData.member.2.Value"] == "4"
      assert form["MetricData.member.2.Dimensions.member.2.Name"] == "Reason"
      assert form["MetricData.member.2.Dimensions.member.2.Value"] == "unauthorized"
      Plug.Conn.send_resp(conn, 200, "<PutMetricDataResponse/>")
    end)

    assert :ok = ReqClient.put_metric_data(@payload, options())
    Req.Test.verify!(__MODULE__)
  end

  test "HTTP failures, redirects and timeouts return bounded errors without retries or response content" do
    for status <- [400, 403, 503, 307] do
      Req.Test.expect(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "https://other.example/")
        |> Plug.Conn.send_resp(status, "private provider response")
      end)

      assert {:error, {:cloud_watch, ^status}} = ReqClient.put_metric_data(@payload, options())
      Req.Test.verify!(__MODULE__)
    end

    Req.Test.expect(__MODULE__, &Req.Test.transport_error(&1, :timeout))
    assert {:error, :transport} = ReqClient.put_metric_data(@payload, options())
    Req.Test.verify!(__MODULE__)
  end

  test "credentials resolve on each export and missing configuration makes no request" do
    counter = start_supervised!({Agent, fn -> 0 end})

    provider = fn ->
      number = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})

      [
        access_key_id: "rotated-#{number}",
        secret_access_key: "test-secret",
        token: "session-#{number}"
      ]
    end

    for number <- 1..2 do
      Req.Test.expect(__MODULE__, fn conn ->
        assert [signature] = Plug.Conn.get_req_header(conn, "authorization")
        assert signature =~ "Credential=rotated-#{number}/"
        assert Plug.Conn.get_req_header(conn, "x-amz-security-token") == ["session-#{number}"]
        Plug.Conn.send_resp(conn, 200, "")
      end)

      assert :ok =
               ReqClient.put_metric_data(@payload, Keyword.put(options(), :credentials, provider))
    end

    Req.Test.verify!(__MODULE__)
    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(owner, :unexpected_cloud_watch_request)
      Plug.Conn.send_resp(conn, 200, "")
    end)

    assert {:error, :invalid_config} =
             ReqClient.put_metric_data(@payload, Keyword.delete(options(), :credentials))

    assert {:error, :invalid_config} =
             ReqClient.put_metric_data(@payload, Keyword.delete(options(), :region))

    assert {:error, :invalid_config} =
             ReqClient.put_metric_data(@payload, Keyword.put(options(), :credentials, []))

    refute_received :unexpected_cloud_watch_request
  end

  test "long-lived credentials sign without a session token" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert [signature] = Plug.Conn.get_req_header(conn, "authorization")
      assert signature =~ "Credential=test-access/"
      assert Plug.Conn.get_req_header(conn, "x-amz-security-token") == []
      Plug.Conn.send_resp(conn, 200, "")
    end)

    credentials = [access_key_id: "test-access", secret_access_key: "test-secret", token: nil]

    assert :ok =
             ReqClient.put_metric_data(
               @payload,
               Keyword.put(options(), :credentials, credentials)
             )

    Req.Test.verify!(__MODULE__)
  end

  defp options do
    [
      region: "us-east-1",
      credentials: [
        access_key_id: "test-access",
        secret_access_key: "test-secret",
        token: "test-session"
      ],
      request_options: [plug: {Req.Test, __MODULE__}]
    ]
  end
end
