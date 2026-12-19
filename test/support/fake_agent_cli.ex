defmodule Clay.FakeAgentCLI do
  @moduledoc false

  import ExUnit.Assertions
  alias Clay.{Agent, Chat, Projects}

  @start %{"type" => "system", "subtype" => "init", "session_id" => "fake"}
  @done %{"type" => "result", "is_error" => false}

  def done("claude"), do: @done
  def done("codex"), do: %{"type" => "turn.completed"}

  def restore_env(originals) do
    for {key, value} <- originals do
      case value do
        {:ok, value} -> Application.put_env(:clay, key, value)
        :error -> Application.delete_env(:clay, key)
      end
    end
  end

  # A stand-in for `claude -p`: runs `shell` in the project directory, then prints
  # one turn's stream-json.
  def fake_claude(tmp, shell, events) do
    path = Path.join(tmp, "claude_#{System.unique_integer([:positive])}")
    lines = Enum.map_join(events, "\n", &"echo '#{Jason.encode!(&1)}'")

    auth = """
    case "$1 $2" in
      'auth status') echo '{"loggedIn":true}'; exit 0 ;;
      'login status') echo 'Logged in using ChatGPT'; exit 0 ;;
    esac
    """

    File.write!(path, "#!/bin/sh\n#{auth}\n#{shell}\n#{lines}\n")
    File.chmod!(path, 0o755)
    Application.put_env(:clay, :claude, path)
  end

  def said(text),
    do: %{
      "type" => "assistant",
      "message" => %{"content" => [%{"type" => "text", "text" => text}]}
    }

  def progress_cli(tmp) do
    pidfile = Path.join(tmp, "pids.json")
    script = Path.join(tmp, "progress.py")
    event = Jason.encode!(said("Still working."))

    File.write!(script, """
    import json, os, time
    with open(os.environ["CLAY_TEST_PIDFILE"], "w") as output:
        json.dump({"parent": os.getpid()}, output)
    while True:
        print(#{inspect(event)}, flush=True)
        time.sleep(0.01)
    """)

    fake_claude(
      tmp,
      "CLAY_TEST_PIDFILE='#{pidfile}' exec '#{Clay.ProcessFixture.python()}' '#{script}'",
      []
    )

    pidfile
  end

  def called(tool, input, id \\ "call"),
    do: %{
      "type" => "assistant",
      "message" => %{
        "content" => [
          %{"type" => "tool_use", "name" => "mcp__clay__#{tool}", "input" => input, "id" => id}
        ]
      }
    }

  def fake_codex(tmp, events) do
    fake_claude(tmp, ":", events)
    Application.put_env(:clay, :codex, Application.fetch_env!(:clay, :claude))
  end

  def codex_done(input, output) do
    [
      %{"type" => "thread.started", "thread_id" => "cx-review"},
      %{
        "type" => "turn.completed",
        "usage" => %{"input_tokens" => input, "output_tokens" => output}
      }
    ]
  end

  def stream_start(name),
    do: %{
      "type" => "stream_event",
      "event" => %{
        "type" => "content_block_start",
        "content_block" => %{"type" => "tool_use", "name" => name}
      }
    }

  def stream_input(json),
    do: %{
      "type" => "stream_event",
      "event" => %{
        "type" => "content_block_delta",
        "delta" => %{"type" => "input_json_delta", "partial_json" => json}
      }
    }

  def stream_stop,
    do: %{"type" => "stream_event", "event" => %{"type" => "content_block_stop"}}

  def answered(id, text, error),
    do: %{
      "type" => "user",
      "message" => %{
        "content" => [
          %{"type" => "tool_result", "tool_use_id" => id, "content" => text, "is_error" => error}
        ]
      }
    }

  # Packets name JSONL files. Keep the FIFO open across packets so a late
  # writer close cannot look like the end of the CLI stream.
  def comments_cli(tmp, backend) do
    assert {_, 0} =
             System.cmd("mkfifo", Enum.map(1..4, &Path.join(tmp, "comment_gate_#{&1}")))

    start =
      if backend == "claude",
        do: @start,
        else: %{"type" => "thread.started", "thread_id" => "comments-thread"}

    initial =
      [start | comment_open(backend, "ready", "get_reference", %{"id" => "s3-ready"})]

    File.write!(Path.join(tmp, "comment_start"), comment_json(initial))
    fake = Path.join(tmp, "comments-cli")

    File.write!(fake, """
    #!/bin/sh
    case "$*" in
      *--no-session-persistence*) echo '{"is_error":false,"result":"SKIP"}'; exit 0 ;;
      *--ephemeral*) echo '{"type":"item.completed","item":{"type":"agent_message","text":"SKIP"}}'; exit 0 ;;
    esac
    n=$(( $(cat '#{tmp}/comment_runs' 2>/dev/null || echo 0) + 1 ))
    echo "$n" > '#{tmp}/comment_runs'
    printf '%s\\n' "$@" > '#{tmp}/comment_prompt_'$n
    cat '#{tmp}/comment_start'
    exec 3<> '#{tmp}/comment_gate_'$n
    while IFS= read -r packet <&3; do
      case "$packet" in
        exit:*) cat "${packet#exit:}"; exit 0 ;;
        *) cat "$packet" ;;
      esac
    done
    """)

    File.chmod!(fake, 0o755)
    Application.put_env(:clay, String.to_existing_atom(backend), fake)
  end

  def comment_json(events), do: Enum.map_join(events, "\n", &Jason.encode!/1) <> "\n"

  def comment_open("claude", id, tool, args) do
    [
      stream_start("mcp__clay__#{tool}"),
      stream_input(Jason.encode!(args)),
      stream_stop(),
      called(tool, args, id)
    ]
  end

  def comment_open("codex", id, tool, args) do
    [
      %{
        "type" => "item.started",
        "item" => %{
          "id" => id,
          "type" => "mcp_tool_call",
          "tool" => tool,
          "arguments" => args
        }
      }
    ]
  end

  def comment_result("claude", id, result) do
    content =
      if result.isError and is_list(result.content),
        do: Enum.map_join(result.content, "\n", &(&1[:text] || &1["text"] || "")),
        else: result.content

    answered(id, content, result.isError)
  end

  def comment_result("codex", id, result),
    do: %{
      "type" => "item.completed",
      "item" => %{
        "id" => id,
        "type" => "mcp_tool_call",
        "result" => Map.delete(result, :isError),
        "status" => if(result.isError, do: "failed", else: "completed"),
        "error" => nil
      }
    }

  def comment_packet(tmp, n, events, exit? \\ false) do
    file = Path.join(tmp, "comment_packet_#{System.unique_integer([:positive])}")
    File.write!(file, comment_json(events))

    File.write!(
      Path.join(tmp, "comment_gate_#{n}"),
      if(exit?, do: "exit:", else: "") <> file <> "\n"
    )
  end

  def comment_print(tmp, n, backend, events, pid) do
    marker = "s3-barrier-#{System.unique_integer([:positive])}"

    comment_packet(
      tmp,
      n,
      events ++ comment_open(backend, marker, "get_reference", %{"id" => marker})
    )

    assert_receive {:chat, %{"kind" => "tool", "name" => "get_reference", "summary" => ^marker}},
                   10_000

    # The tool row broadcasts before the frame's remaining actions reach Narrator.
    assert GenServer.call(pid, :status) == :running
  end

  def comment_ready do
    assert_receive {:chat,
                    %{"kind" => "tool", "name" => "get_reference", "summary" => "s3-ready"}},
                   10_000
  end

  def start_comment_turn(project, tmp, backend \\ "claude", text \\ "Make a case") do
    Projects.update(project, agent_backend: backend)
    comments_cli(tmp, backend)
    assert :ok = Agent.send_message(project.id, text)
    comment_ready()
  end

  def comment_end(tmp, n, backend, events \\ nil) do
    events = events || agent_turn(backend, [], "The case holds six vials. It prints flat.")
    comment_packet(tmp, n, events, true)
  end

  def agent_turn("claude", events, reply), do: [@start | events] ++ [said(reply), @done]

  def agent_turn("codex", events, reply) do
    message = %{
      "type" => "item.completed",
      "item" => %{"type" => "agent_message", "text" => reply}
    }

    events ++ [message | codex_done(100, 10)]
  end

  def comment_states(project, id) do
    for %{"kind" => "pad_comment_state", "comment" => ^id, "state" => state} <-
          Chat.pad_comment_history(project),
        do: state
  end
end
