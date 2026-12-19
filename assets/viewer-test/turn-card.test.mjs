import {test} from "node:test"
import assert from "node:assert/strict"
import {TurnCard} from "../js/studio/turn_card.js"
import {Checks} from "../js/studio/checks.js"

const cue = (seq, kind, result = {}, feed_id = "main") => ({project_id: "p", turn_id: "saved-turn", generation: 1, seq, kind, result, feed_id})
const page = (cues, snapshot = false) => ({project_id: "p", turn_id: "saved-turn", from_seq: cues[0].seq, snapshot, cues})

// @tag spec: "clay.studio_reel.cue_chapters"
test("phase spam leaves chapters alone, errors and retry stay distinct across snapshot and continuation", () => {
  const live = new TurnCard("p", "saved-turn")
  const phases = Array.from({length: 100}, (_, i) => cue(i + 1, "phase", {phase: "thinking"}))
  assert.equal(live.page(page(phases)), false)
  assert.deepEqual(live.chapters, [])
  const rows = [cue(101, "tool_started", {tool: "render"}), cue(102, "tool_failed", {tool: "render", error: "Bad source"}),
    cue(103, "tool_started", {tool: "render"}), cue(104, "part_completed"), cue(105, "tool_completed", {tool: "render"}),
    cue(106, "turn_completed")]
  live.page(page(rows))
  assert.deepEqual(live.chapters.map(c => [c.state, c.parts]), [["failed", 0], ["done", 1]])
  assert.equal(live.chapters[0].error, "Bad source")
  const reload = new TurnCard("p", "saved-turn")
  reload.page(page([...phases, ...rows.slice(0, 2)], true))
  reload.page(page(rows.slice(2)))
  assert.deepEqual(reload.chapters, live.chapters)
  reload.page(page(rows.slice(2)))
  assert.deepEqual(reload.chapters, live.chapters)
})

// @tag spec: "clay.studio_reel.cue_chapters"
test("chapter memory stays bounded, feeds cannot close one another's same tool and notes stay callouts", () => {
  const card = new TurnCard("p", "saved-turn")
  const rows = [cue(1, "tool_started", {tool: "render"}), cue(2, "tool_started", {tool: "render"}, "draft:d"),
    cue(3, "tool_failed", {tool: "render"}, "main"), cue(4, "tool_completed", {tool: "render"}, "draft:d")]
  card.page(page(rows))
  assert.deepEqual(card.chapters.map(c => c.state), ["failed", "done"])
  assert.equal(card.page({...page([cue(5, "tool_started")]), project_id: "other"}), false)
  card.page(page([cue(5, "tool_started", {tool: "post_note"})]))
  assert.equal(card.count, 2)
  for (let i = 6; i < 206; i++) card.page(page([cue(i, "tool_started", {tool: "render"})]))
  assert.equal(card.chapters.length, 8)
  assert.equal(card.count, 202)
})

function rig() {
  const row = {id: "lid", h: "raw-hash", url: "/files/p/lid.hash.stl", matrix: [1, 0], frames: []}
  const calls = []
  let identity = {project_id: "p", feed_id: "main"}
  const viewer = {manifest: {objects: [row]}, state: {selected: "base"},
    select(id) { calls.push(["select", id]); this.state.selected = id }, show(view) { calls.push(["show", view]) }}
  const checks = new Checks(viewer, () => identity, () => calls.push(["hold"]))
  return {row, calls, viewer, checks, feed(value) {identity = value}, target: {...row, project: "p", feed: "main", checked_hash: "report"}}
}

// @tag spec: "clay.studio_shell.checked_targets"
test("click frames the checked mesh and hover restores selection without moving the camera", () => {
  const r = rig()
  assert.ok(r.checks.highlight(r.target))
  assert.deepEqual(r.calls, [["select", "lid"]])
  r.checks.clear()
  assert.equal(r.viewer.state.selected, "base")
  assert.ok(r.checks.frame(r.target))
  assert.deepEqual(r.calls.slice(-2), [["hold"], ["show", {camera: {fit: ["lid"]}, select: "lid"}]])
})

