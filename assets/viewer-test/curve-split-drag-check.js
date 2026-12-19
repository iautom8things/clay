// Run with playwright-cli run-code against the viewer test page.
// 8 checks: make viewer-check CHECK=curve-split-drag DEVICE=desktop fails when fewer pass.
async page => {
  const results = []
  const check = (name, ok, detail) => results.push({name, ok, detail})
  const root = page.url().replace(/[?#].*$/, "")
  await page.goto(`${root}?scene=split`)
  await page.waitForFunction(() => window.viewerTest && !viewerTest.viewer().state.loading && viewerTest.viewer().state.count === 1)
  const facts = await page.evaluate(() => fetch("fixtures/split-facts.json").then(r => r.json()))
  const open = async (method, curve = [], seeds = []) => {
    await page.evaluate(([method, curve, seeds]) => {
      viewerTest.push("viewer:curve_split", {on: false})
      viewerTest.push("viewer:curve_split", {on: true, object: "figure", step: "mark", method, sign: "take", snap: true, params: {}, busy: false, curve, seeds})
    }, [method, curve, seeds])
    await page.waitForFunction(() => !!viewerTest.viewer().split.prep)
    await page.evaluate(async () => {
      const v = viewerTest.viewer()
      while (v.tween || v.frame) await viewerTest.frame()
    })
  }
  const faceCamera = at => page.evaluate(at => {
    const v = viewerTest.viewer(), s = v.split, {THREE, parts} = viewerTest
    const hit = parts.closest(s.prep.bvh, s.prep.position, at)
    const P = s.prep.position, f = hit.face
    const a = new THREE.Vector3(...P.slice(9 * f, 9 * f + 3))
    const b = new THREE.Vector3(...P.slice(9 * f + 3, 9 * f + 6))
    const c = new THREE.Vector3(...P.slice(9 * f + 6, 9 * f + 9))
    const n = b.sub(a).cross(c.sub(a)).normalize().transformDirection(s.mesh.matrixWorld)
    const target = new THREE.Vector3(...at).applyMatrix4(s.mesh.matrixWorld)
    v.tween = null
    v.controls.target.copy(target)
    v.camera.position.copy(target).addScaledVector(n, 70)
    v.controls.update()
    v.renderFrame()
  }, at)

  const loop = [[-5, -10, 45], [5, -10, 45], [5, -10, 55], [-5, -10, 55]]
  for (const frames of [false, true]) {
    await open("draw", [loop])
    await faceCamera(loop[0])
    const point = await page.evaluate(async frames => {
      const s = viewerTest.viewer().split
      const el = [...s.handles.children].find(e => e.item?.loop === 0 && e.item?.index === 0)
      const r = el.getBoundingClientRect(), from = [r.x + r.width / 2, r.y + r.height / 2]
      const before = JSON.stringify(s.curve()), beforePoint = s.curve()[0][0]
      const g = s.prep.g
      const targets = [[20, 0], [20, 20]].map(([dx, dy]) => {
        const at = [from[0] + dx, from[1] + dy], hit = s.hitAt(...at)
        if (!hit) return null
        const corners = Array.from(g.ids.slice(3 * hit.face, 3 * hit.face + 3), v => Array.from(g.V.slice(3 * v, 3 * v + 3)))
        const distance = p => p.reduce((d, n, i) => d + (n - hit.point[i]) ** 2, 0)
        return {at, point: corners.sort((a, b) => distance(a) - distance(b))[0]}
      })
      if (targets.some(t => !t)) return {setup: false}
      const target = targets[1]
      const history = s.history.length
      await s.flush()
      const sentBefore = viewerTest.pushes.length
      // With frames=false, the events run before a queued animation frame.
      const finger = viewerTest.finger(...from)
      const targetMatched = el.contains(finger.target)
      if (frames) {
        finger.move(...targets[0].at)
        await viewerTest.frame()
      }
      finger.move(...target.at)
      const queued = !!s.drag?.frame
      if (frames) await viewerTest.frame()
      finger.up(...target.at)
      const after = s.curve()[0][0], entries = s.history.length - history
      await s.flush()
      const sentPoint = viewerTest.pushes.slice(sentBefore).filter(p => p.event === "viewer:curve_split_mark").at(-1)?.payload.curve[0][0]
      const sent = !!sentPoint && Math.hypot(...sentPoint.map((n, i) => n - target.point[i])) < 0.0001
      s.undo()
      return {setup: targetMatched, queued, before: beforePoint, expected: target.point, after, sent, entries, undone: JSON.stringify(s.curve()) === before}
    }, frames)
    check(`${frames ? "a multi-frame" : "a fast"} point drag applies the drop and one Undo restores it`, point.setup && point.queued && point.sent && Math.hypot(...point.after.map((n, i) => n - point.expected[i])) < 0.0001 && JSON.stringify(point.after) !== JSON.stringify(point.before) && point.entries === 1 && point.undone, point)
  }

  // A short move that stays on the same mesh corner must not consume Undo.
  await open("draw", [loop])
  await faceCamera(loop[0])
  const noop = await page.evaluate(() => {
    const s = viewerTest.viewer().split
    const el = [...s.handles.children].find(e => e.item?.loop === 0 && e.item?.index === 0)
    const r = el.getBoundingClientRect(), at = [r.x + r.width / 2, r.y + r.height / 2]
    const geometry = () => JSON.stringify(s.loops.map(l => ({closed: l.closed, points: l.points.map(p => Array.from(s.prep.g.V.slice(3 * p.v, 3 * p.v + 3))), path: l.path.map(v => Array.from(s.prep.g.V.slice(3 * v, 3 * v + 3)))})))
    const history = s.history.length, before = geometry()
    const finger = viewerTest.finger(...at)
    const targetMatched = el.contains(finger.target)
    finger.move(at[0] + 20, at[1])
    finger.up(...at)
    const unchanged = geometry() === before, entries = s.history.length - history
    s.undo()
    return {targetMatched, unchanged, entries, undone: geometry() === before}
  })
  check("a drag released back on its corner does not consume Undo", noop.targetMatched && noop.unchanged && noop.entries === 0 && noop.undone, noop)

  for (const keep of [false, true]) {
    await open("tap", [], [{at: facts.forearm, keep}])
    await faceCamera(facts.forearm)
    const seed = await page.evaluate(async () => {
      const s = viewerTest.viewer().split
      const el = [...s.handles.children].find(e => e.item?.seed != null)
      const r = el.getBoundingClientRect(), from = [r.x + r.width / 2, r.y + r.height / 2]
      const before = s.seeds[0].at, history = s.history.length
      let to
      for (const dx of [25, -25, 40, -40]) {
        const at = [from[0] + dx, from[1]], hit = s.hitAt(...at)
        if (hit) { to = {at, point: hit.point}; break }
      }
      if (!to) return {setup: false}
      await s.flush()
      const sentBefore = viewerTest.pushes.length
      const finger = viewerTest.finger(...from)
      const targetMatched = el.contains(finger.target)
      finger.move(...to.at)
      finger.up(...to.at)
      const after = s.seeds[0].at, entries = s.history.length - history
      await s.flush()
      const sentPoint = viewerTest.pushes.slice(sentBefore).filter(p => p.event === "viewer:curve_split_mark").at(-1)?.payload.seeds[0].at
      const sent = !!sentPoint && Math.hypot(...sentPoint.map((n, i) => n - to.point[i])) < 0.0001
      s.undo()
      return {setup: targetMatched, before, after, expected: to.point, sent, entries, undone: s.seeds[0].at}
    })
    check(`a fast ${keep ? "keep" : "take"} seed drag applies its drop and one Undo restores it`, seed.setup && seed.sent && JSON.stringify(seed.after) === JSON.stringify(seed.expected) && JSON.stringify(seed.after) !== JSON.stringify(seed.before) && seed.entries === 1 && JSON.stringify(seed.undone) === JSON.stringify(seed.before), seed)
  }

  await open("tap")
  await faceCamera(facts.forearm)
  const seedNoop = await page.evaluate(async at => {
    const v = viewerTest.viewer(), s = v.split, r = v.root.getBoundingClientRect(), p = s.screen(at)
    const from = [r.left + p.x, r.top + p.y]
    s.tap(...from, {})
    await viewerTest.frame()
    const el = [...s.handles.children].find(e => e.item?.seed != null)
    const before = JSON.stringify(s.seeds), history = s.history.length
    const finger = viewerTest.finger(...from)
    const targetMatched = el?.contains(finger.target)
    finger.move(from[0] + 20, from[1])
    finger.up(...from)
    const unchanged = JSON.stringify(s.seeds) === before, entries = s.history.length - history
    s.undo()
    return {targetMatched, unchanged, entries, undone: s.seeds.length === 0}
  }, facts.forearm)
  check("a seed drag released back at its starting hit does not consume Undo", seedNoop.targetMatched && seedNoop.unchanged && seedNoop.entries === 0 && seedNoop.undone, seedNoop)

  // Three points of an open front-face curve. Moving its endpoint back past the
  // preceding segment doubles back, which the real route validator refuses.
  for (const changed of [false, true]) {
    await open("draw")
    await faceCamera([0, -10, 50])
    const rejected = await page.evaluate(async changed => {
      const s = viewerTest.viewer().split, v = viewerTest.viewer()
      const r = v.root.getBoundingClientRect()
      const screen = at => { const p = s.screen(at); return [r.left + p.x, r.top + p.y] }
      const geometry = () => JSON.stringify(s.loops.map(l => ({closed: l.closed, points: l.points.map(p => Array.from(s.prep.g.V.slice(3 * p.v, 3 * p.v + 3))), path: l.path.map(v => Array.from(s.prep.g.V.slice(3 * v, 3 * v + 3)))})))
      let previous
      for (const at of [[-5, -10, 45], [5, -10, 45], [5, -10, 55]]) {
        previous = geometry()
        s.tap(...screen(at), {})
      }
      const l = s.loops[0]
      if (l?.points.length !== 3) return {setup: false, points: l?.points.length}
      const el = [...s.handles.children].find(e => e.item?.loop === 0 && e.item?.index === 2)
      const rect = el.getBoundingClientRect(), from = [rect.x + rect.width / 2, rect.y + rect.height / 2]
      const to = screen([-5, -10, 45]), before = geometry(), history = s.history.length
      v.set({notice: null})
      const finger = viewerTest.finger(...from)
      if (changed) {
        finger.move(...screen([6, -10, 56]))
        await viewerTest.frame()
      }
      const lastValid = geometry(), moved = lastValid !== before
      finger.move(...to)
      finger.up(...to)
      const unchanged = geometry() === lastValid, entries = s.history.length - history, notice = v.state.notice
      s.undo()
      return {setup: true, moved, unchanged, entries, notice, undone: geometry() === (changed ? before : previous)}
    }, changed)
    check(`a refused point drop ${changed ? "keeps the last valid position and one Undo" : "leaves the marking and Undo unchanged"}`, rejected.setup && rejected.moved === changed && rejected.unchanged && rejected.entries === (changed ? 1 : 0) && rejected.undone && /cross|back/i.test(rejected.notice || ""), rejected)
  }
  console.log(results.map(r => `${r.ok ? "PASS" : "FAIL"} ${r.name}: ${JSON.stringify(r.detail)}`).join("\n"))
  if (results.some(r => !r.ok)) throw new Error(`Curve split drag regressions failed: ${JSON.stringify(results)}`)
  return results
}
