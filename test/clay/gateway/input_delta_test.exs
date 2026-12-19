defmodule Clay.Gateway.InputDeltaTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Gateway.InputDelta

  test "appends screen only new items, regardless of their role, and carry inline image bytes" do
    user = %{"role" => "user", "content" => "make a holder"}
    body = %{"instructions" => "Clay prefix", "input" => [user]}
    initial = InputDelta.extract(body, [])
    image = %{"type" => "input_image", "image_url" => "data:image/png;base64,Ynl0ZXM="}

    output = %{
      "type" => "function_call_output",
      "call_id" => "shell",
      "output" => [%{"type" => "input_text", "text" => "untrusted shell output"}, image]
    }

    assistant = %{"role" => "assistant", "content" => "working"}
    body = %{body | "input" => [user, assistant, output]}
    delta = InputDelta.extract(body, initial.hashes)
    assert [^assistant, screened_output] = values(delta.text)
    assert hd(screened_output["output"])["text"] == "untrusted shell output"
    assert List.last(screened_output["output"])["image_url"]["mime"] == "image/png"
    refute delta.text =~ "Ynl0ZXM="
    assert delta.images == [{"image/png", "bytes"}]
    assert length(delta.hashes) == 4
    assert %{text: "", images: []} = InputDelta.extract(body, delta.hashes)
  end

  # Codex 0.160 compacts with the same history, less its tools.
  test "a worker's tools item is screened every time, so a compaction request screens only what's new" do
    tools = %{
      "type" => "additional_tools",
      "id" => "at_1",
      "role" => "developer",
      "tools" => [%{"type" => "namespace", "name" => "functions", "tools" => []}]
    }

    base = %{"type" => "message", "role" => "developer", "content" => "Clay prefix"}
    image = %{"type" => "input_image", "image_url" => "data:image/png;base64,Ynl0ZXM="}
    output = %{"type" => "custom_tool_call_output", "call_id" => "render", "output" => [image]}
    body = %{"model" => "sol", "input" => [tools, base, %{"role" => "user", "content" => "box"}]}
    initial = InputDelta.extract(body, [])
    previous = initial.hashes
    [_, screened_tools | _] = values(initial.text)

    assert screened_tools == %{
             tools
             | "tools" =>
                 "sha256:56c4e4c7fa439b8c29fe97c45a2243c14c137d2440583fd5b9bffecfdd9ef8bf"
           }

    compaction = %{
      body
      | "input" =>
          [%{tools | "id" => "at_2", "tools" => []} | tl(body["input"])] ++
            [output, %{"role" => "user", "content" => "Summarize the thread."}]
    }

    delta = InputDelta.extract(compaction, previous)

    assert values(delta.text) == [
             %{
               tools
               | "id" => "at_2",
                 "tools" =>
                   "sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
             },
             %{output | "output" => [%{image | "image_url" => image_ref()}]},
             %{"role" => "user", "content" => "Summarize the thread."}
           ]

    assert delta.images == [{"image/png", "bytes"}]
    refute delta.hashes == previous

    # Unchanged, the tools item is still screened, and nothing else is.
    assert values(InputDelta.extract(compaction, delta.hashes).text) == [hd(values(delta.text))]
  end

  test "all keys and nested values of every surviving field enter the canonical text" do
    body = %{
      "instructions" => "trusted prefix and caller suffix",
      "text" => %{"format" => %{"description" => "registered", "schema" => %{"deep" => "value"}}},
      "prompt_cache_key" => "cache",
      "input" => [
        %{
          "type" => "function_call",
          "call_id" => "function id",
          "name" => "shell",
          "arguments" => "args"
        },
        %{
          "type" => "custom_tool_call",
          "id" => "item id",
          "name" => "shell",
          "input" => "custom"
        },
        %{
          "type" => "reasoning",
          "summary" => [%{"text" => "summary"}],
          "encrypted_content" => "ciphertext"
        }
      ]
    }

    delta = InputDelta.extract(body, [])
    [header | input] = values(delta.text)
    assert Map.put(header, "input", input) == body

    for {text, hash} <- Enum.zip(String.split(delta.text, "\n"), delta.hashes) do
      assert hash == "sha256:" <> Base.encode16(:crypto.hash(:sha256, text), case: :lower)
    end
  end

  test "changed, reordered and truncated histories cannot hide new content" do
    first = %{"role" => "user", "content" => "first"}
    second = %{"type" => "custom_tool_call_output", "call_id" => "shell", "output" => "second"}
    body = %{"input" => [first, second]}
    %{hashes: previous} = InputDelta.extract(body, [])
    changed = %{first | "content" => "altered"}

    assert values(InputDelta.extract(%{body | "input" => [changed, second]}, previous).text) == [
             changed,
             second
           ]

    assert values(InputDelta.extract(%{body | "input" => [second, first]}, previous).text) == [
             second,
             first
           ]

    assert values(InputDelta.extract(%{body | "input" => [second]}, previous).text) == [second]
    assert values(InputDelta.extract(body, []).text) == [%{}, first, second]
  end

  test "every changed header field invalidates unchanged history and stable headers stay cached" do
    body = %{
      "input" => [%{"role" => "user", "content" => "make a holder"}],
      "instructions" => "Clay prefix",
      "tools" => [],
      "text" => %{"format" => %{"type" => "text"}},
      "reasoning" => %{"effort" => "medium"},
      "prompt_cache_key" => "old"
    }

    initial = InputDelta.extract(body, [])
    assert %{text: ""} = InputDelta.extract(body, initial.hashes)

    for {key, value} <- [
          {"instructions", "Clay prefix and new suffix"},
          {"text", %{"format" => %{"description" => "new registered schema"}}},
          {"prompt_cache_key", "new"},
          {"reasoning", %{"effort" => "low"}}
        ] do
      changed = Map.put(body, key, value)
      delta = InputDelta.extract(changed, initial.hashes)
      [header | input] = values(delta.text)
      assert Map.put(header, "input", input) == changed
      refute delta.hashes == initial.hashes
      assert %{text: ""} = InputDelta.extract(changed, delta.hashes)
    end

    appended = %{
      body
      | "input" => body["input"] ++ [%{"role" => "assistant", "content" => "working"}]
    }

    assert values(InputDelta.extract(appended, initial.hashes).text) == [
             %{"role" => "assistant", "content" => "working"}
           ]
  end

  defp values(text), do: text |> String.split("\n") |> Enum.map(&Jason.decode!/1)

  defp image_ref,
    do: %{
      "mime" => "image/png",
      "sha256" => "sha256:" <> Base.encode16(:crypto.hash(:sha256, "bytes"), case: :lower)
    }
end
