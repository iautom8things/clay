// The Motion stage tool in the studio shell (?frame=shell): it sits beside Point, Fit and
// Section while the design moves, opens the Play button and the slider, and a turn that
// adds or reshapes a path marks it with a dot, without turning Motion on.
//
//   make viewer-check CHECK=stage-motion DEVICE=phone   (and DEVICE=desktop)
//
// Returns one line per check.
// 12 checks: make viewer-check CHECK=stage-motion DEVICE=phone fails when fewer pass.
// @tag spec: "clay.studio_shell.motion_tool"
async page => {
  const results = []
  const check = (name, pass, detail = "") => results.push(`${pass ? "PASS" : "FAIL"}  ${name}  ${typeof detail === "string" ? detail : JSON.stringify(detail)}`)
  await page.goto(`${page.url().replace(/[?#].*$/, "")}?frame=shell`)
  await page.waitForFunction(() => window.viewerTest && viewerTest.viewer().state.count === 6 && !viewerTest.viewer().state.loading && !viewerTest.viewer().tween, null, {timeout: 60000})
  await page.waitForTimeout(400)

  const motion = "#viewer .shell-stage-tool[data-tool=motion]"
  const press = async selector => {
    await page.locator(selector).first().click()
    await page.waitForTimeout(300)
  }
  const look = () => page.evaluate(sel => {
    const b = document.querySelector(sel), s = viewerTest.viewer().state
    const shown = el => !!el && el.isConnected && !el.closest("[hidden]") && el.getClientRects().length > 0
    const row = document.querySelector("#viewer .cv-motion")
    return {
      shown: shown(b), dot: !!b?.classList.contains("cv-dot-on"), on: s.motion, news: s.motionNews,
      row: shown(row), play: shown(row?.querySelector("[aria-label=Play]")), slider: shown(row?.querySelector('input[aria-label="Motion time"]')),
    }
  }, motion)
  // The scene as the server sends it, with the tape's path (and its clip's, which rides
  // along) changed by `edit`: a function of each row's frames and matrix.
  const settled = async () => {
    await page.waitForFunction(() => !viewerTest.viewer().state.loading && !viewerTest.viewer().tween)
    await page.evaluate(() => new Promise(requestAnimationFrame))
  }
  const scene = async edit => {
    await page.evaluate(async code => {
      const v = viewerTest.viewer()
      v.original ||= structuredClone(v.manifest)
      const manifest = structuredClone(v.original)
      const change = eval(code)
      for (const row of manifest.objects) if (row.frames) change(row)
      manifest.version = (v.manifest.version || 0) + 1
      await viewerTest.push("viewer:scene", manifest)
      if (v.manifest.version !== manifest.version || v.state.error) throw new Error("scene did not load")
    }, edit)
    await settled()
  }
  const lift = dz => `row => { row.frames = row.frames.map((m, i) => { const out = [...m]; out[11] += i * ${dz}; return out }) }`

  const tools = await page.evaluate(() => [...document.querySelectorAll("#viewer .cv-bar .shell-stage-tool")].map(b => {
    const r = b.getBoundingClientRect()
    return {label: b.querySelector(":scope > span:not(.k-tip)")?.textContent, h: Math.round(r.height), inside: r.left >= 0 && r.right <= innerWidth}
  }))
  check("Motion sits beside Point, Fit and Section, a full tap tall and on screen",
    tools.map(t => t.label).join() === "Point,Fit,Section,Motion" && tools.every(t => t.h >= 44 && t.inside), tools)
  const opened = await look()
  check("the page's first scene marks nothing", opened.shown && !opened.dot && !opened.on, opened)

  await press(motion)
  const on = await look()
  check("tapping Motion shows the Play button and the slider", on.on && on.row && on.play && on.slider, on)
  const originalZoom = await page.evaluate(() => {
    const v = viewerTest.viewer()
    const zoom = v.camera.zoom
    v.setT(0.93)
    v.zoomBy(6)
    return zoom
  })
  await settled()
  const camera = () => page.evaluate(() => {
    const v = viewerTest.viewer()
    return [v.camera.zoom, v.camera.near, v.camera.far, v.controls.maxDistance,
      ...v.camera.position.toArray(), ...v.controls.target.toArray(),
      ...v.objects.get("tape").group.matrix.elements, v.state.t]
  })
  const close = await camera()
  await scene("row => {}")
  const after = await camera()
  check("an unchanged render keeps the close-up at 93% motion", close[0] > originalZoom &&
    close.at(-1) === 0.93 && Math.abs(close.at(-3) - (128 + 83.7)) < 1e-6 &&
    after.every((x, i) => Math.abs(x - close[i]) < 1e-6), {close, after})
  await press("#viewer .cv-motion .cv-done")
  const off = await look()
  check("Done hides them again", !off.on && !off.row, off)

  await scene("row => { delete row.frames; delete row.times }")
  const still = await look()
  check("a design without motion has no Motion tool", !still.shown, still)

  await scene("row => {}")
  const added = await look()
  check("a turn that adds motion shows Motion with a dot, and leaves it off", added.shown && added.dot && !added.on && !added.row, added)
  await press(motion)
  const seen = await look()
  check("opening Motion clears the dot", seen.on && !seen.dot, seen)
  await press("#viewer .cv-motion .cv-done")

  await scene("row => {}")
  await scene("row => { row.matrix[3] += 30; row.frames = row.frames.map(m => { const out = [...m]; out[3] += 30; return out }) }")
  const moved = await look()
  check("the same path again, or the same path from another rest pose, marks nothing", moved.shown && !moved.dot, moved)

  await scene(lift(4))
  const reshaped = await look()
  check("a turn that reshapes the path marks Motion again", reshaped.dot && !reshaped.on, reshaped)

  await press(motion)
  await scene(lift(8))
  const watching = await look()
  check("a path that changes while Motion is open marks nothing", watching.on && !watching.dot, watching)
  await press("#viewer .cv-motion .cv-done")

  // A narrow part turning 180 degrees reaches its widest pose between samples.
  await page.evaluate(async () => {
    const v = viewerTest.viewer()
    const tape = v.original.objects.find(o => o.id === "tape")
    const matrix = sign => [sign, 0, 0, 0, 0, sign * 0.04, 0, 0, 0, 0, 0.04, 0, 0, 0, 0, 1]
    const frames = Array.from({length: 25}, (_, i) => matrix(i === 12 ? -1 : 1))
    await viewerTest.push("viewer:scene", {version: v.manifest.version + 1, objects: [{...tape, parent: null, frames, matrix: matrix(1)}]})
    v.setT(0.48)
  })
  await settled()
  await page.evaluate(() => viewerTest.viewer().zoomBy(4))
  await settled()
  const rotated = await camera()
  await page.evaluate(async () => {
    const v = viewerTest.viewer()
    await viewerTest.push("viewer:scene", {...v.manifest, version: v.manifest.version + 1})
  })
  await settled()
  const refreshed = await camera()
  check("a refresh between rotation samples keeps the camera", rotated.at(-1) === 0.48 &&
    Math.abs(rotated[8]) > 0.9 && refreshed.every((n, i) => Math.abs(n - rotated[i]) < 1e-6), {rotated, refreshed})
  return results.join("\n")
}
