defmodule Clay.ProposalCLI do
  @moduledoc false

  def install(root) do
    file = Path.join(root, "proposal-cli.py")

    File.write!(file, """
    #!/usr/bin/env python3
    import json, os, sys
    if sys.argv[1:3] == ['auth', 'status']:
        print(json.dumps({'loggedIn':True}))
        sys.exit(0)
    if sys.argv[1:3] == ['login', 'status']:
        print('Logged in using ChatGPT')
        sys.exit(0)
    claude = '--output-format' in sys.argv
    os.makedirs('.clay', exist_ok=True)
    with open('.clay/test-args.json', 'w') as arguments:
        json.dump(sys.argv[1:], arguments)
    gate = '.clay/test-gate'
    os.mkfifo(gate)
    fd = os.open(gate, os.O_RDWR)
    if claude:
        frames = [
          {'type':'system','subtype':'init','session_id':'proposal-test'},
          {'type':'assistant','message':{'content':[{'type':'tool_use','name':'mcp__clay__get_reference','input':{},'id':'ready'}]}}
        ]
    else:
        frames = [
          {'type':'thread.started','thread_id':'proposal-test'},
          {'type':'item.started','item':{'type':'mcp_tool_call','id':'ready','server':'clay','tool':'get_reference','arguments':{}}}
        ]
    for frame in frames:
        print(json.dumps(frame), flush=True)
    with os.fdopen(fd) as channel:
        channel.readline()
    with open('.clay/test-output.jsonl') as output:
        print(output.read(), end='', flush=True)
    os.unlink(gate)
    """)

    File.chmod!(file, 0o755)
    for backend <- [:claude, :codex], do: Application.put_env(:clay, backend, file)
  end

  def finish(project, backend, text \\ "A complete cube.", failure \\ nil) do
    frames =
      case backend do
        "claude" ->
          [
            Clay.FakeAgentCLI.said(text),
            %{
              "type" => "result",
              "is_error" => not is_nil(failure),
              "result" => failure || text,
              "usage" => %{"input_tokens" => 100, "output_tokens" => 20}
            }
          ]

        "codex" ->
          [
            %{"type" => "item.completed", "item" => %{"type" => "agent_message", "text" => text}},
            if(failure,
              do: %{"type" => "turn.failed", "error" => %{"message" => failure}},
              else: %{
                "type" => "turn.completed",
                "usage" => %{"input_tokens" => 100, "output_tokens" => 20}
              }
            )
          ]
      end

    File.write!(
      Clay.Project.path(project, "test-output.jsonl"),
      Enum.map_join(frames, "\n", &Jason.encode!/1) <> "\n"
    )

    File.write!(Clay.Project.path(project, "test-gate"), "finish\n")
  end
end
