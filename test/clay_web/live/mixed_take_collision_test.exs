defmodule ClayWeb.MixedTakeCollisionTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :tmp_dir
  import Phoenix.LiveViewTest
  alias Clay.{History, Project, Projects, Repo, Scene}
  alias Clay.Scene.Object
  alias ClayWeb.Project.Compare

  setup :register_and_log_in_local_owner

  # Main edits base after the round starts. Both contenders changed base too,
  # so base collides with Main in each of them. Latch does not. Each part has a
  # name that differs from its id, as real scenes do, and every message uses it.
  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    {:ok, main} = Projects.create("Collision choices")
    File.rm!(Path.join(main.dir, main.main))
    save(main, 10, 10)
    drawn(main)
    {:ok, _} = History.checkpoint(main, "Start", "user")
    round = Clay.ProposalFixtures.round!(main, "A base and latch")
    a = fork(round, 0, 20, 21)
    b = fork(round, 1, 30, 31)
    File.write!(Path.join(main.dir, "base.scad"), "cube(99);")
    %{main: main, round: round, a: a, b: b}
  end

  @tag spec: [
         "agents.proposals_mixed_pick.replace_main",
         "agents.proposals_mixed_pick.selection",
         "agents.proposals.screens.pick"
       ]
  test "per-part Take shows a part Main also changed with its reason and offers no choice of it",
       c do
    {:ok, view, _} = live(c.conn, ~p"/p/#{c.main.id}?round=#{c.round.id}")

    assert has_element?(
             view,
             "#proposal-outcome-#{c.a.id}",
             "Main changed Base plate since this comparison started. " <>
               "Choose sources by part to replace Main's version"
           )

    open_sources(view)

    for p <- [c.a, c.b] do
      assert has_element?(
               view,
               "#mixed-source-base option[value='#{p.id}'][disabled]",
               "Collides with Main"
             )

      assert has_element?(view, "#mixed-source-latch option[value='#{p.id}']:not([disabled])")
    end

    assert has_element?(
             view,
             "#mixed-collision-base",
             "Main changed Base plate since this comparison started"
           )

    refute has_element?(view, "#mixed-collision-latch")
    assert has_element?(view, "#mixed-replace", "Replace Main's version")

    # Main moves under the open tray: latch closes there too.
    File.write!(Path.join(c.main.dir, "latch.scad"), "cube(98);")
    send(view.pid, {:project, :changed})
    assert has_element?(view, "#mixed-source-latch option[value='#{c.a.id}'][disabled]")
    assert has_element?(view, "#mixed-collision-latch", "Main changed Latch clip since")
  end

  @tag spec: ["agents.proposals_mixed_pick.replace_main", "agents.proposals.screens.pick"]
  test "the tray names a part a contender renamed by its name in Main, as the card does", c do
    # A's agent renamed base. Main still calls it Base plate.
    :ok =
      Scene.save(c.a.project, %Scene{
        objects: [%{part("base") | name: "Base plate v2"}, part("latch")]
      })

    {:ok, view, _} = live(c.conn, ~p"/p/#{c.main.id}?round=#{c.round.id}")
    assert has_element?(view, "#proposal-outcome-#{c.a.id}", "Main changed Base plate since")
    open_sources(view)
    assert has_element?(view, "label[for=mixed-source-base]", "Base plate")
    assert has_element?(view, "#mixed-collision-base", "Main changed Base plate since")
    assert has_element?(view, "#mixed-replace-sheet", "Replace Main's version of Base plate?")
    choose(view, %{"base" => c.a.id})
    assert has_element?(view, "#mixed-take-error", "Main changed Base plate since")

    for selector <- ~w(#mixed-take-tray #mixed-replace-sheet),
        do: refute(has_element?(view, selector, "Base plate v2"))
  end

  @tag spec: ["agents.proposals_mixed_pick.replace_main", "agents.proposals.screens.pick"]
  test "Replace Main's version names the parts, says Undo brings them back and opens them", c do
    {:ok, view, _} = live(c.conn, ~p"/p/#{c.main.id}?round=#{c.round.id}")
    open_sources(view)
    assert has_element?(view, "#mixed-replace-sheet", "Replace Main's version of Base plate?")
    assert has_element?(view, "#mixed-replace-sheet", "Main changed Base plate since")
    assert has_element?(view, "#mixed-replace-sheet", "Undo brings it back")
    assert has_element?(view, "#mixed-replace-sheet-confirm", "Replace Main's version")
    element(view, "#mixed-replace-sheet-confirm") |> render_click()

    assert has_element?(
             view,
             "#mixed-source-base option[value='#{c.a.id}']:not([disabled])",
             "Replaces Main's version"
           )

    assert has_element?(view, "#mixed-collision-base", "Undo brings it back")
    refute has_element?(view, "#mixed-replace")
    choose(view, %{"base" => c.a.id})
    assert has_element?(view, "#mixed-source-base option[value='#{c.a.id}'][selected]")
    refute has_element?(view, "#mixed-take-error")
    assert has_element?(view, "#mixed-preview:not([disabled])")
    assert File.read!(Path.join(c.main.dir, "base.scad")) == "cube(99);"
  end

  @tag spec: ["agents.proposals_mixed_pick.replace_main", "agents.proposals_mixed_pick.conflicts"]
  test "a colliding part is refused until Main's version is replaced, also at preview", c do
    {:ok, view, _} = live(c.conn, ~p"/p/#{c.main.id}?round=#{c.round.id}")
    open_sources(view)
    # A page drawn before Main moved can still send a part that now collides.
    choose(view, %{"base" => c.a.id})
    assert has_element?(view, "#mixed-take-error", "Main changed Base plate since")
    refute has_element?(view, "#mixed-source-base option[value='#{c.a.id}'][selected]")
    assert has_element?(view, "#mixed-preview[disabled]")

    # Main moves after the choice and before the preview.
    choose(view, %{"latch" => c.b.id})
    assert has_element?(view, "#mixed-source-latch option[value='#{c.b.id}'][selected]")
    File.write!(Path.join(c.main.dir, "latch.scad"), "cube(98);")
    element(view, "#mixed-sources-form") |> render_submit()
    assert has_element?(view, "#mixed-take-error", "Main changed Latch clip since")

    assert has_element?(
             view,
             "#mixed-take-error",
             "Your choice for Latch clip went back to Keep Main"
           )

    refute has_element?(view, "#mixed-ready")
    # The refusal closes latch at once, its choice goes back to Keep Main, and
    # the sheet names it beside base.
    assert has_element?(view, "#mixed-source-latch option[value='#{c.b.id}'][disabled]")
    refute has_element?(view, "#mixed-source-latch option[value='#{c.b.id}'][selected]")
    assert has_element?(view, "#mixed-replace-sheet", "Replace Main's version of 2 parts?")

    # A sheet drawn before the refusal named only base, so its confirmation
    # leaves latch closed until a sheet names it too.
    render_click(view, "compare_replace", %{"parts" => ["base"]})
    assert has_element?(view, "#mixed-source-base option[value='#{c.a.id}']:not([disabled])")
    assert has_element?(view, "#mixed-source-latch option[value='#{c.b.id}'][disabled]")
    assert has_element?(view, "#mixed-replace-sheet", "Replace Main's version of Latch clip?")
    assert File.read!(Path.join(c.main.dir, "base.scad")) == "cube(99);"
    assert File.read!(Path.join(c.main.dir, "latch.scad")) == "cube(98);"
  end

  @tag spec: ["agents.proposals_mixed_pick.replace_main", "agents.proposals.screens.pick"]
  test "a chosen source Main then changes goes back to Keep Main and says so", c do
    {:ok, view, _} = live(c.conn, ~p"/p/#{c.main.id}?round=#{c.round.id}")
    open_sources(view)
    choose(view, %{"latch" => c.b.id})
    assert has_element?(view, "#mixed-source-latch option[value='#{c.b.id}'][selected]")

    # Main changes latch under the open tray. The tray can only draw that
    # choice disabled, and a browser leaves a disabled option out of the next
    # change, so it must not stay selected there.
    File.write!(Path.join(c.main.dir, "latch.scad"), "cube(98);")
    send(view.pid, {:project, :changed})
    assert has_element?(view, "#mixed-source-latch option[value='#{c.b.id}'][disabled]")
    refute has_element?(view, "#mixed-source-latch option[value='#{c.b.id}'][selected]")

    assert has_element?(
             view,
             "#mixed-take-error",
             "Main changed Latch clip since this comparison started, so your choice went back to Keep Main"
           )

    assert has_element?(view, "#mixed-preview[disabled]")

    # The next change from the browser sends Keep Main for latch, as the page shows.
    choose(view, %{"base" => "", "latch" => ""})
    refute has_element?(view, "#mixed-source-latch option[value='#{c.b.id}'][selected]")
    refute has_element?(view, "#mixed-take-error")
  end

  # The tray's sources read as the stage and the cards name contenders. A letter
  # tells apart only two contenders with the same label.
  @tag spec: "agents.proposals_mixed_pick.selection"
  test "a tray source goes by its contender's label alone", c do
    {:ok, view, _} = live(c.conn, ~p"/p/#{c.main.id}?round=#{c.round.id}")
    open_sources(view)

    options =
      view
      |> element("#mixed-source-latch")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("option")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))

    assert options == ["Keep Main", Compare.label(c.a), Compare.label(c.b)]

    twins = %{
      proposals:
        for(id <- ~w(x y z), do: %{id: id, backend: "claude", model: nil, effort: nil}) ++
          [%{id: "w", backend: "codex", model: nil, effort: nil}]
    }

    claude = Compare.label(hd(twins.proposals))
    assert Compare.source_label(twins, "y") == "B · " <> claude
    assert Compare.source_label(twins, "w") == Compare.label(List.last(twins.proposals))
    assert Compare.source_label(twins, "main") == "Main"
  end

  # Any Preview refusal can come first, with or without its own period, such as
  # "A pick is in progress", which has none.
  @tag spec: "agents.proposals_mixed_pick.replace_main"
  test "the choices that went back follow the refusal as their own sentence" do
    assert Compare.reverted(["Base plate", "Latch clip"], "Keep Main", "A pick is in progress") ==
             "A pick is in progress. Your choices for Base plate and Latch clip went back to Keep Main."

    assert Compare.reverted(["Latch clip"], "Keep Main", "Main changed Latch clip.") ==
             "Main changed Latch clip. Your choice for Latch clip went back to Keep Main."
  end

  @tag spec: ["agents.proposals_mixed_pick.replace_main", "agents.proposals_mixed_pick.conflicts"]
  test "a part a choice brings in that Main also changed gets its own Replace after Preview", c do
    {:ok, main} = Projects.create("Screw collision")
    File.rm!(Path.join(main.dir, main.main))
    save(main, 10, 10, 12)
    drawn(main)
    {:ok, _} = History.checkpoint(main, "Start", "user")
    round = Clay.ProposalFixtures.round!(main, "A longer base")
    # A changes only base. The screw on base comes along at its old length.
    a = fork(round, 0, 20, 10, 12, ["base"])
    save(main, 10, 10, 16)

    {:ok, view, _} = live(c.conn, ~p"/p/#{main.id}?round=#{round.id}")
    open_sources(view)
    refute has_element?(view, "#mixed-replace")
    # Before any refusal names the screw, a forged Replace does not open it.
    render_click(view, "compare_replace", %{"parts" => ["screw"]})
    choose(view, %{"base" => a.id})
    element(view, "#mixed-sources-form") |> render_submit()

    assert has_element?(
             view,
             "#mixed-take-error",
             "Main changed M3 screw since this comparison started"
           )

    assert has_element?(view, "#mixed-take-error", "the parts you chose need")
    refute has_element?(view, "#mixed-ready")
    assert has_element?(view, "#mixed-replace", "Replace Main's version")
    assert has_element?(view, "#mixed-replace-sheet", "Replace Main's version of M3 screw?")
    assert has_element?(view, "#mixed-replace-sheet", "Undo brings it back")

    # Main puts the old screw back, so nothing collides and Replace leaves.
    save(main, 10, 10, 12)
    send(view.pid, {:project, :changed})
    refute has_element?(view, "#mixed-replace")

    # Main changes it again. Preview names it again, and the sheet opens it.
    save(main, 10, 10, 16)
    element(view, "#mixed-sources-form") |> render_submit()
    assert has_element?(view, "#mixed-replace-sheet", "Replace Main's version of M3 screw?")
    element(view, "#mixed-replace-sheet-confirm") |> render_click()

    refute has_element?(view, "#mixed-replace")
    refute has_element?(view, "#mixed-take-error")
    assert has_element?(view, "#mixed-source-base option[value='#{a.id}'][selected]")
    assert has_element?(view, "#mixed-preview:not([disabled])")

    assert [%{source: %{"length" => 16}}] =
             Enum.filter(Scene.load(main).objects, &(&1.id == "screw"))
  end

  defp open_sources(view), do: element(view, "#comparison-parts") |> render_click()

  defp choose(view, sources),
    do: element(view, "#mixed-sources-form") |> render_change(%{"sources" => sources})

  defp fork(round, index, base, latch, screw \\ nil, changed \\ ["base", "latch"]) do
    proposal = Enum.at(round.proposals, index)
    save(proposal.project, base, latch, screw)

    proposal
    |> Ecto.Changeset.change(
      state: :done,
      metrics: Map.merge(proposal.metrics, %{"parts" => 2, "changed" => changed})
    )
    |> Repo.update!()
  end

  # A drawn Main, so the page has no render to start.
  defp drawn(main) do
    File.mkdir_p!(Project.path(main, "out"))

    File.write!(
      Project.path(main, "out/scene.json"),
      Jason.encode!(%{objects: [], negatives: [], collisions: []})
    )
  end

  # With a screw length, a screw hangs on base.
  defp save(project, base, latch, screw \\ nil) do
    File.write!(Path.join(project.dir, "base.scad"), "cube(#{base});")
    File.write!(Path.join(project.dir, "latch.scad"), "cube(#{latch});")
    objects = Enum.map(~w(base latch), &part/1) ++ if(screw, do: [screw(screw)], else: [])
    :ok = Scene.save(project, %Scene{objects: objects})
  end

  defp screw(length),
    do:
      Object.with_defaults(%Object{
        id: "screw",
        name: "M3 screw",
        role: "hardware",
        parent: "base",
        anchor: "center",
        source: %{"type" => "hardware", "item" => "m3_shcs", "length" => length}
      })

  defp part(id),
    do:
      Object.with_defaults(%Object{
        id: id,
        name: %{"base" => "Base plate", "latch" => "Latch clip"}[id],
        role: "part",
        source: %{"type" => "scad", "file" => id <> ".scad"}
      })
end