// @tag spec: "clay.studio_shell.checked_targets"
test("stale reports, poses and same-ID meshes in another feed never frame or highlight", () => {
  for (const change of [r => r.viewer.state.loading = 1, r => r.target.stale = true, r => delete r.target.checked_hash, r => r.row.h = "new-hash", r => r.row.url = "/new.stl",
    r => r.row.matrix = [9, 0], r => r.row.ghost = true,
    r => r.feed({project_id: "p", feed_id: "draft:d"}), r => r.feed({project_id: "other", feed_id: "main"})]) {
    const r = rig()
    change(r)
    assert.equal(r.checks.frame(r.target), false)
    assert.equal(r.checks.highlight(r.target), false)
    assert.deepEqual(r.calls, [])
  }
})

// @tag spec: "clay.studio_reel.cue_chapters"
test("render completion inside a tool does not create a second chapter, including failed parts", () => {
  for (const failure of [false, true]) {
    const card = new TurnCard("p", "saved-turn")
    card.page(page([cue(1, "tool_started", {tool: "render"}), cue(2, "render_started"),
      cue(3, failure ? "part_failed" : "part_completed"), cue(4, failure ? "render_failed" : "render_completed"),
      cue(5, failure ? "tool_failed" : "tool_completed", {tool: "render"})]))
    assert.equal(card.count, 1)
    assert.equal(card.chapters[0].state, failure ? "failed" : "done")
    assert.equal(card.chapters[0].parts, failure ? 0 : 1)
  }
})

for (const {name, mixed, retry} of [
  {name: "single-part failure", mixed: false, retry: false},
  {name: "mixed render", mixed: true, retry: false},
  {name: "failure then a successful retry", mixed: false, retry: true},
  {name: "mixed failure then a successful retry", mixed: true, retry: true},
]) {
  // @tag spec: "clay.studio_reel.cue_chapters"
  test(`${name} keeps one chapter per attempt in live pages and split snapshots`, () => {
    for (const feed of ["main", "draft:d"]) for (const wrapped of [false, true]) {
      const rows = []
      const emit = (kind, result = {}, generation = 1) => {
        rows.push({...cue(rows.length + 1, kind, result, feed), generation})
      }
      // Assembly.publish_part emits each result before finalize emits render_failed.
      if (wrapped) emit("tool_started", {tool: "render"})
      emit("render_started")
      emit("part_failed", {id: "lid", error: "Bad source", ghost: true})
      if (mixed) emit("part_completed", {id: "base", h: "base-hash"})
      emit("render_failed", {errors: {lid: "Bad source"}, settled: true})
      if (wrapped) emit("tool_failed", {tool: "render", error: "Bad source"})
      const retryStart = rows.length
      if (retry) {
        if (wrapped) emit("tool_started", {tool: "render"}, 2)
        emit("render_started", {}, 2)
        emit("part_completed", {id: "lid", h: "lid-hash"}, 2)
        emit("render_completed", {errors: {}, settled: true}, 2)
        if (wrapped) emit("tool_completed", {tool: "render"}, 2)
      }
      emit("turn_completed", {}, 2)

      const live = new TurnCard("p", "saved-turn")
      for (const row of rows) {
        live.page(page([row]))
        assert.equal(live.count, retry && row.seq > retryStart ? 2 : 1)
        if (row.kind === "part_failed") assert.equal(live.chapters[0].state, "failed")
      }
      assert.deepEqual(live.chapters.map(c => [c.state, c.parts]),
        retry ? [["failed", mixed ? 1 : 0], ["done", 1]] : [["failed", mixed ? 1 : 0]])
      assert.equal(live.chapters[0].error, "Bad source")

      // Cues.deliver_page splits older-generation chapter facts from current cues.
      // Exercise both a single snapshot and continuation boundaries inside an attempt.
      for (const size of [rows.length, 3]) {
        const reload = new TurnCard("p", "saved-turn")
        for (let i = 0; i < rows.length; i += size) {
          const chunk = rows.slice(i, i + size)
          const split = {...page(chunk, true),
            cues: chunk.filter(c => c.generation === 2),
            chapter_cues: chunk.filter(c => c.generation === 1)}
          reload.page(split)
          reload.page({...split, snapshot: false})
        }
        assert.equal(reload.count, retry ? 2 : 1)
        assert.deepEqual(reload.chapters, live.chapters)
      }
    }
  })
}

