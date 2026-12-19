// 3 checks. Production hook, director, stage and STL loader at real shell insets.
// @tag spec: "clay.studio_director.framing"
async page => {
  await page.waitForFunction(() => window.viewerTest)
  await page.evaluate(() => {
    document.body.classList.add("shell")
    viewerTest.hook.destroyed()
    viewerTest.hook.mounted()
  })
  const meshes = await page.evaluate(() => {
    const {THREE} = viewerTest
    return Object.fromEntries([["base", 20], ["tool", 10]].map(([id, size]) => {
      const geometry = new THREE.BoxGeometry(size, size, size).toNonIndexed()
      geometry.translate(0, 0, size / 2)
      const p = geometry.attributes.position
      const triangles = []
      for (let i = 0; i < p.count; i += 3) {
        const vertices = [0, 1, 2].map(n => `vertex ${p.getX(i + n)} ${p.getY(i + n)} ${p.getZ(i + n)}`)
        triangles.push(`facet normal 0 0 0\nouter loop\n${vertices.join("\n")}\nendloop\nendfacet`)
      }
      geometry.dispose()
      return [id, `solid ${id}\n${triangles.join("\n")}\nendsolid ${id}`]
    }))
  })
  await page.context().route("**/files/yfm/**", route => {
    const id = route.request().url().split("?")[0].split("/").at(-1).split(".")[0]
    return route.fulfill({status: 200, contentType: "model/stl", body: meshes[id]})
  })
  const results = []
  for (const feed of ["draft:fit-demo", "main"]) {
    await page.evaluate(async feed => {
      const v = viewerTest.viewer(), hook = viewerTest.hook
      hook.director.update({running: false})
      await viewerTest.push("viewer:scene", {objects: []})
      const r = v.root.getBoundingClientRect()
      v.setInsets({top: 64, ...(r.width < 500 ? {bottom: r.height * 0.56} : {right: 400})})
      viewerTest.push("studio:state", {project_id: "yfm", turn_id: feed, feed_id: feed,
        running: true, held: false, blocked: false, activity: {phase: "thinking", tokens: 1200}})
      v.setReadOnly(feed !== "main")
      // A real arriving pair, matching the G3 draft's dimensions and pose.
      const prefix = feed === "main" ? "" : ".clay/drafts/fit-demo/"
      await viewerTest.push("viewer:scene", {objects: [
        {id: "base", role: "part", h: "base-framing-v1", bbox: {min: [-10, -10, 0], max: [10, 10, 20], size: [20, 20, 20]},
          url: `/files/yfm/${prefix}.clay/out/objects/base.stl?v=1`},
        {id: "tool", role: "fixture", url: `/files/yfm/${prefix}.clay/out/objects/tool.stl?v=1`,
          matrix: [1, 0, 0, 30, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]},
      ]})
      await hook.directorScene()
    }, feed)
    await page.waitForFunction(() => !viewerTest.viewer().tween && !viewerTest.viewer().state.loading)
    const measured = await page.evaluate(() => {
      const v = viewerTest.viewer(), T = viewerTest.THREE, box = v.contentBox(), screen = new T.Box2()
      for (let i = 0; i < 8; i++) {
        const p = new T.Vector3(i & 1 ? box.max.x : box.min.x, i & 2 ? box.max.y : box.min.y, i & 4 ? box.max.z : box.min.z).project(v.camera)
        screen.expandByPoint(new T.Vector2(p.x, p.y))
      }
      const size = screen.getSize(new T.Vector2()), free = v.freeRect()
      const caption = document.getElementById("studio-caption").getBoundingClientRect()
      const follow = document.getElementById("studio-follow").getBoundingClientRect()
      const root = v.root.getBoundingClientRect(), inset = v.ui.insets()
      const rows = [...v.root.querySelector(".cv-dock").children]
        .map(el => el.getBoundingClientRect()).filter(r => r.width && r.height)
      const chromeClear = rows.every((r, i) =>
        (!i || rows[i - 1].bottom < r.top) && follow.bottom < r.top &&
        r.left >= root.left + inset.l && r.right <= root.right - inset.r &&
        r.top >= root.top + inset.t && r.bottom <= root.bottom - inset.b)
      return {width: size.x / 2, height: size.y / 2, freeHeight: free.h,
        chromeClear: rows.length > 0 && caption.height > 0 && chromeClear,
        inside: screen.min.x >= free.cx - free.w && screen.max.x <= free.cx + free.w &&
          screen.min.y >= free.cy - free.h && screen.max.y <= free.cy + free.h}
    })
    results.push({name: `${feed} arrivals fill a readable share of the viewport`,
      ok: measured.width >= 0.2 && measured.height >= 0.07 && measured.freeHeight >= 0.1 &&
        measured.inside && measured.chromeClear &&
        (!results.length || Math.abs(measured.width - results[0].detail.width) < 1e-6),
      detail: measured})
  }
  await page.evaluate(() => {
    const v = viewerTest.viewer(), T = viewerTest.THREE, pins = viewerTest.hook.pins
    pins.send = (_event, _payload, callback) => { callback?.({comments: []}); return true }
    pins.mount(); pins.toggle(true)
    for (let i = 0; i < 2; i++) {
      const p = new T.Box3().setFromObject(v.objects.get("base").group).getCenter(new T.Vector3()).project(v.camera)
      const r = v.renderer.domElement.getBoundingClientRect()
      pins.add(r.left + (p.x + 1) / 2 * r.width, r.top + (1 - p.y) / 2 * r.height)
    }
    v.fit()
  })
  await page.waitForFunction(() => !viewerTest.viewer().tween)
  await page.locator("#pin-text").fill("Keep both faces clear of the latch")
  const pinRowsReachable = []
  for (const row of [page.locator("#pin-anchors li").first(), page.locator("#pin-anchors li").last()]) {
    await row.scrollIntoViewIfNeeded()
    pinRowsReachable.push(await row.evaluate(el => {
      const r = el.getBoundingClientRect(), p = el.closest(".k-glass-bar").getBoundingClientRect()
      return r.top >= p.top && r.bottom <= p.bottom
    }))
  }
  await page.locator("#pin-submit").scrollIntoViewIfNeeded()
  const composition = await page.evaluate(() => {
    const v = viewerTest.viewer(), pins = viewerTest.hook.pins, T = viewerTest.THREE
    const box = v.contentBox(), screen = new T.Box2(), free = v.freeRect()
    for (let i = 0; i < 8; i++) {
      const p = new T.Vector3(i & 1 ? box.max.x : box.min.x, i & 2 ? box.max.y : box.min.y, i & 4 ? box.max.z : box.min.z).project(v.camera)
      screen.expandByPoint(new T.Vector2(p.x, p.y))
    }
    const panel = pins.panel.getBoundingClientRect(), submit = pins.submit.getBoundingClientRect()
    const follow = document.getElementById("studio-follow").getBoundingClientRect()
    const caption = document.getElementById("studio-caption").getBoundingClientRect()
    const dock = v.root.querySelector(".cv-dock").getBoundingClientRect(), root = v.root.getBoundingClientRect()
    const inset = v.ui.insets()
    return {anchors: pins.anchors.length, freeHeight: v.freeRect().h,
      inside: screen.min.x >= free.cx - free.w && screen.max.x <= free.cx + free.w &&
        screen.min.y >= free.cy - free.h && screen.max.y <= free.cy + free.h,
      submitReachable: submit.top >= panel.top && submit.bottom <= panel.bottom,
      clear: follow.bottom < dock.top && panel.bottom < caption.top &&
        dock.top >= root.top + inset.t && dock.bottom <= root.bottom - inset.b}
  })
  composition.pinRowsReachable = pinRowsReachable.every(Boolean)
  results.push({name: "multiple pins remain scrollable without invalidating camera framing",
    ok: composition.anchors === 2 && composition.freeHeight > 0 && composition.inside &&
      composition.pinRowsReachable && composition.submitReachable && composition.clear,
    detail: composition})
  await page.context().unroute("**/files/yfm/**")
  return results
}
