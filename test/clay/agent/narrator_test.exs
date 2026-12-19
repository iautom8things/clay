defmodule Clay.Agent.NarratorTest do
  # The workspace, the agent CLI and the narrator are app config.
  # shared: application config claude, narrator, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :agent

  alias Clay.{Agent, Chat, History, Projects}
  alias Clay.Agent.Narrator

  describe "the prompt and the line" do
    test "the prompt has the request, the lines so far and what happened since" do
      prompt =
        Narrator.prompt("a flexi bat for a school class", ["Planning a bat that flaps"], [
          {:call, "Write", %{"file_path" => "/p/bat.scad", "content" => "// wings on pins"}},
          {:result, "Rendered bat: 54 x 38 x 12 mm"},
          {:writing, "bat.scad", "module wing() {}"}
        ])

      assert prompt =~ "a flexi bat for a school class"
      assert prompt =~ "1. Planning a bat that flaps"
      assert prompt =~ "Wrote bat.scad:\n// wings on pins"
      assert prompt =~ "It answered: Rendered bat: 54 x 38 x 12 mm"
      assert prompt =~ "Is writing bat.scad; the latest part:\nmodule wing() {}"
      refute prompt =~ "/p/bat.scad"

      assert Narrator.prompt("a bat", [], []) =~ "this is the opening line"
    end

    test "a line is one plain sentence, never a repeat or a SKIP" do
      assert Narrator.clean(~s("Sketching a flexi bat."\n), []) == "Sketching a flexi bat"
      assert Narrator.clean("SKIP", []) == nil

      assert Narrator.clean("Viewing the box and lid together from an isometric angle SKIP", []) ==
               nil

      assert Narrator.clean("", []) == nil
      assert Narrator.clean("Sketching a flexi bat", ["sketching a flexi bat"]) == nil
      assert Narrator.clean(String.duplicate("long ", 30), []) == nil
      assert Narrator.clean(nil, []) == nil
    end
  end

  describe "a narrated turn" do
    setup do
      tmp =
        Path.join(System.tmp_dir!(), "clay_narrator_#{System.pid()}_#{System.unique_integer()}")

      saved =
        for key <- [:workspace, :claude, :narrator], do: {key, Application.get_env(:clay, key)}

      Application.put_env(:clay, :workspace, tmp)
      Application.put_env(:clay, :narrator, enabled: true, gap: 0)

      on_exit(fn ->
        for {key, value} <- saved, do: Application.put_env(:clay, key, value)
        History.settle()
        File.rm_rf(tmp)
      end)

      slug = "zt_narrator_#{System.unique_integer([:positive])}"
      File.mkdir_p!(Path.join(tmp, "#{slug}/.clay"))
      File.write!(Path.join(tmp, "#{slug}/bat.scad"), "cube(10);\n")
      project = Projects.get!(slug)
      start_supervised!({Agent, project.slug})
      Chat.subscribe(Clay.Project.key(project))
      %{project: project, tmp: tmp}
    end

    # One stand-in for both: the narrator's call has --no-session-persistence and
    # answers from its prompt; the turn writes bat.scad, then takes a moment so
    # the narrator has time to speak.
    defp fake_claude(tmp, turn) do
      path = Path.join(tmp, "claude")
      assert {_, 0} = System.cmd("mkfifo", [Path.join(tmp, "turn-gate")])
      lines = Enum.map_join(turn, "\n", &"echo '#{Jason.encode!(&1)}'")
      opening = Jason.encode!(%{"is_error" => false, "result" => "\"Sketching a flexi bat.\""})
      writing = Jason.encode!(%{"is_error" => false, "result" => "Shaping the wings on pins"})

      File.write!(path, """
      #!/bin/sh
      case "$*" in
        *--no-session-persistence*)
          case "$*" in
            *"Wrote bat.scad"*) echo '#{writing}' ;;
            *) echo '#{opening}' ;;
          esac ;;
        *) #{lines}; read release < '#{Path.join(tmp, "turn-gate")}' ;;
      esac
      """)

      File.chmod!(path, 0o755)
      Application.put_env(:clay, :claude, path)
    end

    test "opens with a line from the request, then narrates what the agent does", %{
      project: p,
      tmp: tmp
    } do
      write = %{
        "type" => "assistant",
        "message" => %{
          "content" => [
            %{
              "type" => "tool_use",
              "id" => "t1",
              "name" => "Write",
              "input" => %{"file_path" => Path.join(tmp, "bat.scad"), "content" => "// wings"}
            }
          ]
        }
      }

      fake_claude(tmp, [
        %{"type" => "system", "subtype" => "init", "session_id" => "fake"},
        write,
        %{"type" => "system", "subtype" => "thinking_tokens", "estimated_tokens" => 50}
      ])

      Agent.send_message(p.slug, "a flexi bat")

      assert_receive {:chat, %{"kind" => "narration", "text" => "Sketching a flexi bat"}}, 5000

      assert_receive {:chat, %{"kind" => "narration", "text" => "Shaping the wings on pins"}},
                     5000

      assert_receive {:agent_activity, %{"phase" => "thinking"}}, 5000
      File.write!(Path.join(tmp, "turn-gate"), "finish\n")
      assert_receive {:agent, :idle}, 10_000
      assert_receive {:agent_activity, nil}

      refute File.read!(Path.join(p.dir, ".clay/chat.jsonl")) =~ "narration"
    end
  end
end