for (const failedRetry of [false, true]) {
  // @tag spec: "clay.studio_reel.cue_chapters"
  test(`eight failures then a ${failedRetry ? "failed" : "successful"} retry retain the ninth attempt at every cue and snapshot boundary`, () => {
    for (const feed of ["main", "draft:d"]) for (const wrapped of [false, true]) {
      const rows = []
      const starts = []
      const emit = (kind, result, generation) => rows.push({...cue(rows.length + 1, kind, result, feed), generation})
      for (let attempt = 1; attempt <= 9; attempt++) {
        const failed = attempt <= 8 || failedRetry
        starts.push(rows.length + 1)
        if (wrapped) emit("tool_started", {tool: "render"}, attempt)
        emit("render_started", {}, attempt)
        emit(failed ? "part_failed" : "part_completed", failed ? {id: "lid", error: `failure ${attempt}`} : {id: "lid", h: "fixed"}, attempt)
        emit(failed ? "render_failed" : "render_completed", failed ? {errors: {lid: `failure ${attempt}`}} : {}, attempt)
        if (wrapped) emit(failed ? "tool_failed" : "tool_completed", {tool: "render"}, attempt)
      }
      emit("turn_completed", {}, 9)
      const live = new TurnCard("p", "saved-turn")
      for (const row of rows) {
        live.page(page([row]))
        assert.equal(live.count, starts.filter(seq => seq <= row.seq).length)
        assert.ok(live.chapters.length <= 8)
        if (row.generation === 9) {
          const retry = live.chapters.find(c => c.seq === starts[8])
          assert.ok(retry, `retry retained at ${row.kind}`)
          assert.equal(live.chapters[0].seq, starts[1], "oldest settled failure was evicted")
        }
      }
      assert.equal(live.count, 9)
      assert.equal(live.count - live.chapters.length, 1)
      assert.deepEqual(live.chapters.map(c => [c.state, c.parts]), [
        ...Array.from({length: 7}, () => ["failed", 0]), [failedRetry ? "failed" : "done", failedRetry ? 0 : 1],
      ])
      assert.deepEqual(live.active, [])
      for (const size of [1, 3, rows.length]) {
        const reload = new TurnCard("p", "saved-turn")
        for (let i = 0; i < rows.length; i += size) {
          const chunk = rows.slice(i, i + size)
          const snapshot = {...page(chunk, true), cues: chunk.filter(c => c.generation === 9),
            chapter_cues: chunk.filter(c => c.generation < 9)}
          reload.page(snapshot)
          reload.page({...snapshot, snapshot: false})
        }
        assert.equal(reload.count, 9)
        assert.deepEqual(reload.chapters, live.chapters)
        assert.deepEqual(reload.active, [])
      }
    }
  })
}

// @tag spec: "clay.studio_reel.cue_chapters"
test("cap evicts settled successes before failures and retains a failed attempt through its tool boundary", () => {
  const card = new TurnCard("p", "saved-turn")
  let seq = 0
  const emit = (kind, result = {}) => card.page(page([cue(++seq, kind, result)]))
  emit("tool_failed", {tool: "look", error: "first failure"})
  emit("tool_completed", {tool: "look"})
  for (let i = 0; i < 6; i++) emit("tool_failed", {tool: "look"})
  emit("tool_started", {tool: "render"})
  assert.deepEqual(card.chapters.map(c => c.seq), [1, 3, 4, 5, 6, 7, 8, 9])
  emit("render_started")
  emit("part_failed", {error: "bad lid"})
  emit("render_failed")
  emit("tool_started", {tool: "look"})
  assert.equal(card.chapters[0].seq, 3)
  assert.ok(card.chapters.some(c => c.seq === 9 && c.awaitingTool))
  emit("tool_failed", {tool: "render"})
  emit("tool_completed", {tool: "look"})
  assert.equal(card.count, 10)
  assert.deepEqual(card.active, [])
})

