// Colors (coloring.js, DESIGN.md 7.7) on the figure fixture: hover, click, remove, resize,
// mirror, markers, restore, leaving, idle cost, the dark theme, and hover cost on the 110k
// feeder. Mouse driven, so it runs at desktop size and in WebKit iPhone emulation alike;
// touch-check.js has the phone gestures.
//
//   uv run --project py python assets/viewer-test/make_fixtures.py
//   assets/viewer-test/build.sh && python3 assets/viewer-test/serve.py 8765 &
//   playwright-cli -s=colors open http://localhost:8765/ && playwright-cli -s=colors resize 1280 800
//   playwright-cli -s=colors run-code "$(cat assets/viewer-test/coloring-check.js)"
//
// Returns one line per check.
// 51 checks: make viewer-check CHECK=coloring DEVICE=desktop fails when fewer pass.
async page => {
  const results = []
  const check = (name, pass, detail = "") => results.push(`${pass ? "PASS" : "FAIL"}  ${name}  ${typeof detail === "string" ? detail : JSON.stringify(detail)}`)
  const root = page.url().replace(/[?#].*$/, "")
  // Playwright keeps a held key across pages: a run that stopped with Shift down would flip every click.
  await page.keyboard.up("Shift")
  const open = async (scene, count) => {
    await page.goto(`${root}?scene=${scene}`)
    await page.waitForFunction(n => window.viewerTest && viewerTest.viewer().state.count === n && !viewerTest.viewer().state.loading && !viewerTest.viewer().tween, count, {timeout: 90000})
    await page.waitForTimeout(300)
    // Helpers in the page: screen points of the figure's surface, and the mode's state.
    await page.evaluate(() => {
      const {THREE} = viewerTest
      window.cc = {
        v: () => viewerTest.viewer(),
        c: () => viewerTest.viewer().colors,
        // The screen point over a local point, and the face the viewer finds there.
        at(local) {
          const v = viewerTest.viewer()
          const m = v.colors.mesh || v.objects.get("figure").meshes[0]
          const p = new THREE.Vector3(...local).applyMatrix4(m.matrixWorld).project(v.camera)
          const r = v.renderer.domElement.getBoundingClientRect()
          const x = r.left + ((p.x + 1) / 2) * r.width, y = r.top + ((1 - p.y) / 2) * r.height
          const hit = v.colors.on && v.colors.prep ? v.colors.hitAt(x, y) : null
          return {x, y, face: hit?.face ?? null}
        },
        centroid(face) {
          const pos = viewerTest.viewer().colors.prep.position
          return [0, 1, 2].map(k => (pos[9 * face + k] + pos[9 * face + 3 + k] + pos[9 * face + 6 + k]) / 3)
        },
        // A node's faces as a Set, and whether node a lies inside b.
        faces(node) {
          return new Set(viewerTest.parts.faces(viewerTest.viewer().colors.prep.tree, node))
        },
        inside(a, b) {
          const t = viewerTest.viewer().colors.prep.tree
          return t.lo[b] <= t.lo[a] && t.hi[a] <= t.hi[b]
        },
        holdsFace(node, face) {
          const t = viewerTest.viewer().colors.prep.tree
          const p = t.leafpos[t.leaf[face]]
          return t.lo[node] <= p && p < t.hi[node]
        },
        state() {
          const c = viewerTest.viewer().colors
          return {
            on: c.on,
            strokes: c.strokes.map(s => ({id: s.id, color: s.color, erase: s.erase, at: s.part.at, face: s.part.face, area: s.part.area_mm2, node: c.nodeOf(s)?.node, twin: s.twin})),
            target: c.target,
            picked: c.picked,
            hover: c.hover && {node: c.hover.node, face: c.hover.hit.face},
          }
        },
        pushes: name => viewerTest.pushes.filter(p => p.event === name),
      }
    })
  }
  const st = () => page.evaluate(() => cc.state())
  const ready = () => page.waitForFunction(() => cc.c().on && !!cc.c().prep, null, {timeout: 30000})
  const payload = await (await page.request.get(`${root}fixtures/figure-colors.json`)).json()
  const fresh = {...payload, strokes: [], locked: []}
  const startColors = async (p = fresh) => {
    await page.evaluate(p => {
      cc.v().select("figure")
      viewerTest.push("viewer:color", p)
    }, p)
    await ready()
    await page.waitForTimeout(450)
  }
  const hoverAt = async local => {
    const at = await page.evaluate(l => cc.at(l), local)
    await page.mouse.move(at.x, at.y, {steps: 2})
    await page.waitForTimeout(120)
    return at
  }
  const click = async (local, {shift = false} = {}) => {
    const at = await hoverAt(local)
    if (shift) await page.keyboard.down("Shift")
    await page.mouse.down()
    await page.mouse.up()
    if (shift) await page.keyboard.up("Shift")
    await page.waitForTimeout(150)
    return at
  }
  const tapEl = async selector => {
    await page.locator(selector).first().click()
    await page.waitForTimeout(150)
  }
  // Visible points on the figure from the default iso view (front-right).
  const HEAD = [6, -9.5, 87]
  const HEAD_BACK = [9.5, -4, 89]
  const ARM_R = [16.5, -2.8, 46]
  const ARM_L = [-16.5, -2.8, 46]
  const TORSO = [5, -8, 44]

  // ---- entry ----
  await open("figure", 2)
  let entry = await page.evaluate(async () => {
    const v = cc.v()
    const tool = () => document.querySelector("#viewer .cv-btn[data-tool=colors]")
    const before = {tool: !!tool() && !tool().closest("[hidden]"), can: v.state.canColor}
    v.select("stand")
    await viewerTest.sleep(50)
    const stand = {can: v.state.canColor, pill: !document.getElementById("viewer-colors-pill").hidden}
    v.select("figure")
    await viewerTest.sleep(50)
    const figure = {can: v.state.canColor, pill: !document.getElementById("viewer-colors-pill").hidden, tool: !!tool()?.isConnected, icon: !!tool()?.querySelector('svg use[href$="#k-bucket"]')}
    return {before, stand, figure}
  })
  check("Colors is offered only for a selected part with one STL", !entry.before.can && !entry.stand.can && !entry.stand.pill && entry.figure.can && entry.figure.pill && entry.figure.tool && entry.figure.icon, entry)
  await page.keyboard.press("c")
  await page.waitForTimeout(100)
  let opened = await page.evaluate(() => cc.pushes("color_open").map(p => p.payload))
  check("C asks the server to open Colors on the part", opened.length === 1 && opened[0].object === "figure", opened)
  await page.waitForFunction(() => !viewerTest.viewer().colors.loading)

  // ---- Preparing ----
  const prep = await page.evaluate(async p => {
    const c = cc.c()
    c.noteFaces = 0
    viewerTest.push("viewer:color", p)
    const shown = cc.v().state.notice
    const bar = c.note.textContent
    for (let i = 0; i < 200 && !c.prep; i++) await viewerTest.sleep(25)
    await viewerTest.sleep(50)
    return {shown, bar, after: cc.v().state.notice, ms: c.prep?.ms, row: !c.row.hidden, film: cc.v().objects.get("figure").film?.visible}
  }, fresh)
  check("Preparing shows, then clears", prep.shown === "Preparing the parts…" && prep.bar === "Preparing the parts…" && prep.after === null && prep.row, prep)
  check("the stored paint film hides while the mode is on", prep.film === false, prep)
  const hint = await page.evaluate(() => cc.c().note.textContent)
  check("with no strokes the bar gives the hint", /a part to paint it/.test(hint), hint)

  // ---- hover ----
  let at = await hoverAt(HEAD)
  const hover = await page.evaluate(async at => {
    const c = cc.c()
    const tree = c.prep.tree
    const key = `pla:${c.p.current.color}`
    c.endHover()
    c.hoverAt(at.x, at.y)
    const node = viewerTest.parts.region(tree, [], at.face, key)
    const [a, b] = viewerTest.parts.range(tree, node)
    const dr = c.preview.geometry.drawRange
    const moving = [dr.start, dr.count]
    // Held still, the faces the click paints: the node refined, keeping the face under it.
    await viewerTest.sleep(250)
    const want = viewerTest.parts.refine(tree, node, {keep: [at.face]})
    const g = c.preview.geometry
    const shown = new Set()
    for (let k = g.drawRange.start; k < g.drawRange.start + g.drawRange.count; k += 3) shown.add(g.index.array[k] / 3)
    const rested = shown.size === want.length && want.every(f => shown.has(f))
    const z = [...cc.faces(c.hover.node)].map(f => cc.centroid(f)[2])
    return {node, hovered: c.hover?.node, range: [a, b], drawRange: moving, rested, refined: want.length, visible: c.preview.visible && c.border.visible, chip: c.chip.hidden ? null : c.chip.textContent, minZ: Math.min(...z), color: `#${c.preview.material.color.getHexString()}`}
  }, at)
  check("the hover previews parts.region()'s node, and held still the faces parts.refine() gives it", hover.node === hover.hovered && hover.drawRange[0] === 3 * hover.range[0] && hover.drawRange[1] === 3 * (hover.range[1] - hover.range[0]) && hover.rested && hover.visible, hover)
  check("hovering the head previews the head only, in the current colour", hover.minZ > 60 && hover.color === payload.current.color, {minZ: hover.minZ, color: hover.color})
  check("the chip gives the part's area and share", /^[\d,.]+ mm² · (<1|\d+)% of the part$/.test(hover.chip || ""), hover.chip)

  // ---- commit ----
  const pushed0 = await page.evaluate(() => cc.pushes("viewer:color_strokes").length)
  await click(HEAD)
  await page.waitForTimeout(350)
  let s = await st()
  const sent = await page.evaluate(n => cc.pushes("viewer:color_strokes").slice(n).map(p => p.payload), pushed0)
  const last = sent.at(-1)
  const stroke = last?.strokes?.[0]
  // What the stroke covers: its part refined, keeping its own face.
  const covered = await page.evaluate(([node, face]) => {
    const t = cc.c().prep.tree
    let a = 0
    for (const f of viewerTest.parts.refine(t, node, {keep: [face]})) a += t.faceArea[f]
    return a
  }, [hover.node, stroke?.part?.face ?? 0])
  const wellFormed =
    stroke &&
    stroke.color === payload.current.color &&
    stroke.material === "pla" &&
    stroke.name === payload.current.name &&
    stroke.erase === false &&
    stroke.part.at.length === 3 &&
    Number.isInteger(stroke.part.face) &&
    stroke.part.area_mm2 > 0 &&
    stroke.part.part_mm2 > stroke.part.area_mm2 &&
    /^[0-9a-f]{64}$/.test(stroke.part.stl_sha256 || "") &&
    last.areas?.length === 1 &&
    last.areas[0].color === stroke.color &&
    Math.abs(last.areas[0].area_mm2 - covered) < 0.1
  check("a click commits a stroke and pushes viewer:color_strokes once, debounced", s.strokes.length === 1 && s.strokes[0].node === hover.node && sent.length === 1 && last.object === "figure", {n: sent.length, s: s.strokes})
  check("the pushed stroke is well formed (colour, material, name, erase, part rule with face, areas, sha), with what each colour covers", wellFormed, {stroke, areas: last?.areas})
  const marker = await page.evaluate(() => {
    const c = cc.c()
    return {count: c.markers.geometry.attributes.position.count, parent: c.markers.parent === c.group, film: [...c.films.keys()]}
  })
  check("the stroke has a marker and the film shows its colour", marker.count === 1 && marker.parent && marker.film.includes(payload.current.color), marker)

  // ---- a Remove on the painted part ----
  await tapEl("#cv-colors-mode .k-seg-opt:nth-of-type(2)")
  at = await hoverAt(HEAD_BACK)
  const removeHover = await page.evaluate(() => ({node: cc.c().hover?.node, color: `#${cc.c().preview.material.color.getHexString()}`}))
  await click(HEAD_BACK)
  s = await st()
  const head = s.strokes[0], cut = s.strokes[1]
  const refine = cut && (await page.evaluate(([cut, head]) => ({child: cc.c().prep.tree.parent[cut.node] === head.node, smaller: cut.area < head.area}), [cut, head]))
  check("a Remove on the painted head takes the part of it under the cursor", cut?.erase && removeHover.node === cut.node && refine.child && refine.smaller, {refine, cut, removeHover})
  check("a Remove preview draws the part's own colour", removeHover.color === payload.base.color, removeHover.color)
  const film = await page.evaluate(([cut, head]) => {
    const c = cc.c()
    const painted = new Set()
    for (const m of c.films.values()) for (const i of m.geometry.index.array) painted.add((i / 3) | 0)
    // The Remove is the smaller part, so it sits on top of the head whichever came first.
    const took = viewerTest.parts.refine(c.prep.tree, cut.node, {keep: [cut.face]})
    const gone = new Set(took)
    const rest = [...viewerTest.parts.refine(c.prep.tree, head.node, {keep: [head.face]})].filter(f => !gone.has(f))
    return {erased: took.filter(f => painted.has(f)).length, rest: rest.length, kept: rest.filter(f => painted.has(f)).length}
  }, [cut, head])
  check("erased faces leave the film, the rest of the head stays", film.erased === 0 && film.rest > 0 && film.kept === film.rest, film)
  await tapEl("#cv-colors-mode .k-seg-opt:nth-of-type(1)")

  // ---- smaller strokes stay on top ----
  await page.evaluate(p => viewerTest.push("viewer:color", {...p, strokes: null, current: {color: "#ff7f00", material: "pla", name: "PLA Basic Orange"}}), fresh)
  await hoverAt(TORSO)
  for (let i = 0; i < 12; i++) await page.keyboard.press("]")
  const top = await page.evaluate(async head => {
    const c = cc.c()
    const drawn = () => {
      const g = c.preview.geometry
      const out = new Set()
      for (let k = g.drawRange.start; k < g.drawRange.start + g.drawRange.count; k += 3) out.add(g.index.array[k] / 3)
      return out
    }
    // The faces the head and its Remove hold: both smaller than the hover, in other colours.
    const held = []
    c.owner.forEach((o, f) => o >= 0 && held.push(f))
    const node = c.hover.node
    c.endHover()
    c.hoverAt(c.mouse.x, c.mouse.y)
    const moving = drawn()
    const indexed = c.preview.geometry.index !== c.preview.userData.order
    await viewerTest.sleep(250)
    const rested = drawn()
    const t = c.prep.tree
    let area = 0
    for (const f of rested) area += t.faceArea[f]
    return {
      bigger: c.hover.node === node && cc.inside(head.node, node) && t.area[node] > head.area,
      indexed,
      sizes: [moving.size, rested.size],
      over: [held.filter(f => moving.has(f)).length, held.filter(f => rested.has(f)).length],
      chip: parseFloat(c.chip.textContent.replace(/,/g, "")),
      area,
    }
  }, head)
  check("a stroke grown past smaller ones of other colours previews around them, and the chip gives what changes", top.bigger && top.indexed && top.sizes.every(n => n > 0) && top.over.every(n => n === 0) && Math.abs(top.chip - top.area) < 1, top)

  // ---- resize ----
  const ladder = await page.evaluate(() => {
    const c = cc.c()
    const tree = c.prep.tree
    const h = c.hover
    const list = viewerTest.parts.stops(tree, h.hit.face, c.context(), "pla:#ff7f00")
    return {list, node: h.node}
  })
  await page.keyboard.press("[")
  await page.keyboard.press("[")
  const down2 = await page.evaluate(() => cc.c().hover.node)
  const iTop = ladder.list.indexOf(ladder.node)
  check("[ and ] walk the hover through parts.stops()", iTop >= 2 && down2 === ladder.list[iTop - 2], {i: iTop, down2, list: ladder.list.length})
  // Shift+wheel too.
  // Mobile WebKit has no wheel to drive: there the event is dispatched as a browser would.
  await page.keyboard.down("Shift")
  try {
    await page.mouse.wheel(0, -130)
  } catch {
    await page.evaluate(() => {
      const canvas = cc.v().renderer.domElement
      const r = canvas.getBoundingClientRect()
      canvas.dispatchEvent(new WheelEvent("wheel", {deltaY: -130, shiftKey: true, bubbles: true, cancelable: true, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2}))
    })
  }
  await page.keyboard.up("Shift")
  await page.waitForTimeout(100)
  const wheeled = await page.evaluate(() => cc.c().hover.node)
  check("Shift+wheel up makes the hover bigger", wheeled === ladder.list[iTop - 2 + 2] || wheeled === ladder.list[iTop - 1], {wheeled, expect: ladder.list.slice(iTop - 2, iTop + 1)})
  await page.keyboard.press("Escape")
  await page.evaluate(p => viewerTest.push("viewer:color", {...p, strokes: [], command: null}), fresh)
  await page.waitForTimeout(100)
  await click(TORSO)
  s = await st()
  const t0 = s.strokes[0]
  const steps = await page.evaluate(t0 => viewerTest.parts.stops(cc.c().prep.tree, t0.face, [], `pla:${cc.c().p.current.color}`), t0)
  const i0 = steps.indexOf(t0.node)
  await tapEl("#viewer-colors-bigger")
  const bigger = (await st()).strokes[0].node
  await tapEl("#viewer-colors-smaller")
  await tapEl("#viewer-colors-smaller")
  const smaller = (await st()).strokes[0].node
  check("Bigger and Smaller step the last stroke through stops()", i0 >= 1 && bigger === steps[i0 + 1] && smaller === steps[i0 - 1], {i0, bigger, smaller, steps: steps.length})

  // ---- undo / redo ----
  await page.keyboard.press("ControlOrMeta+z")
  const undone = (await st()).strokes[0].node
  await page.keyboard.press("ControlOrMeta+Shift+z")
  const redone = (await st()).strokes[0].node
  check("Cmd/Ctrl+Z undoes and Shift+Cmd/Ctrl+Z redoes", undone === t0.node && redone === smaller, {undone, redone})

  // ---- mirror ----
  await page.evaluate(p => viewerTest.push("viewer:color", {...p, strokes: [], command: null}), fresh)
  await page.waitForTimeout(100)
  const mirrorShown = await page.evaluate(() => !document.getElementById("viewer-colors-mirror").hidden)
  await tapEl("#viewer-colors-mirror")
  await click(ARM_R)
  s = await st()
  const pair = s.strokes.length === 2 && (await page.evaluate(([a, b]) => {
    const mean = node => {
      const fs = [...cc.faces(node)]
      return fs.reduce((x, f) => x + cc.centroid(f)[0], 0) / fs.length
    }
    return {a: mean(a.node), b: mean(b.node), linked: a.twin === b.id && b.twin === a.id, area: [a.area, b.area]}
  }, s.strokes))
  check("Mirror is offered on the symmetric figure, and a stroke on one arm takes the other", mirrorShown && pair && pair.linked && pair.a > 10 && pair.b < -10 && Math.abs(Math.log(pair.area[0] / pair.area[1])) < 0.35, pair)
  await tapEl("#viewer-colors-undo")
  check("one Undo takes the pair back", (await st()).strokes.length === 0)
  await tapEl("#viewer-colors-mirror")
  const mirrorOff = await page.evaluate(() => cc.c().mirrorOn)
  check("Mirror turns off", mirrorOff === false)

  // ---- markers: hit test, pick, move, recolour, delete ----
  await click(ARM_R)
  s = await st()
  const m0 = s.strokes[0]
  const hits = await page.evaluate(m0 => {
    const c = cc.c()
    const r = c.viewer.root.getBoundingClientRect()
    const p = c.screen(m0.at)
    const x = r.left + p.x, y = r.top + p.y
    return {
      x, y,
      near: c.markerAt(x + 15, y, 22)?.id ?? null, far: c.markerAt(x + 30, y, 22)?.id ?? null,
      mouseNear: c.markerAt(x + 8, y, 10)?.id ?? null, mouseFar: c.markerAt(x + 15, y, 10)?.id ?? null,
    }
  }, m0)
  check("a marker takes a tap within 22 px, not beyond", hits.near === m0.id && hits.far === null, hits)
  check("a marker takes a mouse click within 10 px, so a click beside it paints", hits.mouseNear === m0.id && hits.mouseFar === null, hits)
  await page.mouse.move(hits.x + 4, hits.y)
  await page.mouse.down()
  await page.mouse.up()
  await page.waitForTimeout(150)
  let pick = await page.evaluate(() => ({picked: cc.c().picked, target: cc.c().target, pill: !document.getElementById("viewer-colors-pick").hidden}))
  check("a click on a marker picks it and shows its pill", pick.picked && pick.target === m0.id && pick.pill, pick)
  await page.evaluate(p => viewerTest.push("viewer:color", {...p, strokes: null, current: {color: "#00ae42", material: "pla", name: "PLA Basic Green"}}), fresh)
  s = await st()
  check("a palette pick while a marker is picked recolours its stroke", s.strokes[0].color === "#00ae42" && s.strokes.length === 1, s.strokes[0].color)
  // Drag the marker to the left arm.
  // WebKit dispatches mouse moves on whole CSS pixels. Raycast the same pixel we send.
  const dest = await page.evaluate(l => {
    const target = cc.at(l)
    const x = Math.round(target.x), y = Math.round(target.y)
    return {x, y, face: cc.c().hitAt(x, y).face}
  }, ARM_L)
  await page.mouse.move(hits.x, hits.y)
  await page.mouse.down()
  const perFrame = await page.evaluate(async ([from, to]) => {
    const c = cc.c()
    let moves = 0
    c.move = function (...args) {
      moves++
      return Object.getPrototypeOf(this).move.apply(this, args)
    }
    const canvas = cc.v().renderer.domElement
    for (let i = 1; i <= 6; i++) {
      const k = (0.25 * i) / 6
      canvas.dispatchEvent(new PointerEvent("pointermove", {bubbles: true, pointerId: c.press.id, pointerType: "mouse", buttons: 1, clientX: from.x + (to.x - from.x) * k, clientY: from.y + (to.y - from.y) * k}))
    }
    const sync = moves
    await viewerTest.frame()
    await viewerTest.frame()
    delete c.move
    return {sync, framed: moves}
  }, [hits, dest])
  check("a marker drag moves its stroke once per frame, however many moves arrive", perFrame.sync === 0 && perFrame.framed === 1, perFrame)
  await page.mouse.move((hits.x + dest.x) / 2, (hits.y + dest.y) / 2, {steps: 4})
  await page.mouse.move(dest.x, dest.y, {steps: 4})
  await page.mouse.up()
  await page.waitForTimeout(150)
  s = await st()
  const moved = s.strokes[0]
  const expected = await page.evaluate(([face, area]) => {
    const c = cc.c()
    const list = viewerTest.parts.stops(c.prep.tree, face, [], "pla:#00ae42")
    let best = list[0]
    for (const v of list) if (Math.abs(Math.log(c.prep.tree.area[v] / area)) < Math.abs(Math.log(c.prep.tree.area[best] / area))) best = v
    return best
  }, [dest.face, m0.area])
  check("dragging a marker moves its stroke and re-resolves it where it lands", moved.face === dest.face && moved.node === expected && moved.at[0] < 0, {moved, expected, dest: dest.face})
  await page.mouse.move(dest.x + 2, dest.y)
  await page.mouse.down()
  await page.mouse.up()
  await page.waitForTimeout(100)
  pick = await page.evaluate(() => cc.c().picked)
  if (!pick) {
    await page.mouse.down()
    await page.mouse.up()
  }
  await page.keyboard.press("Delete")
  check("Delete removes the picked stroke", (await st()).strokes.length === 0)

  // ---- the server's commands ----
  await click(HEAD)
  await click(TORSO)
  await page.evaluate(p => viewerTest.push("viewer:color", {...p, strokes: null, current: {color: "#00ae42", material: "pla", name: "PLA Basic Green"}, command: {name: "recolor", n: 1, from: {color: "#00ae42", material: "pla"}, to: {color: "#0a2989", material: "pla", name: "PLA Basic Navy"}}}), fresh)
  s = await st()
  check("command recolor moves every stroke of a colour to the new one", s.strokes.length === 2 && s.strokes.every(x => x.color === "#0a2989"), s.strokes.map(x => x.color))
  await page.evaluate(p => viewerTest.push("viewer:color", {...p, strokes: null, command: {name: "recolor", n: 1, from: {color: "#0a2989", material: "pla"}, to: {color: "#00ae42", material: "pla"}}}), fresh)
  check("a command runs once per n", (await st()).strokes.every(x => x.color === "#0a2989"))
  const own = await page.evaluate(async p => {
    const n = cc.pushes("viewer:color_strokes").length
    viewerTest.push("viewer:color", {...p, strokes: null, command: {name: "recolor", n: 2, from: {color: "#0a2989", material: "pla"}, to: {...p.base, name: "", erase: true}}})
    await viewerTest.sleep(0)
    return {sent: cc.pushes("viewer:color_strokes").length - n, erase: cc.c().strokes.map(s => s.erase)}
  }, fresh)
  check("recolour to the part's own colour makes erasers, and reports them at once", own.sent === 1 && own.erase.length === 2 && own.erase.every(Boolean), own)
  await page.evaluate(p => viewerTest.push("viewer:color", {...p, strokes: null, command: {name: "clear", n: 3}}), fresh)
  check("command clear takes every stroke off", (await st()).strokes.length === 0)

  // ---- Shift-click, Enter, errors ----
  await click(HEAD)
  await click(HEAD_BACK, {shift: true})
  s = await st()
  check("Shift-click does the opposite of the mode", s.strokes.length === 2 && !s.strokes[0].erase && s.strokes[1].erase, s.strokes.map(x => x.erase))
  const n0 = await page.evaluate(() => viewerTest.pushes.length)
  await page.keyboard.press("Enter")
  await page.waitForTimeout(250)
  const order = await page.evaluate(n => viewerTest.pushes.slice(n).map(p => p.event), n0)
  check("Enter sends the waiting strokes, then color_apply", order.join() === "viewer:color_strokes,color_apply", order)

  // ---- keys on the panel's controls ----
  // A chip and Apply off the canvas, sending what the panel's phx-click would.
  await page.evaluate(() => {
    for (const [id, event] of [["colors-chip-pla-ff0000", "color_pick"], ["colors-apply", "color_apply"]]) {
      const b = document.createElement("button")
      b.id = id
      b.className = "test-control"
      b.addEventListener("click", () => viewerTest.hook.pushEvent(event, {}))
      document.body.append(b)
    }
    window.lastPush = () => viewerTest.pushes.length
    // A picked marker, which Backspace on the canvas would delete.
    const c = cc.c()
    c.target = c.strokes.at(-1).id
    c.picked = true
    document.getElementById("colors-chip-pla-ff0000").focus()
  })
  let n1 = await page.evaluate(() => lastPush())
  await page.keyboard.press("Enter")
  // WebKit goes back a page on a real Backspace that nothing takes.
  await page.evaluate(() => document.activeElement.dispatchEvent(new KeyboardEvent("keydown", {key: "Backspace", bubbles: true, cancelable: true})))
  await page.waitForTimeout(100)
  const onChip = await page.evaluate(n => {
    cc.c().picked = false
    return {events: viewerTest.pushes.slice(n).map(p => p.event), strokes: cc.c().strokes.length}
  }, n1)
  check("Enter and Backspace on a focused chip are the chip's: color_pick, not color_apply or a delete", onChip.events.join() === "color_pick" && onChip.strokes === 2, onChip)
  n1 = await page.evaluate(() => {
    cc.c().undo()
    document.getElementById("colors-apply").focus()
    return lastPush()
  })
  await page.keyboard.press("Enter")
  await page.waitForTimeout(100)
  const onApply = await page.evaluate(n => viewerTest.pushes.slice(n).map(p => p.event), n1)
  check("Enter on a focused Apply sends the waiting strokes first", onApply.join() === "viewer:color_strokes,color_apply", onApply)
  await page.evaluate(() => {
    const menu = document.createElement("div")
    menu.id = "test-menu"
    menu.className = "test-control"
    menu.popover = "auto"
    document.body.append(menu)
    menu.showPopover()
  })
  await page.keyboard.press("Escape")
  const esc = await page.evaluate(() => ({on: cc.c().on, menu: document.getElementById("test-menu").matches(":popover-open")}))
  check("Esc with a menu open closes the menu, not Colors", esc.on && !esc.menu, esc)
  await page.evaluate(() => document.querySelectorAll(".test-control").forEach(el => el.remove()))

  // ---- a mode that can't send: nothing goes back ----
  await page.evaluate(() => {
    const c = cc.c()
    window.onStrokes = c.onStrokes
    c.onStrokes = null
    c.renderBar()
  })
  const lookOnly = {before: (await st()).strokes.length}
  await click(TORSO)
  await page.keyboard.press("ControlOrMeta+z")
  Object.assign(lookOnly, await page.evaluate(() => ({strokes: cc.c().strokes.length, hover: !!cc.c().hover, note: cc.c().note.textContent, undo: document.getElementById("viewer-colors-undo").disabled})))
  await page.evaluate(() => {
    cc.c().onStrokes = window.onStrokes
    cc.c().renderBar()
  })
  check("a mode that can't send looks only: hover, no strokes, the bar says why", lookOnly.strokes === lookOnly.before && lookOnly.hover && lookOnly.note === "Ask in the chat to change the paint" && lookOnly.undo, lookOnly)
  const error = await page.evaluate(async () => {
    const hook = viewerTest.hook
    const push = hook.pushEvent
    hook.pushEvent = (event, payload) => (event === "viewer:color_strokes" ? Promise.resolve({error: "Too many strokes on Figure: merge some colours"}) : push(event, payload))
    cc.c().undo()
    await viewerTest.sleep(400)
    hook.pushEvent = push
    return cc.v().state.notice
  })
  check("an {error} reply shows in the viewer", error === "Too many strokes on Figure: merge some colours", error)

  // ---- restore ----
  const beforeProposal = (await st()).strokes.map(x => x.face)
  await page.evaluate(p => viewerTest.push("viewer:color", p), payload)
  await page.waitForTimeout(100)
  const restored = await page.evaluate(() => {
    const c = cc.c()
    const e = cc.v().objects.get("figure")
    const counts = Object.fromEntries([...c.films].map(([hex, m]) => [hex, m.geometry.drawRange.count / 3]))
    const labels = e.paint.labels
    let head = 0, soles = 0
    for (const l of labels) (l === 2 ? head++ : l === 1 ? soles++ : 0)
    return {counts, head, soles, strokes: c.strokes.length, outlines: c.outlines.geometry.attributes.position.count}
  })
  check("viewer:color with strokes and locked restores the film: the head stroke over the locked soles", restored.strokes === 1 && restored.counts["#f7e6de"] === restored.head && restored.counts["#3b3b3b"] === restored.soles && restored.outlines > 0, restored)
  await page.keyboard.press("ControlOrMeta+z")
  const replaced = (await st()).strokes.map(x => x.face)
  await page.keyboard.press("ControlOrMeta+Shift+z")
  const proposed = (await st()).strokes.map(x => x.face)
  check("strokes the agent's proposal replaced come back with Undo", replaced.join() === beforeProposal.join() && proposed.join() === String(payload.strokes[0].part.face), {beforeProposal, replaced, proposed})
  const repaints = await page.evaluate(() => {
    const c = cc.c()
    let n = 0
    c.paint = function () {
      n++
      return Object.getPrototypeOf(this).paint.call(this)
    }
    const p = {...c.p, strokes: null}
    viewerTest.push("viewer:color", {...p, current: {color: "#ff0000", material: "pla", name: "PLA Basic Red"}})
    viewerTest.push("viewer:color", {...p, busy: true})
    viewerTest.push("viewer:color", {...p, busy: false})
    const quiet = n
    viewerTest.push("viewer:color", {...p, show: false})
    viewerTest.push("viewer:color", {...p, show: true})
    delete c.paint
    return {quiet, shown: n - quiet}
  })
  check("a palette pick or Applying leaves the film; Show paint redraws it", repaints.quiet === 0 && repaints.shown === 2, repaints)

  // ---- show, busy ----
  const shown = await page.evaluate(async p => {
    viewerTest.push("viewer:color", {...p, strokes: null, show: false})
    const off = [...cc.c().films.values()].some(m => m.visible) || cc.c().outlines.visible
    viewerTest.push("viewer:color", {...p, strokes: null, show: true, busy: true})
    const busy = {note: cc.c().note.textContent, disabled: document.querySelector("#cv-colors-mode .k-seg-opt").disabled, hit: cc.c().hitAt(innerWidth / 2, innerHeight / 2)}
    viewerTest.push("viewer:color", {...p, strokes: null, busy: false})
    return {off, busy}
  }, payload)
  check("Show paint off hides the film; busy locks the canvas", !shown.off && shown.busy.note === "Applying the colors…" && shown.busy.disabled && shown.busy.hit === null, shown)

  // ---- idle ----
  await page.mouse.move(5, 5)
  await page.waitForTimeout(300)
  const idle = await page.evaluate(() => viewerTest.measure(() => viewerTest.sleep(1500)))
  check("an idle Colors view draws nothing", idle.frames === 0, `${idle.frames} frames in 1.5 s`)

  // ---- dark theme ----
  const dark = await page.evaluate(async () => {
    const c = cc.c()
    const before = c.markers.material.uniforms.uRing.value.getHexString()
    document.documentElement.dataset.theme = "dark"
    await viewerTest.sleep(100)
    const t = cc.v().theme
    const u = c.markers.material.uniforms
    const out = {before, ring: u.uRing.value.getHexString(), surface: t.surface.getHexString(), ink: u.uInk.value.equals(t.labelColor), outline: c.outlines.material.color.equals(t.labelColor) && c.outlines.material.opacity === Math.min(1, t.label3Alpha * 1.6), tint: !c.border || c.border.material.color.equals(t.tint)}
    document.documentElement.dataset.theme = "light"
    await viewerTest.sleep(50)
    return out
  })
  check("the dark theme recolours the markers, outlines and border", dark.ring !== dark.before && dark.ring === dark.surface && dark.ink && dark.outline && dark.tint, dark)

  // ---- leaving ----
  const closes = await page.evaluate(() => cc.pushes("color_close").length)
  await page.keyboard.press("Escape")
  const pick2 = await page.evaluate(() => cc.c().on)
  if (pick2) await page.keyboard.press("Escape")
  const left = await page.evaluate(closes => {
    const c = cc.c()
    const v = cc.v()
    return {
      on: c.on,
      close: cc.pushes("color_close").length - closes,
      group: !!c.group.parent,
      row: !c.row.hidden,
      chip: !c.chip.hidden,
      pick: !document.getElementById("viewer-colors-pick").hidden,
      film: v.objects.get("figure").film?.visible,
      controls: v.controls.scheme === "default" && v.controls.enabled,
      state: v.state.colors,
    }
  }, closes)
  check("Esc leaves: color_close, nothing left on the part, the stored film back, controls as before", !left.on && left.close === 1 && !left.group && !left.row && !left.chip && !left.pick && left.film === true && left.controls && !left.state, left)
  const reconnect = await page.evaluate(async p => {
    viewerTest.push("viewer:color", p)
    for (let i = 0; i < 40 && !cc.c().prep; i++) await viewerTest.sleep(25)
    const opens = cc.pushes("color_open").length
    viewerTest.hook.reconnected()
    const c = cc.c()
    return {on: c.on, group: !!c.group.parent, row: !c.row.hidden, film: cc.v().objects.get("figure").film?.visible, opens: cc.pushes("color_open").length - opens}
  }, payload)
  check("{on: false} on reconnect leaves nothing behind, and with nothing painted asks for nothing", !reconnect.on && !reconnect.group && !reconnect.row && reconnect.film === true && reconnect.opens === 0, reconnect)
  await startColors()
  await click(HEAD)
  const reoffer = await page.evaluate(() => {
    const opens = cc.pushes("color_open").length
    viewerTest.hook.reconnected()
    return {on: cc.c().on, sent: cc.pushes("color_open").slice(opens).map(p => ({object: p.payload.object, strokes: p.payload.strokes.length, part: !!p.payload.strokes[0]?.part}))}
  })
  check("a reconnect gives unapplied strokes back: color_open with them", !reoffer.on && reoffer.sent.length === 1 && reoffer.sent[0].object === "figure" && reoffer.sent[0].strokes === 1 && reoffer.sent[0].part, reoffer)

  // ---- reopening keeps no stale GPU objects ----
  const reopen = await page.evaluate(async ([p, head]) => {
    const v = cc.v()
    const cycle = async () => {
      viewerTest.push("viewer:color", p)
      for (let i = 0; i < 40 && !cc.c().prep; i++) await viewerTest.sleep(25)
      const at = cc.at(head)
      cc.c().hoverAt(at.x, at.y)
      await viewerTest.frame()
      await viewerTest.frame()
      viewerTest.push("viewer:color", {on: false})
      await viewerTest.frame()
    }
    await cycle()
    const base = v.renderer.info.memory.geometries
    for (let i = 0; i < 5; i++) await cycle()
    return {base, after: v.renderer.info.memory.geometries}
  }, [payload, HEAD])
  check("five more opens and closes leave the GPU's geometries as one did", reopen.after === reopen.base, reopen)

  // ---- hover cost on the 110k feeder ----
  await open("heavy", 4)
  const heavy = await page.evaluate(async () => {
    const v = cc.v()
    v.select("feeder")
    viewerTest.push("viewer:color", {on: true, object: "feeder", base: {color: "#f59e0b", material: "pla"}, current: {color: "#1d4ed8", material: "pla"}, strokes: [], locked: [], show: true, busy: false})
    for (let i = 0; i < 400 && !v.colors.prep; i++) await viewerTest.sleep(25)
    await viewerTest.sleep(600)
    // What a frame of this scene costs anyway, with nothing moving but the frame.
    const base = await viewerTest.measure(async () => {
      for (let i = 0; i < 60; i++) {
        v.requestRender()
        await viewerTest.frame()
      }
    })
    return {faces: v.colors.prep?.tree.F, prep: v.colors.prep?.ms, base}
  })
  const box = await page.evaluate(() => {
    const v = cc.v()
    const b = v.objects.worldBox(v.objects.get("feeder"))
    const r = v.renderer.domElement.getBoundingClientRect()
    const P = (x, y, z) => {
      const p = new viewerTest.THREE.Vector3(x, y, z).project(v.camera)
      return [r.left + ((p.x + 1) / 2) * r.width, r.top + ((1 - p.y) / 2) * r.height]
    }
    const c = b.getCenter(new viewerTest.THREE.Vector3())
    return {a: P(b.min.x, c.y, c.z), b: P(b.max.x, c.y, c.z)}
  })
  const timing = await page.evaluate(async ({a, b}) => {
    const c = cc.c()
    const costs = []
    const hoverAt = c.hoverAt.bind(c)
    c.hoverAt = (x, y) => {
      const t = performance.now()
      hoverAt(x, y)
      costs.push(performance.now() - t)
    }
    const canvas = cc.v().renderer.domElement
    const frames = await viewerTest.measure(async () => {
      for (let i = 0; i <= 60; i++) {
        const k = i / 60
        canvas.dispatchEvent(new PointerEvent("pointermove", {bubbles: true, pointerType: "mouse", clientX: a[0] + (b[0] - a[0]) * k, clientY: a[1] + (b[1] - a[1]) * k}))
        await viewerTest.frame()
      }
    })
    delete c.hoverAt
    costs.sort((x, y) => x - y)
    return {frames, hover: {n: costs.length, p50: +costs[costs.length >> 1]?.toFixed(2), p95: +costs[Math.floor(costs.length * 0.95)]?.toFixed(2)}, previewed: !!c.hover}
  }, box)
  check("hovering the 110k feeder: the hover under 4 ms at p95, its frames within 1.5 ms of the scene's own", heavy.faces > 100000 && timing.previewed && timing.hover.p95 < 4 && timing.frames.p95 < heavy.base.p95 + 1.5, {heavy, timing})

  return results.join("\n")
}
