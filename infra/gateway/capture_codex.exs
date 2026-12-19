Application.ensure_all_started(:bandit)

{:ok, server} =
  Bandit.start_link(
    plug: {Clay.Gates.FakeOpenAI, owner: self()},
    ip: {127, 0, 0, 1},
    port: 0,
    startup_log: false
  )

root = Path.join(System.tmp_dir!(), "clay-codex-capture-#{System.unique_integer([:positive])}")
capture_home = Path.join(root, "home")
work = Path.join(root, "work")
File.mkdir_p!(capture_home)
File.mkdir_p!(work)
port = Clay.Gates.FakeOpenAI.port(server)
executable = System.find_executable("codex") || raise "codex must be installed"
{version, 0} = System.cmd(executable, ["--version"])

args = [
  "exec",
  "--ignore-user-config",
  "--ignore-rules",
  "--ephemeral",
  "--skip-git-repo-check",
  "--json",
  "-C",
  work,
  "-m",
  "gpt-6.1-sol",
  "-c",
  "model_provider=\"clay_capture\"",
  "-c",
  "model_providers.clay_capture.name=\"Clay capture\"",
  "-c",
  "model_providers.clay_capture.base_url=\"http://127.0.0.1:#{port}/v1\"",
  "-c",
  "model_providers.clay_capture.env_key=\"CLAY_CAPTURE_KEY\"",
  "-c",
  "model_providers.clay_capture.wire_api=\"responses\"",
  "-c",
  "model_providers.clay_capture.supports_websockets=false",
  "-c",
  "model_providers.clay_capture.request_max_retries=0",
  "-c",
  "model_providers.clay_capture.stream_max_retries=0",
  "-c",
  "features.multi_agent=false",
  "-c",
  "features.multi_agent_v2=false",
  "-c",
  "agents.enabled=false",
  "-c",
  "web_search=\"disabled\"",
  "-c",
  "model_reasoning_effort=\"medium\"",
  "-c",
  "developer_instructions=\"You are Clay's design agent. Use only the registered Clay tools.\"",
  "Reply with OK. Do not call tools."
]

task =
  Task.async(fn ->
    System.cmd(
      "python3",
      [
        "-c",
        "import subprocess,sys; r=subprocess.run(sys.argv[1:], stdin=subprocess.DEVNULL, timeout=45); sys.exit(r.returncode)",
        executable | args
      ],
      env: [{"CODEX_HOME", capture_home}, {"CLAY_CAPTURE_KEY", "fake-local-only"}],
      stderr_to_stdout: true
    )
  end)

try do
  body =
    receive do
      {:openai_request, _, _, "/v1/responses", body, _} -> body
    after
      to_timeout(second: 50) -> raise "Codex sent no request to fake_openai"
    end

  {_, status} = Task.await(task, to_timeout(second: 5))
  path = List.first(System.argv()) || "/tmp/clay-codex-capture.json"

  scrubbed =
    body
    |> Map.delete("client_metadata")
    |> Map.put("prompt_cache_key", "<session-id>")
    |> Map.update!("input", fn items ->
      Enum.map(items, fn item ->
        item = if Map.has_key?(item, "id"), do: Map.put(item, "id", "<item-id>"), else: item

        if Map.has_key?(item, "content") do
          Map.update!(item, "content", fn content ->
            if is_list(content) do
              Enum.map(content, fn part ->
                if is_binary(part["text"]),
                  do:
                    Map.update!(
                      part,
                      "text",
                      &(&1
                        |> String.replace(work, "<capture-workdir>")
                        |> String.replace(capture_home, "<capture-home>"))
                    ),
                  else: part
              end)
            else
              content
            end
          end)
        else
          item
        end
      end)
    end)

  File.write!(
    path,
    Jason.encode!(
      %{
        "codex_version" => String.trim_leading(String.trim(version), "codex-cli "),
        "source" => "Installed CLI, loopback fake_openai, no real model calls",
        "scrubbed_fields" => [
          "client_metadata",
          "prompt_cache_key",
          "input[*].id",
          "capture directories"
        ],
        "pinning" =>
          "Unapproved capture. Check the instruction prefix and top-level tool schemas before image registration.",
        "request" => scrubbed
      },
      pretty: true
    )
  )

  IO.puts("Captured #{String.trim(version)} to #{path}; CLI exit #{status}")

  unless is_binary(body["instructions"]) and is_list(body["tools"]) and body["tools"] != [] do
    IO.puts("Clay.Loop trigger: no pinnable top-level instructions and tools")
  end
after
  Task.shutdown(task, :brutal_kill)
  GenServer.stop(server)
  File.rm_rf!(root)
end