// @tag spec: "clay.studio_reel.cue_chapters"
test("in-flight ownership survives visibility overflow and releases at settlement or reset", () => {
  const card = new TurnCard("p", "saved-turn")
  let seq = 0
  const emit = (kind, feed) => card.page(page([cue(++seq, kind, {tool: "render"}, feed)]))
  for (let i = 0; i < 9; i++) emit("tool_started", `draft:${i}`)
  assert.equal(card.chapters.length, 8)
  assert.equal(card.active.length, 9)
  emit("render_started", "draft:8")
  emit("part_failed", "draft:8")
  emit("part_completed", "draft:8")
  emit("render_failed", "draft:8")
  assert.equal(card.active.find(c => c.feed === "draft:8").parts, 1)
  emit("tool_failed", "draft:8")
  assert.equal(card.count, 9)
  assert.equal(card.active.length, 8)
  emit("turn_completed", "main")
  assert.deepEqual(card.active, [])
  assert.equal(card.count, 9)
  emit("tool_started", "main")
  card.reset()
  assert.deepEqual(card.active, [])
  assert.deepEqual(card.chapters, [])
  assert.equal(card.count, 0)
})

// @tag spec: "clay.studio_reel.cue_chapters"
test("a long successful tail keeps the earlier failure visible within eight chips", () => {
  const card = new TurnCard("p", "saved-turn")
  card.page(page([cue(1, "tool_started", {tool: "printability"}), cue(2, "tool_failed", {tool: "printability", error: "Missing part"})]))
  for (let i = 3; i < 30; i++) card.page(page([cue(i, "tool_completed", {tool: "look"})]))
  assert.equal(card.chapters.length, 8)
  assert.equal(card.chapters[0].state, "failed")
  assert.equal(card.chapters[0].error, "Missing part")
  assert.deepEqual(card.active, [])
})

// @tag spec: "clay.studio_reel.cue_chapters"
test("reconnect merges historical chapter facts with current geometry in admitted order", () => {
  const rows = [cue(1, "tool_started", {tool: "render"}), cue(2, "tool_failed", {tool: "render", error: "Bad source"}),
    cue(3, "tool_started", {tool: "render"}), cue(4, "part_completed"), cue(5, "tool_completed", {tool: "render"})]
  const live = new TurnCard("p", "saved-turn")
  live.page(page(rows))
  const reload = new TurnCard("p", "saved-turn")
  reload.page({...page(rows, true), cues: rows.slice(3), chapter_cues: rows.slice(0, 3)})
  assert.deepEqual(reload.chapters, live.chapters)
})

// @tag spec: "clay.studio_shell.checked_targets"
test("ending a hover after feed or mesh replacement drops the owned highlight", () => {
  for (const change of [r => r.feed({project_id: "p", feed_id: "draft:d"}), r => r.row.h = "replacement"]) {
    const r = rig()
    assert.ok(r.checks.highlight(r.target))
    change(r)
    r.checks.clear()
    assert.equal(r.viewer.state.selected, null)
    assert.equal(r.calls.filter(([kind]) => kind === "show").length, 0)
  }
})

function assertRecovery(rows, verify) {
  const live = new TurnCard("p", "saved-turn")
  for (const row of rows) live.page(page([row]))
  verify(live)
  for (let split = 0; split <= rows.length; split++) {
    const reload = new TurnCard("p", "saved-turn")
    if (split) {
      const snapshot = {...page(rows.slice(0, split), true),
        cues: rows.slice(0, split).filter(c => c.generation === 2),
        chapter_cues: rows.slice(0, split).filter(c => c.generation !== 2)}
      reload.page(snapshot)
      reload.page({...snapshot, snapshot: false})
    }
    for (const row of rows.slice(split)) {
      reload.page(page([row]))
      reload.page(page([row]))
    }
    assert.equal(reload.count, live.count)
    assert.deepEqual(reload.chapters, live.chapters)
    assert.deepEqual(reload.active, live.active)
    assert.deepEqual(reload.renders, live.renders)
  }
}

