defmodule ClayWeb.MixedPickLiveTest do
  # shared: application config eval_scenarios_dir, proposal_check_timeout, proposal_score_fun, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration
  import Phoenix.LiveViewTest
  alias Clay.{Chat, History, Projects, Proposals, Repo, Scene}
  alias Clay.Workpad.Drafts.Copy
  alias Clay.Scene.Object

  @moduletag timeout: 180_000, ownership_timeout: 240_000
  setup :register_and_log_in_local_owner

  setup do
    tasks = Clay.TestTasks.snapshot()
    score = Application.fetch_env(:clay, :proposal_score_fun)

    Application.put_env(:clay, :proposal_score_fun, fn _, _ ->
      Clay.Proposals.Metrics.unknown("Checks are not the subject of this pick lifecycle test")
    end)

    on_exit(fn ->
      case score do
        {:ok, previous} -> Application.put_env(:clay, :proposal_score_fun, previous)
        :error -> Application.delete_env(:clay, :proposal_score_fun)
      end
    end)

    root = Path.join(System.tmp_dir!(), "mixed-live-" <> Ecto.UUID.generate())

    old =
      Map.new(
        [:workspace, :proposal_check_timeout, :eval_scenarios_dir],
        &{&1, Application.fetch_env(:clay, &1)}
      )

    Application.put_env(:clay, :workspace, root)
    Application.put_env(:clay, :proposal_check_timeout, 100)
    Application.put_env(:clay, :eval_scenarios_dir, Path.join(root, "evals"))

    on_exit(fn ->
      Clay.TestTasks.cleanup(tasks)
      History.settle()
      Clay.FakeAgentCLI.restore_env(old)
      File.rm_rf!(root)
    end)

    {:ok, main} = Projects.create("Mixed source choices")
    File.rm!(Path.join(main.dir, main.main))
    save(main, 10, 10)
    {:ok, _before} = History.checkpoint(main, "Start", "user")
    round = Clay.ProposalFixtures.round!(main, "A base and latch")

    a = fork(main, round, "a", 20, 21)
    b = fork(main, round, "b", 30, 31)
    Chat.subscribe(main.id)
    %{main: main, round: round, a: a, b: b, root: root}
  end

  @tag spec: [
         "agents.proposals_mixed_pick.selection",
         "agents.eval_lineup.save_ui",
         "clay.studio_composition.event_contract",
         "agents.proposals_mixed_pick.verdict",
         "agents.proposals_mixed_pick.undo_repick",
         "agents.proposals.screens.pick"
       ]
  test "routed mixed Take previews exact hashes, saves provenance, reloads, undoes and repicks",
       c do
    {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    element(view, "#tab-objects") |> render_click()
    assert has_element?(view, "#parts-compare-sources")
    element(view, "#parts-compare-sources") |> render_click()
    choose(view, %{"base" => c.a.id, "latch" => c.b.id})
    preview(view)
    assert has_element?(view, "#mixed-part-base", "Claude")
    assert has_element?(view, "#mixed-part-latch", "Codex")
    assert has_element?(view, "#mixed-inputs", "base.scad")
    assert has_element?(view, "#mixed-inputs", "latch.scad")
    assert has_element?(view, "#mixed-advice", "advise")
    refute has_element?(view, "#comparison-switch-agent")
    assert sources(c.main) == {"cube(10);", "cube(10);"}
    {:ok, payload} = preview_payload(view)

    assert Enum.all?(
             payload.manifest["objects"],
             &String.starts_with?(&1["url"], "/files/#{c.main.id}/.clay/out/mixed-")
           )

    preview_hashes = preview_hashes(c.main, payload.manifest)
    element(view, "#mixed-confirm-form") |> render_submit()
    await_result(c.main, c.round.id)
    picked = Proposals.round(c.main, c.round.id)
    assert picked.pick_state == "picked"
    assert picked.picked_proposal_id == nil
    assert picked.pick_data["kind"] == "mixed"
    assert picked.pick_data["after_objects"] == preview_hashes
    assert sources(c.main) == {"cube(20);", "cube(31);"}
    assert has_element?(view, "#round-verdict-#{c.round.id}", "no winner")
    assert has_element?(view, "#round-undo-#{c.round.id}")
    {:ok, reloaded, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    assert has_element?(reloaded, "#comparison-read-only", "agent unchanged")
    assert has_element?(reloaded, "#comparison-provenance", "base")
    refute has_element?(reloaded, "#comparison-parts")
    element(reloaded, "#comparison-save-eval") |> render_click()

    element(reloaded, "#comparison-eval-form")
    |> render_submit(%{"eval" => %{"name" => "mixed_live"}})

    assert has_element?(reloaded, "#comparison-eval-saved", "mixed_live")
    saved = Path.join(c.root, "evals/mixed_live.json")
    assert File.read!(saved) =~ c.a.id
    element(reloaded, "#comparison-undo") |> render_click()
    render_async(reloaded, 150_000)
    assert sources(c.main) == {"cube(10);", "cube(10);"}
    assert has_element?(reloaded, "#comparison-read-only", "undone")
  end

  @tag spec: ["agents.proposals_mixed_pick.selection", "agents.proposals_mixed_pick.conflicts"]
  test "shared source conflicts remain editable and never write Main", c do
    shared(c.a.project, 20)
    shared(c.b.project, 30)
    fingerprint = History.fingerprint(c.main)
    {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    open_sources(view)
    choose(view, %{"base" => c.a.id, "latch" => c.b.id})
    element(view, "#mixed-sources-form") |> render_submit()
    assert has_element?(view, "#mixed-take-error", "Rename")
    assert has_element?(view, "#mixed-source-base option[value='#{c.a.id}'][selected]")
    assert History.fingerprint(c.main) == fingerprint
    refute has_element?(view, "#mixed-confirm")
    choose(view, %{"base" => c.a.id, "latch" => c.a.id})
    preview(view)
    assert has_element?(view, "#mixed-confirm:not([disabled])")
    assert History.fingerprint(c.main) == fingerprint
  end

  @tag spec: [
         "agents.proposals_mixed_pick.replace_main",
         "agents.proposals_mixed_pick.undo_repick"
       ]
  test "replacing Main's version lands the contender's part and Undo brings the edit back", c do
    File.write!(Path.join(c.main.dir, "base.scad"), "cube(99);")
    {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    open_sources(view)
    assert has_element?(view, "#mixed-source-base option[value='#{c.a.id}'][disabled]")
    element(view, "#mixed-replace-sheet-confirm") |> render_click()
    choose(view, %{"base" => c.a.id})
    preview(view)
    assert has_element?(view, "#mixed-part-base", "Replaces Main's version")
    assert sources(c.main) == {"cube(99);", "cube(10);"}
    element(view, "#mixed-confirm-form") |> render_submit()
    picked = await_result(c.main, c.round.id)
    assert picked.pick_state == "picked"
    assert picked.pick_data["replaced"] == ["base"]
    assert sources(c.main) == {"cube(20);", "cube(10);"}
    {:ok, saved, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    assert has_element?(saved, "#comparison-provenance", "Replaced Main's version")
    element(saved, "#comparison-undo") |> render_click()
    render_async(saved, 150_000)
    assert sources(c.main) == {"cube(99);", "cube(10);"}
  end

  @tag spec: [
         "agents.proposals_mixed_pick.replace_main",
         "agents.proposals_mixed_pick.conflicts",
         "agents.proposals.screens.review"
       ]
  test "a round ended from the board still takes parts by source after it reopens", c do
    File.write!(Path.join(c.main.dir, "base.scad"), "cube(99);")
    {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    # Both proposals collide with Main on base, so whole Take is closed on each
    # and End comparison ends the round at once.
    element(view, "#comparison-end", "End comparison") |> render_click()
    assert Repo.reload!(c.round).cancelled_at
    element(view, "#round-open-#{c.round.id}") |> render_click()

    assert has_element?(
             view,
             "#proposal-outcome-#{c.a.id}",
             "Choose sources by part to replace Main's version"
           )

    open_sources(view)
    element(view, "#mixed-replace-sheet-confirm") |> render_click()
    choose(view, %{"base" => c.a.id})
    preview(view)
    refute has_element?(view, "#mixed-take-error")
    assert has_element?(view, "#mixed-part-base", "Replaces Main's version")
    # Preview writes nothing. The Take lands on the ended round.
    assert sources(c.main) == {"cube(99);", "cube(10);"}
    element(view, "#mixed-confirm-form") |> render_submit()
    picked = await_result(c.main, c.round.id)
    assert {picked.pick_state, picked.pick_error} == {"picked", nil}
    assert picked.pick_data["replaced"] == ["base"]
    assert picked.cancelled_at
    assert sources(c.main) == {"cube(20);", "cube(10);"}
  end

  @tag spec: ["agents.proposals_mixed_pick.selection", "agents.proposals_mixed_pick.conflicts"]
  test "required additions need confirmation and changed Main requires a new preview", c do
    shared(c.a.project, 20)
    {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    open_sources(view)
    choose(view, %{"base" => c.a.id})
    preview(view)
    assert has_element?(view, "#mixed-part-latch", "Required addition")
    element(view, "#mixed-confirm-form") |> render_submit()
    assert has_element?(view, "#mixed-take-error", "Confirm the required")
    assert sources(c.main) == {"cube(10);", "cube(10);"}
    File.write!(Path.join(c.main.dir, "base.scad"), "cube(11);")
    element(view, "#mixed-confirm-form") |> render_submit(%{"required" => "true"})
    assert has_element?(view, "#mixed-take-error", "Main changed")
    assert sources(c.main) == {"cube(11);", "cube(10);"}
    choose(view, %{"base" => "", "latch" => ""})
    assert has_element?(view, "#mixed-preview[disabled]")
    refute has_element?(view, "#mixed-confirm")
    render_async(view, 150_000)
  end

  @tag spec: ["agents.proposals_mixed_pick.verdict", "agents.proposals_multicam.whole_take"]
  test "whole Take still wins and switches agent after a mixed verdict", c do
    {:ok, plan} =
      Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.a.id, "latch" => c.b.id})

    {:ok, _} = Proposals.pick_mixed(c.main, c.round.id, plan)
    {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    element(view, "#comparison-repick") |> render_click()
    element(view, "#proposal-pick-#{c.b.id}") |> render_click()
    refute has_element?(view, "#comparison-pick-form")
    picked = await_pick(c.main, c.round.id)
    assert picked.picked_proposal_id == c.b.id
    assert Projects.get!(c.main.id).agent_backend == "codex"
    assert Enum.any?(Proposals.league(Projects.local_scope()), &(&1.won == 1))
  end

  @tag spec: ["agents.proposals_mixed_pick.selection", "agents.proposals_mixed_pick.undo_repick"]
  test "replacement preview labels and hashes the restored earlier Main part", c do
    {:ok, plan} =
      Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.a.id, "latch" => c.b.id})

    {:ok, picked} = Proposals.pick_mixed(c.main, c.round.id, plan)
    original_latch = picked.pick_data["before_objects"]["latch"]
    {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    element(view, "#comparison-repick") |> render_click()
    open_sources(view)
    choose(view, %{"base" => c.b.id})
    preview(view)
    assert has_element?(view, "#mixed-source-latch option[value='']", "before this comparison")

    assert has_element?(
             view,
             "#mixed-part-latch[data-source='main'][data-hash='#{original_latch}']"
           )

    assert sources(c.main) == {"cube(20);", "cube(31);"}
    element(view, "#mixed-confirm-form") |> render_submit()
    await_result(c.main, c.round.id)
    assert sources(c.main) == {"cube(30);", "cube(10);"}
    assert Proposals.round(c.main, c.round.id).pick_data["kind"] == "partial"
    assert Enum.all?(Proposals.league(Projects.local_scope()), &(&1.won == 0))
  end

  @tag spec: [
         "agents.proposals_mixed_pick.replace_main",
         "agents.proposals_mixed_pick.undo_repick"
       ]
  test "after Undo, a choice Main locks goes back to the empty choice its picker names", c do
    {:ok, plan} = Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.a.id})
    {:ok, picked} = Proposals.pick_mixed(c.main, c.round.id, plan)
    {:ok, _} = History.restore(c.main, picked.before_revision)
    {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    element(view, "#comparison-repick") |> render_click()
    open_sources(view)
    # Undo took the pick back, so taking no contender's latch keeps Main's.
    assert has_element?(view, "#mixed-source-latch option[value='']", "Keep Main")
    refute has_element?(view, "#mixed-take-tray", "before this comparison")
    choose(view, %{"latch" => c.b.id})
    assert has_element?(view, "#mixed-source-latch option[value='#{c.b.id}'][selected]")

    File.write!(Path.join(c.main.dir, "latch.scad"), "cube(98);")
    send(view.pid, {:project, :changed})
    refute has_element?(view, "#mixed-source-latch option[value='#{c.b.id}'][selected]")
    assert has_element?(view, "#mixed-take-error", "your choice went back to Keep Main")
  end

  for {choices, label} <- [
        {%{"base" => :a}, "Partial Take"}
      ] do
    @tag spec: ["agents.proposals.screens.pick", "agents.proposals.screens.durable_pick"]
    test "#{label} to whole Take applies in one click and works after Undo", c do
      choices = Map.new(unquote(Macro.escape(choices)), fn {id, source} -> {id, c[source].id} end)
      {:ok, plan} = Proposals.preview_mixed(c.main, c.round.id, choices)
      {:ok, _} = Proposals.pick_mixed(c.main, c.round.id, plan)
      {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
      element(view, "#comparison-repick") |> render_click()
      element(view, "#proposal-pick-#{c.b.id}") |> render_click()
      refute has_element?(view, "#comparison-pick-form")
      picked = await_pick(c.main, c.round.id)
      assert picked.picked_proposal_id == c.b.id
      GenServer.stop(view.pid, :normal)
      # Reopen the saved verdict to Undo, then reload before taking a whole proposal again.
      {:ok, saved, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
      element(saved, "#comparison-undo") |> render_click()
      render_async(saved, 150_000)
      {:ok, undone, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
      element(undone, "#comparison-repick") |> render_click()
      element(undone, "#proposal-pick-#{c.b.id}") |> render_click()
      refute has_element?(undone, "#comparison-pick-form")
      picked_again = await_pick(c.main, c.round.id)
      assert picked_again.picked_proposal_id == c.b.id
    end
  end

  @tag spec: ["agents.proposals_mixed_pick.atomic", "agents.proposals.screens.durable_pick"]
  test "routed accepted Take survives closing the initiating page before preparation", c do
    {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    open_sources(view)
    choose(view, %{"base" => c.a.id, "latch" => c.b.id})
    preview(view)
    parent = self()

    blocker =
      start_supervised!(
        {Task,
         fn ->
           Clay.Assembly.while_idle(c.main, fn ->
             send(parent, :render_locked)
             receive do: (:continue -> :ok)
           end)
         end}
      )

    assert_receive :render_locked
    element(view, "#mixed-confirm-form") |> render_submit()
    assert has_element?(view, "#comparison-pick-working")
    pending = Proposals.round(c.main, c.round.id)
    assert pending.pick_state == "picking"
    assert is_binary(pending.pick_data["plan_token"])
    GenServer.stop(view.pid, :normal)
    {:ok, fresh, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
    assert has_element?(fresh, "#comparison-picking")
    send(blocker, :continue)
    assert await_result(c.main, c.round.id).pick_state == "picked"
    assert has_element?(fresh, "#round-verdict-#{c.round.id}", "Mixed Take")
    assert length(History.list(c.main)) == 2
    assert sources(c.main) == {"cube(20);", "cube(31);"}
  end

  for boundary <- [:before_prepare, {:publish, "latch.scad"}], interrupt? <- [true] do
    @tag spec: ["agents.proposals_mixed_pick.atomic", "agents.proposals.screens.durable_pick"]
    test "page shutdown at #{inspect(boundary)}, worker interrupted: #{interrupt?}", c do
      {:ok, view, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")

      {:ok, plan} =
        Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.a.id, "latch" => c.b.id})

      parent = self()

      assert :ok =
               Proposals.pick_mixed_async(c.main, c.round.id, plan,
                 boundary: fn point ->
                   if point == unquote(Macro.escape(boundary)) do
                     send(parent, {:paused, self()})
                     receive do: (:continue -> :ok)
                   end
                 end
               )

      assert_receive {:paused, worker}, 150_000
      assert worker in Task.Supervisor.children(Clay.TaskSup)
      pending = Proposals.round(c.main, c.round.id)
      assert pending.pick_state == "picking"
      assert pending.pick_data["plan_token"] == plan.token
      ref = Process.monitor(view.pid)
      GenServer.stop(view.pid, :normal)
      assert_receive {:DOWN, ^ref, :process, _, :normal}
      {:ok, fresh, _} = open_live(c.conn, "/p/#{c.main.id}?round=#{c.round.id}")
      assert has_element?(fresh, "#comparison-picking")

      worker_ref = Process.monitor(worker)

      if unquote(interrupt?) do
        Process.exit(worker, :kill)
        assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}
        assert await_result(c.main, c.round.id).pick_state == "failed"
        assert has_element?(fresh, "#comparison-pick-failed", "Your design is as it was before")
        assert sources(c.main) == {"cube(10);", "cube(10);"}
        assert length(History.list(c.main)) == 1
      else
        send(worker, :continue)
        assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 150_000
        assert await_result(c.main, c.round.id).pick_state == "picked"
        assert has_element?(fresh, "#round-verdict-#{c.round.id}", "Mixed Take")
        assert sources(c.main) == {"cube(20);", "cube(31);"}
        assert length(History.list(c.main)) == 2
      end
    end
  end

  defp open_live(conn, url) do
    {:ok, view, html} = live(conn, url)

    on_exit(fn ->
      try do
        GenServer.stop(view.pid, :normal)
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, view, html}
  end

  defp open_sources(view), do: element(view, "#comparison-parts") |> render_click()

  defp choose(view, sources),
    do: element(view, "#mixed-sources-form") |> render_change(%{"sources" => sources})

  defp preview(view) do
    element(view, "#mixed-sources-form") |> render_submit()
    render_async(view, 150_000)
    assert has_element?(view, "#mixed-ready")
  end

  defp preview_payload(view) do
    assert_push_event(view, "mixed:preview", payload)
    {:ok, payload}
  end

  defp preview_hashes(main, manifest) do
    [row | _] = manifest["objects"]
    prefix = "/files/#{main.id}/"

    rel =
      row["url"] |> String.replace_prefix(prefix, "") |> String.split("?") |> hd() |> URI.decode()

    dir = Path.join(main.dir, hd(String.split(rel, "/.clay/out/objects/")))
    {:ok, hashes} = Copy.project_hashes(%{main | id: nil, dir: dir})
    hashes
  end

  defp await_pick(main, id) do
    Chat.subscribe(main.id)
    round = Proposals.round(main, id)

    if round.pick_state == "picked" && round.picked_proposal_id do
      round
    else
      receive do
        _ -> await_pick(main, id)
      after
        150_000 -> flunk("Whole Take did not finish")
      end
    end
  end

  defp await_result(main, id) do
    round = Proposals.round(main, id)

    if round.pick_state in ["picked", "failed"] do
      round
    else
      receive do
        {:round, ^id} -> await_result(main, id)
      after
        150_000 -> flunk("Mixed Take did not finish")
      end
    end
  end

  defp fork(_main, round, name, base, latch) do
    proposal = Enum.at(round.proposals, if(name == "a", do: 0, else: 1))
    project = proposal.project
    Projects.update(project, %{title: "Contender " <> name})
    save(project, base, latch)

    proposal
    |> Ecto.Changeset.change(
      state: :done,
      metrics: Map.merge(proposal.metrics, %{"parts" => 2, "changed" => ["base", "latch"]})
    )
    |> Repo.update!()
    |> Map.put(:project, project)
  end

  defp save(project, base, latch) do
    File.write!(Path.join(project.dir, "base.scad"), "cube(#{base});")
    File.write!(Path.join(project.dir, "latch.scad"), "cube(#{latch});")
    Scene.save(project, %Scene{objects: Enum.map(~w(base latch), &part/1)})
  end

  defp part(id),
    do:
      Object.with_defaults(%Object{
        id: id,
        name: id,
        role: "part",
        source: %{"type" => "scad", "file" => id <> ".scad"}
      })

  defp shared(project, size) do
    File.write!(Path.join(project.dir, "shared.scad"), "cube(#{size});")

    Scene.save(project, %Scene{
      objects:
        Enum.map(~w(base latch), fn id ->
          %{part(id) | source: %{"type" => "scad", "file" => "shared.scad"}}
        end)
    })
  end

  defp sources(project),
    do:
      {File.read!(Path.join(project.dir, "base.scad")),
       File.read!(Path.join(project.dir, "latch.scad"))}
end
