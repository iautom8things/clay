// Curve split in the viewer (split-DESIGN 8.3), on the split scene (make_split_fixtures.py):
// a capsule figure whose right arm touches the torso at the elbow and the leg at the fist.
// Run on a phone (iphone-webkit.json, ?frame=phone) and on a desktop; check 12 loads the
// heavy scene. Prints a PASS or FAIL line per check.
// 15 checks on either device: make viewer-check CHECK=curve-split DEVICE=phone|desktop fails when fewer pass.
async page => {
  const results = []
  const check = (name, ok, detail = {}) => results.push(`${ok ? "PASS" : "FAIL"}  ${name}  ${JSON.stringify(detail)}`)
  const errors = []
  page.on("pageerror", e => errors.push(e.message))
  const root = page.url().replace(/[?#].*$/, "")
  const touch = await page.evaluate(() => matchMedia("(pointer: coarse)").matches)
  const frame = touch ? "&frame=phone" : ""
  const tap = (x, y) => (touch ? page.touchscreen.tap(x, y) : page.mouse.click(x, y))
  const load = async scene => {
    await page.goto(`${root}?scene=${scene}${frame}`)
    await page.waitForFunction(() => window.viewerTest && viewerTest.viewer().state.count >= 1 && !viewerTest.viewer().state.loading && !viewerTest.viewer().tween, null, {timeout: 60000})
  }
  const settle = () =>
    page.evaluate(async () => {
      const v = viewerTest.viewer()
      for (let i = 0; i < 200 && (v.tween || v.frame || v.split.slide); i++) await viewerTest.frame()
    })
  const pushes = name => page.evaluate(n => viewerTest.pushes.filter(p => p.event === n).map(p => p.payload), name)
  // Points of the part on screen: aim the camera at a point of the part from along its
  // surface normal (or near it, where the part itself is in the way), then where it lands,
  // in client px.
  const aim = (at, distance = 70) =>
    page.evaluate(
      ([at, distance]) => {
        const v = viewerTest.viewer()
        const {THREE, parts} = viewerTest
        const s = v.split
        const hit = parts.closest(s.prep.bvh, s.prep.position, at)
        const f = hit.face, P = s.prep.position
        const a = new THREE.Vector3(P[9 * f], P[9 * f + 1], P[9 * f + 2]), b = new THREE.Vector3(P[9 * f + 3], P[9 * f + 4], P[9 * f + 5]), c = new THREE.Vector3(P[9 * f + 6], P[9 * f + 7], P[9 * f + 8])
        const n = b.clone().sub(a).cross(c.clone().sub(a)).normalize()
        const m = s.mesh.matrixWorld
        const local = new THREE.Vector3(...hit.point)
        const world = local.clone().applyMatrix4(m)
        const r = v.root.getBoundingClientRect()
        let best = null
        for (const tilt of [[0, 0, 0.25], [0, 0, 0], [0, -0.6, 0.3], [0, 0.6, 0.3], [0, 0, 0.8], [0, -0.6, -0.3], [0, 0.6, -0.3], [0.6, 0, 0.3], [-0.6, 0, 0.3]]) {
          const dir = n.clone().add(new THREE.Vector3(...tilt)).normalize().transformDirection(m)
          v.tween = null
          v.controls.target.copy(world)
          v.camera.position.copy(world).addScaledVector(dir, distance)
          v.controls.update()
          v.renderFrame()
          const p = s.screen(hit.point)
          const x = Math.round(r.left + p.x), y = Math.round(r.top + p.y)
          const got = s.hitAt(x, y)
          const off = got ? new THREE.Vector3(...got.point).distanceTo(local) : Infinity
          if (!best || off < best.off) best = {x, y, face: f, off, tilt}
          if (off < 0.15) break
        }
        if (best.off >= 0.15) {
          v.controls.target.copy(world)
          v.camera.position.copy(world).addScaledVector(n.clone().add(new THREE.Vector3(...best.tilt)).normalize().transformDirection(m), distance)
          v.controls.update()
          v.renderFrame()
        }
        return best
      },
      [at, distance],
    )
  const mark = () => page.evaluate(() => viewerTest.pushes.filter(p => p.event === "viewer:curve_split_mark").at(-1)?.payload || null)
  const flushMark = () => page.evaluate(() => viewerTest.viewer().split.flush())
  // viewer:curve_split as the server sends it; `command` runs once per nonce n.
  const push = ({command, ...payload}, n) =>
    page.evaluate(([p, command, n]) => viewerTest.push("viewer:curve_split", {on: true, object: "figure", step: "mark", method: "tap", sign: "take", snap: true, params: {}, busy: false, ...p, command: n ? {name: command, n} : null}), [payload, command, n])
  let nonce = 1

  await load("split")
  const facts = await page.evaluate(() => fetch("fixtures/split-facts.json").then(r => r.json()))
  await page.evaluate(async () => {
    const buf = await fetch("fixtures/split/labels.bin").then(r => r.arrayBuffer())
    window.splitLabels = new Uint8Array(buf)
  })
  const ARM = facts.parts.indexOf("arm_r"), TORSO = facts.parts.indexOf("torso")

  // 1. Preparing shows, then clears.
  const t0 = Date.now()
  await push({seeds: [], curve: []})
  const noteAtOnce = await page.evaluate(() => viewerTest.viewer().state.notice)
  await page.waitForFunction(() => !!viewerTest.viewer().split.prep, null, {timeout: 20000})
  await settle()
  const after = await page.evaluate(() => ({notice: viewerTest.viewer().state.notice, ms: viewerTest.viewer().split.prep.ms, mode: viewerTest.viewer().modeOn, row: !document.getElementById("viewer-split-row").hidden}))
  check("1 preparing note shows, then clears", ["Loading Curve split…", "Preparing…"].includes(noteAtOnce) && after.notice == null && after.mode === "split" && after.row, {noteAtOnce, ...after, wall: Date.now() - t0})

  // 2. A real tap on the forearm takes the arm, with the seam all the way round.
  let p = await aim(facts.forearm)
  await tap(p.x, p.y)
  await page.waitForTimeout(80)
  const tapped = await page.evaluate(
    ([ARM]) => {
      const s = viewerTest.viewer().split
      const L = window.splitLabels
      let piece = 0, arm = 0, armAll = 0
      for (let f = 0; f < L.length; f++) {
        if (L[f] === ARM) armAll++
        if (!s.mask?.[f]) continue
        piece++
        if (L[f] === ARM) arm++
      }
      // Every seam endpoint is shared by an even number of segments: a closed loop.
      const geo = s.seam.objects[0].geometry
      const start = geo.attributes.instanceStart, end = geo.attributes.instanceEnd
      const deg = new Map()
      const key = (a, i) => [a.getX(i), a.getY(i), a.getZ(i)].map(x => x.toFixed(3)).join()
      for (let i = 0; i < start.count; i++) for (const k of [key(start, i), key(end, i)]) deg.set(k, (deg.get(k) || 0) + 1)
      const odd = [...deg.values()].filter(d => d % 2).length
      return {seeds: s.seeds.length, piece, precision: arm / Math.max(1, piece), recall: arm / armAll, segments: start.count, odd, visible: s.seam.objects[0].visible && s.film.visible}
    },
    [ARM],
  )
  check("2 a tap on the arm tints arm faces only, seam closed", tapped.seeds === 1 && tapped.precision >= 0.97 && tapped.recall >= 0.8 && tapped.segments > 20 && tapped.odd === 0 && tapped.visible, tapped)

  // 3. A long press on the torso keeps it: the piece shrinks or stays.
  const before3 = await page.evaluate(() => viewerTest.viewer().split.info?.count || 0)
  p = await aim([0, -11, 50])
  await page.evaluate(async ([x, y]) => {
    const f = viewerTest.finger(x, y)
    await viewerTest.sleep(750)
    f.up(x, y)
  }, [p.x, p.y])
  await page.waitForTimeout(50)
  const kept = await page.evaluate(() => {
    const s = viewerTest.viewer().split
    return {seeds: s.seeds.map(x => x.keep), count: s.info?.count || 0, badge: document.querySelector('.cv-split-handle[data-kind="keep"]') != null}
  })
  check("3 a long press keeps; the piece shrinks or stays", kept.seeds.length === 2 && kept.seeds[1] === true && kept.count <= before3 && kept.badge, {before: before3, ...kept})

  // 4. Smaller and Bigger step the piece's area monotonically.
  const area = () => page.evaluate(() => viewerTest.viewer().split.info?.count || 0)
  const a0 = await area()
  await push({command: "smaller"}, nonce++)
  const a1 = await area()
  await push({command: "bigger"}, nonce++)
  await push({command: "bigger"}, nonce++)
  const a2 = await area()
  check("4 smaller / bigger change the piece monotonically", a1 <= a0 && a2 >= a0 && (a1 < a0 || a2 > a0), {start: a0, smaller: a1, bigger: a2})

  // 9a. Idle in step 1 draws nothing.
  await settle()
  const idle1 = await page.evaluate(() => viewerTest.measure(() => viewerTest.sleep(1500)))

  // 10a. Dark theme repaints the seam, the piece and the badges.
  await aim(facts.forearm)
  await page.evaluate(() => viewerTest.frame())
  const theme1 = await page.evaluate(async () => {
    const s = viewerTest.viewer().split
    const dot = () => document.querySelector('.cv-split-handle:is([data-kind="take"], [data-kind="keep"]):not([hidden]) .cv-split-dot')
    const was = getComputedStyle(dot()).backgroundColor
    document.documentElement.dataset.theme = "dark"
    await viewerTest.frame()
    const t = viewerTest.viewer().theme
    const ok = s.seam.objects[0].material.color.equals(t.tint) && s.film.material.color.equals(t.tint)
    const now = getComputedStyle(dot()).backgroundColor
    document.documentElement.dataset.theme = "light"
    await viewerTest.frame()
    return {ok, badge: [was, now]}
  })

  // 5. Draw: four points round the shoulder, each a vertex on the mesh; tapping the first
  // closes the curve, which still holds on at the elbow and the fist.
  await push({method: "draw", seeds: [], curve: []})
  await page.evaluate(() => viewerTest.push("viewer:curve_split", {on: true, object: "figure", step: "mark", method: "draw", sign: "take", snap: true, params: {}, busy: false, command: {name: "clear", n: 900}}))
  for (const at of facts.shoulder) {
    p = await aim(at)
    await tap(p.x, p.y)
    await page.waitForFunction(n => viewerTest.viewer().split.loops[0]?.points.length === n, facts.shoulder.indexOf(at) + 1, {timeout: 5000}).catch(() => {})
  }
  const drawn = await page.evaluate(() => {
    const s = viewerTest.viewer().split
    const l = s.loops[0]
    const {parts} = viewerTest
    let far = 0
    for (const v of l?.path || []) {
      const at = [s.prep.g.V[3 * v], s.prep.g.V[3 * v + 1], s.prep.g.V[3 * v + 2]]
      far = Math.max(far, parts.closest(s.prep.bvh, s.prep.position, at).d)
    }
    return {points: l?.points.length, path: l?.path.length, far, closed: l?.closed, at: l?.points.map(p => [0, 1, 2].map(k => s.prep.g.V[3 * p.v + k]))}
  })
  await flushMark()
  const m4 = await mark()
  p = await aim(facts.shoulder[0])
  await tap(p.x + 4, p.y + 3)
  await page.waitForTimeout(50)
  await flushMark()
  const closed = await page.evaluate(() => {
    const s = viewerTest.viewer().split
    return {closed: s.loops[0]?.closed, attached: s.attached, held: !!document.querySelector('.cv-split-handle[data-kind="held"]'), note: document.querySelector("#viewer-split-row .cv-note").textContent}
  })
  const m5 = await mark()
  check("5 draw: points on the mesh, the panel hears each, the first closes, still attached", drawn.points === 4 && drawn.far <= 0.05 && closed.closed && closed.attached > 0 && m5?.attached > 0 && m5?.closed && m5.curve[0]?.length === 4 && m5.drawing === 0 && m4?.drawing === 4 && m4.curve.length === 0 && closed.held, {...drawn, at: undefined, ...closed, drawing: m4 && {drawing: m4.drawing, curve: m4.curve.length}, payload: m5 && {closed: m5.closed, attached: m5.attached, points: m5.curve[0]?.length, drawing: m5.drawing}})

  // 6. A crossing order is refused with the text: a bowtie on the torso's front.
  await page.evaluate(() => viewerTest.push("viewer:curve_split", {on: true, object: "figure", step: "mark", method: "draw", sign: "take", snap: true, params: {}, busy: false, command: {name: "clear", n: 901}}))
  const bowtie = [[-5, -9.8, 45], [5, -9.8, 55], [5, -9.8, 45], [-5, -9.8, 55]]
  const front = await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.tween = null
    const m = v.split.mesh.matrixWorld
    const target = new viewerTest.THREE.Vector3(0, -10, 50).applyMatrix4(m)
    v.controls.target.copy(target)
    v.camera.position.copy(target).add(new viewerTest.THREE.Vector3(0, -90, 0))
    v.controls.update()
    v.renderFrame()
    return true
  })
  let refusal = null
  for (const at of bowtie) {
    const q = await page.evaluate(at => {
      const v = viewerTest.viewer()
      const r = v.root.getBoundingClientRect()
      const s = v.split.screen(at)
      return {x: r.left + s.x, y: r.top + s.y}
    }, at)
    await tap(q.x, q.y)
    await page.waitForTimeout(60)
    refusal = await page.evaluate(() => viewerTest.viewer().state.notice)
  }
  const six = await page.evaluate(() => viewerTest.viewer().split.loops[0]?.points.length)
  check("6 a self-crossing order is refused with the text", front && six === 3 && /cross/i.test(refusal || ""), {points: six, notice: refusal})

  // 7. The marking is in the part's own frame and survives a Move.
  await push({method: "tap", seeds: [], curve: []})
  await page.evaluate(() => viewerTest.push("viewer:curve_split", {on: true, object: "figure", step: "mark", method: "tap", sign: "take", snap: true, params: {}, busy: false, command: {name: "clear", n: 902}}))
  await page.evaluate(() => {
    const v = viewerTest.viewer()
    const e = v.objects.get("figure")
    e.base.premultiply(new viewerTest.THREE.Matrix4().makeRotationZ(Math.PI / 2).setPosition(40, 10, 0))
    v.updatePose()
    v.objects.root.updateMatrixWorld(true)
  })
  p = await aim(facts.forearm)
  await tap(p.x, p.y)
  await page.waitForTimeout(50)
  await flushMark()
  const m7 = await mark()
  const at7 = m7?.seeds?.[0]?.at
  const off7 = at7 ? Math.hypot(...at7.map((x, k) => x - facts.forearm[k])) : null
  check("7 the mark payload is in the part's frame and survives a Move", m7?.method === "tap" && m7.seeds.length === 1 && off7 < 3 && m5.curve[0].every((q, i) => Math.hypot(...q.map((x, k) => x - drawn.at[i][k])) < 1e-3), {at: at7, off: off7, face: m7?.seeds?.[0]?.face, area: m7?.seeds?.[0]?.area_mm2})
  await page.evaluate(() => {
    const v = viewerTest.viewer()
    const e = v.objects.get("figure")
    e.base.identity()
    v.updatePose()
  })

  // 8. Step 2 from the fixture's preview: the cut surface and six rings; live height and area
  // redraw at once; tapping the arrow pushes the flip.
  const surface = await page.evaluate(() => fetch("fixtures/split-surface.json").then(r => r.json()))
  for (const s of surface.preview.result.stops) {
    s.max_height = {piece: 4, rest: 4}
    s.ok = true
  }
  surface.params = {fill: "bulge", stop: 3, area: 18.4, height: 2, taper: 10, tolerance: 0.2, plug_on: "piece"}
  await page.evaluate(p => viewerTest.push("viewer:curve_split", p), surface)
  await page.waitForFunction(() => !!viewerTest.viewer().split.drawn && !!viewerTest.viewer().split.files, null, {timeout: 10000})
  const dimmed = await page.evaluate(() => {
    const m = viewerTest.viewer().objects.get("figure").meshes[0].material
    return {opacity: m.opacity, transparent: m.transparent}
  })
  const s8 = await page.evaluate(() => {
    const s = viewerTest.viewer().split
    return {caps: s.caps.geometry.attributes.position.count / 3, rings: s.drawn.rings, base: s.drawn.base, top: s.drawn.top, mouth: s.drawn.mouth, plug: s.drawn.plug, row: document.getElementById("viewer-split-row").hidden, mode: viewerTest.viewer().modeOn}
  })
  const live = await page.evaluate(() => {
    const v = viewerTest.viewer()
    const s = v.split
    const sig = () => {
      const g = s.top.objects[0].geometry.attributes.instanceStart
      return g ? [g.count, g.getX(0).toFixed(3), g.getY(0).toFixed(3), g.getZ(0).toFixed(3), s.drawn.stop, s.drawn.height].join() : "none"
    }
    const a = sig()
    v.frame && cancelAnimationFrame(v.frame)
    v.frame = null
    window.dispatchEvent(new CustomEvent("clay:curve-split-live", {detail: {name: "height", value: 3.5}}))
    const b = sig()
    const queued = !!v.frame
    window.dispatchEvent(new CustomEvent("clay:curve-split-live", {detail: {name: "area", value: 5}}))
    const c = sig()
    return {a, b, c, queued, stop: s.drawn.stop, height: s.drawn.height}
  })
  await settle()
  const arrow = await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.tween = null
    const s = v.split
    const tip = s.arrow.userData.tip.clone().applyMatrix4(s.mesh.matrixWorld)
    const base = new viewerTest.THREE.Vector3(...s.centre).applyMatrix4(s.mesh.matrixWorld)
    // Look at the arrow side on.
    const dir = tip.clone().sub(base).normalize()
    const side = new viewerTest.THREE.Vector3(0, 0, 1).cross(dir).normalize()
    if (side.lengthSq() < 0.5) side.set(1, 0, 0)
    const mid = base.clone().lerp(tip, 0.6)
    v.controls.target.copy(mid)
    v.camera.position.copy(mid).addScaledVector(side, 60)
    v.controls.update()
    v.renderFrame()
    const r = v.root.getBoundingClientRect()
    const p = s.screen(s.mesh.worldToLocal(mid.clone()).toArray())
    return {x: r.left + p.x, y: r.top + p.y, visible: s.arrow.visible}
  })
  const flipsBefore = (await pushes("viewer:curve_split_flip")).length
  await tap(arrow.x, arrow.y)
  await page.waitForTimeout(80)
  const flips = await pushes("viewer:curve_split_flip")
  check(
    "8 step 2: cut surface, 6 rings, live redraw, arrow flips",
    s8.caps === surface.preview.result.caps.triangles && s8.rings >= 6 && s8.base > 0 && s8.top > 0 && s8.mouth > 0 && s8.plug > 0 && dimmed.opacity < 0.5 && live.a !== live.b && live.b !== live.c && live.queued && live.stop === 5 && live.height === 3.5 && arrow.visible && flips.length === flipsBefore + 1 && flips.at(-1).plug_on === "rest" && s8.row && s8.mode !== "split",
    {...s8, dimmed, live, flip: flips.at(-1)},
  )

  // 9. Idle draws nothing, in both steps.
  await settle()
  const idle2 = await page.evaluate(() => viewerTest.measure(() => viewerTest.sleep(1500)))
  check("9 idle draws 0 frames in both steps", idle1.frames === 0 && idle2.frames === 0, {mark: idle1.frames, surface: idle2.frames})

  // 10. Dark theme repaints (step 1 above; step 2's arrow and dashed seams here).
  const theme2 = await page.evaluate(async () => {
    const s = viewerTest.viewer().split
    const was = s.arrow.children[0].material.color.clone()
    document.documentElement.dataset.theme = "dark"
    await viewerTest.frame()
    const t = viewerTest.viewer().theme
    const now = s.arrow.children[0].material.color
    const ok = now.equals(t.labelColor) && !now.equals(was) && s.caps.material.color.equals(t.tint)
    document.documentElement.dataset.theme = "light"
    await viewerTest.frame()
    return {ok}
  })
  check("10 dark theme repaints seam, piece, badges and arrow", theme1.ok && theme1.badge[0] !== theme1.badge[1] && theme2.ok, {theme1, theme2})

  // 11. {on: false} takes everything away and puts the part's look back.
  const restored = await page.evaluate(async () => {
    const v = viewerTest.viewer()
    const material = v.objects.get("figure").meshes[0].material
    viewerTest.push("viewer:curve_split", {on: false})
    await viewerTest.frame()
    let inScene = false
    v.scene.traverse(o => {
      if (o === v.split.group) inScene = true
    })
    return {opacity: material.opacity, transparent: material.transparent, depthWrite: material.depthWrite, inScene, handles: document.querySelectorAll(".cv-split-handle").length, row: document.getElementById("viewer-split-row").hidden, on: v.split.on, mode: v.modeOn}
  })
  check("11 {on: false} removes every overlay and restores the part", restored.opacity === 1 && restored.depthWrite && !restored.inScene && restored.handles === 0 && restored.row && !restored.on && restored.mode == null, restored)

  // 12. The heavy scene: Preparing under 1.5 s, and a mouse moving over the part in Draw costs
  // under 16 ms a frame at p95.
  await load("heavy")
  const heavy = await page.evaluate(async () => {
    const v = viewerTest.viewer()
    const part = v.objects.list().filter(e => e.row.role === "part" && v.split.splittable(e)).sort((a, b) => b.meshes[0].geometry.attributes.position.count - a.meshes[0].geometry.attributes.position.count)[0]
    const start = performance.now()
    viewerTest.push("viewer:curve_split", {on: true, object: part.id, step: "mark", method: "draw", sign: "take", snap: true, params: {}, busy: false, seeds: [], curve: []})
    while (!v.split.prep) await viewerTest.sleep(20)
    const prepare = performance.now() - start
    for (let i = 0; i < 100 && v.tween; i++) await viewerTest.frame()
    const r = v.root.getBoundingClientRect()
    const canvas = v.renderer.domElement
    // A first point in the middle of the part, then the cursor sweeps across it.
    const cx = r.left + r.width / 2, cy = r.top + r.height / 2
    const s = v.split
    let first = null
    for (let k = 0; k < 40 && !first; k++) {
      const x = cx + (k % 7) * 9 - 27, y = cy + Math.floor(k / 7) * 9 - 20
      if (s.hitAt(x, y)) first = [x, y]
    }
    if (!first) return {prepare, error: "no hit"}
    s.clickDraw(s.hitAt(...first), false, ...first)
    while (!s.loops.length) await viewerTest.sleep(20)
    const faces = part.meshes[0].geometry.attributes.position.count / 3
    const move = (x, y) => canvas.dispatchEvent(new PointerEvent("pointermove", {bubbles: true, pointerId: 1, pointerType: "mouse", clientX: x, clientY: y, buttons: 0}))
    let hovered = 0
    const cost = await viewerTest.measure(async () => {
      for (let i = 0; i < 90; i++) {
        const a = (i / 90) * Math.PI * 2
        move(cx + Math.cos(a) * r.width * 0.12, cy + Math.sin(a) * r.height * 0.12)
        await viewerTest.frame()
        if (s.hover?.path?.length > 1) hovered++
      }
    })
    viewerTest.push("viewer:curve_split", {on: false})
    return {prepare: Math.round(prepare), faces, hovered, ...cost}
  })
  check("12 heavy: preparing under 1.5 s, draw hover p95 under 16 ms", heavy.prepare < 1500 && heavy.p95 < 16 && heavy.frames > 30 && heavy.hovered > 30, heavy)

  // 13. The agent's proposal arrives with Continue before the part is prepared: the viewer
  // continues once, after it sent the marking with the render's hash.
  await load("split")
  const sha = /^[0-9a-f]{64}$/
  const before13 = await page.evaluate(() => viewerTest.pushes.length)
  await push({seeds: [{at: facts.forearm}], curve: [], command: "continue"}, nonce++)
  await page.waitForFunction(n => viewerTest.pushes.slice(n).some(p => p.event === "curve_split_continue"), before13, {timeout: 20000}).catch(() => {})
  await page.waitForTimeout(400)
  const sent13 = await page.evaluate(n => viewerTest.pushes.slice(n).map(p => ({event: p.event, sha: p.payload?.seeds?.[0]?.stl_sha256})), before13)
  const at13 = sent13.findIndex(p => p.event === "curve_split_continue")
  const marked13 = sent13.slice(0, Math.max(0, at13)).filter(p => p.event === "viewer:curve_split_mark")
  check("13 the agent's proposal continues once, after the hashed marking", at13 > 0 && sent13.filter(p => p.event === "curve_split_continue").length === 1 && sha.test(marked13.at(-1)?.sha || ""), {sent: sent13})

  // 14. Another proposal replaces the marking; Undo brings the one it replaced back.
  const seedAt = () => page.evaluate(() => viewerTest.viewer().split.seeds.map(s => s.at.map(x => Math.round(x))))
  const own = await seedAt()
  await push({seeds: [{at: [0, -11, 50]}], curve: []})
  const proposed = await seedAt()
  await push({command: "undo"}, nonce++)
  const undone = await seedAt()
  check("14 undo brings back the marking a proposal replaced", own.length === 1 && JSON.stringify(proposed) === JSON.stringify([[0, -11, 50]]) && JSON.stringify(undone) === JSON.stringify(own), {own, proposed, undone})

  // 15. Generating's added seams draw while the server says its preview is fresh, and not
  // once it isn't.
  await flushMark()
  const added = {base: "fixtures/split/preview/", result: {ok: true, seams: [{added: false, points: []}, {added: true, points: [[16, -3, 40], [19, 0, 40], [16, 3, 40]]}]}}
  const dashes = () => page.evaluate(() => viewerTest.viewer().split.preSeams.objects[0].geometry.attributes.instanceStart?.count || 0)
  await push({preview: added, fresh: true})
  const freshDashes = await dashes()
  await push({preview: added, fresh: false})
  const staleDashes = await dashes()
  check("15 added seams draw only while the preview is fresh", freshDashes > 0 && staleDashes === 0, {fresh: freshDashes, stale: staleDashes})

  if (errors.length) results.push(`FAIL  page errors  ${JSON.stringify(errors.slice(0, 5))}`)
  return results.join("\n")
}
