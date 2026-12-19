// Drafts stay read-only while inspection tools and scene updates keep working.
// Uses the real ModelViewer hook on the figure and motion fixtures, like coloring-check.
// 37 checks: make viewer-check CHECK=areas DEVICE=desktop|phone.
async page => {
  const results = []
  const check = (name, pass, detail = "") => results.push(`${pass ? "PASS" : "FAIL"}  ${name}  ${JSON.stringify(detail)}`)
  const root = page.url().replace(/[?#].*$/, "")
  const ready = count => page.waitForFunction(n => {
    const v = window.viewerTest?.viewer()
    return v && v.state.count === n && !v.state.loading && !v.tween
  }, count, {timeout: 90000})
  await page.goto(`${root}?scene=figure`)
  await ready(2)
  const figure = await (await page.request.get(`${root}fixtures/figure.json`)).json()
  const motion = await (await page.request.get(`${root}fixtures/scene.json`)).json()
  const colors = await (await page.request.get(`${root}fixtures/figure-colors.json`)).json()
  const edits = ["move", "rotate", "hide", "surface", "colors", "split", "send"]
  const tools = () => page.evaluate(ids => Object.fromEntries(ids.map(id => [id,
    !!document.querySelector(`#viewer [data-tool="${id}"]`),
  ])), edits)

  await page.evaluate(() => viewerTest.viewer().select("figure"))
  const before = await tools()
  check("Main offers every editing tool for a part", Object.values(before).every(Boolean), before)
  const pills = await page.evaluate(() => ["viewer-colors-pill", "viewer-texture-pill"].every(id => !document.getElementById(id).hidden))
  check("Main offers Colors and Texture pills", pills)

  const cancelled = await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.tool("move")
    const e = v.objects.get("figure")
    const base = e.base.toArray()
    v.beginDrag()
    e.base.elements[12] += 10
    v.setReadOnly(true)
    return {base, after: e.base.toArray(), move: v.state.move, gizmo: !!v.transform.object, moved: viewerTest.pushes.some(p => p.event === "viewer:moved")}
  })
  check("entering a draft cancels the active move and detaches its gizmo", !cancelled.move && !cancelled.gizmo, cancelled)
  check("a flip restores an unfinished drag without sending it", JSON.stringify(cancelled.base) === JSON.stringify(cancelled.after) && !cancelled.moved, cancelled)
  const hidden = await tools()
  for (const id of edits) check(`a draft removes the ${id} control from the chrome`, !hidden[id])
  check("a draft hides Colors and Texture pills", await page.evaluate(() => ["viewer-colors-pill", "viewer-texture-pill"].every(id => document.getElementById(id).hidden)))

  const pushes = await page.evaluate(() => viewerTest.pushes.length)
  for (const key of ["w", "e", "c", "k"]) await page.keyboard.press(key)
  const keys = await page.evaluate(() => {
    const v = viewerTest.viewer()
    return {move: v.state.move, colors: v.colors.on, split: v.split.on, gizmo: !!v.transform.object, pushes: viewerTest.pushes.length}
  })
  check("w, e, c and k do nothing on a draft", !keys.move && !keys.colors && !keys.split && !keys.gizmo && keys.pushes === pushes, keys)
  await page.evaluate(ids => {
    const v = viewerTest.viewer()
    ids.forEach(id => v.tool(id))
    v.setMove(true)
    v.hideSelection()
    v.sendSnapshot()
    document.getElementById("viewer-texture-pill").click()
  }, edits)
  check("direct tool calls and a stale Texture click send no edit", await page.evaluate(n => viewerTest.pushes.length === n, pushes))
  await page.evaluate(colors => {
    const v = viewerTest.viewer()
    v.setColor(colors)
    v.setCurveSplit({on: true, object: "figure"})
    v.setTexture({on: true, object: "figure"})
    v.setGuide({on: true})
    v.setPlates({on: true})
  }, colors)
  check("late editing mode events cannot enter a draft", await page.evaluate(() => {
    const v = viewerTest.viewer()
    return !v.colors.on && !v.split.on && !v.texture.on && !v.surface.active && !v.guide.on && !v.plates.on
  }))

  const orbit = await page.evaluate(async () => {
    const v = viewerTest.viewer()
    v.fit(null, undefined, {animate: false})
    const base = v.objects.get("figure").base.toArray()
    const camera = v.camera.position.clone()
    const r = v.renderer.domElement.getBoundingClientRect()
    const x = r.left + r.width * 0.45, y = r.top + r.height * 0.4
    await viewerTest.gesture([[[x, y], [x + 65, y + 30]]])
    return {turned: camera.distanceTo(v.camera.position) > 1, base, after: v.objects.get("figure").base.toArray(), moved: viewerTest.pushes.some(p => p.event === "viewer:moved")}
  })
  check("a drag on a draft orbits the camera", orbit.turned, orbit)
  check("a drag on a draft moves no object and sends no move", JSON.stringify(orbit.base) === JSON.stringify(orbit.after) && !orbit.moved, orbit)

  await page.evaluate(m => viewerTest.push("viewer:scene", m), motion)
  await ready(6)
  for (const mode of ["section", "measure", "explode", "motion"]) {
    const state = await page.evaluate(async ({mode, manifest}) => {
      const v = viewerTest.viewer()
      v.tool(mode)
      if (mode === "section") v.set({sectionAxis: "x", sectionPos: 0, sectionFlip: true})
      if (mode === "measure") {
        v.points = [new viewerTest.THREE.Vector3(1, 2, 3), new viewerTest.THREE.Vector3(4, 6, 3)]
        v.set({})
      }
      if (mode === "explode") v.set({explodeF: 0.7})
      if (mode === "motion") v.setT(0.35)
      const value = () => ({on: v.state[mode], axis: v.state.sectionAxis, flip: v.state.sectionFlip, pos: v.state.sectionPos,
        distance: v.measurement()?.mm, explode: v.state.explodeF, t: v.state.t})
      const before = value()
      await v.setScene({...manifest, version: 2})
      return {before, after: value()}
    }, {mode, manifest: motion})
    check(`${mode} works on a draft and stays set across setScene`, state.before.on && JSON.stringify(state.before) === JSON.stringify(state.after), state)
  }
  const play = await page.evaluate(async () => {
    const v = viewerTest.viewer()
    const before = v.state.t
    v.togglePlay()
    await viewerTest.frame()
    await viewerTest.frame()
    v.togglePlay()
    return v.state.t !== before
  })
  check("motion plays and pauses on a draft", play)
  const empty = await page.evaluate(async m => {
    const v = viewerTest.viewer()
    await v.setScene({objects: []})
    const stayed = v.state.motion && v.state.t > 0
    await v.setScene(m)
    return stayed && v.state.motion
  }, motion)
  check("motion remains selected through an empty draft", empty)

  await page.evaluate(async m => {
    const v = viewerTest.viewer()
    v.set({motion: false})
    await v.setScene(m)
    v.select("figure")
    v.setReadOnly(false)
  }, figure)
  const restored = await tools()
  check("returning to Main restores every editing tool", Object.values(restored).every(Boolean), restored)
  check("returning to Main restores the Texture pill", await page.evaluate(() => !document.getElementById("viewer-texture-pill").hidden))
  await page.keyboard.press("w")
  check("w moves again on Main", await page.evaluate(() => viewerTest.viewer().state.move && !!viewerTest.viewer().transform.object))
  await page.keyboard.press("e")
  check("e rotates again on Main", await page.evaluate(() => viewerTest.viewer().state.moveMode === "rotate"))
  await page.evaluate(() => viewerTest.viewer().setMove(false))
  const requests = await page.evaluate(() => viewerTest.pushes.length)
  await page.keyboard.press("c")
  await page.keyboard.press("k")
  check("c and k open their tools again on Main", await page.evaluate(n => {
    const sent = viewerTest.pushes.slice(n)
    return sent.some(p => p.event === "color_open") && sent.some(p => p.event === "curve_split_open")
  }, requests))

  // Hold Main's manifest fetch until the draft is already on screen.
  let releaseMain, mainStarted
  const started = new Promise(resolve => (mainStarted = resolve))
  await page.route("**/fixtures/scene.json?held", async route => {
    mainStarted()
    await new Promise(resolve => (releaseMain = resolve))
    await route.fulfill({json: motion})
  })
  await page.evaluate(() => {
    const {hook} = viewerTest
    hook.el.dataset.sceneUrl = "fixtures/scene.json?held"
    hook.updated()
    window.heldMain = hook.sceneLoad
  })
  await started
  await page.evaluate(async m => {
    const {hook} = viewerTest
    hook.el.dataset.area = "lid"
    hook.updated()
    viewerTest.push("viewer:select", {id: null})
    await viewerTest.push("viewer:scene", {...m, version: "draft"})
  }, figure)
  releaseMain()
  await page.evaluate(() => window.heldMain)
  check("a Main fetch in flight cannot replace a draft's setScene", await page.evaluate(() => {
    const v = viewerTest.viewer()
    return v.manifest.version === "draft" && v.state.count === 2 && v.readOnly
  }))
  const selection = await page.evaluate(async () => {
    const n = viewerTest.pushes.length
    await viewerTest.push("viewer:show", {select: "figure"})
    const selected = viewerTest.viewer().state.selected
    await viewerTest.push("viewer:show", {select: null})
    return {selected, cleared: viewerTest.viewer().state.selected === null, silent: viewerTest.pushes.length === n}
  })
  check("show_user selects a draft's part without sending a page selection", selection.selected === "figure" && selection.silent, selection)
  check("show_user can clear a draft's selection", selection.cleared, selection)
  let latestRequests = 0
  page.on("request", request => { if (request.url().endsWith("?latest")) latestRequests++ })
  await page.evaluate(async () => {
    const {hook} = viewerTest
    hook.el.dataset.sceneUrl = "fixtures/scene.json?latest"
    hook.updated()
    await viewerTest.frame()
    await viewerTest.frame()
  })
  check("Main's URL updates do not load while a draft is selected", latestRequests === 0 && await page.evaluate(() => viewerTest.viewer().manifest.version === "draft"), latestRequests)

  // show_user must wait for both the manifest fetch and its meshes before aiming.
  let releaseLatest, latestStarted
  const latest = new Promise(resolve => (latestStarted = resolve))
  await page.route("**/fixtures/scene.json?latest", async route => {
    latestStarted()
    await new Promise(resolve => (releaseLatest = resolve))
    await route.fulfill({json: {...motion, version: "main-latest"}})
  })
  await page.evaluate(() => {
    const {hook} = viewerTest
    delete hook.el.dataset.area
    hook.updated()
    window.showingMain = viewerTest.push("viewer:show", {select: "holder", t: 0.6, section: {axis: "x", offset: 0}})
  })
  await latest
  check("show_user waits while the destination scene loads", await page.evaluate(() => viewerTest.viewer().manifest.version === "draft" && !viewerTest.viewer().state.section))
  releaseLatest()
  await page.evaluate(() => window.showingMain)
  await ready(6)
  check("leaving a draft fetches Main's newest URL", latestRequests === 1 && await page.evaluate(() => viewerTest.viewer().manifest.version === "main-latest" && !viewerTest.viewer().readOnly), latestRequests)
  check("show_user applies selection, section and motion after the scene loads", await page.evaluate(() => {
    const s = viewerTest.viewer().state
    return s.selected === "holder" && s.section && s.sectionAxis === "x" && s.motion && s.t === 0.6
  }))
  await page.evaluate(async () => {
    const {hook} = viewerTest
    hook.el.dataset.area = "empty"
    hook.updated()
    await viewerTest.push("viewer:scene", {objects: []})
    delete hook.el.dataset.area
    delete hook.el.dataset.sceneUrl
    hook.updated()
    await hook.sceneLoad
  })
  check("returning to Main without a manifest clears the draft", await page.evaluate(() => !viewerTest.viewer().readOnly && viewerTest.viewer().state.count === 0))
  const chips = await page.evaluate(() => {
    const row = document.createElement("nav")
    Object.assign(row.style, {position: "fixed", top: "60px", left: "12px", width: "calc(100vw - 24px)", display: "flex", overflowX: "auto"})
    for (let i = 0; i < 8; i++) {
      const chip = document.createElement("button")
      chip.id = `polish-area-${i}`
      chip.textContent = `Draft ${i}: another latch design`
      Object.assign(chip.style, {flexShrink: "0", width: "200px"})
      chip.setAttribute("aria-pressed", String(i === 7))
      row.append(chip)
    }
    const composer = document.createElement("textarea")
    document.body.append(row, composer)
    composer.focus({preventScroll: true})
    const top = window.scrollY
    const hook = Object.assign(Object.create(viewerTest.AreaSwitcher), {el: row})
    const visible = chip => {
      const box = chip.getBoundingClientRect(), bounds = row.getBoundingClientRect()
      return box.left >= bounds.left - 1 && box.right <= bounds.right + 1
    }
    hook.mounted()
    const mounted = visible(row.lastChild)
    row.lastChild.setAttribute("aria-pressed", "false")
    row.firstChild.setAttribute("aria-pressed", "true")
    hook.updated()
    const updated = visible(row.firstChild)
    row.scrollLeft = row.scrollWidth
    const manual = row.scrollLeft
    hook.updated()
    const kept = row.scrollLeft === manual
    const focus = document.activeElement === composer && window.scrollY === top
    row.remove()
    composer.remove()
    return {mounted, updated, kept, focus}
  })
  check("the draft switcher reveals changed selections without taking focus or undoing a manual scroll", Object.values(chips).every(Boolean), chips)
  return results.join("\n")
}