// @tag spec: "clay.studio_reel.cue_chapters"
test("interleaved same-feed calls bind renders and reversed tool completions by producer ID", () => {
  for (const feed of ["main", "draft:d"]) {
    const rows = []
    const emit = (kind, call, result = {}, generation = 1) =>
      rows.push({...cue(rows.length + 1, kind, result, feed), tool_call_id: call, generation})
    emit("tool_started", "read", {tool: "scene"})
    emit("tool_started", "first", {tool: "render"})
    emit("tool_started", "second", {tool: "render"})
    emit("tool_started", "measure", {tool: "measure"})
    // Geometry-reading tools can also initiate a render. Tool name is insufficient.
    emit("render_started", "measure")
    emit("part_completed", "measure")
    emit("render_completed", "measure")
    emit("tool_completed", "measure", {tool: "measure"})
    emit("render_started", "first", {}, 2)
    emit("part_failed", "first", {error: "Bad lid"}, 2)
    emit("part_completed", "first", {}, 2)
    emit("render_failed", "first", {}, 2)
    emit("tool_failed", "second", {tool: "render", error: "Cancelled"}, 2)
    emit("tool_failed", "first", {tool: "render"}, 2)
    emit("tool_completed", "read", {tool: "scene"}, 2)
    emit("turn_completed", null, {}, 2)
    assertRecovery(rows, card => {
      assert.equal(card.count, 4)
      assert.deepEqual(card.chapters.map(c => [c.call, c.state, c.parts]), [
        ["read", "done", 0], ["first", "failed", 1], ["second", "failed", 0], ["measure", "done", 1],
      ])
      assert.equal(card.chapters[1].error, "Bad lid")
      assert.equal(card.chapters[2].error, "Cancelled")
    })
  }
})

// @tag spec: "clay.studio_reel.cue_chapters"
test("replay consumers receive the render owner across overlapping calls and page boundaries", () => {
  for (const identified of [true, false]) {
    const rows = [
      cue(1, "tool_started", {tool: "render"}), cue(2, "tool_started", {tool: "measure"}),
      cue(3, "render_started"), cue(4, "part_completed"), cue(5, "render_completed"),
      cue(6, "tool_completed", {tool: "measure"}), cue(7, "tool_completed", {tool: "render"}),
      cue(8, "part_completed"),
    ].map(c => ({...c, tool_call_id: identified ? [2, 6].includes(c.seq) ? "measure" : "build" : null}))
    for (const snapshot of [false, true]) {
      const card = new TurnCard("p", "saved-turn"), owners = []
      const visit = (c, owner) => { if (owner) owners.push([c.seq, owner.seq]) }
      if (snapshot) card.page({...page(rows, true), cues: rows.slice(2), chapter_cues: rows.slice(0, 2)}, visit)
      else for (const c of rows) card.page(page([c]), visit)
      assert.deepEqual(owners, [[1, 1], [2, 2], [3, 1], [4, 1], [5, 1], [6, 2], [7, 1]])
      card.page(page(rows), visit)
      assert.equal(owners.length, 7, "duplicate pages cannot reassign settled results")
    }
  }
})

// @tag spec: "clay.studio_reel.cue_chapters"
test("legacy material after tool completion needs an unambiguous chapter", () => {
  const card = new TurnCard("p", "saved-turn"), owners = []
  const visit = (c, owner) => { if (c.kind === "sheet") owners.push(owner?.seq ?? null) }
  const rows = [
    {...cue(1, "tool_started", {tool: "draw_sheet"}), tool_call_id: "drawing"},
    {...cue(2, "tool_completed", {tool: "draw_sheet"}), tool_call_id: "drawing"},
    cue(3, "sheet"),
    {...cue(4, "tool_started", {tool: "draw_sheet"}), tool_call_id: "next"},
    {...cue(5, "tool_started", {tool: "measure"}), tool_call_id: "measure"},
    cue(6, "sheet"),
    {...cue(7, "tool_completed", {tool: "measure"}), tool_call_id: "measure"},
    cue(8, "sheet"),
    {...cue(9, "sheet"), tool_call_id: "next"},
  ]
  card.page(page(rows), visit)
  assert.deepEqual(owners, [1, null, null, 4])
})

