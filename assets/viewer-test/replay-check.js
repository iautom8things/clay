// 58 checks. Real ModelViewer, immutable frame responses at the HTTP boundary.
async page => {
  const results = []
  const check = (name, pass, detail = "") => results.push(`${pass ? "PASS" : "FAIL"}  ${name}  ${JSON.stringify(detail)}`)
  const root = page.url().replace(/[?#].*$/, "")
  await page.goto(`${root}?scene=figure`)
  await page.waitForFunction(() => window.viewerTest?.viewer().state.count === 2 && !viewerTest.viewer().state.loading)
  await page.evaluate(() => {
    document.body.classList.add("shell")
    viewerTest.hook.destroyed()
    viewerTest.hook.mounted()
  })
  await page.waitForFunction(() => viewerTest.viewer().state.count === 2 && !viewerTest.viewer().state.loading)
  const manifest = await (await page.request.get(`${root}fixtures/figure.json`)).json()
  manifest.objects[0].h = "checked-mesh"
  await page.evaluate(async manifest => { await viewerTest.push("viewer:scene", manifest) }, manifest)
  const project = "replay-owner", turn = "past-turn"
  const cues = [
    {seq: 1, kind: "tool_started", targets: ["figure"], result: {tool: "render"}},
    {seq: 2, kind: "render_started", targets: ["figure"], objects: manifest.objects},
    {seq: 3, kind: "part_completed", targets: ["figure"], objects: [manifest.objects[0]], result: {...manifest.objects[0], h: "checked-mesh"}},
    {seq: 4, kind: "render_completed", targets: ["figure"], objects: manifest.objects},
    {seq: 5, kind: "tool_completed", targets: ["figure"], result: {tool: "render"}},
    {seq: 6, kind: "tool_started", targets: ["figure"], result: {tool: "check_fit"}},
    {seq: 7, kind: "tool_failed", targets: ["figure"], result: {tool: "check_fit", error: "Could not check"}},
  ].map(c => ({project_id: project, turn_id: turn, feed_id: "main", generation: 1, result: {}, ...c}))
  await page.route(`**/reels/${project}/${turn}**`, route => {
    const seq = Number(route.request().url().split("?")[0].split("/").at(-1))
    route.fulfill({json: Number.isFinite(seq) ? cues.find(c => c.seq === seq) : {cues, through_seq: 7}})
  })
  await page.evaluate(({project, turn, cues}) => {
    viewerTest.push("studio:state", {project_id: project, turn_id: turn, feed_id: "main", running: false})
    const row = document.createElement("div")
    row.id = "replay-test-chapters"; row.dataset.cueTurn = turn
    row.innerHTML = '<span class="kc-turn-chapter">Build parts</span><span class="kc-turn-chapter">Check fit · Failed</span>'
    document.body.append(row)
    viewerTest.push("studio:cues", {project_id: project, turn_id: turn, cues, through_seq: 7})
  }, {project, turn, cues})
  check("live view has no scrubber", await page.locator("#studio-replay").isHidden())
  await page.waitForFunction(() => document.querySelector("[data-replay-turn]")?.tabIndex === 0)
  check("Talk chapters accept keyboard activation", await page.locator("[data-replay-turn]").first().getAttribute("role") === "button")
  for (const running of [true, false]) {
    await page.evaluate(({project, turn, cues, running}) => {
      viewerTest.push("studio:state", {project_id: project, turn_id: turn, feed_id: "main", running})
      if (running) viewerTest.push("studio:cues", {project_id: project, turn_id: turn, cues, through_seq: 7})
      viewerTest.hook.replay.highlight(document.querySelector("[data-replay-turn]"))
    }, {project, turn, cues, running})
    check(`${running ? "running" : "completed"} chapter highlights unchanged current geometry`, await page.evaluate(() => viewerTest.viewer().state.selected === "figure"))
    await page.evaluate(() => viewerTest.hook.replay.clearHighlight())
  }
  for (const changed of ["hash", "feed"]) {
    await page.evaluate(changed => {
      const {hook} = viewerTest
      if (changed === "hash") hook.viewer.manifest.objects[0].h = "different-mesh"
      else hook.director.update({...hook.director.state, feed_id: "draft:foreign"})
      hook.replay.highlight(document.querySelector("[data-replay-turn]"))
    }, changed)
    check(`hover refuses changed ${changed}`, await page.evaluate(() => viewerTest.viewer().state.selected == null))
    await page.evaluate(() => {
      viewerTest.viewer().manifest.objects[0].h = "checked-mesh"
      viewerTest.hook.director.update({...viewerTest.hook.director.state, feed_id: "main"})
    })
  }
  const before = await page.evaluate(() => ({pushes: viewerTest.pushes.filter(p => !["studio_ack", "studio_hold"].includes(p.event)), manifest: JSON.stringify(viewerTest.viewer().manifest)}))
  await page.locator("[data-replay-turn]").first().dispatchEvent("pointerover")
  check("hover leaves scrubber and manifest live", await page.locator("#studio-replay").isHidden() && await page.evaluate(s => JSON.stringify(viewerTest.viewer().manifest) === s, before.manifest))
  await page.locator("[data-replay-turn]").first().focus()
  await page.evaluate(() => {
    const {pins} = viewerTest.hook, entry = viewerTest.viewer().objects.get("figure")
    pins.syncPoint()
    pins.anchors = [{feed_id: "main", object_id: "figure", h: entry.row.h,
      box: entry.row.bbox, point: [0, 0, 0], name: "Figure"}]
    pins.paint()
  })
  const pinsWereVisible = await page.locator("#studio-pins").isVisible()
  check("live toolbar Point and numbered anchor are visible", await page.locator("#studio-point:visible, .shell-stage-tool[data-tool=send]:visible").count() === 1 && await page.locator(".studio-pin-marker").isVisible())
  await page.keyboard.press("Enter")
  await page.waitForFunction(() => viewerTest.hook.replay.ready && !document.querySelector("#studio-replay").hidden && !viewerTest.viewer().state.loading && viewerTest.viewer().readOnly)
  check("chapter opens replay with scrubber and Back to live", await page.locator("#studio-replay-live").isVisible())
  check("replay disables edits", await page.evaluate(() => viewerTest.viewer().readOnly))
  check("replay hides the live pin controls", pinsWereVisible && await page.locator("#studio-pins").isHidden())
  check("replay hides toolbar Point and numbered anchors", await page.locator("#studio-point").isHidden() && await page.locator(".studio-pin-marker:visible").count() === 0)
  await page.evaluate(() => viewerTest.viewer().stage.checkReplay.unknown())
  check("check status and Back to live remain separate and inside the viewport", await page.evaluate(() => {
    const root = viewerTest.viewer().root.getBoundingClientRect()
    const check = viewerTest.viewer().stage.checkReplay.hud.getBoundingClientRect()
    const replay = document.getElementById("studio-replay").getBoundingClientRect()
    return check.bottom < replay.top && check.top >= root.top && replay.bottom <= root.bottom &&
      check.left >= root.left && check.right <= root.right && replay.left >= root.left && replay.right <= root.right
  }))
  await page.evaluate(() => viewerTest.viewer().stage.checkReplay.clear())
  await page.evaluate(() => { const field = document.createElement("input"); field.id = "replay-test-input"; document.body.append(field) })
  const oldStep = await page.locator("#studio-replay-seek").inputValue()
  await page.locator("#replay-test-input").focus()
  await page.keyboard.press("ArrowRight")
  check("arrows in a text field do not seek", await page.locator("#studio-replay-seek").inputValue() === oldStep)
  await page.locator("#studio-replay-seek").focus()
  await page.keyboard.press("ArrowRight")
  check("arrows on scrubber seek", await page.locator("#studio-replay-seek").inputValue() !== oldStep)
  await page.evaluate(async manifest => {
    manifest.objects = manifest.objects.map(o => ({...o, name: "Latest live generation"}))
    await viewerTest.push("viewer:scene", manifest)
  }, JSON.parse(JSON.stringify(manifest)))
  check("new live arrival leaves replay selected", await page.locator("#studio-replay").isVisible() && await page.evaluate(() => viewerTest.viewer().manifest.objects.every(o => o.name !== "Latest live generation")))
  await page.locator("#studio-replay-live").click()
  await page.waitForFunction(() => document.querySelector("#studio-replay").hidden && !viewerTest.viewer().readOnly)
  check("Back to live shows newest generation", await page.evaluate(() => viewerTest.viewer().manifest.objects.every(o => o.name === "Latest live generation")))
  check("Back to live removes scrubber", await page.locator("#studio-replay").isHidden())
  const restoredPins = await page.evaluate(() => {
    const {pins} = viewerTest.hook
    return {points: [...document.querySelectorAll("#studio-point, .shell-stage-tool[data-tool=send]")].filter(el => el.getBoundingClientRect().height > 0).length,
      markers: pins.markers.filter(el => el.getBoundingClientRect().height > 0).length, anchors: pins.anchors.length}
  })
  check("Back to live restores Point and its numbered anchor", restoredPins.points === 1 && restoredPins.markers === 1, restoredPins)
  await page.evaluate(() => { viewerTest.hook.pins.accepted(); document.body.classList.remove("shell"); viewerTest.hook.pins.syncPoint() })
  check("seeking sends no edit or restore", await page.evaluate(old => JSON.stringify(viewerTest.pushes.filter(p => !["studio_ack", "studio_hold"].includes(p.event))) === JSON.stringify(old), before.pushes))
  await page.route(`**/reels/${project}/pruned*`, route => route.fulfill({status: 404, json: {available: false}}))
  await page.evaluate(() => { const button = document.createElement("button"); button.dataset.replayTurn = "pruned"; button.id = "pruned-replay"; document.body.append(button); button.click() })
  await page.waitForFunction(() => document.querySelector("#studio-replay [role=status]").textContent.includes("no longer kept"))
  check("pruned turn explains fallback", await page.locator("#studio-replay").innerText().then(s => s.includes("Pictures, notes and saved versions")))
  check("pruned fallback retains Back to live", await page.locator("#studio-replay-live").isVisible())
  await page.locator("#studio-replay-live").click()
  await page.waitForFunction(() => document.querySelector("#studio-replay").hidden)
  check("pruned fallback returns to newest live model", await page.evaluate(() => viewerTest.viewer().manifest.objects.every(o => o.name === "Latest live generation")))
  const drawingCues = [
    {seq: 1, kind: "tool_started", tool_call_id: "drawing", result: {tool: "draw_sheet"}},
    {seq: 2, kind: "tool_completed", tool_call_id: "drawing", result: {tool: "draw_sheet"}},
    {seq: 3, kind: "sheet", result: {sheet: `/files/${project}/g1.sheet`, image: `/files/${project}/g1.png`}},
  ].map(c => ({project_id: project, turn_id: "drawing-turn", feed_id: "main", generation: 1, ...c}))
  await page.route(`**/files/${project}/g1.*`, async route => {
    const name = route.request().url().split("?")[0].split("/").at(-1)
    await route.fulfill({response: await page.request.get(`${root}fixtures/${name}`)})
  })
  await page.route(`**/reels/${project}/drawing-turn**`, route => route.fulfill({json: {cues: drawingCues, through_seq: 3}}))
  await page.evaluate(() => { const button = document.createElement("button"); button.dataset.replayTurn = "drawing-turn"; button.id = "drawing-replay"; document.body.append(button); button.click() })
  await page.waitForFunction(() => viewerTest.hook.replay.ready && viewerTest.hook.replay.replaySheets?.records.get("main")?.data)
  check("a chapter before the first mesh draws its measured sheet", await page.evaluate(() => !viewerTest.viewer().objects.list().length && viewerTest.hook.replay.replaySheets.records.get("main").group.children.length > 0))
  check("archived drawing retains original-image zoom", await page.locator("#studio-replay-drawing").isVisible() && (await page.locator("#studio-replay-drawing").getAttribute("href")).includes("g1.png"))
  await page.locator("#studio-replay-live").click()
  await page.waitForFunction(() => document.querySelector("#studio-replay").hidden)
  check("Back to live removes archived sheets and restores latest geometry", await page.evaluate(() => !document.querySelector("#studio-replay-drawing") && viewerTest.viewer().manifest.objects.every(o => o.name === "Latest live generation")))
  await page.locator("#drawing-replay").evaluate(el => el.remove())
  await page.evaluate(() => { document.querySelector("#replay-test-chapters").remove(); document.querySelector("#replay-test-input").remove(); document.querySelector("#pruned-replay").remove() })
  check("page has one WebGL canvas", await page.locator("#viewer canvas").count() === 1)
  // The first live sheet must survive even if the turn finishes while replay is open.
  await page.evaluate(async () => { await viewerTest.push("viewer:scene", {objects: []}) })
  await page.evaluate(() => viewerTest.hook.replay.open("past-turn", 1, "main"))
  await page.evaluate(async ({project, drawingCues}) => {
    viewerTest.push("studio:state", {project_id: project, turn_id: "drawing-turn", feed_id: "main", running: true})
    await viewerTest.push("studio:cues", {project_id: project, turn_id: "drawing-turn", cues: drawingCues, through_seq: 3})
  }, {project, drawingCues})
  check("replay ingests first live drawing before acknowledging", await page.evaluate(() =>
    !!viewerTest.hook.sheets.records.get("main")?.data && viewerTest.pushes.some(p => p.event === "studio_ack" && p.payload.turn_id === "drawing-turn")))
  check("live drawing stays hidden during replay", await page.evaluate(() =>
    !viewerTest.hook.sheets.records.get("main").group && !document.querySelector("#viewer-drawing-zoom")))
  await page.evaluate(({project}) => viewerTest.push("studio:state", {project_id: project, turn_id: "drawing-turn", feed_id: "main", running: false}), {project})
  await page.locator("#studio-replay-live").click()
  await page.waitForFunction(() => !viewerTest.hook.replay.active)
  check("Back to live shows the first drawing before any mesh", await page.evaluate(() =>
    viewerTest.viewer().objects.list().length === 0 && viewerTest.hook.sheets.records.get("main").group.visible))
  check("live drawing retains original zoom after replay and turn completion", await page.locator("#viewer-drawing-zoom").isVisible())

  for (const recording of ["past-turn", "pruned"]) {
    await page.goto(`${root}?mode=legacy`)
    await page.waitForFunction(() => window.viewerTest?.viewer().state.count === 2 && !viewerTest.viewer().state.loading)
    await page.evaluate(({project, turn}) => viewerTest.push("studio:state", {project_id: project, turn_id: turn, feed_id: "main", running: false}), {project, turn})
    await page.evaluate(recording => viewerTest.hook.replay.open(recording, 1, "main"), recording)
    const displayed = await page.evaluate(() => JSON.stringify(viewerTest.viewer().manifest))
    await page.evaluate(async () => {
      await viewerTest.push("viewer:model", {url: "fixtures/rack.stl?v=2"})
      await viewerTest.push("viewer:ref", {url: "fixtures/scan.glb?v=2"})
    })
    check(`${recording}: legacy URL arrivals preserve replay`, await page.evaluate(displayed => JSON.stringify(viewerTest.viewer().manifest) === displayed, displayed))
    await page.locator("#studio-replay-live").click()
    await page.waitForFunction(() => !viewerTest.hook.replay.active && !viewerTest.viewer().state.loading)
    check(`${recording}: Back to live restores newest legacy model and reference`, await page.evaluate(() => {
      const v = viewerTest.viewer()
      return !v.manifest && v.state.count === 2 && !v.readOnly && v.legacy.model.endsWith("v=2") && v.legacy.ref.endsWith("v=2")
    }))
  }
  await page.evaluate(async () => {
    await Promise.all([
      viewerTest.push("viewer:model", {url: "fixtures/rack.stl?v=5"}),
      viewerTest.push("viewer:ref", {url: "fixtures/scan.glb?v=5"}),
    ])
  })
  check("concurrent live model and reference URLs both survive queued rendering", await page.evaluate(() =>
    viewerTest.viewer().legacy.model.endsWith("v=5") && viewerTest.viewer().legacy.ref.endsWith("v=5") && viewerTest.viewer().state.count === 2))
  await page.evaluate(() => viewerTest.hook.replay.open("past-turn", 1, "main"))
  await page.evaluate(async () => {
    const h = viewerTest.hook
    h.el.dataset.sceneUrl = "fixtures/missing.json"
    h.el.dataset.modelUrl = "fixtures/rack.stl?v=3"
    h.el.dataset.refUrl = "fixtures/scan.glb?v=3"
    await h.load()
  })
  check("legacy manifest fallback is buffered during replay", await page.evaluate(() =>
    viewerTest.hook.replay.active && viewerTest.viewer().manifest.objects.some(o => o.id === "figure")))
  await page.locator("#studio-replay-live").click()
  await page.waitForFunction(() => !viewerTest.hook.replay.active && !viewerTest.viewer().state.loading)
  check("Back to live restores the latest legacy fallback URLs", await page.evaluate(() =>
    !viewerTest.viewer().manifest && viewerTest.viewer().state.count === 2 && viewerTest.viewer().legacy.model.endsWith("v=3")))
  await page.evaluate(async manifest => {
    await viewerTest.hook.replay.open("past-turn", 1, "main")
    await viewerTest.push("viewer:scene", manifest)
    await viewerTest.push("viewer:model", {url: "fixtures/rack.stl?v=4"})
    await viewerTest.push("viewer:ref", {url: "fixtures/scan.glb?v=4"})
  }, manifest)
  await page.locator("#studio-replay-live").click()
  await page.waitForFunction(() => !viewerTest.hook.replay.active && !viewerTest.viewer().state.loading)
  check("a newer manifest switches live mode and keeps the latest reference", await page.evaluate(() => {
    const objects = viewerTest.viewer().manifest?.objects
    return objects?.some(o => o.id === "figure") && objects.some(o => o.id === "reference" && o.url.endsWith("v=4")) && !objects.some(o => o.id === "main")
  }))
  // A fresh mount receives idle state and journal pages, without Director generations.
  await page.goto(`${root}?scene=figure`)
  await page.waitForFunction(() => window.viewerTest?.viewer().state.count === 2 && !viewerTest.viewer().state.loading)
  await page.evaluate(async ({project, turn, cues, manifest}) => {
    await viewerTest.push("viewer:scene", manifest)
    viewerTest.push("studio:state", {project_id: project, turn_id: turn, feed_id: "main", running: false})
    const row = document.createElement("div")
    row.dataset.cueTurn = turn
    row.innerHTML = '<span class="kc-turn-chapter">Build parts</span>'
    document.body.append(row)
    await viewerTest.push("studio:cues", {project_id: project, turn_id: turn, cues, through_seq: 7})
    viewerTest.hook.replay.highlight(row.firstChild)
  }, {project, turn, cues, manifest})
  check("fresh completed mount highlights retained geometry without running generations", await page.evaluate(() =>
    !viewerTest.hook.director.generations.size && viewerTest.viewer().state.selected === "figure"))

  // Same-feed overlap: Measure starts before Build's retained render arrives.
  // Also keep legacy ownership and the scene preceding the selected chapter.
  for (const scenario of ["identified", "legacy", "baseline"]) {
    await page.goto(`${root}?scene=figure`)
    await page.waitForFunction(() => window.viewerTest?.viewer().state.count === 2 && !viewerTest.viewer().state.loading)
    const turn = `overlap-${scenario}`, offset = scenario === "baseline" ? 1 : 0
    const overlap = [
      {seq: 1, kind: "tool_started", tool_call_id: "build", result: {tool: "render"}},
      {seq: 2, kind: "tool_started", tool_call_id: "measure", result: {tool: "measure"}},
      {seq: 3, kind: "render_started", tool_call_id: "build", objects: manifest.objects},
      {seq: 4, kind: "part_completed", tool_call_id: "build", targets: ["figure"], objects: [manifest.objects[0]], result: {h: "checked-mesh"}},
      {seq: 5, kind: "render_completed", tool_call_id: "build", objects: manifest.objects},
      {seq: 6, kind: "tool_completed", tool_call_id: "measure", result: {tool: "measure"}},
      {seq: 7, kind: "tool_completed", tool_call_id: "build", result: {tool: "render"}},
    ].map(c => ({project_id: project, turn_id: turn, feed_id: "main", generation: 1, ...c,
      seq: c.seq + offset, tool_call_id: scenario === "legacy" ? null : c.tool_call_id}))
    if (offset) overlap.unshift({project_id: project, turn_id: turn, feed_id: "main", generation: 0,
      seq: 1, kind: "render_completed", objects: [manifest.objects[1]]})
    const frames = []
    await page.route(`**/reels/${project}/${turn}**`, route => {
      const seq = Number(route.request().url().split("?")[0].split("/").at(-1))
      if (Number.isFinite(seq)) frames.push(seq)
      return route.fulfill({json: Number.isFinite(seq) ? overlap.find(c => c.seq === seq) : {cues: overlap, through_seq: 7 + offset}})
    })
    await page.evaluate(async ({project, turn, overlap, manifest}) => {
      await viewerTest.push("viewer:scene", manifest)
      viewerTest.push("studio:state", {project_id: project, turn_id: turn, feed_id: "main", running: false})
      const row = document.createElement("div")
      row.id = "overlap-chapters"; row.dataset.cueTurn = turn
      document.body.append(row)
      // Deliver separately so ownership also survives live page boundaries.
      for (const cue of overlap) await viewerTest.push("studio:cues", {project_id: project, turn_id: turn, cues: [cue], through_seq: cue.seq})
      viewerTest.hook.replay.cards.get(turn).render(row)
    }, {project, turn, overlap, manifest})
    const build = page.locator(`#overlap-chapters [data-replay-seq="${1 + offset}"]`)
    const measure = page.locator(`#overlap-chapters [data-replay-seq="${2 + offset}"]`)
    await build.dispatchEvent("pointerover")
    check(`${scenario}: Build hover selects its part without seeking`, await page.evaluate(() =>
      viewerTest.viewer().state.selected === "figure" && !viewerTest.hook.replay.active && viewerTest.hook.replay.playhead == null))
    await build.dispatchEvent("pointerout")
    await measure.dispatchEvent("pointerover")
    check(`${scenario}: Measure cannot borrow Build's hover target`, await page.evaluate(() => viewerTest.viewer().state.selected == null))
    await measure.dispatchEvent("pointerout")
    await build.focus()
    await page.keyboard.press("Enter")
    await page.waitForFunction(() => viewerTest.hook.replay.ready || document.querySelector("#studio-replay [role=status]").textContent.includes("No geometry"))
    check(`${scenario}: Build opens its full retained render after Measure starts`, await page.evaluate(() =>
      viewerTest.hook.replay.ready && viewerTest.viewer().manifest.objects.length === 2 &&
      document.querySelector("#studio-replay [role=status]").textContent === "Replay · Build parts"))
    check(`${scenario}: Build fetches the owned render through completion`, [3, 4, 5].every(seq => frames.includes(seq + offset)))
    await page.locator("#studio-replay-live").click()
    await page.waitForFunction(() => !viewerTest.hook.replay.active)
    frames.length = 0
    await measure.focus()
    await page.keyboard.press("Enter")
    await page.waitForFunction(() => viewerTest.hook.replay.ready || document.querySelector("#studio-replay [role=status]").textContent.includes("No geometry"))
    check(`${scenario}: Measure keeps only its preceding scene`, await page.evaluate(baseline => {
      const r = viewerTest.hook.replay
      return baseline ? r.ready && r.viewer.manifest.objects.length === 1 && r.viewer.manifest.objects[0].id !== "figure"
        : !r.ready && r.status.textContent.includes("No geometry was kept")
    }, !!offset))
    check(`${scenario}: Measure never fetches Build's later retained frames`, frames.every(seq => seq <= 2 + offset))
    await page.locator("#studio-replay-live").click()
    await page.waitForFunction(() => !viewerTest.hook.replay.active)
  }
  return results.join("\n")
}
