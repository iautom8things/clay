// Print mode's plates (plates.js, DESIGN.md 7.13) in WebKit with iPhone emulation, on the
// plates fixture (make_fixtures.py): drags and pinches are the harness's synthetic touch
// pointers, taps are real.
//
//   uv run --project py python assets/viewer-test/make_fixtures.py
//   assets/viewer-test/build.sh && python3 assets/viewer-test/serve.py 8765 &
//   playwright-cli -s=plates open --config=assets/viewer-test/iphone-webkit.json http://localhost:8765/
//   playwright-cli -s=plates run-code "$(cat assets/viewer-test/plates-check.js)"
//
// Returns one line per check.
// 16 checks: make viewer-check CHECK=plates DEVICE=phone fails when fewer pass.
async page => {
  const results = []
  const check = (name, pass, detail = "") => results.push(`${pass ? "PASS" : "FAIL"}  ${name}  ${typeof detail === "string" ? detail : JSON.stringify(detail)}`)
  // The scene loads after Print mode begins, as on a reload into ?tab=print.
  await page.goto(`${page.url().replace(/[?#].*$/, "")}?mode=none`)
  await page.waitForFunction(() => window.viewerTest)
  const layout = await page.evaluate(async () => {
    const layout = await (await fetch("fixtures/plates-layout.json")).json()
    window.layout = layout
    // Helpers for the checks below.
    window.plates = {
      v: () => viewerTest.viewer(),
      p: () => viewerTest.viewer().plates,
      // Nothing moving, the camera included (an orbit coasts to a stop).
      settled: () => {
        const v = viewerTest.viewer()
        const p = v.plates
        const camera = v.camera.position.toArray().map(x => x.toFixed(2)).join()
        const still = camera === plates.camera
        plates.camera = camera
        return still && !p.anims.size && !v.tween && !p.plateFade && !p.floorFade && !p.fades.length && !v.state.loading
      },
      // Where a point on plate n shows on the screen.
      screen: (n, [x, y]) => {
        const v = viewerTest.viewer()
        const o = v.plates.origin(n)
        const q = new viewerTest.THREE.Vector3(o.x + x, o.y + y, o.z).project(v.camera)
        const r = v.renderer.domElement.getBoundingClientRect()
        return [r.left + ((q.x + 1) / 2) * r.width, r.top + ((1 - q.y) / 2) * r.height]
      },
      // Each printed part where Clay.Plates put it, by its matrix.
      offTarget: () => {
        const v = viewerTest.viewer()
        const off = []
        for (const [id, t] of v.plates.targets) {
          const e = v.objects.get(id)
          if (!e || t.matrix.elements.some((x, i) => Math.abs(x - e.group.matrix.elements[i]) > 1e-3)) off.push(id)
        }
        return off
      },
      at: id => viewerTest.viewer().plates.targets.get(id),
      places: () => viewerTest.pushes.filter(p => p.event === "plates_place").map(p => p.payload),
      names: () => viewerTest.viewer().plates.payload.plates.map(p => `${p.n}. ${p.name}`),
      // Both plates in view, for drags from one to the other.
      both: () => {
        const v = viewerTest.viewer()
        const {THREE} = viewerTest
        const p = v.plates
        const box = new THREE.Box3(p.origin(1), p.origin(p.payload.plates.length).add(new THREE.Vector3(256, 256, 20)))
        v.fit(new THREE.Vector3(-0.42, -1, 1.15).normalize(), box, {animate: false})
      },
      key: (key, extra = {}) => document.body.dispatchEvent(new KeyboardEvent("keydown", {key, bubbles: true, ...extra})),
    }
    viewerTest.push("viewer:plates", structuredClone(layout))
    return layout
  })
  const settle = () => page.waitForFunction(() => plates.settled(), null, {timeout: 20000}).then(() => page.waitForTimeout(150))
  // A drag on the plates from (plate, at) to (plate, at), as one finger.
  const drag = async (from, to) => {
    const [a, b] = await page.evaluate(([from, to]) => [plates.screen(...from), plates.screen(...to)], [from, to])
    const inside = ([x, y]) => x > 0 && y > 0 && x < 390 && y < 844
    if (!inside(a) || !inside(b)) return check(`a drag from ${JSON.stringify(from)} to ${JSON.stringify(to)} is on the screen`, false, {a, b})
    await page.evaluate(([a, b]) => viewerTest.gesture([[a, b]], {steps: 16}), [a, b])
    await settle()
  }

  await page.evaluate(() => {
    const el = document.getElementById("viewer")
    el.dataset.sceneUrl = "fixtures/plates.json"
    viewerTest.hook.updated()
  })
  await page.waitForFunction(() => viewerTest.viewer().state.count === 5, null, {timeout: 60000})
  await settle()
  let state = await page.evaluate(() => ({off: plates.offTarget(), targets: plates.p().targets.size, jig: plates.v().objects.get("jig").group.visible}))
  check("parts that load after Print mode begins fly to their spots; the jig fades", state.targets === 4 && !state.off.length && !state.jig, state)

  state = await page.evaluate(() => {
    plates.v().select("lid")
    plates.v().ui.render(plates.v().state)
    plates.key("w")
    return {tools: [...document.querySelectorAll("#viewer [data-tool]")].map(b => b.dataset.tool), move: plates.v().state.move}
  })
  const blocked = ["move", "rotate", "hide", "isolate", "section", "explode", "motion", "measure", "surface"]
  check("the tools that would fight the layout are gone, W too", !state.tools.some(t => blocked.includes(t)) && !state.move, state)

  const idle = await page.evaluate(() => viewerTest.measure(() => viewerTest.sleep(1500)))
  check("an idle Print mode draws nothing", idle.frames === 0, `${idle.frames} frames in 1.5 s`)

  await drag([1, [160, 60]], [1, [160, 150]])
  state = await page.evaluate(() => ({places: plates.places(), at: plates.at("lid").at, off: plates.offTarget()}))
  const [put] = state.places
  const rounded = v => Math.abs(v * 100 - Math.round(v * 100)) < 1e-6
  check(
    "a drop sends one plates_place, rounded as the server keeps it, and the part stays there",
    state.places.length === 1 && put.id === "lid" && put.plate === 1 && put.turn_z === 0 && put.at.every(rounded) && Math.hypot(put.at[0] - 160, put.at[1] - 150) < 3 && put.at.join() === state.at.join() && !state.off.length,
    state,
  )

  await drag([1, state.at], [1, [70, 60]])
  state = await page.evaluate(() => ({places: plates.places().length, at: plates.at("lid").at, off: plates.offTarget()}))
  check("a drop onto another part sends nothing and the part goes back", state.places === 1 && state.at.join() === put.at.join() && !state.off.length, state)

  state = await page.evaluate(async () => {
    plates.v().select("lid")
    plates.key("r")
    plates.key("r", {repeat: true})
    await viewerTest.frame()
    await viewerTest.frame()
    const p = plates.p()
    return {places: plates.places().slice(1), turning: p.anims.has("lid"), buttons: !p.turnEl.hidden, names: plates.names()}
  })
  check(
    "R turns the selected part 15° once, the turn buttons stay up, the plate keeps its name",
    state.places.length === 1 && state.places[0].turn_z === 15 && state.turning && state.buttons && state.names[0] === "1. Lids and bases",
    state,
  )
  await settle()

  const button = await page.locator("#viewer .cv-plates-turn button[data-turn='-1']").boundingBox()
  await page.touchscreen.tap(button.x + button.width / 2, button.y + button.height / 2)
  await settle()
  state = await page.evaluate(() => ({last: plates.places().at(-1), label: document.querySelector("#viewer .cv-plates-turn button[data-turn='-1']").getAttribute("aria-label")}))
  check("the clockwise button turns it back", state.last.turn_z === 0 && state.label === "Turn clockwise 15°", state)

  // A second finger mid-press: a pinch, not a drag.
  state = await page.evaluate(async () => {
    const before = plates.places().length
    const camera = plates.v().camera.position.clone()
    const [a, b] = [plates.screen(1, plates.at("lid").at), plates.screen(1, [40, 200])]
    const one = viewerTest.finger(...a)
    const two = viewerTest.finger(...b)
    for (let s = 1; s <= 8; s++) {
      one.move(a[0] + 6 * s, a[1])
      await viewerTest.frame()
    }
    one.up(a[0] + 48, a[1])
    two.up(...b)
    await viewerTest.sleep(600)
    const p = plates.p()
    return {pushed: plates.places().length - before, press: !!p.press, drag: !!p.drag, off: plates.offTarget(), swung: +plates.v().camera.position.distanceTo(camera).toFixed(1)}
  })
  check("a second finger ends the press: nothing moves or saves, the view doesn't swing", !state.pushed && !state.press && !state.drag && !state.off.length && state.swung < 1, state)
  await settle()

  await page.evaluate(() => plates.both())
  await drag([1, await page.evaluate(() => plates.at("lid").at)], [2, [130, 100]])
  state = await page.evaluate(() => ({last: plates.places().at(-1), names: plates.names(), plate: plates.p().payload.plate, off: plates.offTarget()}))
  check(
    "a part moved to another plate renames both plates",
    state.last.plate === 2 && state.names.join("|") === "1. Base|2. Peg, Clip, Lid" && state.plate === 2 && !state.off.length,
    state,
  )

  await page.evaluate(() => plates.both())
  await drag([1, [70, 60]], [2, [70, 40]])
  state = await page.evaluate(() => ({last: plates.places().at(-1), names: plates.names(), plate: plates.p().payload.plate, groups: plates.p().plates.length, off: plates.offTarget()}))
  check(
    "a plate left empty closes up and the rest renumber",
    state.last.id === "base" && state.last.plate === 2 && state.names.join("|") === "1. 4 parts" && state.plate === 1 && state.groups === 1 && !state.off.length,
    state,
  )

  for (const flag of ["read_only", "busy"]) {
    await page.evaluate(flag => viewerTest.push("viewer:plates", {...structuredClone(plates.p().payload), on: true, [flag]: true}), flag)
    await settle()
    const before = await page.evaluate(() => plates.places().length)
    await drag([1, await page.evaluate(() => plates.at("peg").at)], [1, [200, 60]])
    state = await page.evaluate(before => {
      plates.v().select("peg")
      plates.key("r")
      return {pushed: plates.places().length - before, peg: plates.at("peg").at, buttons: !plates.p().turnEl.hidden, off: plates.offTarget()}
    }, before)
    check(`${flag}: no drags, no turns, no turn buttons`, !state.pushed && state.peg.join() === "60,200" && !state.buttons && !state.off.length, state)
  }

  // A theme change repaints the plates where they are; so does a bed that only gained its
  // no-go areas (the catalog's bed, then the planner's).
  state = await page.evaluate(async () => {
    const p = plates.p()
    const before = p.plates.map(x => x.group)
    const map = p.plates[0].top.material.map
    document.documentElement.dataset.theme = "dark"
    await viewerTest.frame()
    const theme = {same: p.plates.every((x, i) => x.group === before[i]), rising: !!p.plateFade, repainted: p.plates[0].top.material.map !== map}
    const face = p.plates[0].face
    viewerTest.push("viewer:plates", {...structuredClone(p.payload), busy: false, read_only: false, bed: {...p.payload.bed, exclude: []}})
    const bed = {same: p.plates.every((x, i) => x.group === before[i]), rising: !!p.plateFade, repainted: p.plates[0].face !== face}
    delete document.documentElement.dataset.theme
    return {theme, bed}
  })
  check("a theme change or new no-go areas repaint the plates where they stand", Object.values(state).every(x => x.same && !x.rising && x.repainted), state)

  state = await page.evaluate(() => {
    viewerTest.push("viewer:plates", {...structuredClone(plates.p().payload), busy: false, plates: []})
    return plates.p().chipEl.textContent
  })
  check("with no plates and nothing laying them out, the chip says so", state === "No plates", state)

  await page.evaluate(() => viewerTest.push("viewer:plates", {on: false}))
  await page.waitForTimeout(1300)
  await settle()
  state = await page.evaluate(() => {
    const v = plates.v()
    const off = v.objects.list().filter(e => e.base && e.group.matrix.elements.some((x, i) => Math.abs(x - e.base.elements[i]) > 1e-3)).map(e => e.id)
    const jig = v.objects.get("jig")
    return {stage: !!v.plates.stage, off, jig: jig.group.visible && jig.meshes.every(m => m.material.opacity > 0), blocked: v.state.blocked, grid: v.grid.visible, chip: !!document.querySelector(".cv-plates-chip")}
  })
  check("{on: false} puts the assembly back as it was", !state.stage && !state.off.length && state.jig && !state.blocked && state.grid && !state.chip, state)

  // A mode that starts during the way back (the Assembly guide) finishes it at once.
  state = await page.evaluate(() => {
    viewerTest.push("viewer:plates", structuredClone(layout))
    viewerTest.push("viewer:plates", {on: false})
    const p = plates.p()
    const leaving = p.leaving
    p.finish()
    return {leaving, stage: !!p.stage, restylers: plates.v().objects.restylers.size, blocked: plates.v().state.blocked}
  })
  check("finish() ends the way back at once", state.leaving && !state.stage && !state.restylers && !state.blocked, state)
  return results.join("\n")
}
