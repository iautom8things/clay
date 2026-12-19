defmodule Clay.Runner.ProtocolTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner

  alias Clay.Runner.{Payload, Protocol}

  test "each event has a closed schema and exact JSON types" do
    examples = [
      {"progress", %{"text" => "working"}},
      {"chat", %{"text" => "hello"}},
      {"artifact",
       %{"key" => "staging/object", "sha256" => String.duplicate("a", 64), "size" => 10}},
      {"fit_claim",
       %{
         "key" => "staging/project/photo.png",
         "sha256" => String.duplicate("a", 64),
         "size" => 10,
         "part" => "lid",
         "paper" => "a4"
       }},
      {"fit_claim_refused",
       %{"key" => "staging/project/photo.png", "part" => "lid", "reason" => "no_mat"}},
      {"checkpoint", %{"sha256" => String.duplicate("a", 64), "size" => 10}},
      {"turn_completed", %{}},
      {"stopped", %{"reason" => "cancelled"}},
      {"command_ack", %{"command_seq" => 1}}
    ]

    for {kind, payload} <- examples do
      event = %{"seq" => 1, "kind" => kind, "payload" => payload}
      assert :ok = Protocol.event(event)
      assert {:ok, _} = Payload.encode(kind, payload)
      assert {:error, :invalid_event} = Protocol.event(Map.put(event, "usage", %{}))
      assert {:error, :invalid_payload} = Payload.encode(kind, Map.put(payload, "usage", %{}))
    end

    for {kind, payload} <- [
          {"chat", %{}},
          {"chat", %{"text" => 123}},
          {"chat", %{"text" => %{"html" => "hello"}}},
          {"chat", %{text: "hello"}},
          {"progress", %{"text" => <<255>>}},
          {"artifact", %{"key" => "https://evil.test", "size" => 10, "sha256" => "fake"}},
          {"artifact",
           %{"key" => "staging/object", "size" => "10", "sha256" => String.duplicate("a", 64)}},
          {"checkpoint", %{"checkpoint" => "saved"}},
          {"checkpoint", %{"sha256" => String.duplicate("a", 64)}},
          {"checkpoint", %{"size" => 10}},
          {"checkpoint", %{"sha256" => String.duplicate("a", 64), "size" => 0}},
          {"fit_claim",
           %{"key" => "staging/photo.png", "sha256" => String.duplicate("a", 64), "size" => 10}},
          {"fit_claim_refused", %{"key" => "staging/photo.png", "part" => "lid"}},
          {"fit_claim_refused",
           %{"key" => "staging/photo.png", "part" => "lid", "reason" => "", "text" => "no"}},
          {"turn_completed", %{"changed" => "lid"}},
          {"command_ack", %{"command_seq" => 1.0}},
          {"stopped", %{"reason" => nil}}
        ] do
      assert {:error, :invalid_payload} = Payload.encode(kind, payload)
    end
  end

  test "join and command messages reject unknown fields, oversized text and invalid cursors" do
    assert :ok = Protocol.join(%{"event_ack" => 0})

    for cursor <- [-1, 0.0, "0", 9_223_372_036_854_775_808] do
      assert {:error, :invalid_payload} = Protocol.join(%{"event_ack" => cursor})
    end

    assert {:error, :invalid_payload} = Protocol.join(%{"event_ack" => 0, "extra" => true})

    assert {:error, :invalid_payload} =
             Payload.encode("turn", %{"text" => String.duplicate("x", 65_526)}, :command)

    assert :ok = Protocol.resume(%{"event_ack" => 0, "command_ack" => 1})
    assert {:error, :invalid_payload} = Protocol.resume(%{"event_ack" => 0})

    assert {:error, :invalid_command} =
             Protocol.command(%{"seq" => "1", "kind" => "turn", "payload" => %{}})
  end

  @sha String.duplicate("a", 64)
  @url "https://clay-projects.s3.us-east-1.amazonaws.com/checkpoints/a?X-Amz-Signature=b"

  @commands [
    {"restore", %{"version" => 0, "slug" => "box", "main" => "box.scad", "source" => "cube(1);"}},
    {"restore", %{"version" => 3, "slug" => "box", "main" => "box.scad", "url" => @url}},
    {"restore",
     %{
       "version" => 0,
       "slug" => "box",
       "main" => "box.scad",
       "settings" => ~s({"printer":"a1mini"})
     }},
    {"turn", %{"text" => "Make a box"}},
    {"turn", %{"text" => "Make a box", "fresh" => true}},
    {"stage", %{"url" => "https://bucket.s3.amazonaws.com/", "fields" => ~s({"key":"k"})}},
    {"checkpoint", %{"version" => 4}},
    {"checkpoint", %{"reason" => "storage_cap"}},
    {"stop", %{}},
    {"fit_photo",
     %{"key" => "staging/project/photo.png", "url" => @url, "name" => "mat.png", "part" => "lid"}}
  ]

  test "each command kind accepts exactly its fields, never arrays, nested values or unknown keys" do
    for {kind, payload} <- @commands do
      command = %{"seq" => 1, "kind" => kind, "payload" => payload}
      assert :ok = Protocol.command(command), inspect(command)
      assert {:ok, _} = Payload.encode(kind, payload, :command)
      assert {:error, :invalid_command} = Protocol.command(put_in(command["payload"]["usage"], 1))

      for {field, value} <- payload, wrapped <- [[value], %{"value" => value}, nil] do
        assert {:error, :invalid_payload} =
                 Payload.encode(kind, Map.put(payload, field, wrapped), :command),
               "#{kind}.#{field} = #{inspect(wrapped)}"
      end
    end

    for {kind, payload} <- [
          {"restore", %{"version" => 0, "slug" => "box"}},
          {"restore", %{"version" => -1, "slug" => "box", "main" => "box.scad"}},
          {"restore", %{"version" => 1.0, "slug" => "box", "main" => "box.scad"}},
          {"restore", %{"version" => 0, "slug" => "", "main" => "box.scad"}},
          {"restore", %{"version" => 0, "slug" => "box", "main" => String.duplicate("m", 257)}},
          {"restore", %{"version" => 0, "slug" => "box", "main" => "box.scad", "settings" => 1}},
          {"restore",
           %{"version" => 0, "slug" => "box", "main" => "box.scad", "settings" => "{\u0000}"}},
          {"turn", %{}},
          {"turn", %{"fresh" => true}},
          {"stage", %{"url" => @url}},
          {"stage", %{"fields" => "{}"}},
          {"checkpoint", %{}},
          {"checkpoint", %{"version" => 1, "reason" => "storage_cap"}},
          {"checkpoint", %{"reason" => ""}},
          {"stop", %{"text" => "now"}},
          {"fit_photo", %{}},
          {"fit_photo",
           %{"key" => "staging/project/photo.png", "name" => "mat.png", "part" => "lid"}},
          {"fit_photo",
           %{
             "key" => "staging/project/photo.png",
             "url" => "http://bucket.s3.amazonaws.com/staging/photo.png",
             "name" => "mat.png",
             "part" => "lid"
           }},
          {"fit_photo",
           %{
             "key" => "staging/project/photo.png",
             "url" => @url,
             "name" => String.duplicate("n", 257),
             "part" => "lid"
           }},
          {"fit_photo",
           %{"key" => "../photo.png", "url" => @url, "name" => "mat.png", "part" => "lid"}},
          {"shell", %{}}
        ] do
      assert {:error, :invalid_payload} = Payload.encode(kind, payload, :command),
             inspect({kind, payload})
    end
  end

  test "restore's settings are text of at most 65,525 bytes" do
    restore = fn bytes ->
      payload = %{
        "version" => 0,
        "slug" => "box",
        "main" => "box.scad",
        "settings" => String.duplicate("x", bytes)
      }

      Protocol.command(%{"seq" => 1, "kind" => "restore", "payload" => payload})
    end

    assert :ok = restore.(65_525)
    assert {:error, :invalid_command} = restore.(65_526)
  end

  test "each event field rejects arrays and nested values" do
    for {kind, payload} <- [
          {"progress", %{"text" => "working"}},
          {"chat", %{"text" => "hello"}},
          {"artifact",
           %{"key" => "staging/object", "sha256" => @sha, "size" => 10, "name" => "checkpoint"}},
          {"checkpoint", %{"sha256" => @sha, "size" => 10}},
          {"fit_claim_refused",
           %{"key" => "staging/photo.png", "part" => "lid", "reason" => "no_mat"}},
          {"stopped", %{"reason" => "restore_failed"}},
          {"command_ack", %{"command_seq" => 1}}
        ],
        {field, value} <- payload,
        wrapped <- [[value], %{"value" => value}] do
      assert {:error, :invalid_payload} = Payload.encode(kind, Map.put(payload, field, wrapped))
    end
  end

  test "URLs are HTTPS or local HTTP, without userinfo or a fragment, up to 8,192 bytes" do
    stage = fn url -> Payload.encode("stage", %{"url" => url, "fields" => "{}"}, :command) end

    for url <- [
          "https://bucket.s3.us-east-1.amazonaws.com/staging/a?X-Amz-Expires=300",
          "http://127.0.0.1:19000/clay/checkpoints/a",
          "http://localhost:9000/clay",
          "http://[::1]:9000/clay",
          "http://host.docker.internal:9000/clay-projects/checkpoints/a?X-Amz-Signature=b",
          "https://bucket.test/" <>
            String.duplicate("a", 8_192 - byte_size("https://bucket.test/"))
        ] do
      assert {:ok, _} = stage.(url), url
    end

    for url <- [
          "http://bucket.s3.amazonaws.com/staging/a",
          "http://169.254.169.254/latest/meta-data",
          "https://user:secret@bucket.test/a",
          "https://bucket.test/a#fragment",
          "https://bucket.test/" <>
            String.duplicate("a", 8_193 - byte_size("https://bucket.test/")),
          "ftp://bucket.test/a",
          "https:///a",
          "https://bucket.test/a b",
          "/staging/a",
          ""
        ] do
      assert {:error, :invalid_payload} = stage.(url), url
    end
  end

  test "a flag is exactly true" do
    assert {:ok, _} = Payload.encode("turn", %{"text" => "go", "fresh" => true}, :command)

    for fresh <- [false, "true", 1, nil] do
      assert {:error, :invalid_payload} =
               Payload.encode("turn", %{"text" => "go", "fresh" => fresh}, :command)
    end
  end
end
