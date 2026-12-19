// Production signatures, headless desktop/phone. null runs the fake-clock contract.
async page => {
  if (!page) {
    const assert = (await import("node:assert/strict")).default
    const THREE = await import("../node_modules/three/build/three.module.js")
    const {Feed} = await import("../js/viewer/feed.js")
    const {CheckReplay} = await import("../js/studio/check_replay.js")
    const {Stage} = await import("../js/viewer/stage.js")
    const {View} = await import("../js/viewer/view.js")
    const {ROLES} = await import("../js/viewer/objects.js")
    const theme = {roles: Object.fromEntries(Object.keys(ROLES).map(role => [role, new THREE.Color("#61a6a6")])), tint: new THREE.Color("#0c69ce"), agent: new THREE.Color("#611ba7"), fail: new THREE.Color("#d33a3c"), warn: new THREE.Color("#f2ab35")}
    let now = 0, still = false
    const feed = new Feed({}, theme), objects = feed.objects
    feed.id = "main"
    const geometry = new THREE.BoxGeometry(10, 20, 30).toNonIndexed()
    geometry.computeBoundingBox()
    const resource = {geometry, box: geometry.boundingBox.clone(), key: `stl-facets-2:${"a".repeat(64)}`}
    const I = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    const moved = [...I]; moved[3] = 20
    const row = {kind: "object", id: "part", role: "part", url: "/files/g3/part.stl", h: "a".repeat(64), matrix: I}
    objects.arrivals.now = () => now
    objects.arrivals.reduced = () => still
    objects.commit([{...row, ghost: true}], new Map([[row.url, resource]]))
    assert.equal(objects.arrivals.active.size, 0, "ghosts cannot print in")
    objects.commit([row], new Map([[row.url, resource]]))
    const e = objects.get("part")
    objects.pose(0, 0)
    assert.equal(objects.arrivals.active.get("part").duration, 800)
    now = 400
    const material = e.meshes[0].material, base = e.base.toArray(), saved = JSON.stringify(e.row)
    const restore = objects.arrivals.before()
    assert.equal(material.clippingPlanes.length, 2)
    assert.equal(objects.arrivals.active.get("part").plane.constant, 0)
    restore()
    assert.equal(material.clippingPlanes.length, 1)
    assert.deepEqual(e.base.toArray(), base)
    assert.equal(JSON.stringify(e.row), saved)
    now = 800; objects.arrivals.before()()
    assert.equal(objects.arrivals.active.size, 0)
    // Each render can show the last good STL as a ghost until its turn in the queue.
    const content = e.content
    objects.commit([{...row, ghost: true}], new Map([[row.url, resource]]))
    objects.commit([row], new Map([[row.url, resource]]))
    assert.equal(e.content, content, "an unpainted cache hit keeps its meshes and materials")
    assert.equal(objects.arrivals.active.size, 0, "an unchanged part stays whole")
    objects.commit([{...row, ghost: true}], new Map([[row.url, resource]]))
    const replacement = {...resource, key: `stl-facets-2:${"b".repeat(64)}`}
    // No global worker is needed for this local, already loaded resource boundary.
    objects.store = {}
    objects.commit([{...row, url: "/files/g3/edit.stl", h: "b".repeat(64)}], new Map([["/files/g3/edit.stl", replacement]]))
    assert.equal(objects.arrivals.active.get("part").duration, 200)
    assert.equal(objects.arrivals.active.get("part").print, false)
    now = 900
    const undo = objects.arrivals.before()
    assert.equal(objects.get("part").meshes[0].material.opacity, 0.5)
    assert.equal(objects.arrivals.active.get("part").old.children[0].material.opacity, 0.5)
    undo()
    objects.commit([{...row, ghost: true}], new Map([[row.url, resource]]))
    assert.equal(objects.arrivals.active.size, 0, "a pending part cannot keep an unfinished fade")
    objects.commit([row], new Map([[row.url, resource]]))
    assert.equal(objects.arrivals.active.size, 0, "a retry never crossfades the displayed mesh into itself")
    now = 1000; objects.arrivals.before()()
    assert.equal(objects.arrivals.active.size, 0)
    still = true
    objects.commit([row], new Map([[row.url, resource]]))
    assert.equal(objects.arrivals.active.size, 0)
    still = false
    const viewer = {feed, state: feed.state, stage: {}, requestRender() {}}
    const replay = new CheckReplay(viewer, {now: () => now, reduced: () => still})
    const motionRow = {...row, frames: [I, moved], times: [0, 1]}
    objects.commit([motionRow, {...row, id: "fixed"}], new Map([[row.url, resource]]))
    objects.arrivals.clear(); objects.pose(0, 0)
    const data = {version: 1, state: "measured", kind: "fit", times: [0, 1], joints: [], objects: [{id: "part", h: row.h, frames: [I, moved]}, {id: "fixed", h: row.h, frames: [I]}], pairs: [{other: "fixed", part: "part", status: "interferes", worst_t: 1, worst_frames: {fixed: I, part: moved}, collision: {h: row.h}}]}
    const options = {collisions: new Map([[data.pairs[0], {...resource, edges: new THREE.EdgesGeometry(geometry)}]])}
    assert.equal(replay.play(data), false, "a collision without its actual artifact stays unknown")
    const missingCollision = structuredClone(data)
    missingCollision.pairs[0].collision = null
    assert.equal(replay.play(missingCollision), false, "missing collision identity cannot imply measured replay")
    assert.equal(replay.play(data, options), true)
    const original = objects.get("part").group.matrix.clone()
    const checkPose = (at, t, worst) => {
      now = 1000 + at
      const restore = replay.before(feed)
      assert.equal(replay.lastPose.t, t)
      assert.equal(replay.lastPose.worst, worst)
      assert.equal(objects.get("part").group.matrix.elements[12], t * 20)
      assert.equal(replay.active.overlays[0].visible, worst)
      restore()
      assert.ok(objects.get("part").group.matrix.equals(original))
    }
    checkPose(300, 0.5, false); checkPose(600, 1, true); checkPose(899, 1, true); checkPose(1200, 0.5, false)
    now = 2500; replay.before(feed)
    assert.equal(replay.active, null, "1.2s travel plus 300ms worst hold then rest")
    const clean = structuredClone(data)
    clean.pairs[0].status = "ok"; clean.pairs[0].collision = null
    clean.pairs[0].worst_t = 0; clean.pairs[0].worst_frames.part = I
    assert.equal(replay.play(clean), true)
    assert.equal(replay.active.overlays.length, 0, "fixed check cannot retain coral geometry")
    now += 600
    replay.before(feed)()
    assert.equal(replay.lastPose.t, 0.5, "a clean check still swings the full measured range")
    still = true
    replay.before(feed)()
    assert.equal(replay.lastPose.t, 0)
    assert.equal(replay.moving(feed), false)
    const bad = structuredClone(clean); bad.objects[0].h = "c".repeat(64)
    assert.equal(replay.play(bad), false)
    assert.equal(replay.play({...clean, state: "unknown"}), false)
    const changed = structuredClone(clean); changed.objects[0].frames[1][3] = 21
    assert.equal(replay.play(changed), false, "changed motion refuses")
    const seated = [{...row}, {...row, id: "fixed"}]
    objects.commit(seated, new Map([[row.url, resource]])); objects.pose(0, 0)
    const assembly = {version: 1, state: "measured", kind: "assembly", objects: seated.map(o => ({id: o.id, h: row.h, copies: [I]})), frames: {}, joints: [], sequence: {ok: true, steps: [{n: 1, objects: ["part"], direction: [0, 0, -1], distance_mm: 10}]}}
    still = false; now = 0
    assert.equal(replay.play(assembly), true)
    now = 350
    replay.before(feed)()
    assert.equal(replay.lastPose.separation, 1)
    assert.ok(objects.get("part").group.matrix.equals(original))
    now = 700; replay.before(feed)
    assert.equal(replay.active, null)
    const staged = structuredClone(assembly)
    staged.sequence.steps[0].then = {direction: [1, 0, 0], distance_mm: 4}
    assert.equal(replay.play(staged), true)
    now += 175
    const restoreStage = replay.before(feed)
    assert.equal(objects.get("part").group.matrix.elements[12], -4)
    assert.equal(objects.get("part").group.matrix.elements[14], 0, "a staged removal must not cut a diagonal across the measured corner")
    restoreStage()
    const count = geometry.attributes.position.count / 3
    const mask = {version: 1, state: "measured", kind: "printability", objects: [{id: "part", h: row.h}], facet_mask: {mesh_h: row.h, facet_count: count, facets: [4], normals: [[0, -1, 0]], angles_deg: [0], rotate: [0, 0, 0], print_transform: I}}
    assert.equal(replay.play(mask), true)
    assert.deepEqual(Array.from(replay.active.maskGeometry.attributes.position.array), Array.from(geometry.attributes.position.array.slice(36, 45)))
    assert.equal(replay.moving(feed), false)
    const bytes = new TextEncoder().encode(JSON.stringify({version: 1, ...mask.facet_mask}))
    const hash = [...new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))].map(n => n.toString(16).padStart(2, "0")).join("")
    const fetch = globalThis.fetch
    globalThis.fetch = async () => new Response(bytes)
    replay.update({project_id: "g3", feed_id: "main", turn_id: "mask"})
    const target = {project: "g3", feed: "main", url: `/files/g3/${hash}.json`, h: hash, object: "part", print_transform: I}
    try {
      assert.equal(await replay.load(target), true, "saved reports replay their actual hash-verified facet mask")
      assert.equal(replay.active.data.kind, "printability")
      assert.equal(await replay.load({...target, object: "missing"}), false)
      assert.equal(await replay.load({...target, print_transform: moved}), false)
      assert.equal(await replay.load({...target, h: "0".repeat(64)}), false)
    } finally { globalThis.fetch = fetch }
    assert.equal(replay.play(mask, {printTransform: moved}), false)
    const invalid = structuredClone(mask); invalid.facet_mask.facets = [count]
    assert.equal(replay.play(invalid), false)
    assert.equal(replay.play(mask), true)
    objects.get("part").row = {...row, h: "c".repeat(64)}
    replay.before(feed)
    assert.equal(replay.active, null, "a new hash removes an old mask")
    // Use the real stage scheduler with a fake frame clock. Stills must repaint
    // the restored model exactly once when their turn or scope disappears.
    const pending = new Map()
    let frameId = 0
    const noop = () => {}
    const renderer = new Proxy({domElement: Object.assign(new EventTarget(), {setAttribute: noop}), shadowMap: {},
      state: {buffers: Object.fromEntries(["color", "depth", "stencil"].map(k => [k, {setMask: noop, setTest: noop, setClear: noop}]))}},
      {get: (target, key) => target[key] ?? noop})
    const stage = new Stage({prepend: noop}, {renderer, requestFrame: fn => {pending.set(++frameId, fn); return frameId}, cancelFrame: id => pending.delete(id)})
    const view = new View({}, feed)
    stage.bind(view, () => stage.draw(view))
    viewer.stage = stage
    viewer.requestRender = () => stage.requestRender()
    stage.checkReplay = replay
    const before = replay.before.bind(replay)
    replay.before = feed => before(feed, now)
    const tick = () => {
      now += 16
      const batch = [...pending.values()]
      pending.clear()
      batch.forEach(fn => fn())
    }
    for (const kind of ["printability", "fit"]) for (const change of [{turn_id: null}, {project_id: "other"}, {feed_id: "draft"}]) {
      const rows = kind === "fit" ? [motionRow, {...row, id: "fixed"}] : [row]
      objects.commit(rows, new Map([[row.url, resource]]))
      objects.arrivals.clear(); objects.pose(0, 0)
      still = true
      const scope = {project_id: "g3", turn_id: "turn", feed_id: "main"}
      replay.update(scope)
      assert.equal(replay.play(kind === "fit" ? data : mask, options), true)
      tick()
      assert.equal(pending.size, 0, "diagnostic still rests")
      assert.equal(stage.timer, null)
      const frames = stage.frames
      replay.update({...scope, ...change})
      assert.equal(replay.active, null)
      assert.equal(pending.size, 1, `${kind} cleanup requests a repaint for ${JSON.stringify(change)}`)
      replay.clear()
      tick()
      assert.equal(stage.frames - frames, 1, "cleanup repaints the restored model once")
      for (let n = 0; n < 120; n++) tick()
      assert.equal(stage.frames - frames, 1, "no resting frames after cleanup")
      assert.equal(pending.size, 0)
      assert.equal(stage.timer, null)
    }
    still = false
    objects.commit([motionRow, {...row, id: "fixed"}], new Map([[row.url, resource]]))
    objects.arrivals.clear(); objects.pose(0, 0)
    assert.equal(replay.play(clean), true)
    now += 1500
    tick()
    assert.equal(replay.active, null)
    assert.equal(pending.size, 0, "expiry inside a draw needs no extra repaint")
    assert.equal(stage.timer, null)
    const presence = feed.presence
    presence.reduced = () => still
    feed.state.rendering = feed.state.hasContent = true
    feed.sweepStart = 0
    still = false
    assert.equal(presence.before(0), true)
    assert.equal(presence.rimMoving, true)
    assert.equal(objects.outlines.size, 2)
    objects.commit([{...motionRow, ghost: true}, {...row, id: "fixed"}], new Map([[row.url, resource]]))
    presence.before(100)
    assert.deepEqual([...objects.outlines.keys()], ["object:fixed"])
    presence.before(15_000)
    assert.equal(presence.rimMoving, false)
    assert.equal(presence.bandMoving, true)
    assert.equal(presence.before(30_000), false)
    assert.equal(presence.before(60_000), false)
    feed.state.rendering = false
    for (const time of [60_001, 60_002]) {
      assert.equal(presence.before(time), false)
      assert.equal(objects.outlines.size, 0)
    }
    still = true
    feed.state.rendering = true
    presence.clear()
    assert.equal(presence.before(0), false)
    stage.destroy(); geometry.dispose()
    console.log("G3 production signatures passed")
    return
  }

  const results = [], errors = []
  const check = (name, ok, detail) => results.push({name, ok: !!ok, detail})
  page.on("pageerror", error => errors.push(error.message))
  await page.waitForFunction(() => window.viewerTest?.hook?.director?.replay)
  const base = page.url().split("/").slice(0, 3).join("/")
  const bundle = await page.request.get(`${base}/fixtures/g3.json`).then(r => r.json())
  const assets = Object.assign({}, ...Object.values(bundle).map(phase => phase.assets))
  await page.context().route("**/files/**", async route => {
    const key = route.request().url().replace(/^https?:\/\/[^/]+/, "")
    const name = assets[key]
    if (!name) return route.fulfill({status: 404, body: "Missing fixture"})
    const response = await page.request.get(`${base}/fixtures/${name}`)
    await route.fulfill({response})
  })
  const device = page.viewportSize().width < 500 ? "phone" : "desktop"
  const dir = "/tmp/clay-signatures"
  const show = async (phase, turn) => {
    await page.evaluate(async ({phase, turn}) => {
      const state = {project_id: phase.project, turn_id: turn, feed_id: "main", running: true, held: true}
      await viewerTest.push("studio:state", state)
      await viewerTest.push("viewer:scene", phase.manifest)
      const v = viewerTest.viewer()
      v.fit(null, undefined, {animate: false})
      await v.stage.checkReplay.load({project: phase.project, feed: "main", url: phase.url})
    }, {phase, turn})
  }
  for (const theme of ["light", "dark"]) {
    await page.evaluate(theme => { document.documentElement.dataset.theme = theme }, theme)
    await page.screenshot({path: `${dir}/${device}-${theme}-before.png`})
    await page.evaluate(async phase => {
      const state = {project_id: phase.project, turn_id: "arrival", feed_id: "main", running: true, held: true}
      viewerTest.push("studio:state", state)
      await viewerTest.push("viewer:scene", {version: 1, objects: [], collisions: []})
      await viewerTest.push("viewer:scene", {...phase.manifest, collisions: []})
    }, bundle.fail)
    check(`${theme}: real published STL prints in`, await page.evaluate(() => viewerTest.viewer().objects.arrivals.active.get("base")?.print === true))
    await page.screenshot({path: `${dir}/${device}-${theme}-arrival.png`})
    await page.waitForFunction(() => viewerTest.viewer().objects.arrivals.active.size === 0)
    check(`${theme}: arrival returns to rest`, await page.evaluate(() => viewerTest.viewer().stage.checkReplay.active === null))
    await show(bundle.fail, `${theme}-fail`)
    check(`${theme}: measured failure admitted`, await page.evaluate(() => viewerTest.viewer().stage.checkReplay.active?.data.kind === "fit"))
    await page.waitForFunction(() => { const r = viewerTest.viewer().stage.checkReplay; return r.active && r.lastPose?.worst })
    check(`${theme}: exact measured worst pose and contour`, await page.evaluate(() => {
      const r = viewerTest.viewer().stage.checkReplay, a = r.active
      return a.pair.status === "interferes" && a.overlays.length === 1 && a.overlays[0].visible && a.overlays[0].children[0].isLineSegments && r.lastPose.t === a.pair.worst_t
    }))
    await page.screenshot({path: `${dir}/${device}-${theme}-worst.png`})
    await page.evaluate(() => viewerTest.viewer().renderer.domElement.style.filter = "grayscale(1)")
    await page.screenshot({path: `${dir}/${device}-${theme}-grayscale.png`})
    await page.evaluate(() => viewerTest.viewer().renderer.domElement.style.filter = "")
    await page.waitForFunction(() => !viewerTest.viewer().stage.checkReplay.active)
    check(`${theme}: failure finishes without saved pose changes`, await page.evaluate(() => viewerTest.viewer().objects.list().every(e => JSON.stringify(e.row.matrix) === JSON.stringify(e.base.clone().transpose().toArray()))))
    await show(bundle.clean, `${theme}-clean`)
    check(`${theme}: fix replays clean without the previous collision`, await page.evaluate(() => viewerTest.viewer().stage.checkReplay.active?.pair.status === "ok" && viewerTest.viewer().stage.checkReplay.active.overlays.length === 0))
    await page.screenshot({path: `${dir}/${device}-${theme}-clean.png`})
    await show(bundle.assembly, `${theme}-assembly`)
    check(`${theme}: solver assembly order admitted`, await page.evaluate(() => viewerTest.viewer().stage.checkReplay.active?.data.sequence.ok))
    await page.screenshot({path: `${dir}/${device}-${theme}-assembly.png`})
    await show(bundle.mask, `${theme}-mask`)
    check(`${theme}: exact rotated facet mask admitted`, await page.evaluate(() => viewerTest.viewer().stage.checkReplay.active?.data.kind === "printability"))
    check(`${theme}: angle and return control remain readable above the caption`, await page.locator("#viewer-check-replay").evaluate(el => {
      const caption = document.getElementById("studio-caption").getBoundingClientRect()
      return /overhang up to \d+°/.test(el.textContent) && el.textContent.includes("Back to model") && el.getBoundingClientRect().bottom < caption.top
    }))
    check(`${theme}: mask contains exactly measured original facets`, await page.evaluate(() => {
      const a = viewerTest.viewer().stage.checkReplay.active
      return a.maskGeometry.attributes.position.count === a.data.facet_mask.facets.length * 3
    }))
    check(`${theme}: replay label clears shell chrome after the turn caption disappears`, await page.evaluate(() => {
      const v = viewerTest.viewer(), caption = document.getElementById("studio-caption"), hidden = caption.hidden
      caption.hidden = true
      v.stage.checkReplay.placeLabel()
      const root = v.root.getBoundingClientRect(), safe = v.freeRect()
      const bottom = root.top + root.height * (1 - (safe.cy - safe.h) / 2)
      const visible = v.stage.checkReplay.hud.getBoundingClientRect().bottom < bottom
      caption.hidden = hidden
      v.stage.checkReplay.placeLabel()
      return visible
    }))
    await page.screenshot({path: `${dir}/${device}-${theme}-mask.png`})
    await page.emulateMedia({reducedMotion: "reduce"})
    await page.waitForFunction(() => viewerTest.viewer().reduceMotion.matches)
    await show(bundle.fail, `${theme}-still`)
    await page.waitForFunction(() => { const r = viewerTest.viewer().stage.checkReplay; return r.active && r.lastPose?.worst })
    check(`${theme}: reduced motion holds the exact diagnostic pose`, await page.evaluate(() => { const r = viewerTest.viewer().stage.checkReplay; return r.active && !r.moving(viewerTest.viewer().feed) && r.lastPose.t === r.active.pair.worst_t }))
    await page.screenshot({path: `${dir}/${device}-${theme}-reduced.png`})
    const rest = await page.evaluate(async () => {
      const v = viewerTest.viewer()
      await new Promise(resolve => setTimeout(resolve, 2200))
      const before = [v.stage.frames, v.stage.callbacks]
      await new Promise(resolve => setTimeout(resolve, 1000))
      return [v.stage.frames - before[0], v.stage.callbacks - before[1]]
    })
    check(`${theme}: diagnostic still requests zero resting frames`, rest.every(n => n === 0), rest)
    await page.evaluate(() => { viewerTest.viewer().stage.checkReplay.clear(); viewerTest.viewer().requestRender() })
    await page.emulateMedia({reducedMotion: "no-preference"})
    check(`${theme}: stale hash refuses the overlay`, await page.evaluate(data => {
      data.objects[0].h = "0".repeat(64)
      return !viewerTest.viewer().stage.checkReplay.play(data)
    }, bundle.mask.data))
    check(`${theme}: unknown inputs refuse animation`, await page.evaluate(() => !viewerTest.viewer().stage.checkReplay.play({state: "unknown"})))
    await page.evaluate(() => { viewerTest.viewer().stage.checkReplay.clear(); viewerTest.viewer().requestRender() })
    check(`${theme}: one stage renderer`, await page.locator("#viewer canvas").count() === 1)
    check(`${theme}: no runtime errors`, errors.length === 0, errors)
  }
  await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.stage.checkReplay.clear(); v.cancelCamera(); v.setRendering(true)
    v.pulseUntil = 0; v.changedPulse = null
    window.g3Presence = {start: performance.now(), frames: v.stage.frames, callbacks: v.stage.callbacks}
  })
  // A real sixty-second held job, sampled externally without a measuring RAF.
  await page.waitForTimeout(10_100)
  check("presence rim freezes after ten seconds", await page.evaluate(() => viewerTest.viewer().feed.presence.rimMoving === false))
  await page.waitForTimeout(20_200)
  const stopped = await page.evaluate(() => {
    const v = viewerTest.viewer()
    return {frames: v.stage.frames, callbacks: v.stage.callbacks, elapsed: performance.now() - g3Presence.start, moving: v.feed.presence.bandMoving}
  })
  const cadence = await page.evaluate(stopped => ({callbacks: stopped.callbacks - g3Presence.callbacks, elapsed: stopped.elapsed}), stopped)
  check("presence stays within thirty frames per second", cadence.callbacks <= cadence.elapsed * 30 / 1000 + 2, cadence)
  check("presence band freezes after thirty seconds", stopped.moving === false)
  await page.waitForTimeout(30_000)
  check("held render stays at zero frames through sixty seconds", await page.evaluate(stopped => {
    const v = viewerTest.viewer()
    return v.stage.frames === stopped.frames && v.stage.callbacks === stopped.callbacks
  }, stopped))
  await page.evaluate(() => viewerTest.viewer().setRendering(false))
  if (results.some(r => !r.ok)) throw new Error(JSON.stringify(results.filter(r => !r.ok)))
  return results
}
