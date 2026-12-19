// 15 checks. Production director and Viewer, headless desktop and phone.
async page => {
  const results = []
  const check = (name, ok, detail) => results.push({name, ok: !!ok, detail})
  await page.waitForFunction(() => window.viewerTest?.viewer()?.state.hasContent && viewerTest.viewer().state.loading === 0)
  const state = {project_id: "d3", turn_id: "asked", feed_id: "main", running: true, held: false, blocked: false, activity: {phase: "thinking", tokens: 1234}}
  await page.evaluate(state => {
    window.directorState = state
    window.directorReplies = []
    const hook = viewerTest.hook
    hook.pushEvent = (event, payload, callback) => {
      viewerTest.pushes.push({event, payload})
      if (event === "release" && callback) window.directorReplies.push(() => callback({ok: true, state: window.directorState}))
    }
  }, state)
  const start = Date.now()
  await page.evaluate(state => viewerTest.push("studio:state", state), state)
  check("first fallback caption appears within one second", Date.now() - start < 1000 && await page.locator("#studio-caption").isVisible())
  check("caption retains the thinking count and a small Stop", await page.locator("#studio-caption").innerText().then(t => /1,234 thinking tokens/.test(t) && /Stop/.test(t)))
  const compactCaption = await page.evaluate(() => {
    const cap = document.getElementById("studio-caption").getBoundingClientRect()
    const copy = document.querySelector("#studio-caption .studio-caption-copy").getBoundingClientRect()
    return {capH: Math.round(cap.height), copyH: Math.round(copy.height), bottomPad: Math.round(cap.bottom - copy.bottom)}
  })
  check("bottom caption capsule stays compact without an empty bottom band", compactCaption.capH <= 68 && compactCaption.bottomPad <= 14, compactCaption)
  await page.evaluate(() => viewerTest.hook.director.target({camera: {azimuth: 0, elevation: 30}}))
  check("automatic shot uses responsive tween", await page.evaluate(() => viewerTest.viewer().tween?.ms === 900))
  // A canvas press must cancel before any frame or server reply.
  const interrupted = await page.evaluate(() => {
    const v = viewerTest.viewer(), canvas = v.renderer.domElement
    const r = canvas.getBoundingClientRect()
    canvas.dispatchEvent(new PointerEvent("pointerdown", {bubbles: true, pointerId: 1, pointerType: "mouse", button: 0, buttons: 1, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2}))
    const stopped = v.tween === null && viewerTest.hook.director.held()
    canvas.dispatchEvent(new PointerEvent("pointerup", {bubbles: true, pointerId: 1, pointerType: "mouse", button: 0}))
    return stopped
  })
  check("touch cancels synchronously before the hold acknowledgement", interrupted)
  await page.evaluate(state => viewerTest.push("studio:state", state), state)
  await page.evaluate(async () => {
    await viewerTest.push("viewer:show", {camera: {azimuth: 90}})
    await viewerTest.frame()
  })
  check("late pre-hold state and show_user cannot restart motion", await page.evaluate(() => viewerTest.viewer().tween === null && viewerTest.hook.director.held()))
  check("paused control explains Resume", /Resume/.test(await page.locator("#studio-follow").innerText()))
  await page.evaluate(() => viewerTest.hook.director.target({camera: {azimuth: 180}}))
  await page.locator("#studio-follow").click()
  check("Resume waits for server authorization", await page.evaluate(() => viewerTest.hook.director.held() && viewerTest.viewer().tween === null))
  await page.evaluate(() => window.directorReplies.shift()())
  check("Resume frames the latest target", await page.evaluate(() => !viewerTest.hook.director.held() && viewerTest.viewer().tween?.ms === 900))
  // Idle focus on a textarea (like desktop composer after Send) must NOT block following.
  await page.evaluate(() => {
    const input = document.createElement("textarea")
    input.id = "director-typing"
    document.body.append(input)
    input.focus()
    window.dispatchEvent(new CustomEvent("clay:composer-sent"))
    viewerTest.pushes.length = 0
    viewerTest.hook.director.moves.length = 0
    viewerTest.hook.director.stop()
    viewerTest.hook.director.target({camera: {azimuth: 240}})
  })
  check("idle focused composer after Send does not hold director", await page.evaluate(() =>
    viewerTest.viewer().tween?.ms === 900 && !viewerTest.pushes.some(p => p.event === "hold" && p.payload?.reason === "attention")))
  // Actual typing MUST hold motion and preserve text.
  await page.evaluate(() => {
    viewerTest.hook.director.moves.length = 0
    viewerTest.hook.director.stop()
  })
  await page.keyboard.type("Leave this draft here")
  await page.evaluate(() => viewerTest.hook.director.target({camera: {azimuth: 270}}))
  check("actual typing holds motion and preserves text", await page.evaluate(() => viewerTest.viewer().tween === null && document.activeElement.value === "Leave this draft here"))
  await page.evaluate(() => { document.getElementById("director-typing").remove(); viewerTest.hook.lastTypedAt = -Infinity; viewerTest.hook.director.setAttention(false) })
  await page.emulateMedia({reducedMotion: "reduce"})
  await page.waitForFunction(() => viewerTest.viewer().reduceMotion.matches)
  await page.evaluate(state => {
    viewerTest.push("studio:state", {...state, turn_id: "next"})
    viewerTest.hook.director.target({camera: {azimuth: 60, elevation: 35}})
  }, state)
  check("next turn follows with still framing under reduced motion", await page.evaluate(() => !viewerTest.hook.director.held() && viewerTest.viewer().tween === null))
  await page.keyboard.press("Shift+L")
  check("Shift-L requests release without toggling labels", await page.evaluate(() => viewerTest.pushes.at(-1).event === "release" && !viewerTest.viewer().state.labels))
  const safe = await page.evaluate(() => {
    const v = viewerTest.viewer(), root = v.root.getBoundingClientRect(), caption = document.getElementById("studio-caption").getBoundingClientRect()
    return caption.left >= root.left && caption.right <= root.right && caption.top > root.top && caption.bottom < root.bottom && v.freeRect().h < 1
  })
  check("caption stays within the viewport and reserves framing space", safe)
  const insetSafe = await page.evaluate(() => {
    const v = viewerTest.viewer(), r = v.root.getBoundingClientRect()
    v.setInsets(r.width < 500 ? {bottom: r.height * 0.56} : {right: 400})
    v.show({camera: {}})
    const caption = document.getElementById("studio-caption").getBoundingClientRect(), free = v.freeRect()
    const projectedBottom = r.top + (1 - free.cy + free.h) * r.height / 2
    return caption.left >= r.left && caption.right <= r.right && projectedBottom <= caption.top && v.controls.fits(v.contentBox())
  })
  check("column insets keep caption space outside the camera target", insetSafe)
  const dir = 'tmp/viewer-check'
  const device = page.viewportSize().width < 500 ? "phone" : "desktop"
  await page.screenshot({path: `${dir}/${device}-director.png`})
  return results
}
