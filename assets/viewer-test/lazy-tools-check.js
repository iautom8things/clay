// 12 checks. Delay real tool chunks while the production stage keeps drawing.
async page => {
  const results = [], errors = [], requests = []
  const check = (name, pass) => results.push(`${pass ? "PASS" : "FAIL"}  ${name}`)
  page.on("pageerror", error => errors.push(error.message))
  page.on("request", request => requests.push(request.url()))
  const evidence = await page.evaluate(() => new URL(location.href).searchParams.get("evidence"))
  const root = page.url().replace(/[?#].*$/, "")
  await page.goto(`${root}?scene=figure`)
  await page.waitForFunction(() => window.viewerTest?.viewer().state.count === 2 && !viewerTest.viewer().state.loading)
  check("first content draws without either tool chunk", !requests.some(url => /\/(coloring|curve_split)-[^/]+\.js/.test(url)))
  if (evidence) await page.screenshot({path: `${evidence}/first-content.png`})
  const colors = await page.request.get(`${root}fixtures/figure-colors.json`).then(r => r.json())
  for (const [field, chunk, event, payload] of [
    ["colors", "coloring", "viewer:color", colors],
    ["split", "curve_split", "viewer:curve_split", {on: true, object: "figure", step: "mark", method: "tap", sign: "take", params: {}}],
  ]) {
    let release
    const blocked = new Promise(resolve => { release = resolve })
    const pattern = `**/${chunk}-*.js`
    await page.route(pattern, async route => { await blocked; await route.continue() })
    await page.evaluate(({event, payload}) => viewerTest.push(event, payload), {event, payload})
    await page.waitForFunction(() => viewerTest.viewer().state.notice?.startsWith("Loading "))
    check(`${field}: first use has a loading status`, await page.locator(".cv-status").isVisible())
    if (evidence) await page.screenshot({path: `${evidence}/${field}-loading.png`})
    const before = await page.evaluate(() => {
      const v = viewerTest.viewer(), rect = v.renderer.domElement.getBoundingClientRect()
      return {frame: v.renderer.info.render.frame, pose: v.camera.position.toArray(), x: rect.x + rect.width / 2, y: rect.y + rect.height / 2}
    })
    await page.mouse.move(before.x, before.y)
    await page.mouse.down()
    await page.mouse.move(before.x + 90, before.y + 35, {steps: 8})
    await page.mouse.up()
    await page.waitForFunction(frame => viewerTest.viewer().renderer.info.render.frame > frame, before.frame)
    check(`${field}: stage turns during the delayed import`, await page.evaluate(pose => viewerTest.viewer().camera.position.toArray().some((n, i) => n !== pose[i]), before.pose))
    await page.evaluate(field => viewerTest.viewer()[field].close(), field)
    release()
    await page.waitForFunction(field => !viewerTest.viewer()[field].loading, field)
    check(`${field}: closing prevents late activation`, await page.evaluate(field => !viewerTest.viewer()[field].on && !viewerTest.viewer()[field].group, field))
    await page.unroute(pattern)
    await page.evaluate(({event, payload}) => viewerTest.push(event, payload), {event, payload})
    await page.waitForFunction(field => viewerTest.viewer()[field].on && !!viewerTest.viewer()[field].prep, field)
    check(`${field}: reopening prepares the real tool`, true)
    if (evidence) await page.screenshot({path: `${evidence}/${field}-ready.png`})
    await page.evaluate(field => viewerTest.viewer()[field].close(), field)
    check(`${field}: stage remains usable after closing`, await page.evaluate(() => !viewerTest.viewer().editMode()))
  }
  check("no browser errors", errors.length === 0)
  return results.join("\n")
}
