defmodule Clay.ProposalsMetricsTest do
  # shared: application config proposal_copy_check_timeout is global
  use Clay.TestCase, async: false
  @moduletag area: :history
  alias Clay.{Project, Scene}
  alias Clay.Proposals.Metrics
  alias Clay.Workpad.Drafts
  alias Clay.Workpad.Drafts.Copy

  @tag spec: "agents.proposals.metrics"
  test "card outcomes name changed Main objects and uncopied drafts" do
    root =
      Path.join(System.tmp_dir!(), "clay-proposal-metrics-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(root) end)
    project = %Project{slug: "metrics", dir: root, title: "Metrics"}
    :ok = Scene.save(project, %Scene{objects: [part("main")]})
    assert {:ok, baseline} = Copy.project_hashes(project)
    assert %{"changed" => [], "uncopied" => []} = Metrics.changes(project, baseline)
    assert {:ok, draft} = Drafts.open(project, "An alternative")
    :ok = Scene.save(Drafts.project(project, draft), %Scene{objects: [part("waiting")]})

    assert %{"changed" => [], "uncopied" => ["An alternative"]} =
             Metrics.changes(project, baseline)

    :ok = Scene.save(project, %Scene{objects: [part("made")]})

    assert %{"changed" => ["made", "main"], "uncopied" => ["An alternative"]} =
             Metrics.changes(project, baseline)
  end

  @tag spec: "agents.proposals_multicam.metrics"
  test "live measurements retain partial counts and payer/source without invented prices" do
    assert %{"tokens" => nil, "cost_usd" => nil} = Metrics.live_usage(nil)

    assert %{"tokens" => nil, "payer" => "api_key", "pricing_basis" => "source"} =
             Metrics.live_usage(%{
               "ordinary_input" => 2,
               "output" => nil,
               "payer" => "api_key",
               "pricing_basis" => "source"
             })
  end

  # A round summary's line names how many agents it sums, so it counts the
  # agents in its own provider and payer group.
  @tag spec: "agents.proposals.screens.usage"
  test "each usage line counts the agents of its provider and payer" do
    rows = [
      {"claude", %{"payer" => "plan", "tokens" => 100}},
      {"claude", %{"payer" => "plan", "tokens" => 300}},
      {"claude", %{"payer" => "api_key", "tokens" => 50}},
      {"codex", %{"payer" => "plan", "tokens" => 70}}
    ]

    assert [
             %{"backend" => "claude", "payer" => "api_key", "agents" => 1, "tokens" => 50},
             %{"backend" => "claude", "payer" => "plan", "agents" => 2, "tokens" => 400},
             %{"backend" => "codex", "payer" => "plan", "agents" => 1, "tokens" => 70}
           ] = Metrics.usage(rows, :sum)
  end

  @tag spec: ["agents.proposals_multicam.metrics", "agents.proposals_multicam.copy_checks"]
  test "a timed-out copy check remains unknown" do
    old = Application.fetch_env(:clay, :proposal_copy_check_timeout)
    Application.put_env(:clay, :proposal_copy_check_timeout, 1)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:clay, :proposal_copy_check_timeout, value)
        :error -> Application.delete_env(:clay, :proposal_copy_check_timeout)
      end
    end)

    result =
      Metrics.cheap(%Project{slug: "timeout", dir: System.tmp_dir!()}, fn _ ->
        receive do
          :never -> %{"pass" => true}
        end
      end)

    assert result["fit"] == nil
    assert result["mechanics"] == nil
    assert result["warning"] =~ "unknown"
    refute Map.has_key?(result, "pass")
  end

  defp part(id) do
    Clay.Scene.Object.with_defaults(%Clay.Scene.Object{
      id: id,
      name: id,
      role: "part",
      source: %{"type" => "primitive", "shape" => "box", "size" => [12, 10, 10]}
    })
  end
end
