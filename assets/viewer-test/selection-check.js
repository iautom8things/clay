// Select surface (docs/PLUGINS.md 4.13) in WebKit with iPhone emulation: real taps, and a
// synthetic finger for the long press (Playwright can't hold a touch in WebKit).
//
//   assets/viewer-test/build.sh && python3 assets/viewer-test/serve.py 8765 &
//   playwright-cli -s=extras open --config=assets/viewer-test/iphone-webkit.json http://localhost:8765/
//   playwright-cli -s=extras run-code "$(cat assets/viewer-test/selection-check.js)"
//
// Returns one line per check.
// 12 checks: make viewer-check CHECK=selection DEVICE=phone fails when fewer pass.
async page => {
  const results = []
  const check = (name, pass, detail = "") => results.push(`${pass ? "PASS" : "FAIL"}  ${name}  ${typeof detail === "string" ? detail : JSON.stringify(detail)}`)
  await page.goto(`${page.url().replace(/[?#].*$/, "")}?frame=phone`)
  await page.waitForFunction(() => window.viewerTest && viewerTest.viewer().state.count === 6 && !viewerTest.viewer().state.loading && !viewerTest.viewer().tween, null, {timeout: 60000})
  await page.waitForTimeout(400)
  const tap = async (x, y) => {
    await page.touchscreen.tap(x, y)
    await page.waitForTimeout(350)
  }
  const tapEl = async selector => {
    const b = await page.locator(selector).first().boundingBox()
    await tap(b.x + b.width / 2, b.y + b.height / 2)
  }
  const surface = () => page.evaluate(() => {
    const s = viewerTest.viewer().surface
    return {active: s.active, object: s.entry?.id || null, faces: s.faces.size, pill: viewerTest.viewer().state.canSurface, row: !s.row.hidden, note: s.note.textContent}
  })

  // Where to touch the holder: the screen point of its first face that faces the camera.
  const target = () => page.evaluate(() => {
    const v = viewerTest.viewer()
    const {THREE} = viewerTest
    const e = v.objects.get("holder")
    const mesh = e.meshes[0]
    const rect = v.renderer.domElement.getBoundingClientRect()
    mesh.updateMatrixWorld()
    const pos = mesh.geometry.attributes.position
    const tri = new THREE.Triangle()
    const toEye = new THREE.Vector3()
    const n = new THREE.Vector3()
    for (let f = 0; f < pos.count / 3; f += 7) {
      tri.setFromAttributeAndIndices(pos, 3 * f, 3 * f + 1, 3 * f + 2)
      if (tri.getArea() < 20) continue
      const c = tri.getMidpoint(new THREE.Vector3()).applyMatrix4(mesh.matrixWorld)
      tri.getNormal(n).transformDirection(mesh.matrixWorld)
      if (n.dot(toEye.copy(v.camera.position).sub(c).normalize()) < 0.5) continue
      const p = c.clone().project(v.camera)
      const x = rect.left + ((p.x + 1) / 2) * rect.width
      const y = rect.top + ((1 - p.y) / 2) * rect.height
      const hit = v.surface.hit(x, y)
      if (hit?.entry.id === "holder" && x > rect.left + 30 && x < rect.right - 30 && y > rect.top + 70 && y < rect.bottom - 70) return {x, y, face: hit.faceIndex}
    }
    return null
  })

  check("no Select surface tool until a part is selected", !(await surface()).pill)
  await page.evaluate(() => viewerTest.viewer().select("holder"))
  await page.waitForTimeout(200)
  check("selecting a part shows Select surface", (await surface()).pill)
  await tapEl("#viewer .cv-btn[data-tool=more]")
  await tapEl("#viewer .cv-btn[data-tool=surface]")
  let s = await surface()
  check("Select surface starts the mode on that part", s.active && s.row && s.object === "holder", s)

  const at = await target()
  check("found a face of the holder facing the camera", !!at, at)
  await tap(at.x, at.y)
  s = await surface()
  const fill = await page.evaluate(face => {
    const v = viewerTest.viewer()
    const sel = v.surface
    const g = viewerTest.faceGraph(sel.mesh.geometry)
    const n = i => [g.normals[3 * i], g.normals[3 * i + 1], g.normals[3 * i + 2]]
    const t = n(face)
    const worst = Math.max(...[...sel.faces].map(f => (Math.acos(Math.min(1, n(f).reduce((a, x, k) => a + x * t[k], 0))) * 180) / Math.PI))
    return {count: sel.faces.size, tapped: sel.faces.has(face), worst: +worst.toFixed(2), overlay: !!sel.overlay?.parent}
  }, at.face)
  check("a tap selects the face and its neighbours within 20°", fill.count > 1 && fill.tapped && fill.worst <= 20.01 && fill.overlay, fill)
  check("the bar counts them", s.row && s.note.includes(`${s.faces} face`), s.note)
  check("tapping stayed in Select mode (no orbit, no new selection)", (await page.evaluate(() => viewerTest.viewer().state.selected)) === "holder")

  // Long press removes the patch.
  const before = s.faces
  await page.evaluate(async ({x, y}) => {
    const f = viewerTest.finger(x, y)
    await viewerTest.sleep(800)
    f.up(x, y)
    await viewerTest.sleep(100)
  }, at)
  await page.waitForTimeout(300)
  s = await surface()
  check("a long press takes the patch away", before > 0 && s.faces === 0, {before, after: s.faces})
  // And the tap that follows a long press isn't eaten.
  await tap(at.x, at.y)
  s = await surface()
  check("the next tap adds again", s.faces === before, {faces: s.faces})

  await tapEl("#viewer .cv-surface .cv-go")
  await page.waitForTimeout(500)
  const pushed = await page.evaluate(() => viewerTest.pushes.filter(p => p.event === "viewer:selection").map(p => ({object: p.payload.object, n: p.payload.triangles.length, sorted: p.payload.triangles.every((t, i, a) => !i || a[i - 1] < t), png: p.payload.png.startsWith("data:image/png")})))
  check("Ask about it pushes viewer:selection with the object, its sorted faces and the view", pushed.length === 1 && pushed[0].object === "holder" && pushed[0].n === before && pushed[0].sorted && pushed[0].png, pushed)
  s = await surface()
  check("Ask about it ends the mode", !s.active && !s.row, s)

  // Done leaves without sending.
  await page.evaluate(() => viewerTest.viewer().select("holder"))
  await page.waitForTimeout(200)
  await tapEl("#viewer .cv-btn[data-tool=more]")
  await tapEl("#viewer .cv-btn[data-tool=surface]")
  await tap(at.x, at.y)
  await tapEl("#viewer .cv-surface .cv-done")
  s = await surface()
  const sent = await page.evaluate(() => viewerTest.pushes.filter(p => p.event === "viewer:selection").length)
  check("Done ends the mode without sending", !s.active && s.faces === 0 && sent === 1, {s, sent})
  return results.join("\n")
}
