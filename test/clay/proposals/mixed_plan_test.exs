defmodule Clay.Proposals.MixedPlanTest do
  use Clay.TestCase, async: true
  @moduletag area: :history

  alias Clay.{Project, Scene}
  alias Clay.Proposals.{MixedPick, MixedPlan, Proposal, Round}
  alias Clay.Scene.Object
  alias Clay.Workpad.Drafts.Copy

  setup do
    root = Path.join(System.tmp_dir!(), "clay-mixed-plan-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    {:ok, root} = Clay.SafePath.resolve(root, ".")
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(root) end)
    main = project(root, "main", nil)
    a = project(root, "a", main.id)
    b = project(root, "b", main.id)

    for p <- [main, a, b] do
      save(p, [part("base"), part("latch")])
      file(p, "base.scad", "cube(10);")
      file(p, "latch.scad", "sphere(2);")
    end

    {:ok, baseline} = Copy.project_hashes(main)
    file(a, "base.scad", "cube(20);")
    file(b, "latch.scad", "sphere(3);")

    round = %Round{
      id: Ecto.UUID.generate(),
      project_id: main.id,
      baseline: %{"objects" => baseline},
      proposals: [
        %Proposal{id: "a", project: a, project_id: a.id, state: :done},
        %Proposal{id: "b", project: b, project_id: b.id, state: :done}
      ]
    }

    %{root: root, main: main, a: a, b: b, round: round}
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "independent base from A and latch from B retain exact copy plans and provenance", c do
    before = hashes(c.root)
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a", "latch" => "b"})
    assert plan.selected == ~w(base latch)
    assert plan.required == []
    assert plan.parts["base"].contender == "a"
    assert plan.parts["latch"].contender == "b"
    assert plan.parts["base"].snapshot == plan.sources["a"].snapshot
    assert plan.parts["base"].source == %{"type" => "scad", "file" => "base.scad"}
    assert plan.parts["base"].inputs["base.scad"] == sha("cube(20);")
    assert plan.files["latch.scad"].bytes == "sphere(3);"
    assert plan.files["base.scad"].sha256 == sha("cube(20);")
    assert plan.sources["a"].copy.files[Path.join(c.a.dir, "base.scad")] == "cube(20);"
    assert :ok = MixedPlan.revalidate(c.main, c.round, plan)
    assert {:ok, ^plan} = MixedPlan.build(c.main, c.round, %{"latch" => "b", "base" => "a"})
    assert hashes(c.root) == before
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "partial choice retains Main provenance for unselected parts", c do
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"})
    assert plan.selected == ["base"]
    assert plan.required == []
    assert plan.parts["latch"].contender == :main
    refute Map.has_key?(plan.files, "latch.scad")
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "same source shows the other required object before Take", c do
    save(c.a, [part("base", "shared.scad"), part("latch", "shared.scad")])
    file(c.a, "shared.scad", "cube(20);")
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"})
    assert plan.selected == ["base"]
    assert plan.required == ["latch"]
    assert plan.parts["latch"].source["file"] == "shared.scad"
    assert plan.parts["latch"].contender == "a"
    assert Map.keys(plan.files) == ["shared.scad"]
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "unequal versions of the same source name both objects and Rename", c do
    for p <- [c.a, c.b], do: save(p, [part("base", "shared.scad"), part("latch", "shared.scad")])
    file(c.a, "shared.scad", "cube(20);")
    file(c.b, "shared.scad", "cube(30);")
    reason = refuses(c, %{"base" => "a", "latch" => "b"}, "shared.scad")
    assert reason =~ "base (a)"
    assert reason =~ "latch (b)"
    assert reason =~ "Rename in one contender"
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "equal transitive common includes share bytes across contenders", c do
    for {p, name} <- [{c.a, "base"}, {c.b, "latch"}] do
      file(p, "#{name}.scad", "include <sub/common.scad>\nshape();")
      file(p, "sub/common.scad", "use <shape.scad>\n")
      file(p, "sub/shape.scad", "module shape() { cube(5); }")
    end

    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a", "latch" => "b"})

    assert Enum.sort(Map.keys(plan.files)) ==
             ~w(base.scad latch.scad sub/common.scad sub/shape.scad)

    assert Enum.map(plan.files["sub/shape.scad"].sources, & &1.contender) == ~w(a b)
    assert plan.required == []
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "unequal common include versions refuse without changing any hash", c do
    file(c.a, "base.scad", "include <common.scad>\ncube(n);")
    file(c.b, "latch.scad", "include <common.scad>\nsphere(n);")
    file(c.a, "common.scad", "n=20;")
    file(c.b, "common.scad", "n=30;")
    reason = refuses(c, %{"base" => "a", "latch" => "b"}, "common.scad")
    assert reason =~ "Rename in one contender"
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "absolute and relative includes compare by portable bytes", c do
    file(c.a, "base.scad", "include <#{Path.join(c.a.dir, "common.scad")}>\ncube(n);")
    file(c.b, "latch.scad", "include <common.scad>\nsphere(n);")
    for p <- [c.a, c.b], do: file(p, "common.scad", "n=20;")
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a", "latch" => "b"})
    assert plan.files["base.scad"].bytes == "include <common.scad>\ncube(n);"
    assert length(plan.files["common.scad"].sources) == 2
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "a changed dependency adds its unselected sibling to the closure", c do
    for p <- [c.main, c.a] do
      file(p, "base.scad", "include <common.scad>\ncube(n);")
      file(p, "latch.scad", "include <common.scad>\nsphere(n);")
      file(p, "common.scad", "n=10;")
    end

    {:ok, baseline} = Copy.project_hashes(c.main)
    round = %{c.round | baseline: %{"objects" => baseline}}
    file(c.a, "common.scad", "n=20;")
    assert {:ok, plan} = MixedPlan.build(c.main, round, %{"base" => "a"})
    assert plan.required == ["latch"]
    assert plan.parts["latch"].inputs["common.scad"] == sha("n=20;")
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "family closure includes volumes, plugin source, hardware and used fixture", c do
    source = %{primitive("raw") | role: "source"}
    base = %{part("base") | derived: %{"from" => "raw", "plugin" => "test", "run" => "r"}}

    carve = %{
      primitive("carve")
      | role: "volume",
        color: Object.default_color("volume"),
        parent: "base",
        volume: %{"kind" => "carve"}
    }

    screw = %{
      primitive("screw")
      | role: "hardware",
        parent: "base",
        anchor: "center",
        source: %{"type" => "hardware", "item" => "m3_shcs", "length" => 12}
    }

    fixture = %{primitive("tape") | role: "fixture"}
    save(c.a, [base, source, carve, screw, fixture])
    file(c.a, ".clay/plugins/runs/r/result.json", "{}")
    file(c.a, ".clay/out/objects/base.eval.json", Jason.encode!(%{uses: [["negative", "tape"]]}))
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"})
    assert plan.required == ~w(carve raw screw tape)
    assert plan.parts["raw"].object.role == "source"
    assert Map.has_key?(plan.files, ".clay/plugins/runs/r/result.json")
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "deletion conflicts with a required family member", c do
    carve = %{
      primitive("carve")
      | role: "volume",
        color: Object.default_color("volume"),
        parent: "base",
        volume: %{"kind" => "carve"}
    }

    save(c.a, [part("base"), carve])
    save(c.b, [part("base")])
    save(c.main, [part("base"), carve])
    {:ok, baseline} = Copy.project_hashes(c.main)
    c = %{c | round: %{c.round | baseline: %{"objects" => baseline}}}
    refuses(c, %{"base" => "a", "carve" => "b"}, "family")
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "explicit baseline deletion is recorded without removing anything", c do
    save(c.a, [part("latch")])
    before = hashes(c.root)
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"})
    assert plan.deletions["base"].contender == "a"
    refute Map.has_key?(plan.parts, "base")
    assert plan.files == %{}
    assert Scene.get(Scene.load(c.main), "base")
    assert hashes(c.root) == before
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "deleting a parent required by a retained Main object refuses", c do
    save(c.main, [part("base"), %{part("latch") | parent: "base"}])
    {:ok, baseline} = Copy.project_hashes(c.main)
    save(c.a, [])
    c = %{c | round: %{c.round | baseline: %{"objects" => baseline}}}
    refuses(c, %{"base" => "a"}, "latch needs missing parent base")
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "moved Main refuses collisions but allows unrelated edits in the first preview", c do
    file(c.main, "base.scad", "cube(99);")
    refuses(c, %{"base" => "a"}, "Main changed base since")
    file(c.main, "base.scad", "cube(10);")
    file(c.main, "latch.scad", "sphere(99);")
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"})
    assert plan.parts["latch"].contender == :main
  end

  @tag spec: "agents.proposals_mixed_pick.replace_main"
  test "a part Main also changed lands only when the person replaces Main's version", c do
    file(c.main, "base.scad", "cube(99);")
    assert refuses(c, %{"base" => "a"}, "Main changed base since") =~ "Replace Main's version"
    refuses(c, %{"base" => "a"}, "Main changed base since", replace: ["latch"])
    before = hashes(c.root)

    assert {:ok, plan} =
             MixedPlan.build(c.main, c.round, %{"base" => "a"}, replace: ["base", "latch"])

    assert plan.replace == ["base"]
    assert plan.parts["base"].contender == "a"
    assert :ok = MixedPlan.revalidate(c.main, c.round, plan)
    assert {:ok, unchanged} = MixedPlan.build(c.main, c.round, %{"latch" => "b"})
    assert unchanged.replace == []
    assert hashes(c.root) == before
  end

  @tag spec: ["agents.proposals_mixed_pick.replace_main", "agents.proposals_mixed_pick.conflicts"]
  test "a part a choice brings in that Main also changed refuses until Main's version is replaced",
       c do
    # A changed only base. Its connected cut family brings latch along at the
    # baseline version, and Main changed latch since then.
    connected(c.main)
    connected(c.a)
    {:ok, baseline} = Copy.project_hashes(c.main)
    c = %{c | round: %{c.round | baseline: %{"objects" => baseline}}}
    file(c.a, "base.scad", "cube(20);")
    file(c.main, "latch.scad", "sphere(9);")

    reason = refuses(c, %{"base" => "a"}, "Main changed latch since this comparison started")
    assert reason =~ "the parts you chose need their contender's version of it"
    assert reason =~ "Choose Replace Main's version to take it"
    assert MixedPick.plan_collisions(c.main, c.round, %{"base" => "a"}) == [{"latch", "latch"}]
    before = hashes(c.root)
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"}, replace: ["latch"])
    assert plan.replace == ["latch"]
    assert "latch" in plan.required
    assert plan.parts["latch"].contender == "a"
    assert hashes(c.root) == before
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "a round the person stopped or closed still plans, as whole Take does", c do
    round = %{c.round | cancelled_at: DateTime.utc_now()}
    assert {:ok, plan} = MixedPlan.build(c.main, round, %{"base" => "a"})
    assert plan.parts["base"].contender == "a"
    assert :ok = MixedPlan.revalidate(c.main, round, plan)
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "Main moving after preview invalidates the immutable plan", c do
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"})
    file(c.main, "latch.scad", "sphere(99);")
    revalidation_refuses(c, c.round, plan, "Main changed")
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "source edits and missing bytes invalidate the preview before writes", c do
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"})
    file(c.a, "base.scad", "cube(99);")
    revalidation_refuses(c, c.round, plan, "snapshot")
    File.rm!(Path.join(c.a.dir, "base.scad"))
    revalidation_refuses(c, c.round, plan, "doesn't exist")
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "missing transitive bytes refuse without writes", c do
    file(c.a, "base.scad", "use <missing.scad>\nshape();")
    refuses(c, %{"base" => "a"}, "missing.scad doesn't exist")
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "swept forks, another parent's fork, and stale round verdicts refuse", c do
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"})

    round = %{
      c.round
      | picked_proposal_id: "b",
        picked_at: DateTime.utc_now(),
        pick_state: "picked"
    }

    revalidation_refuses(c, round, plan, "verdict changed")
    [a, b] = c.round.proposals
    foreign = %{a | project: %{c.a | parent_id: Ecto.UUID.generate()}}
    refuses(%{c | round: %{c.round | proposals: [foreign, b]}}, %{"base" => "a"}, "another Main")
    File.rm_rf!(c.a.dir)
    revalidation_refuses(c, c.round, plan, "expired")
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "a changed input cannot silently alter a retained Main-only object", c do
    save(c.main, [part("base"), part("latch"), part("extra", "base.scad")])
    {:ok, baseline} = Copy.project_hashes(c.main)
    c = %{c | round: %{c.round | baseline: %{"objects" => baseline}}}
    refuses(c, %{"base" => "a"}, "base.scad would change retained Main part extra")
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "connected cut hosts and connector appear as required additions", c do
    connected(c.a)
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"})
    assert plan.required == ~w(key latch raw)
    assert plan.parts["key"].contender == "a"
    assert plan.parts["latch"].contender == "a"
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "connector family refuses hosts selected from different snapshots", c do
    connected(c.a)
    connected(c.b)
    reason = refuses(c, %{"base" => "a", "latch" => "b"}, "Connected cut family")
    assert reason =~ "key"
    assert reason =~ "base"
    assert reason =~ "latch"
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "retained Main connector refuses replacement from a disconnected fork", c do
    connected(c.main)
    {:ok, baseline} = Copy.project_hashes(c.main)
    c = %{c | round: %{c.round | baseline: %{"objects" => baseline}}}
    refuses(c, %{"base" => "a"}, "Connected cut family")
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "swept, busy and unknown contenders refuse without writes", c do
    # The rule every Take surface closes on, in its words.
    for {round, reason} <- [
          {%{c.round | swept_at: DateTime.utc_now()}, "This comparison is saved"},
          {%{c.round | pick_state: "picking"}, "A pick is in progress"}
        ] do
      assert refuses(%{c | round: round}, %{"base" => "a"}, reason) == reason
    end

    [a, b] = c.round.proposals

    refuses(
      %{c | round: %{c.round | proposals: [%{a | state: :running}, b]}},
      %{"base" => "a"},
      "busy"
    )

    refuses(c, %{"base" => "unknown"}, "missing")
    refuses(c, %{"absent" => "a"}, "absent is missing")
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "missing parent project refuses before planning files", c do
    File.rm_rf!(c.main.dir)
    refuses(c, %{"base" => "a"}, "parent Main project is missing")
  end

  @tag spec: ["agents.proposals_mixed_pick.source_closure", "agents.proposals.copies"]
  test "equal shared source bytes allow explicit per-part choices", c do
    for p <- [c.a, c.b] do
      save(p, [part("base", "shared.scad"), part("latch", "shared.scad")])
      file(p, "shared.scad", "cube(20);")
    end

    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a", "latch" => "b"})
    assert plan.required == []
    assert plan.parts["base"].contender == "a"
    assert plan.parts["latch"].contender == "b"
    assert Enum.map(plan.files["shared.scad"].sources, & &1.object) == ~w(base latch)
    assert {:ok, a_hashes} = Copy.project_hashes(c.a)
    assert {:ok, b_hashes} = Copy.project_hashes(c.b)
    assert a_hashes == b_hashes
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "equal portable dependencies do not require an unchanged sibling or a new object", c do
    for p <- [c.main, c.a] do
      file(p, "base.scad", "include <common.scad>\ncube(n);")
      file(p, "latch.scad", "include <common.scad>\nsphere(n);")
      file(p, "common.scad", "use <#{Path.join(p.dir, "sub/size.scad")}>\nn=size();")
      file(p, "sub/size.scad", "function size()=10;")
    end

    {:ok, baseline} = Copy.project_hashes(c.main)
    round = %{c.round | baseline: %{"objects" => baseline}}
    file(c.a, "base.scad", "include <common.scad>\ncube(n*2);")
    file(c.a, "extra.scad", "include <common.scad>\ncube(n*3);")
    save(c.a, [part("base"), part("latch"), part("extra")])
    assert {:ok, plan} = MixedPlan.build(c.main, round, %{"base" => "a"})
    assert plan.required == []
    assert plan.parts["latch"].contender == :main
    refute Map.has_key?(plan.parts, "extra")
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "outputs sharing a plugin source are explicit required objects", c do
    derived = %{"from" => "raw", "plugin" => "test", "run" => "r"}

    save(c.a, [
      %{part("base") | derived: derived},
      %{part("latch") | derived: derived},
      %{primitive("raw") | role: "source"}
    ])

    file(c.a, ".clay/plugins/runs/r/result.json", "{}")
    assert {:ok, plan} = MixedPlan.build(c.main, c.round, %{"base" => "a"})
    assert plan.required == ~w(latch raw)
    assert plan.parts["latch"].contender == "a"
  end

  @tag spec: "agents.proposals_mixed_pick.source_closure"
  test "shared-file plugin source terminates with its output and source explicitly required", c do
    supervisor = start_supervised!(Task.Supervisor)
    latch = part("latch", "shared.scad")
    raw = %{part("raw", "shared.scad") | role: "source"}

    output = %{
      primitive("output")
      | derived: %{"from" => "raw", "plugin" => "test", "run" => "r"}
    }

    save(c.main, [latch])
    save(c.a, [latch, raw, output])
    file(c.main, "shared.scad", "cube(10);")
    file(c.a, "shared.scad", "cube(10);")
    file(c.a, ".clay/plugins/runs/r/result.json", "{}")
    assert :ok = Scene.validate(Scene.load(c.a))
    assert {:ok, baseline} = Copy.project_hashes(c.main)
    round = %{c.round | baseline: %{"objects" => baseline}}
    assert {:ok, copy} = Copy.plan(c.a, ["latch"], [])
    assert Enum.map(copy.objects, & &1.id) == ["latch"]

    for bytes <- ["cube(10);", "cube(20);"] do
      file(c.a, "shared.scad", bytes)
      before = hashes(c.root)
      # Closure reads files too; leave room for parallel-suite I/O while bounding a loop.
      build =
        Task.Supervisor.async_nolink(supervisor, fn ->
          MixedPlan.build(c.main, round, %{"latch" => "a"})
        end)

      assert {:ok, plan} = Task.await(build, to_timeout(second: 15))
      assert plan.selected == ["latch"]
      assert plan.required == ~w(output raw)
      assert Enum.sort(Map.keys(plan.parts)) == ~w(latch output raw)
      assert plan.parts["raw"].contender == "a"
      assert plan.parts["raw"].inputs["shared.scad"] == sha(bytes)
      assert plan.parts["output"].object.derived["from"] == "raw"
      assert Enum.sort(Enum.map(plan.sources["a"].copy.objects, & &1.id)) == ~w(latch output raw)
      assert plan.files["shared.scad"].bytes == bytes
      assert hashes(c.root) == before
    end
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "non-advancing shared-file source closure refuses by name without writes", c do
    supervisor = start_supervised!(Task.Supervisor)
    save(c.a, [part("latch"), %{part("raw", "latch.scad") | role: "source"}])
    assert :ok = Scene.validate(Scene.load(c.a))

    before = hashes(c.root)
    # Bound closure convergence after filesystem setup, rather than timing the whole test.
    build =
      Task.Supervisor.async_nolink(supervisor, fn ->
        MixedPlan.build(c.main, c.round, %{"latch" => "a"})
      end)

    assert {:error, reason} = Task.await(build, to_timeout(second: 15))
    assert reason =~ "Source closure cannot advance for raw"
    assert hashes(c.root) == before
    assert reason =~ "contender a"
    assert reason =~ "Choose its output part"
    assert reason =~ "Rename the shared file"
  end

  @tag spec: "agents.proposals_mixed_pick.conflicts"
  test "changing a shared scene source cannot alter a retained Main-only output", c do
    derived = %{"from" => "raw", "plugin" => "test", "run" => "r"}
    raw = %{primitive("raw") | role: "source"}
    for p <- [c.main, c.a], do: file(p, ".clay/plugins/runs/r/result.json", "{}")
    save(c.main, [part("base"), %{part("latch") | derived: derived}, raw])
    {:ok, baseline} = Copy.project_hashes(c.main)
    raw = %{raw | source: %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]}}
    save(c.a, [%{part("base") | derived: derived}, raw])
    c = %{c | round: %{c.round | baseline: %{"objects" => baseline}}}
    refuses(c, %{"base" => "a"}, "Source raw would change retained Main part latch")
  end

  defp connected(project) do
    run = "20261108-120000-test-abcd"
    derived = %{"from" => "raw", "plugin" => "test", "run" => run, "cut_role" => "model-piece"}
    hosts = Enum.map(~w(base latch), &%{"id" => &1, "sha256" => sha(&1)})

    key = %{
      primitive("key")
      | derived: %{derived | "cut_role" => "connector"},
        cut_connection: %{
          "candidate" => %{
            "id" => sha("candidate") <> "." <> sha("request"),
            "manifest_sha256" => sha("candidate")
          },
          "run" => run,
          "connection" => 0,
          "hosts" => hosts,
          "connector_sha256" => sha("key"),
          "pair_sha256" => Object.pair_sha256(sha("key"), Enum.map(hosts, & &1["sha256"])),
          "profile" => %{
            "status" => "development",
            "family" => "test",
            "revision" => "v1",
            "sha256" => sha("profile")
          },
          "process" => %{"status" => "unavailable", "reason" => "Not qualified"},
          "orientations" => %{"status" => "unavailable", "reason" => "Not qualified"},
          "references" => %{"check" => nil, "repair" => nil}
        }
    }

    objects = [
      %{part("base") | derived: derived},
      %{part("latch") | derived: derived},
      key,
      %{primitive("raw") | role: "source"}
    ]

    save(project, objects)
    file(project, ".clay/plugins/runs/#{run}/result.json", "{}")
  end

  defp refuses(c, choices, fragment, opts \\ []) do
    before = hashes(c.root)
    assert {:error, reason} = MixedPlan.build(c.main, c.round, choices, opts)
    assert reason =~ fragment
    assert hashes(c.root) == before
    reason
  end

  defp revalidation_refuses(c, round, plan, fragment) do
    before = hashes(c.root)
    assert {:error, reason} = MixedPlan.revalidate(c.main, round, plan)
    assert reason =~ fragment
    assert hashes(c.root) == before
  end

  defp project(root, name, parent) do
    p = %Project{
      id: Ecto.UUID.generate(),
      parent_id: parent,
      slug: name,
      dir: Path.join(root, name),
      title: name
    }

    File.mkdir_p!(Project.clay_dir(p))
    p
  end

  defp part(id, source \\ nil),
    do:
      Object.with_defaults(%Object{
        id: id,
        name: id,
        role: "part",
        source: %{"type" => "scad", "file" => source || "#{id}.scad"}
      })

  defp primitive(id),
    do: %{part(id) | source: %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}}

  defp save(project, objects), do: assert(:ok = Scene.save(project, %Scene{objects: objects}))

  defp file(project, rel, bytes) do
    target = Path.join(project.dir, rel)
    File.mkdir_p!(Path.dirname(target))
    File.write!(target, bytes)
  end

  defp hashes(root) do
    Path.wildcard(Path.join(root, "**/*"), match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Map.new(&{Path.relative_to(&1, root), sha(File.read!(&1))})
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
