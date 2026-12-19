defmodule Clay.Gates.FakeOpenAITest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Gates.{FakeOpenAI, Fixtures}

  # A ceiling, not a wait: replies return at once, but a loaded run can stall a loopback read.
  @socket_timeout to_timeout(second: 15)

  test "loopback fake captures a Responses request and emits terminal usage with a stable ID" do
    server = start_supervised!({FakeOpenAI, owner: self()})
    body = Fixtures.request()
    socket = post(server, "/v1/responses", body)
    response = receive_all(socket)

    assert_receive {:openai_request, _handler, id, "/v1/responses", ^body, headers}
    assert {"authorization", "Bearer fake-gate-key"} in headers
    assert response =~ "HTTP/1.1 200"
    assert response =~ "x-request-id: #{id}"
    events = events(response)

    assert [
             %{"type" => "response.created"},
             %{"type" => "response.completed", "response" => terminal}
           ] = events

    assert terminal["id"] == id
    assert terminal["usage"] == FakeOpenAI.usage()
    assert_receive {:openai_terminal_sent, ^id, :ok}
  end

  test "paused stream emits no terminal event until released by the test" do
    server = start_supervised!({FakeOpenAI, owner: self(), mode: :paused})
    socket = post(server, "/v1/responses", Fixtures.request())
    assert_receive {:openai_paused, handler, id}, @socket_timeout
    prefix = receive_until(socket, "response.created")
    refute prefix =~ "response.completed"

    send(handler, {:finish_openai, id})
    response = prefix <> receive_all(socket)
    assert [%{"type" => "response.created"}, %{"type" => "response.completed"}] = events(response)
    assert_receive {:openai_terminal_sent, ^id, :ok}
  end

  test "an upstream ending without terminal usage supports unknown-outcome settlement tests" do
    server = start_supervised!({FakeOpenAI, owner: self(), mode: :abrupt})
    response = server |> post("/v1/responses", Fixtures.request()) |> receive_all()
    assert [%{"type" => "response.created"}] = events(response)
    assert_receive {:openai_without_terminal, _id}
  end

  test "rate limit response does not emit a successful stream" do
    server = start_supervised!({FakeOpenAI, owner: self(), mode: :rate_limit})
    response = server |> post("/v1/responses", Fixtures.request()) |> receive_all()
    assert response =~ "HTTP/1.1 429"
    assert response =~ "rate_limit_exceeded"
    assert events(response) == []
  end

  test "moderation fake can flag tool output without an external API call" do
    server = start_supervised!({FakeOpenAI, owner: self(), flagged: true})
    body = %{"input" => "hostile tool output"}
    response = server |> post("/v1/moderations", body) |> receive_all()
    assert_receive {:openai_request, _, _, "/v1/moderations", ^body, _}
    assert response =~ "HTTP/1.1 200"
    assert response =~ "\"flagged\":true"
  end

  test "unknown endpoints fail closed" do
    server = start_supervised!({FakeOpenAI, owner: self()})
    response = server |> post("/v1/arbitrary", %{}) |> receive_all()
    assert response =~ "HTTP/1.1 404"
    refute_receive {:openai_request, _, _, _, _, _}
  end

  test "inline image bodies larger than one read are captured and complete normally" do
    server = start_supervised!({FakeOpenAI, owner: self()})
    image = "data:image/png;base64," <> Base.encode64(:binary.copy(<<0>>, 1_572_864))

    body =
      Map.put(Fixtures.request(), "input", [
        %{
          "role" => "user",
          "content" => [%{"type" => "input_image", "image_url" => image}]
        }
      ])

    response = server |> post("/v1/responses", body) |> receive_all()
    assert response =~ "HTTP/1.1 200"
    assert_receive {:openai_request, _, id, "/v1/responses", ^body, _}
    assert_receive {:openai_terminal_sent, ^id, :ok}
    assert [%{"type" => "response.created"}, %{"type" => "response.completed"}] = events(response)
  end

  test "bodies above the configured total limit receive 413 without request capture" do
    server = start_supervised!({FakeOpenAI, owner: self(), max_body_bytes: 1024})

    response =
      server |> post("/v1/responses", %{"input" => String.duplicate("x", 2048)}) |> receive_all()

    assert response =~ "HTTP/1.1 413"
    assert response =~ "body_too_large"
    refute_received {:openai_request, _, _, _, _, _}
  end

  test "a body at the exact total limit is accepted" do
    body = Fixtures.request()

    server =
      start_supervised!(
        {FakeOpenAI, owner: self(), max_body_bytes: byte_size(Jason.encode!(body))}
      )

    response = server |> post("/v1/responses", body) |> receive_all()
    assert response =~ "HTTP/1.1 200"
    assert_receive {:openai_request, _, _, "/v1/responses", ^body, _}
  end

  test "invalid JSON receives 400 without request capture" do
    server = start_supervised!({FakeOpenAI, owner: self()})
    response = server |> post_raw("/v1/responses", "{") |> receive_all()
    assert response =~ "HTTP/1.1 400"
    assert response =~ "invalid_body"
    refute_received {:openai_request, _, _, _, _, _}
  end

  defp post(server, path, body) do
    post_raw(server, path, Jason.encode!(body))
  end

  defp post_raw(server, path, json) do
    {:ok, socket} =
      :gen_tcp.connect(
        {127, 0, 0, 1},
        FakeOpenAI.port(server),
        [:binary, active: false],
        @socket_timeout
      )

    on_exit(fn -> :gen_tcp.close(socket) end)

    :ok =
      :gen_tcp.send(socket, [
        "POST #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n",
        "Content-Type: application/json\r\nAuthorization: Bearer fake-gate-key\r\n",
        "Content-Length: #{byte_size(json)}\r\n\r\n",
        json
      ])

    socket
  end

  defp receive_all(socket, acc \\ "") do
    if complete_response?(acc) do
      acc
    else
      case :gen_tcp.recv(socket, 0, @socket_timeout) do
        {:ok, data} -> receive_all(socket, acc <> data)
        {:error, :closed} -> acc
        other -> flunk("fake OpenAI socket did not complete: #{inspect(other)}")
      end
    end
  end

  # Content-Length completes a non-streaming reply independently of socket teardown.
  defp complete_response?(response) do
    with [headers, body] <- String.split(response, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/\r\ncontent-length: (\d+)/i, headers) do
      byte_size(body) >= String.to_integer(length)
    else
      _ -> false
    end
  end

  defp receive_until(socket, marker, acc \\ "") do
    if String.contains?(acc, marker) do
      acc
    else
      assert {:ok, data} = :gen_tcp.recv(socket, 0, @socket_timeout)
      receive_until(socket, marker, acc <> data)
    end
  end

  defp events(response) do
    Regex.scan(~r/data: ([^\n]+)\n/, response, capture: :all_but_first)
    |> Enum.map(fn [json] -> Jason.decode!(json) end)
  end
end
