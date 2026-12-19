defmodule Clay.MCP.WorkerToolsTest do
  # Clay's tools as the hosted worker's Codex calls them: through the
  # loopback, in the worker role, on a restored project with no Postgres.
  # shared: the hosted worker role config set by WorkerTools
  use Clay.TestCase, async: false
  @moduletag area: :mcp

  alias Clay.MCP.Loopback
  alias Clay.{Project, Scene, Settings}
  alias Clay.Test.WorkerTools

  @moduletag :openscad
  @moduletag :tmp_dir
  @moduletag timeout: to_timeout(minute: 10)

  @capability "worker-tools-capability"

  setup_all do
    WorkerTools.bake_python!()
  end

  setup %{tmp_dir: tmp} do
    WorkerTools.worker_env!(Path.join(tmp, "settings.json"))
    WorkerTools.runner_client!()
    on_exit(fn -> Clay.History.settle() end)

    # The driver's restore at the worker's fixed path, in this test's folder.
    dir = Path.join(tmp, "work/project")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "main.scad"), "cube(10);\n")
    project = %Project{slug: "box", dir: dir, main: "main.scad"}
    key = Project.key(project)

    loopback =
      start_supervised!({Loopback, key: key, capability: @capability, name: nil})

    :ok = Loopback.open(loopback, project)

    id = "worker-tools-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(id, [:clay, :repo, :query], &__MODULE__.repo_query/4, {self(), loopback})

    on_exit(fn -> :telemetry.detach(id) end)
    %{project: project, key: key, port: Loopback.port(loopback)}
  end

  @doc false
  def repo_query(_event, _measurements, metadata, {test, loopback}) do
    callers = [self() | Process.get(:"$callers", [])]

    if test in callers or loopback in callers,
      do: send(test, {:repo_query, metadata[:source]})
  end

  defp tool(ctx, name, args \\ %{}) do
    %{status: 200, body: %{"result" => result}} =
      Req.post!("http://127.0.0.1:#{ctx.port}/mcp/#{ctx.key}",
        json: %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => name, "arguments" => args}
        },
        headers: [{"authorization", "Bearer " <> @capability}],
        retry: false,
        receive_timeout: to_timeout(minute: 5)
      )

    result
  end

  defp ok!(result) do
    refute result["isError"], text(result)
    result
  end

  defp text(%{"content" => content}),
    do: Enum.map_join(for(%{"type" => "text", "text" => t} <- content, do: t), "\n", & &1)

  defp image?(%{"content" => content}), do: Enum.any?(content, &(&1["type"] == "image"))

  test "the design tools run on the worker's project, none of them through Postgres", ctx do
    %{project: project} = ctx

    ok!(tool(ctx, "new_part", %{"id" => "hook", "template" => "hook", "render" => false}))
    assert File.regular?(Path.join(project.dir, "hook.scad"))

    assert image?(ok!(tool(ctx, "render")))
    assert File.regular?(Project.path(project, "out/scene.json"))
    assert image?(ok!(tool(ctx, "look", %{"views" => ["iso"]})))

    ok!(tool(ctx, "set_params", %{"object" => "hook", "values" => %{"reach" => 50}}))
    assert File.read!(Path.join(project.dir, "hook.scad")) =~ "reach = 50;"
    ok!(tool(ctx, "check_assembly"))

    assert text(ok!(tool(ctx, "history", %{"save" => "Before the mirror"}))) =~ "Saved as #"

    mirrored =
      ok!(tool(ctx, "plugin_run", %{"plugin" => "mirror", "inputs" => %{"object" => "hook"}}))

    assert image?(mirrored)
    assert %{"type" => "mesh", "file" => ".clay/plugins/runs/" <> _} = source(project, "hook")

    [%{"n" => before} | _] =
      Clay.History.list(project) |> Enum.filter(&(&1["label"] == "Before the mirror"))

    ok!(tool(ctx, "restore", %{"n" => before}))
    assert %{"type" => "scad", "file" => "hook.scad"} = source(project, "hook")

    status = text(ok!(tool(ctx, "project_status")))
    assert status =~ "hook: part"
    refute status =~ "Jobs:"

    refute_received {:repo_query, _}
  end

  test "tolerance's fit isn't saved on the worker: the session keeps the tenant's, and the result names the Printer fit page",
       ctx do
    tenant =
      ~s({"printer":"a1mini","fits":{"a1mini/pla":{"slip":0.3,"measured_at":"2026-10-09T12:00:00Z"}}})

    File.write!(Settings.file(), tenant)

    recorded =
      ok!(
        tool(ctx, "plugin_run", %{
          "plugin" => "tolerance",
          "params" => %{"mode" => "record", "slip" => 0.2, "press" => 0.1}
        })
      )

    assert text(recorded) =~
             "The fit wasn't saved: Fits are saved on the Printer fit page in the app, and design sessions started after that use them"

    assert File.read!(Settings.file()) == tenant
    assert %{"source" => "measured", "slip" => 0.3} = Settings.fit(ctx.project, nil, nil)
    refute_received {:repo_query, _}
  end

  test "ask_user goes to control's chat as text, its options numbered, without NUL", ctx do
    result =
      ok!(
        tool(ctx, "ask_user", %{
          "question" => "Which hook?\u0000",
          "options" => ["Short", %{"label" => "Long", "detail" => "50 mm"}]
        })
      )

    assert text(result) =~ "which the chat shows"
    assert text(result) =~ "next message"
    assert_receive {:event, _seq, "chat", %{"text" => "Which hook?\n\n1. Short\n2. Long"}}
    refute_received {:event, _, _, _}
    refute_received {:repo_query, _}
  end

  defp source(project, id), do: Scene.get(Scene.load(project), id).source
end
