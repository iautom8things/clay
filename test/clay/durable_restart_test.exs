defmodule Clay.DurableRestartTest do
  # shared: the restart fixture and its application supervisors
  use Clay.TestCase, async: false
  @moduletag area: :history
  @moduletag :integration

  @moduletag :tmp_dir
  @moduletag timeout: to_timeout(minute: 5)

  @tag spec: "clay.studio_feedback.draft_persistence"
  test "SIGKILL mid-export and mid-turn preserves acknowledged chat and recoverable progress", %{
    tmp_dir: workspace
  } do
    for name <- ~w(render-wait agent-wait) do
      assert {_, 0} = System.cmd("mkfifo", [Path.join(workspace, name)])
    end

    File.write!(Path.join(workspace, "fake-openscad"), """
    #!/bin/sh
    read token < '#{workspace}/render-wait'
    """)

    File.write!(Path.join(workspace, "fake-agent"), """
    #!/bin/sh
    echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Partial answer before crash"}}}'
    read token < '#{workspace}/agent-wait'
    """)

    File.chmod!(Path.join(workspace, "fake-openscad"), 0o755)
    File.chmod!(Path.join(workspace, "fake-agent"), 0o755)

    uri = URI.parse(Application.fetch_env!(:clay, Clay.Repo)[:url])
    url = URI.to_string(%{uri | path: uri.path <> "_restart"})

    env = [
      {"MIX_ENV", "test"},
      {"TEST_DATABASE_URL", url},
      {"CLAY_WORKSPACE", workspace},
      {"CLAY_DURABLE_MODE", "seed"},
      {"CLAY_HOSTED", "false"},
      {"CLAY_ROLE", "control"}
    ]

    node = start_supervised!({Clay.DurableNode, owner: self(), env: env}, restart: :temporary)

    assert_receive {:durable_node, ^node,
                    %{"pid" => os_pid, "project_id" => project_id, "job_id" => job_id}},
                   to_timeout(minute: 2)

    assert {_, 0} = System.cmd("/bin/kill", ["-KILL", os_pid])
    assert_receive {:durable_exit, ^node, status}, to_timeout(second: 10)
    assert status != 0

    env =
      Enum.into(env, %{})
      |> Map.merge(%{
        "CLAY_DURABLE_MODE" => "recover",
        "CLAY_DURABLE_PROJECT" => project_id,
        "CLAY_DURABLE_JOB" => job_id
      })

    recovered =
      start_supervised!(
        Supervisor.child_spec({Clay.DurableNode, owner: self(), env: env},
          id: :recovered,
          restart: :temporary
        )
      )

    assert_receive {:durable_node, ^recovered, result}, to_timeout(minute: 2)

    assert [
             %{
               "id" => ^job_id,
               "status" => "error",
               "stage" => "interrupted",
               "fraction" => fraction,
               "message" => message
             }
           ] = result["jobs"]

    assert fraction == 0.0
    assert message =~ "Start the action again"

    assert [
             %{
               "id" => request_id,
               "kind" => "user",
               "text" => "Acknowledged request before crash"
             },
             %{"kind" => "turn_start", "requests" => requests},
             %{
               "kind" => "assistant",
               "text" => "Partial answer before crash",
               "interrupted" => true
             },
             %{"kind" => "status", "level" => "error"}
           ] = result["chat"]

    assert requests == [request_id]

    assert result["status"] == "idle"
    assert result["draft"] == ""
    assert_receive {:durable_exit, ^recovered, 0}, to_timeout(second: 10)
  end
end
