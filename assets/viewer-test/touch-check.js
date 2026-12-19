// The viewer's touch behaviour in WebKit with iPhone emulation: taps are real (Playwright
// taps in WebKit); drags, pinches and pans are the harness's synthetic touch pointers,
// since Playwright can't make those in WebKit.
//
//   assets/viewer-test/build.sh && python3 assets/viewer-test/serve.py 8765 &
//   playwright-cli -s=touch open --config=assets/viewer-test/iphone-webkit.json http://localhost:8765/
//   playwright-cli -s=touch run-code "$(cat assets/viewer-test/touch-check.js)"
//
// Returns one line per check. What it can't see: iOS's own gestures (double-tap zoom,
// callouts, the native range thumb), which desktop WebKit doesn't have; those are
// covered by checking the CSS that turns them off.
// 40 checks: make viewer-check CHECK=touch DEVICE=phone fails when fewer pass.
async page => {
  const results = []
  const check = (name, pass, detail = "") => results.push(`${pass ? "PASS" : "FAIL"}  ${name}  ${typeof detail === "string" ? detail : JSON.stringify(detail)}`)
  const base = `${page.url().replace(/[?#].*$/, "")}?frame=phone`
  const open = async () => {
    await page.goto(base)
    await page.waitForFunction(() => window.viewerTest && viewerTest.viewer().state.count === 6 && !viewerTest.viewer().state.loading && !viewerTest.viewer().tween, null, {timeout: 60000})
    await page.waitForTimeout(400)
  }
  const tap = async (x, y) => {
    await page.touchscreen.tap(x, y)
    await page.waitForTimeout(350)
  }
  const tapEl = async selector => {
    const b = await page.locator(selector).first().boundingBox()
    await tap(b.x + b.width / 2, b.y + b.height / 2)
  }
  // distance is the effective one, |C - T| / zoom: close up the camera magnifies instead of
  // moving in (navigation.js).
  const state = () => page.evaluate(() => {
    const v = viewerTest.viewer()
    const d = v.camera.position.clone().sub(v.controls.target)
    return {azimuth: (Math.atan2(d.y, d.x) * 180) / Math.PI, distance: d.length() / v.camera.zoom, target: v.controls.target.toArray(), ...v.state, selection: null, sizes: null}
  })
  const gesture = (tracks, options) => page.evaluate(([tracks, options]) => viewerTest.gesture(tracks, options), [tracks, options])
  const settle = () => page.waitForTimeout(1200)

  await open()
  // After the collision pulse, which draws for its 6 s on purpose.
  await page.waitForFunction(() => !viewerTest.viewer().pulseUntil, null, {timeout: 10000})
  const idle = await page.evaluate(() => viewerTest.measure(() => viewerTest.sleep(1500)))
  check("an idle view draws nothing", idle.frames === 0, `${idle.frames} frames in 1.5 s`)

  const styles = await page.evaluate(() =>
    ["canvas", ".cv-btn", ".cv-range", ".cv-dock .cv-row", ".cv-gizmo", ".cv-alert"].map(s => {
      const el = document.querySelector(`#viewer ${s}`)
      return [s, el && getComputedStyle(el).touchAction]
    }),
  )
  check("no page pan or zoom anywhere on the viewer", styles.every(([, t]) => t === "none"), Object.fromEntries(styles))

  // Orbit, pinch, pan.
  let a = await state()
  await gesture([[[140, 200], [240, 200]]], {steps: 10})
  await settle()
  let b = await state()
  const turned = Math.abs(((b.azimuth - a.azimuth + 540) % 360) - 180)
  check("one finger orbits, 60° per 100 px in a phone-height view", turned > 50 && turned < 70 && b.selected === a.selected, `${turned.toFixed(1)}°`)
  a = b
  await gesture([[[170, 180], [120, 160]], [[230, 200], [280, 220]]], {steps: 12})
  await settle()
  b = await state()
  check("pinching out zooms in", b.distance < a.distance * 0.6, `${a.distance.toFixed(0)} -> ${b.distance.toFixed(0)} mm`)
  a = b
  await gesture([[[170, 180], [170, 230]], [[230, 200], [230, 250]]], {steps: 12})
  await settle()
  b = await state()
  const moved = Math.hypot(...b.target.map((x, i) => x - a.target[i]))
  check("two fingers pan without zooming", moved > 5 && Math.abs(b.distance - a.distance) < 0.01 * a.distance, `target moved ${moved.toFixed(1)} mm`)

  // Tap to select and to clear.
  await open()
  const holder = await page.evaluate(() => {
    const v = viewerTest.viewer()
    const r = v.renderer.domElement.getBoundingClientRect()
    const c = v.objects.worldBox(v.objects.get("holder")).getCenter(v.camera.position.clone()).project(v.camera)
    return [r.left + ((c.x + 1) / 2) * r.width, r.top + ((1 - c.y) / 2) * r.height]
  })
  await tap(...holder)
  const picked = (await state()).selected
  check("a tap selects what's under the finger", ["holder", "tape"].includes(picked), picked)
  // Somewhere with nothing under it, found now that the selection's chip is showing.
  const empty = await page.evaluate(() => {
    const v = viewerTest.viewer()
    const r = v.renderer.domElement.getBoundingClientRect()
    for (let y = r.bottom - 90; y > r.top + 20; y -= 10) {
      for (let x = r.left + 20; x < r.right - 20; x += 10) {
        if (document.elementFromPoint(x, y) === v.renderer.domElement && !v.pickAt(x, y).length) return [x, y]
      }
    }
  })
  await tap(...empty)
  check("a tap on nothing clears the selection", (await state()).selected === null, empty)

  // The gizmo: Move on by touch, then handles as a finger finds them.
  await tap(...holder)
  await tapEl("#viewer .cv-btn[data-tool=move]")
  const handles = await page.evaluate(() => viewerTest.hitMap(2, false))
  check("move arrows are 44+ px thick for a finger", ["X", "Y", "Z"].every(k => handles[k]?.depth >= 22), Object.fromEntries(["X", "Y", "Z"].map(k => [k, 2 * (handles[k]?.depth ?? 0)])))
  const cam0 = (await state()).distance
  const pushed = await page.evaluate(() => viewerTest.pushes.length)
  const [hx, hy] = handles.X.at
  const drag = await page.evaluate(async ([x, y]) => {
    const v = viewerTest.viewer()
    const e = v.objects.get(v.state.selected)
    const at = () => e.group.matrix.elements[12]
    const camera = v.camera.position.clone()
    const one = viewerTest.finger(x, y)
    const grabbed = v.transform.dragging
    one.move(x + 20, y)
    await viewerTest.frame()
    const before = at()
    // A second finger lands, wanders and lifts mid-drag.
    const two = viewerTest.finger(40, 200)
    two.move(20, 240)
    await viewerTest.frame()
    const jumped = at() !== before
    two.up(20, 240)
    const stillDragging = v.transform.dragging
    one.move(x + 40, y)
    await viewerTest.frame()
    const followed = at() !== before
    one.up(x + 40, y)
    return {grabbed, jumped, stillDragging, followed, orbited: camera.distanceTo(v.camera.position) > 1e-6}
  }, [hx, hy])
  const saves = await page.evaluate(n => viewerTest.pushes.slice(n).filter(p => p.event === "viewer:moved").length, pushed)
  check("dragging an arrow moves the object, not the camera", drag.grabbed && drag.followed && !drag.orbited, drag)
  check("a second finger mid-drag neither moves the object nor ends the drag", !drag.jumped && drag.stillDragging, drag)
  check("one drag saves once", saves === 1, `${saves} viewer:moved`)
  const joiner = await page.evaluate(async ([x, y]) => {
    const v = viewerTest.viewer()
    const e = v.objects.get(v.state.selected)
    const at = e.group.matrix.elements[13]
    const one = viewerTest.finger(60, 150)
    one.move(70, 150)
    await viewerTest.frame()
    const two = viewerTest.finger(x, y)
    const grabbed = v.transform.dragging
    two.move(x + 40, y + 20)
    await viewerTest.frame()
    two.up(x + 40, y + 20)
    one.up(70, 150)
    return {grabbed, objectMoved: e.group.matrix.elements[13] !== at, transformEnabled: v.transform.enabled}
  }, (await page.evaluate(() => viewerTest.hitMap(2, false))).Y.at)
  check("a finger joining an orbit on a handle pinches instead of grabbing it", !joiner.grabbed && !joiner.objectMoved && joiner.transformEnabled, joiner)
  await tapEl("#viewer .cv-move .k-seg-opt:nth-of-type(2)")
  const rings = await page.evaluate(() => viewerTest.hitMap(2, false))
  // How thick a ring looks depends on the view; without the slop they're 20 to 24 px.
  check("touch rotates by the axis rings alone, each 32+ px thick", Object.keys(rings).sort().join() === "X,Y,Z" && Object.values(rings).every(h => h.depth >= 16), Object.fromEntries(Object.entries(rings).map(([k, h]) => [k, 2 * h.depth])))
  await tapEl("#viewer .cv-move .cv-done")
  await page.evaluate(() => viewerTest.viewer().select(null))
  await page.waitForTimeout(300)

  // Section slider: a tap anywhere on the track sets it, a drag from beside the thumb slides it.
  await tapEl("#viewer .cv-btn[data-tool=section]")
  const sr = await page.locator('#viewer input[aria-label="Section position"]').boundingBox()
  const values = []
  for (const k of [0, 0.25, 1]) {
    await tap(sr.x + 14 + k * (sr.width - 28), sr.y + sr.height / 2)
    values.push((await state()).sectionPos)
  }
  const range = (await state()).sectionRange
  const want = [0, 0.25, 1].map(k => range[0] + k * (range[1] - range[0]))
  check("section track is wide and a tap anywhere sets it", sr.width > 300 && values.every((v, i) => Math.abs(v - want[i]) < 1), {width: Math.round(sr.width), values})
  await gesture([[[sr.x + 40, sr.y + sr.height / 2], [sr.x + sr.width / 2, sr.y + sr.height / 2]]], {steps: 8})
  const slid = (await state()).sectionPos
  check("a drag from beside the thumb slides the section", Math.abs(slid - (range[0] + range[1]) / 2) < 2, slid)
  await tapEl("#viewer .cv-section .cv-done")

  // Scrubber, play, and detents at a path's corners. Motion is under More on a phone.
  await tapEl("#viewer .cv-btn[data-tool=more]")
  await tapEl("#viewer .cv-btn[data-tool=motion]")
  const mr = await page.locator('#viewer input[aria-label="Motion time"]').boundingBox()
  const xAt = t => mr.x + 14 + t * (mr.width - 28)
  await tap(xAt(0.5), mr.y + mr.height / 2)
  check("a tap on the scrubber sets t", (await state()).t === 0.5, (await state()).t)
  await tapEl("#viewer .cv-icon[aria-label=Play]")
  await page.waitForTimeout(300)
  const playing = (await state()).playing
  await tap(xAt(0.25), mr.y + mr.height / 2)
  const stopped = await state()
  check("touching the scrubber stops playback there", playing && !stopped.playing && Math.abs(stopped.t - 0.25) < 0.004, {t: stopped.t})
  // The tape's lift becomes a five-keyframe zig-zag, sampled like the server does.
  const corners = await page.evaluate(() => {
    const v = viewerTest.viewer()
    const manifest = structuredClone(v.manifest)
    manifest.objects = manifest.objects.filter(o => o.id !== "clip")
    const tape = manifest.objects.find(o => o.id === "tape")
    const keys = [[0, 0, 0], [0, 0, 50], [0, -60, 50], [0, -60, 90], [60, -60, 90], [60, -60, 140]]
    const times = [...new Set([...Array(25)].map((_, i) => +(i / 24).toFixed(6)).concat([0.2, 0.4, 0.6, 0.8]))].sort((a, b) => a - b)
    tape.times = times
    tape.frames = times.map(t => {
      const i = Math.min(4, Math.floor(t * 5))
      const f = t * 5 - i
      const m = [...tape.matrix]
      ;[3, 7, 11].forEach((j, k) => (m[j] += keys[i][k] + (keys[i + 1][k] - keys[i][k]) * f))
      return m
    })
    viewerTest.push("viewer:scene", manifest)
    return new Promise(resolve => setTimeout(() => resolve(v.state.corners || []), 800))
  })
  check("a path's corners become scrubber detents", corners.join() === "0,0.2,0.4,0.6,0.8,1", corners)
  const snapped = []
  for (const [t, dx] of [[0.2, 6], [0.4, -6], [0.6, 5], [0.8, -5]]) {
    await tap(xAt(t) + dx, mr.y + mr.height / 2)
    snapped.push((await state()).t)
  }
  await tap(xAt(0.4) + 20, mr.y + mr.height / 2)
  const free = (await state()).t
  check("a tap near a corner lands on it exactly", snapped.join() === "0.2,0.4,0.6,0.8" && free !== 0.4, {snapped, free})
  await tapEl("#viewer .cv-motion .cv-done")

  // Send this view, from More.
  const sent = await page.evaluate(() => viewerTest.pushes.length)
  await tapEl("#viewer .cv-btn[data-tool=more]")
  await tapEl("#viewer .cv-btn[data-tool=send]")
  await page.waitForTimeout(800)
  const snapshot = await page.evaluate(n => viewerTest.pushes.slice(n).find(p => p.event === "viewer:snapshot")?.payload, sent)
  check("Send attaches the view", snapshot?.png?.startsWith("data:image/png;base64,") && snapshot.png.length > 20000, snapshot && `${snapshot.png.length} chars`)

  // Full screen keeps clear of an iPhone's status bar and home indicator; embedded, the
  // shell's insets (none on this page) are all there is.
  await open()
  await page.addStyleTag({content: "#viewer.cv-full{--cv-inset-t:59px;--cv-inset-b:34px}"})
  const layout = () => page.evaluate(() => {
    const v = viewerTest.viewer()
    const root = v.root.getBoundingClientRect()
    const r = s => v.root.querySelector(s).getBoundingClientRect()
    const dock = r(".cv-dock")
    return {rail: Math.round(r(".cv-bar").top - root.top), dock: Math.round(root.bottom - dock.bottom), gizmoGap: Math.round(dock.top - r(".cv-gizmo").bottom), exit: v.root.querySelector(".cv-exit").hidden ? null : Math.round(r(".cv-exit").top - root.top)}
  })
  const embedded = await layout()
  await tapEl("#viewer .cv-btn[data-tool=more]")
  await tapEl("#viewer .cv-btn[data-tool=full]")
  await page.waitForTimeout(600)
  const full = await layout()
  check("embedded, chrome sits 12 px in and the gizmo clears Point", embedded.rail === 12 && embedded.dock === 12 && embedded.gizmoGap === 8 && embedded.exit === null, embedded)
  check("full screen clears the safe areas, the gizmo above Point and rail under Exit", full.exit === 71 && full.rail === 127 && full.dock === 46 && full.gizmoGap === 8, full)
  await tapEl("#viewer .cv-exit")

  // Clay:insets: the chrome moves clear of the shell, and a framed model stays in the rest.
  await open()
  const inset = await page.evaluate(async () => {
    const v = viewerTest.viewer()
    let root = v.root.getBoundingClientRect()
    window.dispatchEvent(new CustomEvent("clay:insets", {detail: {top: root.top + 60, right: 0, bottom: innerHeight - root.bottom + 150, left: 0, animate: false}}))
    await viewerTest.sleep(100)
    root = v.root.getBoundingClientRect()
    const box = v.contentBox()
    let maxY = -Infinity
    for (let i = 0; i < 8; i++) {
      const p = new v.camera.position.constructor(i & 1 ? box.max.x : box.min.x, i & 2 ? box.max.y : box.min.y, i & 4 ? box.max.z : box.min.z).project(v.camera)
      maxY = Math.max(maxY, root.top + ((1 - p.y) / 2) * root.height)
    }
    const rail = v.root.querySelector(".cv-bar").getBoundingClientRect().top - root.top
    window.dispatchEvent(new CustomEvent("clay:insets", {detail: {top: 0, right: 0, bottom: 0, left: 0, animate: false}}))
    return {rail: Math.round(rail), lowest: Math.round(maxY - root.top), sheetTop: Math.round(root.height - 150)}
  })
  check("clay:insets moves the rail under the header and frames the model above the sheet", inset.rail === 72 && inset.lowest < inset.sheetTop, inset)

  // Name tags: none hides under a panel, a drag that starts on one orbits, a tap selects.
  await open()
  if (!(await page.locator("#viewer .cv-btn[data-tool=labels]").first().isVisible())) await tapEl("#viewer .cv-btn[data-tool=more]")
  await tapEl("#viewer .cv-btn[data-tool=labels]")
  const tags = await page.evaluate(() => {
    const v = viewerTest.viewer()
    const panels = v.ui.obstacles().map(el => el.getBoundingClientRect())
    const shown = [...v.tagEls].filter(([, el]) => !el.hidden).map(([id, el]) => ({id, r: el.getBoundingClientRect()}))
    const under = shown.filter(({r}) => panels.some(p => r.left < p.right && r.right > p.left && r.top < p.bottom && r.bottom > p.top))
    const {id, r} = shown[0]
    return {count: shown.length, under: under.map(t => t.id), first: {id, x: (r.left + r.right) / 2, y: (r.top + r.bottom) / 2}}
  })
  check("no name tag hides under the chips, the rail or the bars", tags.count > 1 && !tags.under.length, tags)
  a = await state()
  await gesture([[[tags.first.x, tags.first.y], [tags.first.x + 90, tags.first.y]]], {steps: 10})
  await settle()
  b = await state()
  const fromTag = Math.abs(((b.azimuth - a.azimuth + 540) % 360) - 180)
  check("a drag that starts on a name tag orbits", fromTag > 40, `${fromTag.toFixed(1)}°`)
  // The orbit moved the tags, and may have taken one off screen; wait for them to stop.
  const tagAt = await page.evaluate(async () => {
    const where = () => {
      const [id, el] = [...viewerTest.viewer().tagEls].find(([, el]) => !el.hidden)
      const r = el.getBoundingClientRect()
      return {id, at: [r.left + r.width / 2, r.top + r.height / 2]}
    }
    let last = where()
    for (let i = 0; i < 20; i++) {
      await viewerTest.sleep(150)
      const now = where()
      if (now.id === last.id && now.at.join() === last.at.join()) return now
      last = now
    }
    return last
  })
  await tap(...tagAt.at)
  check("a tap on a name tag selects its object", (await state()).selected === tagAt.id, {tag: tagAt.id, selected: (await state()).selected})

  // ---- Colors on a phone (coloring.js): press to preview, lift to paint, hold to flip,
  // drag to resize, slide a marker, two fingers orbit. ----
  await page.goto(`${base}&scene=figure`)
  await page.waitForFunction(() => window.viewerTest && viewerTest.viewer().state.count === 2 && !viewerTest.viewer().state.loading && !viewerTest.viewer().tween, null, {timeout: 60000})
  await page.waitForTimeout(400)
  const colorsPayload = await (await page.request.get(`${base.replace(/\?.*$/, "")}fixtures/figure-colors.json`)).json()
  const fresh = {...colorsPayload, strokes: [], locked: []}
  await page.evaluate(() => viewerTest.viewer().select("figure"))
  await page.waitForTimeout(200)
  await tapEl("#viewer .cv-btn[data-tool=more]")
  const grid = await page.evaluate(() => [...document.querySelectorAll("#viewer .cv-grid .cv-btn")].map(b => b.dataset.tool))
  check("with a part selected, More offers Colors right after Select surface", grid.indexOf("colors") === grid.indexOf("surface") + 1, grid)
  await tapEl("#viewer .cv-grid .cv-btn[data-tool=colors]")
  const asked = await page.evaluate(() => viewerTest.pushes.filter(p => p.event === "color_open").map(p => p.payload.object))
  check("Colors in More asks the server to open the mode", asked.join() === "figure", asked)
  await page.evaluate(p => viewerTest.push("viewer:color", p), fresh)
  await page.waitForFunction(() => viewerTest.viewer().colors.prep, null, {timeout: 30000})
  await page.waitForTimeout(500)
  const cs = () => page.evaluate(() => {
    const c = viewerTest.viewer().colors
    return {strokes: c.strokes.map(s => ({id: s.id, erase: s.erase, face: s.part.face, node: c.nodeOf(s)?.node, at: s.part.at})), hover: c.hover && {node: c.hover.node, erase: c.hover.swatch.erase, face: c.hover.hit.face}, chip: !c.chip.hidden, controls: viewerTest.viewer().controls.enabled, picked: c.picked, target: c.target}
  })
  const pt = local => page.evaluate(l => {
    const v = viewerTest.viewer()
    const p = new viewerTest.THREE.Vector3(...l).applyMatrix4(v.colors.mesh.matrixWorld).project(v.camera)
    const r = v.renderer.domElement.getBoundingClientRect()
    const x = r.left + ((p.x + 1) / 2) * r.width, y = r.top + ((1 - p.y) / 2) * r.height
    return {x, y, face: v.colors.hitAt(x, y)?.face ?? null}
  }, local)
  const hold = (at, ms, moves = []) => page.evaluate(async ({at, ms, moves}) => {
    const f = viewerTest.finger(at.x, at.y)
    await viewerTest.sleep(ms)
    const during = {hover: viewerTest.viewer().colors.hover?.node ?? null, chip: !viewerTest.viewer().colors.chip.hidden, controls: viewerTest.viewer().controls.enabled, erase: viewerTest.viewer().colors.hover?.swatch.erase ?? null}
    let last = at
    for (const m of moves) {
      f.move(m.x, m.y)
      last = m
      await viewerTest.frame()
      await viewerTest.sleep(30)
    }
    const after = {hover: viewerTest.viewer().colors.hover?.node ?? null}
    f.up(last.x, last.y)
    await viewerTest.sleep(80)
    return {during, after}
  }, {at, ms, moves})
  // Where the camera was, to put it back exactly after an orbit.
  await page.evaluate(() => {
    const v = viewerTest.viewer()
    window.cam0 = [v.camera.position.clone(), v.controls.target.clone()]
  })
  const restoreCam = async () => {
    await page.evaluate(() => {
      const v = viewerTest.viewer()
      v.tween = null
      v.camera.position.copy(cam0[0])
      v.controls.target.copy(cam0[1])
      v.controls.update()
      v.requestRender()
    })
    await page.waitForTimeout(400)
  }
  const head = await pt([6, -9.5, 87])
  const headBack = await pt([9.5, -4, 89])
  const torso = await pt([5, -8, 44])
  const armR = await pt([16.5, -2.8, 46])
  const armL = await pt([-16.5, -2.8, 46])

  const quick = await page.evaluate(async at => {
    const f = viewerTest.finger(at.x, at.y)
    await viewerTest.sleep(30)
    const hover = viewerTest.viewer().colors.hover
    f.up(at.x, at.y)
    await viewerTest.sleep(80)
    return {hover: !!hover}
  }, torso)
  let c = await cs()
  const natural = await page.evaluate(face => viewerTest.parts.region(viewerTest.viewer().colors.prep.tree, [], face, "x"), torso.face)
  check("a quick tap paints the natural part, with no preview first", !quick.hover && c.strokes.length === 1 && c.strokes[0].node === natural, {quick, c: c.strokes, natural})
  await page.evaluate(() => viewerTest.viewer().colors.undo())

  let h = await hold(head, 220)
  c = await cs()
  check("holding 120 ms previews the part with its chip and stops the orbit", h.during.hover != null && h.during.chip && h.during.controls === false && h.during.erase === false, h.during)
  check("lifting paints what the preview showed, and the orbit comes back", c.strokes.length === 1 && c.strokes[0].node === h.during.hover && !c.erase && c.controls && !c.chip, {c, h})

  const az = () => page.evaluate(() => {
    const v = viewerTest.viewer()
    const d = v.camera.position.clone().sub(v.controls.target)
    return (Math.atan2(d.y, d.x) * 180) / Math.PI
  })
  let a0 = await az()
  await page.evaluate(async at => {
    const f = viewerTest.finger(at.x, at.y)
    for (let i = 1; i <= 6; i++) {
      f.move(at.x + 12 * i, at.y)
      await viewerTest.frame()
    }
    f.up(at.x + 72, at.y)
    await viewerTest.sleep(80)
  }, torso)
  await page.waitForTimeout(600)
  let a1 = await az()
  c = await cs()
  check("moving more than 8 px before 120 ms cancels the stroke and orbits", c.strokes.length === 1 && Math.abs(a1 - a0) > 5, {strokes: c.strokes.length, turned: +(a1 - a0).toFixed(1)})
  await restoreCam()

  // On a phone the head's marker covers most of the head: start over for the flip.
  await page.evaluate(() => viewerTest.viewer().colors.run({name: "clear"}))
  h = await hold(headBack, 750)
  c = await cs()
  check("holding 550 ms flips the preview to the opposite, and lifting removes", h.during.erase === true && c.strokes.length === 1 && c.strokes[0].erase, {during: h.during, strokes: c.strokes.map(s => s.erase)})
  await page.evaluate(() => viewerTest.viewer().colors.run({name: "clear"}))

  const ladder = await page.evaluate(face => {
    const c = viewerTest.viewer().colors
    const key = `pla:${c.p.current.color}`
    const list = viewerTest.parts.stops(c.prep.tree, face, [], key)
    return {list, at: list.indexOf(viewerTest.parts.region(c.prep.tree, [], face, key))}
  }, torso.face)
  h = await hold(torso, 200, [{x: torso.x, y: torso.y - 30}, {x: torso.x, y: torso.y - 52}])
  c = await cs()
  const bigger = ladder.list[Math.min(ladder.list.length - 1, ladder.at + 2)]
  check("dragging a pressed preview up 2 x 24 px makes it two stops bigger, and lifting paints that", h.after.hover === bigger && c.strokes.length === 1 && c.strokes[0].node === bigger, {after: h.after, bigger, ladder})
  await page.evaluate(() => viewerTest.viewer().colors.run({name: "clear"}))
  h = await hold(torso, 200, [{x: torso.x, y: torso.y + 30}])
  c = await cs()
  check("dragging down makes it smaller", c.strokes.length === 1 && c.strokes[0].node === ladder.list[Math.max(0, ladder.at - 1)], {got: c.strokes[0]?.node, want: ladder.list[ladder.at - 1]})
  await page.evaluate(() => viewerTest.viewer().colors.run({name: "clear"}))

  // Two fingers orbit and never paint.
  a0 = await az()
  await gesture([[[armR.x, armR.y], [armR.x + 60, armR.y]], [[torso.x, torso.y], [torso.x + 60, torso.y]]], {steps: 10})
  await page.waitForTimeout(600)
  a1 = await az()
  c = await cs()
  check("two fingers orbit and paint nothing", c.strokes.length === 0 && Math.abs(a1 - a0) > 3, {strokes: c.strokes.length, turned: +(a1 - a0).toFixed(1)})
  await restoreCam()

  // A marker: a tap picks it, a press-slide moves it.
  await page.evaluate(async at => {
    const f = viewerTest.finger(at.x, at.y)
    await viewerTest.sleep(30)
    f.up(at.x, at.y)
    await viewerTest.sleep(80)
  }, armR)
  const mk = await page.evaluate(() => {
    const c = viewerTest.viewer().colors
    const r = c.viewer.root.getBoundingClientRect()
    const q = c.screen(c.strokes[0].part.at)
    return {x: r.left + q.x, y: r.top + q.y}
  })
  await tap(mk.x + 6, mk.y + 6)
  c = await cs()
  const pill = await page.evaluate(() => [...document.querySelectorAll("#viewer-colors-pick button")].map(b => Math.round(Math.min(b.getBoundingClientRect().width, b.getBoundingClientRect().height))))
  check("a tap near a marker picks it and its pill's buttons are 44 px", c.picked && c.target === c.strokes[0].id && pill.length === 3 && pill.every(x => x >= 44), {picked: c.picked, pill})
  const before = c.strokes[0]
  await hold(mk, 200, [{x: (mk.x + armL.x) / 2, y: mk.y}, {x: armL.x, y: armL.y}])
  c = await cs()
  check("pressing a marker and sliding moves its stroke", c.strokes.length === 1 && c.strokes[0].face === armL.face && c.strokes[0].at[0] < 0 && before.at[0] > 0, {before: before.face, after: c.strokes[0].face, want: armL.face})

  // The bar on a phone.
  const bar = await page.evaluate(() => {
    const row = document.getElementById("viewer-colors-row")
    const r = row.getBoundingClientRect()
    const sizes = [...row.querySelectorAll("button")].filter(b => b.offsetParent).map(b => {
      const q = b.getBoundingClientRect()
      return [b.id || b.textContent.trim(), Math.round(q.width), Math.round(q.height)]
    })
    return {left: Math.round(r.left), right: Math.round(innerWidth - r.right), width: Math.round(r.width), overflow: row.scrollWidth > row.clientWidth + 1, sizes, redo: !document.getElementById("viewer-colors-redo").hidden}
  })
  const tall = bar.sizes.every(([id, w, h]) => (id.startsWith("viewer-colors") ? w >= 44 && h >= 44 : h >= 34))
  check("the bar fits a 390 px phone with 44 px targets, Redo left to the desktop", bar.left >= 12 && bar.right >= 12 && !bar.overflow && tall && !bar.redo, bar)
  const idle2 = await page.evaluate(() => viewerTest.measure(() => viewerTest.sleep(1500)))
  check("an idle Colors view draws nothing on a phone", idle2.frames === 0, `${idle2.frames} frames`)

  return results.join("\n")
}
