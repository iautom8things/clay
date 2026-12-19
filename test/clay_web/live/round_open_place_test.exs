defmodule ClayWeb.RoundOpenPlaceTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :tmp_dir
  import Phoenix.LiveViewTest
  alias Clay.{History, Project, Projects, Scene}

  setup :register_and_log_in_local_owner

  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    {:ok, project} = Projects.create("Round place")
    :ok = Scene.save(project, %Scene{})
    # A drawn Main, so the page has no render to start.
    File.mkdir_p!(Project.path(project, "out"))

    File.write!(
      Project.path(project, "out/scene.json"),
      Jason.encode!(%{objects: [], negatives: [], collisions: []})
    )

    %{project: project, round: Clay.ProposalFixtures.round!(project, "A lid")}
  end

  # After a round opened from its Talk row, Talk showed the top of its loaded page
  # (stage/27-b9888939-grid-reasons-1440.png). The round's stage holder and Round
  # details were new elements before the sheet and before the feed. A patch that adds
  # an element moves every later sibling, and a moved feed loses its scroll place.
  @tag spec: ["clay.studio_shell.phone", "agents.proposals_multicam.review"]
  test "opening a round from its Talk row adds nothing before the Talk sheet or the feed",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#comparison-close") |> render_click()
    refute has_element?(view, "#comparison-details")
    closed = frame(view)

    view |> element("#round-open-#{ctx.round.id}") |> render_click()
    assert has_element?(view, "#comparison-details")
    assert has_element?(view, "#multicam-takes")
    assert frame(view) == closed
  end

  # A person couldn't watch a round's agents work: their progress sat in Round
  # details, which stayed closed.
  @tag spec: "agents.proposals_multicam.review"
  test "Round details open while a proposal runs and stay closed once all have ended", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-details:not([open])")

    ctx.round.proposals
    |> hd()
    |> Ecto.Changeset.change(state: :running)
    |> Clay.Repo.update!()

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-details[open]")
  end

  # The page's elements before the Talk sheet, and Talk's before its feed, by id or tag.
  defp frame(view) do
    doc = LazyHTML.from_fragment(render(view))

    {before(doc, "#project > *", "project-sheet"),
     before(doc, ":has(> #chat-panel) > *", "chat-panel")}
  end

  defp before(doc, children, stop) do
    nodes = LazyHTML.query(doc, children)

    nodes
    |> LazyHTML.attributes()
    |> Enum.zip(LazyHTML.tag(nodes))
    |> Enum.map(fn {attributes, tag} ->
      List.keyfind(attributes, "id", 0, {"id", tag}) |> elem(1)
    end)
    |> Enum.take_while(&(&1 != stop))
  end
end
