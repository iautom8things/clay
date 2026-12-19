defmodule Clay.AgentNativeFramesTest do
  use Clay.TestCase, async: true
  @moduletag area: :agent

  alias Clay.{FakeAgentCLI, Workpad.Comments}

  for {backend, decoder} <- [{"claude", Clay.Agent.Claude}, {"codex", Clay.Agent.Codex}] do
    @tag spec: "clay.drafting_comments.received_means_printed"
    test "#{backend} fake helpers match captured native tool and error frames" do
      Code.ensure_loaded!(FakeAgentCLI)

      records =
        __DIR__
        |> Path.join("../fixtures/agent/#{unquote(backend)}.json")
        |> File.read!()
        |> Jason.decode!()

      assert Enum.any?(records, & &1["error"])

      for record <- records do
        helper = String.to_existing_atom(record["helper"])
        fake = apply(FakeAgentCLI, helper, arguments(record))
        fake = Jason.decode!(Jason.encode!(fake))
        expected = unquote(decoder).decode(record["native"])
        assert Enum.flat_map(List.wrap(fake), &unquote(decoder).decode/1) == expected

        if record["error"] do
          assert [{:result, text}] = Enum.filter(expected, &match?({:result, _}, &1))
          assert text =~ "No reference mesh yet."
          assert Comments.refs(text) != []
        end
      end
    end
  end

  defp arguments(%{"helper" => "comment_result", "args" => [backend, id, result]}) do
    [backend, id, %{content: result["content"], isError: result["isError"]}]
  end

  defp arguments(record), do: record["args"]
end
