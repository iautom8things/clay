defmodule ClayWeb.TileLiveTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag spec: "agents.proposals_multicam.tile_live"
  @moduletag :tmp_dir
  import Phoenix.LiveViewTest
  alias Clay.{History, Project, Projects, Repo, Scene}

  setup :register_and_log_in_local_owner

  @started "2026-12-18T19:32:45Z"

  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    {:ok, project} = Projects.create("Live tiles")
    :ok = Scene.save(project, %Scene{})
    File.mkdir_p!(Project.path(project, "out"))

    File.write!(
      Project.path(project, "out/scene.json"),
      Jason.encode!(%{objects: [], negatives: [], collisions: []})
    )

    [first | _] = Clay.ProposalFixtures.round!(project, "A lid").proposals

    running =
      first
      |> Ecto.Changeset.change(
        state: :running,
        metrics: Map.put(first.metrics, "started_at", @started)
      )
      |> Repo.update!()

    %{project: project, running: running}
  end

  test "a running contender's step, note, usage, and end reach its tile without rebuilding data-round",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert %{"line" => "Starting the agent", "since" => @started} = tile_live(view, ctx.running)
    assert has_element?(view, "#comparison-live-card")
    assert has_element?(view, "#comparison-live-row-#{ctx.running.id}")
    payload = attribute(view, "data-round")

    at = DateTime.to_iso8601(DateTime.utc_now())
    progress = &send(view.pid, {:round, {:progress, ctx.running.project_id, :chat, &1}})
    progress.(%{"kind" => "turn_start", "id" => "turn-1", "at" => at})
    progress.(%{"kind" => "tool", "id" => "t1", "name" => "check_fit", "at" => at})

    progress.(%{
      "kind" => "pad_item",
      "id" => "n1",
      "note" => "decision",
      "text" => "Latch at 3 mm",
      "at" => at
    })

    send(
      view.pid,
      {:round,
       {:progress, ctx.running.project_id, :usage, %{"cost_usd" => 0.42, "tokens" => 5000}}}
    )

    assert %{
             "line" => "Checking how the parts fit",
             "note" => "Latch at 3 mm",
             "ended" => nil,
             "stats" => %{"cost_usd" => 0.42}
           } = tile_live(view, ctx.running)

    assert render(element(view, "#comparison-live-row-#{ctx.running.id}")) =~ "$0.42"
    assert attribute(view, "data-round") == payload

    progress.(%{
      "kind" => "status",
      "level" => "error",
      "text" => "Clay refused a tool.",
      "at" => at
    })

    progress.(%{"kind" => "turn_end", "turn_id" => "turn-1", "at" => at})

    assert %{
             "label" => "Could not finish",
             "reason" => "Clay refused a tool.",
             "tone" => "fail"
           } = tile_live(view, ctx.running)["ended"]
  end

  defp attribute(view, name) do
    view
    |> element("#multicam-state")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute(name)
    |> hd()
  end

  defp tile_live(view, proposal),
    do: view |> attribute("data-live") |> Jason.decode!() |> Map.fetch!(proposal.id)
end