// @tag spec: "clay.studio_reel.cue_chapters"
test("legacy interleaving only borrows an unambiguous render tool chapter", () => {
  const rows = [cue(1, "tool_started", {tool: "scene"}), cue(2, "tool_started", {tool: "render"}),
    cue(3, "render_started"), cue(4, "part_completed"), cue(5, "render_completed"),
    cue(6, "tool_completed", {tool: "render"}), cue(7, "tool_completed", {tool: "scene"})]
  assertRecovery(rows, card => {
    assert.equal(card.count, 2)
    assert.deepEqual(card.chapters.map(c => [c.tool, c.parts]), [["scene", 0], ["render", 1]])
  })
  const ambiguous = [cue(1, "tool_started", {tool: "render"}), cue(2, "tool_started", {tool: "render"}),
    cue(3, "render_started"), cue(4, "part_completed"), cue(5, "turn_completed")]
  assertRecovery(ambiguous, card => {
    assert.equal(card.count, 3)
    assert.deepEqual(card.chapters.map(c => c.parts), [0, 0, 1])
  })
  const successive = [cue(1, "tool_started", {tool: "render"}), cue(2, "render_started"),
    cue(3, "part_completed"), cue(4, "render_completed"),
    {...cue(5, "render_started"), generation: 2}, {...cue(6, "part_completed"), generation: 2},
    {...cue(7, "render_completed"), generation: 2}, {...cue(8, "tool_completed", {tool: "render"}), generation: 2}]
  assertRecovery(successive, card => {
    assert.equal(card.count, 2, "legacy cues cannot identify a second generation's initiating call")
    assert.deepEqual(card.chapters.map(c => [c.state, c.parts]), [["done", 1], ["done", 1]])
  })
})

// @tag spec: "clay.studio_reel.cue_chapters"
test("one identified call owns successive generations while settled generations ignore late parts", () => {
  for (const feed of ["main", "draft:d"]) {
    const rows = []
    const emit = (kind, generation, result = {}) =>
      rows.push({...cue(rows.length + 1, kind, result, feed), generation, tool_call_id: "pin"})
    emit("tool_started", 0, {tool: "pin"})
    for (const generation of [1, 2]) {
      emit("render_started", generation)
      // Old successes and failures cannot change the owner of a newer generation.
      if (generation === 2) {
        emit("part_completed", 1)
        emit("part_failed", 1, {error: "Late failure"})
      }
      emit("part_completed", generation)
      emit("render_completed", generation)
      emit("part_completed", generation)
      emit("part_failed", generation, {error: "Late failure"})
    }
    emit("tool_completed", 2, {tool: "pin"})
    emit("part_completed", 2)
    emit("part_failed", 1, {error: "Late failure"})
    assertRecovery(rows, card => {
      assert.equal(card.count, 1)
      assert.deepEqual(card.chapters.map(c => [c.tool, c.state, c.parts, c.error]), [["pin", "done", 2, undefined]])
      assert.equal(card.renders.get(feed).generation, 2)
      assert.equal(card.renders.get(feed).chapter, null)
    })
  }
})

// @tag spec: "clay.studio_reel.cue_chapters"
test("settled generations ignore late success and failure before and after tool settlement or eviction", () => {
  for (const feed of ["main", "draft:d"]) for (const wrapped of [false, true]) {
    for (const failure of [false, true]) for (const toolSettled of [false, true]) for (const evicted of [false, true]) {
      const rows = []
      const emit = (kind, result = {}, generation = 1) =>
        rows.push({...cue(rows.length + 1, kind, result, feed), generation})
      if (wrapped) emit("tool_started", {tool: "render"})
      emit("render_started")
      emit("part_completed", {id: "lid"})
      emit(failure ? "render_failed" : "render_completed")
      if (wrapped && toolSettled) emit("tool_completed", {tool: "render"})
      if (evicted) for (let i = 0; i < 9; i++) emit("tool_completed", {tool: "scene"})
      // A pending retry must not inherit an old generation's late results.
      if (wrapped) emit("tool_started", {tool: "render"})
      emit("part_completed", {id: "lid"})
      emit("part_failed", {id: "lid", error: "Late failure"})
      if (wrapped && !toolSettled) emit("tool_completed", {tool: "render"})
      emit("render_started", {}, 2)
      emit("part_completed", {id: "fixed"}, 2)
      emit("render_completed", {}, 2)
      if (wrapped) emit("tool_completed", {tool: "render"}, 2)
      emit("turn_completed", {}, 2)
      assertRecovery(rows, card => {
        assert.equal(card.count, evicted ? 11 : 2)
        const first = card.chapters.find(c => c.seq === 1)
        if (first) {
          assert.equal(first.parts, 1)
          assert.equal(first.state, failure ? "failed" : "done")
        }
        assert.equal(card.chapters.at(-1).parts, 1)
        assert.equal(card.chapters.at(-1).state, "done")
        assert.deepEqual(card.active, [])
        assert.equal(card.renders.size, 1)
        assert.equal(card.renders.get(feed).chapter, null)
      })
    }
  }
})
