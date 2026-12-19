// Camera navigation, measured and judged: what each mouse, trackpad, keyboard and touch
// input does to the camera, how far the model and the point under the pointer drift on
// screen, and whether that meets the camera navigation spec. It prints one
// JSON line per scenario with the raw camera numbers (azimuth and elevation in degrees,
// distance and target in mm, camera.zoom, effective distance |C - T| / zoom) beside the
// drifts, so a later run compares line by line with this one.
//
// Each line also names the spec criteria it measures (`criteria`), the spec's threshold in
// words (`threshold`), the verdict (`pass`: true, false, or null when this device or a
// synthetic run can't judge it, with the `reason`) and the measured `value` the verdict
// rests on. A scenario or a judge that throws fails its criteria. nav-report.mjs turns two
// runs (main and a branch) into the before and after table.
//
//   make nav-check BROWSER=chromium DEVICE=desktop OUT=<dir>     # or webkit, firefox
//   make nav-check BROWSER=webkit DEVICE=phone OUT=<dir>
//   make nav-check BROWSER=webkit DEVICE=phone-shell SHELL_URL=http://localhost:4831/p/<owned-clone> OUT=<dir>
//
// By hand: build, serve, open a named session with a config (desktop-chromium.json,
// desktop-webkit.json, desktop-firefox.json or iphone-webkit.json; the phone shell also
// needs ?device=shell&shellUrl=<encoded project URL>), then
//   playwright-cli -s=nav run-code "$(cat assets/viewer-test/nav-check.js)" | sed -n '/^### Result/{n;p;}' | jq -r . > nav.jsonl
//
// Open the page with ?nav=pivot,zoom-anchor to run only the scenarios whose names start
// with one of those. The device is the page's pointer: coarse is the phone, which gets the
// ?frame=phone layout (390x371), or with ?device=shell the whole 390x844 routed shell
// with its actual header and sheet insets (peek, medium, large). Each
// scenario that doesn't apply to the device prints a line saying so.
// For the production shell, add &shellUrl=<encoded owned project URL>. Serve build/
// beside this page. Only the A1 scene/mesh responses are fixtures; shell DOM, CSS,
// detents, insets, Point and the viewer hook all come from the routed application.
//
// Inputs: the desktop's buttons, modifiers, keys and wheel are Playwright's real input
// (trusted events through the browser). A trackpad pinch (ctrl+wheel without the Control
// key), Safari's gesture events, Mac Ctrl+click shapes, aux buttons, notch values and
// every touch drag, pinch and twist are dispatched events; taps are real. Each line's
// `synthetic` says which. The load's collision pulse is cut short so a settled view is idle.
//
// What it can't see: a real trackpad's momentum and macOS turning Shift+scroll into a
// horizontal scroll, desktop Safari's own pinch handling, iOS's system gestures, and frame
// pacing on a real GPU. Recorded traces (wheel-traces/, touch-traces/, from nav-trace.html)
// stand in for the real devices in the trace-replay scenarios.
async page => {
  const lines = []
  // run-code has no URL global.
  const startUrl = page.url()
  const param = k => decodeURIComponent((startUrl.match(new RegExp(`[?&]${k}=([^&#]*)`)) || [])[1] || "")
  const only = param("nav").split(",").filter(Boolean)
  const ua = await page.evaluate(() => ({coarse: matchMedia("(pointer: coarse)").matches, agent: navigator.userAgent, platform: navigator.platform}))
  const phone = ua.coarse
  const shell = phone && param("device") === "shell"
  const routedShell = shell && param("shellUrl")
  if (shell && !routedShell) throw new Error("phone-shell requires shellUrl naming an owned lane project")
  const kind = shell ? "phone-shell" : phone ? "phone" : "desktop"
  // The device a scenario's list names: desktop, phone, or the phone shell.
  const tag = shell ? "shell" : kind
  const engine = /Chrome\//.test(ua.agent) ? "chromium" : /Firefox\//.test(ua.agent) ? "firefox" : "webkit"
  const device = `${kind}-${engine}`
  const mac = /Mac/.test(ua.platform)
  const root = startUrl.replace(/[?#].*$/, "")
  let fixtureScene = "scene"
  if (routedShell) {
    await page.route("**/.clay/out/scene.json?*", async route => {
      const response = await page.request.get(`${root}fixtures/${fixtureScene}.json`)
      const manifest = await response.json()
      for (const object of [...manifest.objects, ...(manifest.collisions || [])]) {
        if (object.url) object.url = `/__nav/${object.url}`
      }
      await route.fulfill({json: manifest})
    })
    await page.route("**/__nav/**", async route => {
      const relative = route.request().url().split("/__nav/")[1]
      await route.fulfill({response: await page.request.get(`${root}${relative}`)})
    })
  }
  const urlFor = scene => {
    if (routedShell) return routedShell
    const q = [phone && !shell && "frame=phone", scene && `scene=${scene}`].filter(Boolean)
    return q.length ? `${root}?${q.join("&")}` : root
  }

  const r = (n, d = 2) => (typeof n === "number" && Number.isFinite(n) ? Math.round(n * 10 ** d) / 10 ** d : n)
  const wrap = a => ((((a + 180) % 360) + 360) % 360) - 180
  const dist2 = (a, b) => Math.hypot(a[0] - b[0], a[1] - b[1])
  const clamp = (x, lo, hi) => Math.min(hi, Math.max(lo, x))

  // ---- In the page: camera state, projections, picking, settling, frames, synthetic input.
  const install = area => {
    const T = viewerTest.THREE
    const v = () => viewerTest.viewer()
    const canvas = () => v().renderer.domElement
    const rect = () => canvas().getBoundingClientRect()
    const short = () => Math.min(rect().width, rect().height)
    const r = (n, d = 3) => (typeof n === "number" && Number.isFinite(n) ? Math.round(n * 10 ** d) / 10 ** d : n)
    const deg = a => (a * 180) / Math.PI
    const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))
    const frame = () => viewerTest.frame()
    const SOLID = new Set(["part", "fixture"])
    const coarse = matchMedia("(pointer: coarse)").matches
    // The spec's API where the viewer has it, today's where it doesn't.
    const zoomOf = () => v().camera.zoom || 1
    const pivotOf = () => v().controls.pivot ?? v().controls.target
    const forward = () => v().controls.target.clone().sub(v().camera.position).normalize()

    // freeRect() (fractions of the view, centre in NDC) in client px.
    const free = () => {
      const R = rect()
      const f = v().freeRect()
      const [cx, cy, w, h] = [R.left + ((f.cx + 1) / 2) * R.width, R.top + ((1 - f.cy) / 2) * R.height, f.w * R.width, f.h * R.height]
      return {left: cx - w / 2, right: cx + w / 2, top: cy - h / 2, bottom: cy + h / 2, cx, cy, w, h}
    }
    // Where the scans for a surface or empty space look: the free rect in the phone shell,
    // since the sheet covers the rest; the whole canvas elsewhere, as the baseline did.
    const scanRect = () => (area === "free" ? free() : rect())

    const cam = () => {
      const V = v()
      const d = V.camera.position.clone().sub(V.controls.target)
      const len = d.length()
      const zoom = zoomOf()
      return {az: r(deg(Math.atan2(d.y, d.x))), el: r(deg(Math.asin(d.z / len))), dist: r(len), zoom: r(zoom, 4), eff: r(len / zoom), target: V.controls.target.toArray().map(n => r(n)), position: V.camera.position.toArray().map(n => r(n))}
    }
    const camKey = () => {
      const V = v()
      return [...V.camera.position.toArray(), ...V.controls.target.toArray(), zoomOf()].map(n => n.toFixed(4)).join()
    }

    const project = p => {
      const V = v()
      V.camera.updateMatrixWorld()
      const q = new T.Vector3(...p).project(V.camera)
      const R = rect()
      const x = R.left + ((q.x + 1) / 2) * R.width
      const y = R.top + ((1 - q.y) / 2) * R.height
      const front = q.z >= -1 && q.z <= 1
      return {x, y, front, inView: front && x >= R.left && x <= R.right && y >= R.top && y <= R.bottom}
    }

    // The framed content's box (contentBox, what Fit frames) as the user sees it.
    const model = (box = v().contentBox()) => {
      const V = v()
      const R = rect()
      const F = free()
      let [x0, y0, x1, y1, behind] = [Infinity, Infinity, -Infinity, -Infinity, 0]
      for (let i = 0; i < 8; i++) {
        const s = project([i & 1 ? box.max.x : box.min.x, i & 2 ? box.max.y : box.min.y, i & 4 ? box.max.z : box.min.z])
        if (!s.front) behind++
        ;[x0, y0, x1, y1] = [Math.min(x0, s.x), Math.min(y0, s.y), Math.max(x1, s.x), Math.max(y1, s.y)]
      }
      const area = (x1 - x0) * (y1 - y0)
      const seen = Math.max(0, Math.min(x1, R.right) - Math.max(x0, R.left)) * Math.max(0, Math.min(y1, R.bottom) - Math.max(y0, R.top))
      const seenFree = Math.max(0, Math.min(x1, F.right) - Math.max(x0, F.left)) * Math.max(0, Math.min(y1, F.bottom) - Math.max(y0, F.top))
      const c = box.getCenter(new T.Vector3())
      const centre = project(c.toArray())
      return {
        centre: [r(centre.x, 1), r(centre.y, 1)],
        centreInView: centre.inView,
        // Share of the projected box inside the view; null when a corner is behind the camera.
        visibleFrac: behind ? null : r(area > 0 ? seen / area : 0),
        // The same inside the free rect, the Fit chip's rule (§5.4).
        freeFrac: behind ? null : r(area > 0 ? seenFree / area : 0),
        // The projected box's longer side over the view's short side.
        sizeFrac: behind ? null : r(Math.max(x1 - x0, y1 - y0) / short()),
        cornersBehind: behind,
        cameraInside: box.containsPoint(V.camera.position),
        pivotToCentreMm: r(pivotOf().distanceTo(c), 1),
        pivotToBoxMm: r(box.distanceToPoint(pivotOf()), 1),
      }
    }
    const part = id => model(v().objects.worldBox(v().objects.get(id)))

    const solidAt = (x, y) => {
      if (document.elementFromPoint(x, y) !== canvas()) return null
      const h = v().pickAt(x, y, {ghosts: false})[0]
      return h && SOLID.has(h.entry.row?.role) ? h : null
    }
    // The solid surface point farthest from the view's centre whose neighbours hit the same
    // object: an off-centre spot a user would aim at. `id` keeps it on one object.
    const findSurface = ({id = null} = {}) => {
      const R = scanRect()
      const [cx, cy] = [(R.left + R.right) / 2, (R.top + R.bottom) / 2]
      const step = Math.max(6, Math.round(short() / 60))
      let best = null
      for (let y = R.top + 3 * step; y < R.bottom - 3 * step; y += step) {
        for (let x = R.left + 3 * step; x < R.right - 3 * step; x += step) {
          const d = Math.hypot(x - cx, y - cy)
          if (best && d <= best.d) continue
          const h = solidAt(x, y)
          const k = 2 * step
          if (!h || (id && h.entry.id !== id) || ![[k, 0], [-k, 0], [0, k], [0, -k]].every(([a, b]) => solidAt(x + a, y + b)?.entry === h.entry)) continue
          best = {x, y, d, point: h.point.toArray(), id: h.entry.id}
        }
      }
      return best && {at: [best.x, best.y], point: best.point.map(n => r(n)), id: best.id, fromCentrePx: r(best.d, 1), fromCentrePct: r((best.d / short()) * 100, 1)}
    }
    // The interior solid point nearest the camera: the depth furthest from a pivot behind it.
    const nearestSurface = () => {
      const R = scanRect()
      const step = Math.max(6, Math.round(short() / 60))
      let best = null
      for (let y = R.top + 3 * step; y < R.bottom - 3 * step; y += step) {
        for (let x = R.left + 3 * step; x < R.right - 3 * step; x += step) {
          const h = solidAt(x, y)
          const distance = h && h.point.distanceTo(v().camera.position)
          if (!h || (best && distance >= best.distance)) continue
          const k = 2 * step
          if (![[k, 0], [-k, 0], [0, k], [0, -k]].every(([a, b]) => solidAt(x + a, y + b)?.entry === h.entry)) continue
          best = {x, y, distance, point: h.point.toArray(), id: h.entry.id}
        }
      }
      return best && {at: [best.x, best.y], point: best.point.map(n => r(n)), id: best.id, camToPointMm: r(best.distance, 1)}
    }
    // The solid point of `id` nearest (x, y) on screen, searched outwards in rings.
    const partPoint = (id, [x, y]) => {
      for (let rad = 0; rad < 300; rad += 6) {
        for (let i = 0; i < Math.max(1, Math.round(rad / 3)); i++) {
          const a = (i / Math.max(1, Math.round(rad / 3))) * 2 * Math.PI
          const [px, py] = [x + rad * Math.cos(a), y + rad * Math.sin(a)]
          const h = solidAt(px, py)
          if (h?.entry.id === id) return {at: [r(px, 1), r(py, 1)], point: h.point.toArray().map(n => r(n)), id}
        }
      }
      return null
    }
    // What's under (x, y): the surface hit, else the point at the pivot's depth.
    const worldAt = (x, y) => {
      const V = v()
      const h = V.pickAt(x, y)[0]
      if (h) return {point: h.point.toArray(), surface: true}
      const R = rect()
      const ndc = new T.Vector3(((x - R.left) / R.width) * 2 - 1, -((y - R.top) / R.height) * 2 + 1, 0.5).unproject(V.camera)
      const dir = ndc.sub(V.camera.position).normalize()
      const fwd = V.controls.target.clone().sub(V.camera.position)
      const t = fwd.lengthSq() / fwd.dot(dir)
      return {point: V.camera.position.clone().addScaledVector(dir, t).toArray(), surface: false}
    }
    // The spec's anchor A (§3.2, §3.3): the surface under (x, y), solid parts first, with the
    // 12 px ring on a coarse pointer; else the point on that ray at fallbackDepth(), the
    // content centre's depth floored at half the content diagonal.
    const hitAt = (x, y) => v().pickAt(x, y, {ghosts: false})[0] || v().pickAt(x, y)[0]
    const fallbackDepth = () => {
      const V = v()
      const box = V.contentBox()
      if (box.isEmpty()) return V.camera.position.distanceTo(V.controls.target)
      return Math.max(box.getCenter(new T.Vector3()).sub(V.camera.position).dot(forward()), box.getSize(new T.Vector3()).length() / 2)
    }
    const rayAt = (x, y, depth) => {
      const V = v()
      const R = rect()
      const dir = new T.Vector3(((x - R.left) / R.width) * 2 - 1, -((y - R.top) / R.height) * 2 + 1, 0.5).unproject(V.camera).sub(V.camera.position).normalize()
      return V.camera.position.clone().addScaledVector(dir, depth / dir.dot(forward()))
    }
    const anchorAt = (x, y) => {
      const C = v().camera.position
      let h = hitAt(x, y)
      if (!h && coarse) {
        h = [[0, -12], [12, 0], [0, 12], [-12, 0]]
          .map(([a, b]) => hitAt(x + a, y + b))
          .filter(Boolean)
          .sort((a, b) => a.point.distanceTo(C) - b.point.distanceTo(C))[0]
      }
      return h ? {point: h.point.toArray().map(n => r(n)), surface: true, id: h.entry.id} : {point: rayAt(x, y, fallbackDepth()).toArray().map(n => r(n)), surface: false}
    }
    // A spot on the canvas with nothing under it; the view's centre when the camera is
    // inside the model and everything is under something.
    // A canvas point with nothing under it; the view's middle, or null when `strict`, if
    // the model fills the view. A finger's taps pick through the 12 px ring (§3.3), so on
    // a coarse pointer the ring around the point is empty too.
    const emptyAt = (strict = false) => {
      const R = scanRect()
      const ring = coarse ? [[0, 0], [0, -12], [12, 0], [0, 12], [-12, 0]] : [[0, 0]]
      for (let y = R.top + 70; y < R.bottom - 100; y += 12) {
        for (let x = R.left + 40; x < R.right - 80; x += 12) {
          if (document.elementFromPoint(x, y) === canvas() && ring.every(([a, b]) => !v().pickAt(x + a, y + b).length)) return [x, y]
        }
      }
      return strict ? null : [(R.left + R.right) / 2, (R.top + R.bottom) / 2]
    }
    const point = p => {
      const V = v()
      const s = project(p)
      const P = new T.Vector3(...p)
      const depth = -P.clone().applyMatrix4(V.camera.matrixWorldInverse).z
      const focal = rect().height / 2 / Math.tan(T.MathUtils.degToRad(V.camera.fov) / 2)
      let occluded = null
      if (s.inView) {
        const h = V.pickAt(s.x, s.y, {ghosts: false})[0]
        occluded = !!h && h.point.distanceTo(P) > 0.5
      }
      return {at: [r(s.x, 1), r(s.y, 1)], inView: s.inView, occluded, camToPointMm: r(V.camera.position.distanceTo(P)), camToTargetMm: r(V.camera.position.distanceTo(V.controls.target)), pxPerMm: depth > 0 ? r((focal * zoomOf()) / depth) : null}
    }
    const pivot = () => {
      const V = v()
      const p = pivotOf().clone()
      const s = project(p.toArray())
      return {point: p.toArray().map(n => r(n)), source: V.controls.pivotSource ?? null, at: [r(s.x, 1), r(s.y, 1)], depth: r(p.sub(V.camera.position).dot(forward())), near: r(V.camera.near, 4)}
    }
    // Whether the camera is inside a solid part: a ray from it crosses that part's surface
    // an odd number of times. Returns the part's id or null.
    const insidePart = () => {
      const V = v()
      const C = V.camera.position
      const ray = new T.Ray(C.clone(), new T.Vector3(0.5773, 0.5774, 0.5775).normalize())
      const [a, b, c, hit] = [new T.Vector3(), new T.Vector3(), new T.Vector3(), new T.Vector3()]
      for (const e of V.objects.list()) {
        if (!SOLID.has(e.row?.role) || !e.group.visible || !V.objects.worldBox(e).containsPoint(C)) continue
        let n = 0
        for (const m of e.meshes) {
          m.updateWorldMatrix(true, false)
          const pos = m.geometry.attributes.position
          const idx = m.geometry.index
          const count = (idx ? idx.count : pos.count) / 3
          for (let i = 0; i < count; i++) {
            const [ia, ib, ic] = idx ? [idx.getX(3 * i), idx.getX(3 * i + 1), idx.getX(3 * i + 2)] : [3 * i, 3 * i + 1, 3 * i + 2]
            a.fromBufferAttribute(pos, ia).applyMatrix4(m.matrixWorld)
            b.fromBufferAttribute(pos, ib).applyMatrix4(m.matrixWorld)
            c.fromBufferAttribute(pos, ic).applyMatrix4(m.matrixWorld)
            if (ray.intersectTriangle(a, b, c, false, hit)) n++
          }
        }
        if (n % 2) return e.id
      }
      return null
    }
    const close = () => {
      const p = pivot()
      return {inside: insidePart(), pivotDepth: p.depth, near: p.near, source: p.source}
    }
    const sample = spec => ({...(spec.point ? point(spec.point) : spec.part ? part(spec.part) : spec.cam ? cam() : spec.close ? close() : model()), pivotSource: v().controls.pivotSource ?? null})

    // An element's on-screen state: the pivot marker (.cv-pivot) and the Fit chip.
    const shown = el => {
      if (!el) return {exists: false, visible: false}
      const cs = getComputedStyle(el)
      const R = el.getBoundingClientRect()
      const visible = !el.hidden && cs.display !== "none" && cs.visibility !== "hidden" && parseFloat(cs.opacity) > 0.01 && R.width > 0
      return {exists: true, visible, at: [r(R.left + R.width / 2, 1), r(R.top + R.height / 2, 1)], size: [r(R.width, 1), r(R.height, 1)], opacity: r(parseFloat(cs.opacity)), transition: cs.transitionDuration}
    }
    const marker = () => shown(document.querySelector(".cv-pivot"))
    const chip = () => shown(document.getElementById("cv-fit-chip"))

    // Waits until the camera holds still for 3 frames with no frame pending.
    const settle = async (maxMs = 8000) => {
      const V = v()
      const t0 = performance.now()
      let [still, last] = [0, ""]
      while (performance.now() - t0 < maxMs) {
        await frame()
        const k = camKey()
        if (k === last && !V.tween && !V.frame) {
          if (++still >= 3) return Math.round(performance.now() - t0)
        } else still = 0
        last = k
      }
      return null
    }

    // Frames drawn, split at the moment the input ended, and the frames in which the camera
    // moved after it (a pose set by the input's own last event doesn't count).
    const frames = {
      start() {
        const log = (this.log = [])
        this.endAt = null
        const draw = v().renderFrame
        v().renderFrame = function () {
          const out = draw.call(this)
          log.push({t: performance.now(), k: camKey()})
          return out
        }
      },
      mark() {
        this.endAt = performance.now()
        this.endKey = camKey()
      },
      stop() {
        delete v().renderFrame
        const end = this.endAt ?? performance.now()
        const after = this.log.filter(f => f.t > end)
        let [last, moving, lastMove] = [this.endKey, 0, null]
        for (const f of after) {
          if (f.k !== last) [moving, lastMove] = [moving + 1, f.t]
          last = f.k
        }
        return {framesDuring: this.log.length - after.length, framesAfter: after.length, tailMs: after.length ? Math.round(after[after.length - 1].t - end) : 0, movingFramesAfter: moving, lastMoveMs: lastMove === null ? 0 : Math.round(lastMove - end)}
      },
    }

    // Synthetic pointers: touch, or a mouse with a button and modifiers. Each event goes to
    // the element the pointer went down on, as a captured pointer's would. Capturing a
    // made-up pointer id throws, so capture calls for these ids are ignored.
    const mine = new Set()
    for (const name of ["setPointerCapture", "releasePointerCapture"]) {
      const original = Element.prototype[name]
      Element.prototype[name] = function (id) {
        if (!mine.has(id)) return original.call(this, id)
      }
    }
    let nextId = 900
    const touches = new Set()
    const BUTTONS = [1, 4, 2, 8, 16]
    const pointer = (x, y, {type = "touch", button = 0, mods = {}, id = null} = {}) => {
      const p = {id: id ?? nextId++, type, button, buttons: type === "touch" ? 1 : BUTTONS[button], target: document.elementFromPoint(x, y), primary: type !== "touch" || touches.size === 0}
      mine.add(p.id)
      if (type === "touch") touches.add(p.id)
      p.fire = (kind, x, y, extra = {}) => {
        const up = kind === "pointerup" || kind === "pointercancel"
        const ev = new PointerEvent(kind, {
          bubbles: true,
          cancelable: true,
          composed: true,
          pointerId: p.id,
          pointerType: type,
          isPrimary: p.primary,
          clientX: x,
          clientY: y,
          screenX: x,
          screenY: y,
          button: kind === "pointermove" ? -1 : button,
          buttons: up ? 0 : p.buttons,
          width: type === "touch" ? 20 : 1,
          height: type === "touch" ? 20 : 1,
          pressure: up ? 0 : 0.5,
          ctrlKey: !!mods.ctrl,
          shiftKey: !!mods.shift,
          metaKey: !!mods.meta,
          altKey: !!mods.alt,
          ...extra,
        })
        p.target.dispatchEvent(ev)
        return ev
      }
      const end = kind => (x, y) => {
        const ev = p.fire(kind, x, y)
        mine.delete(p.id)
        touches.delete(p.id)
        return ev
      }
      p.move = (x, y) => p.fire("pointermove", x, y)
      p.up = end("pointerup")
      p.cancel = end("pointercancel")
      p.fire("pointerdown", x, y)
      return p
    }
    const tapAt = async (x, y, {type = "touch", mods = {}} = {}) => {
      const p = pointer(x, y, {type, mods})
      await sleep(30)
      p.up(x, y)
    }

    // Pointers along precomputed paths, one [x, y] per step for each; `dt` ms between steps
    // (0: one per frame); samples `spec` after each step; ends with "up" or "cancel", an "up"
    // after the pointers have held still for `rest` ms.
    const touch = async (paths, spec, {dt = 0, end = "up", rest = 0, type = "touch", button = 0, mods = {}} = {}) => {
      const wait = () => (dt ? sleep(dt) : frame())
      const fingers = paths.map(path => ({path, f: pointer(...path[0], {type, button, mods})}))
      await wait()
      const samples = []
      for (let s = 1; s < paths[0].length; s++) {
        for (const {path, f} of fingers) f.move(...path[s])
        await wait()
        if (spec) samples.push(sample(spec))
      }
      if (rest && end === "up") await sleep(rest)
      for (const {path, f} of fingers) (end === "cancel" ? f.cancel : f.up)(...path[path.length - 1])
      frames.mark()
      await frame()
      return samples
    }
    // A quick one-pointer drag: a move per frame and the release right after the last.
    const quickDrag = async (from, px, steps = 6) => {
      const p = pointer(...from)
      await frame()
      for (let s = 1; s <= steps; s++) {
        p.move(from[0] + (px * s) / steps, from[1])
        if (s < steps) await frame()
      }
      p.up(from[0] + px, from[1])
    }
    // A synthetic mouse drag, optionally with the contextmenu a Mac fires on Ctrl+click.
    const mouseDrag = async (from, to, {button = 0, mods = {}, steps = 12, contextmenu = false} = {}) => {
      const p = pointer(...from, {type: "mouse", button, mods})
      let menu = null
      if (contextmenu) {
        const ev = new MouseEvent("contextmenu", {bubbles: true, cancelable: true, composed: true, clientX: from[0], clientY: from[1], button, buttons: p.buttons, ctrlKey: !!mods.ctrl, metaKey: !!mods.meta, shiftKey: !!mods.shift, altKey: !!mods.alt})
        p.target.dispatchEvent(ev)
        menu = {prevented: ev.defaultPrevented}
      }
      await frame()
      for (let s = 1; s <= steps; s++) {
        p.move(from[0] + ((to[0] - from[0]) * s) / steps, from[1] + ((to[1] - from[1]) * s) / steps)
        await frame()
      }
      p.up(...to)
      await frame()
      return {menu}
    }

    // Wheel events at `at`, each {dx, dy, mode (deltaMode), ctrl, shift, meta, alt, wdy
    // (wheelDeltaY), at, gap}. With `gap` the event waits that many ms after the previous
    // one; without, it waits a frame after itself.
    const wheel = async (events, at) => {
      let prevented = 0
      let el = document.elementFromPoint(...at)
      for (const e of events) {
        if (e.gap != null) await sleep(e.gap)
        const p = e.at || at
        if (e.at) el = document.elementFromPoint(...p)
        const ev = new WheelEvent("wheel", {bubbles: true, cancelable: true, composed: true, clientX: p[0], clientY: p[1], screenX: p[0], screenY: p[1], deltaX: e.dx || 0, deltaY: e.dy || 0, deltaMode: e.mode || 0, ctrlKey: !!e.ctrl, shiftKey: !!e.shift, metaKey: !!e.meta, altKey: !!e.alt})
        if (e.wdy != null) Object.defineProperty(ev, "wheelDeltaY", {value: e.wdy})
        el.dispatchEvent(ev)
        if (ev.defaultPrevented) prevented++
        if (e.gap == null) await frame()
      }
      frames.mark()
      return {target: el === canvas() ? "canvas" : el.tagName.toLowerCase(), events: events.length, prevented}
    }

    // Desktop Safari's trackpad pinch and rotate: gesturestart, gesturechange per step, gestureend.
    const gestureFire = (el, at, type, scale, rotation) => {
      const ev = new Event(type, {bubbles: true, cancelable: true, composed: true})
      for (const [k, val] of Object.entries({scale, rotation, clientX: at[0], clientY: at[1]})) Object.defineProperty(ev, k, {value: val})
      el.dispatchEvent(ev)
      return ev.defaultPrevented
    }
    const safariGesture = async (steps, at) => {
      const el = document.elementFromPoint(...at)
      let prevented = 0
      prevented += gestureFire(el, at, "gesturestart", 1, 0) ? 1 : 0
      for (const [scale, rotation] of steps) {
        prevented += gestureFire(el, at, "gesturechange", scale, rotation) ? 1 : 0
        await frame()
      }
      const [scale, rotation] = steps[steps.length - 1]
      prevented += gestureFire(el, at, "gestureend", scale, rotation) ? 1 : 0
      frames.mark()
      return {target: el === canvas() ? "canvas" : el.tagName.toLowerCase(), events: steps.length + 2, prevented, GestureEvent: typeof GestureEvent}
    }
    // Safari's ctrl+wheel copy of a pinch, sent inside a gesture: it should change nothing.
    const wheelInGesture = async at => {
      const el = document.elementFromPoint(...at)
      gestureFire(el, at, "gesturestart", 1, 0)
      await frame()
      const e0 = cam().eff
      for (let i = 0; i < 10; i++) {
        const ev = new WheelEvent("wheel", {bubbles: true, cancelable: true, composed: true, clientX: at[0], clientY: at[1], deltaY: -5, ctrlKey: true})
        el.dispatchEvent(ev)
        await frame()
      }
      const e1 = cam().eff
      gestureFire(el, at, "gesturechange", 1, 0)
      gestureFire(el, at, "gestureend", 1, 0)
      await frame()
      return {effRatio: r(e1 / e0, 4)}
    }

    // What the page saw: trusted wheel and context-menu events, and whether anything
    // stopped their default (a page zoom, a menu).
    const seen = []
    for (const type of ["wheel", "contextmenu", "dblclick"]) {
      window.addEventListener(type, e => seen.push({type, dx: e.deltaX, dy: e.deltaY, mode: e.deltaMode, ctrl: e.ctrlKey, shift: e.shiftKey, meta: e.metaKey, alt: e.altKey, button: e.button, prevented: e.defaultPrevented, trusted: e.isTrusted}))
    }
    const events = () => {
      const out = {}
      for (const e of seen.splice(0)) {
        const o = (out[e.type] ||= {count: 0, prevented: 0, trusted: 0})
        o.count++
        o.prevented += e.prevented ? 1 : 0
        o.trusted += e.trusted ? 1 : 0
        if (e.type === "wheel") {
          o.sumDx = r((o.sumDx || 0) + e.dx)
          o.sumDy = r((o.sumDy || 0) + e.dy)
          o.fractional = (o.fractional || 0) + (e.dx % 1 || e.dy % 1 ? 1 : 0)
          o.mods = [...new Set([...(o.mods || []), ...["ctrl", "shift", "meta", "alt"].filter(k => e[k])])]
        }
        if (e.type === "contextmenu") o.button = e.button
      }
      return out
    }

    // The camera when the next pointerup reached the window, after the canvas handled it.
    const atRelease = () => {
      nav.released = null
      window.addEventListener("pointerup", () => (nav.released = cam()), {once: true})
    }
    // The ms from the next pointerup or pointercancel until the marker is hidden (null:
    // still shown after 2 s).
    const armHide = () => {
      nav.hidden = new Promise(resolve => {
        let armed = true
        const ended = () => {
          if (!armed) return
          armed = false
          const t0 = performance.now()
          const tick = () => {
            if (!marker().visible) return resolve(Math.round(performance.now() - t0))
            if (performance.now() - t0 > 2000) return resolve(null)
            requestAnimationFrame(tick)
          }
          tick()
        }
        window.addEventListener("pointerup", ended, {once: true})
        window.addEventListener("pointercancel", ended, {once: true})
      })
    }
    // Every frame until watchStop(): whether the Fit chip showed, and when the last pointer
    // gesture or wheel event ended.
    const watchStart = () => {
      const w = (nav.watching = {log: [], up: null, wheel: null, on: true})
      const tick = () => {
        if (!w.on) return
        w.log.push({t: performance.now(), chip: chip().visible})
        requestAnimationFrame(tick)
      }
      requestAnimationFrame(tick)
      w.onUp = () => (w.up = performance.now())
      w.onWheel = () => (w.wheel = performance.now())
      window.addEventListener("pointerup", w.onUp)
      window.addEventListener("pointercancel", w.onUp)
      window.addEventListener("wheel", w.onWheel)
    }
    const watchStop = () => {
      const w = nav.watching
      w.on = false
      window.removeEventListener("pointerup", w.onUp)
      window.removeEventListener("pointercancel", w.onUp)
      window.removeEventListener("wheel", w.onWheel)
      // A run of wheel events is one gesture until 400 ms pass without one (§2.5).
      const endAt = Math.max(w.up ?? -Infinity, w.wheel != null ? w.wheel + 400 : -Infinity)
      const after = w.log.filter(f => f.t > endAt)
      const first = after.find(f => f.chip)
      return {endedBy: w.wheel != null && w.wheel + 400 > (w.up ?? -Infinity) ? "wheel" : "pointer", firstFrameChip: after.length ? after[0].chip : null, chipAfterMs: first ? Math.round(first.t - endAt) : null, chipNow: chip().visible}
    }

    // Recorded traces (nav-trace.js): every event dispatched where it was recorded, scaled
    // from the recorder's area to the canvas, with its gaps (capped at `maxGap` ms). Each
    // wheel event is followed by a frame and the effective distance it left. The page
    // reports the trace's devicePixelRatio while it plays, since the wheel's notch test
    // reads the page zoom from it.
    const replay = async (trace, opts = {}) => {
      const own = Object.getOwnPropertyDescriptor(window, "devicePixelRatio")
      if (trace.devicePixelRatio) Object.defineProperty(window, "devicePixelRatio", {configurable: true, get: () => trace.devicePixelRatio})
      try {
        return await play(trace, opts)
      } finally {
        if (own) Object.defineProperty(window, "devicePixelRatio", own)
        else delete window.devicePixelRatio
      }
    }
    const play = async (trace, {maxGap = 1000}) => {
      const R = rect()
      const [sx, sy] = [R.width / (trace.area?.width || R.width), R.height / (trace.area?.height || R.height)]
      const out = []
      const live = new Map()
      let prev = null
      for (const e of trace.events || []) {
        if (prev !== null) await sleep(Math.max(0, Math.min(maxGap, e.t - prev)))
        prev = e.t
        const [x, y] = [R.left + (e.clientX ?? 0) * sx, R.top + (e.clientY ?? 0) * sy]
        const mods = {ctrl: e.ctrlKey, shift: e.shiftKey, meta: e.metaKey, alt: e.altKey}
        if (e.type === "wheel") {
          const before = cam().eff
          const ev = new WheelEvent("wheel", {bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, deltaX: e.deltaX || 0, deltaY: e.deltaY || 0, deltaZ: e.deltaZ || 0, deltaMode: e.deltaMode || 0, ctrlKey: !!e.ctrlKey, shiftKey: !!e.shiftKey, metaKey: !!e.metaKey, altKey: !!e.altKey})
          if (e.wheelDeltaY != null) Object.defineProperty(ev, "wheelDeltaY", {value: e.wheelDeltaY})
          if (e.wheelDeltaX != null) Object.defineProperty(ev, "wheelDeltaX", {value: e.wheelDeltaX})
          ;(document.elementFromPoint(x, y) || canvas()).dispatchEvent(ev)
          await frame()
          out.push({t: e.t, type: e.type, deltaMode: e.deltaMode, deltaY: e.deltaY, ctrl: !!e.ctrlKey, shift: !!e.shiftKey, prevented: ev.defaultPrevented, effBefore: before, effAfter: cam().eff})
        } else if (e.type.startsWith("gesture")) {
          gestureFire(document.elementFromPoint(x, y) || canvas(), [x, y], e.type, e.scale ?? 1, e.rotation ?? 0)
        } else if (e.type === "pointerdown") {
          live.set(e.pointerId, pointer(x, y, {type: e.pointerType || "touch", button: Math.max(0, e.button ?? 0), mods, id: 5000 + e.pointerId}))
        } else if (e.type === "pointermove" || e.type === "pointerup" || e.type === "pointercancel") {
          const p = live.get(e.pointerId)
          if (!p) continue
          if (e.type === "pointermove") p.move(x, y)
          else {
            p[e.type === "pointerup" ? "up" : "cancel"](x, y)
            live.delete(e.pointerId)
          }
        } else if (e.type === "keydown" || e.type === "keyup") {
          window.dispatchEvent(new KeyboardEvent(e.type, {key: e.key, code: e.code, bubbles: true, ctrlKey: !!e.ctrlKey, shiftKey: !!e.shiftKey, metaKey: !!e.metaKey, altKey: !!e.altKey}))
        }
      }
      for (const p of live.values()) p.cancel(0, 0)
      return out
    }

    const pushMark = () => viewerTest.pushes.length
    const pushed = (from, event) => viewerTest.pushes.slice(from).filter(p => !event || p.event === event).length

    const ready = async () => {
      const V = v()
      if (V.pulseUntil) V.pulseUntil = 1
      V.requestRender()
      await settle()
      seen.length = 0
      const R = rect()
      const F = free()
      const c = V.controls
      return {
        view: [Math.round(R.width), Math.round(R.height)],
        left: R.left,
        top: R.top,
        rotateSpeed: r(c.rotateSpeed),
        px90: r(R.height / (4 * c.rotateSpeed), 1),
        damping: c.enableDamping && c.dampingFactor,
        zoomToCursor: c.zoomToCursor,
        minDistance: c.minDistance,
        maxDistance: r(c.maxDistance, 1),
        near: r(V.camera.near),
        fov: V.camera.fov,
        free: {left: r(F.left, 1), top: r(F.top, 1), right: r(F.right, 1), bottom: r(F.bottom, 1), cx: r(F.cx, 1), cy: r(F.cy, 1)},
        api: {pivot: "pivot" in c, pivotSource: "pivotSource" in c, scheme: c.scheme ?? null, moved: typeof c.moved === "function", zoom: zoomOf()},
        fitted: !!V.fitted,
      }
    }

    window.nav = {cam, camKey, model, part, point, pivot, sample, findSurface, nearestSurface, partPoint, worldAt, anchorAt, emptyAt, insidePart, marker, chip, settle, frames, pointer, tapAt, touch, quickDrag, mouseDrag, wheel, safariGesture, wheelInGesture, events, atRelease, armHide, watchStart, watchStop, replay, pushMark, pushed, ready, free, selected: () => v().state.selected, fitted: () => !!v().fitted}
  }

  // Camera criteria use the real shell's peek and medium detents. The insets
  // scenario also visits large, where very little canvas remains available.
  let sheet = null
  let env = null
  // Degrees per px of the primary orbit input (mouse or one finger), measured once, so a
  // scenario's "90°" drag is 90° on main and on the branch alike.
  let rate = null
  // The fitted iso pose after load.
  let home = null
  const open = async ({scene = null, count = 6} = {}) => {
    fixtureScene = scene || "scene"
    await page.goto(urlFor(scene))
    if (routedShell) {
      await page.waitForFunction(() => window.liveSocket?.main?.getHook(document.getElementById("viewer"))?.viewer)
      await page.addScriptTag({url: `${root}build/routed-nav.js`})
    }
    await page.waitForFunction(n => window.viewerTest && viewerTest.viewer().state.count === n && !viewerTest.viewer().state.loading && !viewerTest.viewer().tween, count, {timeout: 90000})
    await page.evaluate(install, shell ? "free" : "canvas")
    if (sheet && routedShell) {
      const detent = sheet === "half" ? "medium" : sheet
      await page.locator("#project-sheet").evaluate((el, detent) => el.dispatchEvent(new CustomEvent("k:set-detent", {detail: {detent}})), detent)
      await page.waitForFunction(detent => {
        const panel = document.getElementById("project-sheet-panel")
        const inset = parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--k-inset-bottom"))
        return panel.dataset.detent === detent && Math.abs(panel.getBoundingClientRect().height - inset) < 1
      }, detent)
      await page.evaluate(() => nav.settle())
    }
    env = await page.evaluate(() => nav.ready())
    // 360° per max(view height, 600 px) for touch (§2.5); px90 by the measured rate.
    env.touchPx90 = r(Math.max(env.view[1], 600) / 4, 1)
    if (rate) env.px90 = r(90 / rate, 1)
    env.cx = shell ? env.free.cx : env.left + env.view[0] / 2
    env.cy = shell ? env.free.cy : env.top + env.view[1] / 2
    env.short = Math.min(...env.view)
    env.freeShort = Math.max(1, Math.min(env.free.right - env.free.left, env.free.bottom - env.free.top))
    home = await cam()
    return env
  }
  const cam = () => page.evaluate(() => nav.cam())
  const model = () => page.evaluate(() => nav.model())
  const point = p => page.evaluate(p => nav.point(p), p)
  const settle = () => page.evaluate(() => nav.settle())
  const events = () => page.evaluate(() => nav.events())
  const findSurface = (opts = {}) => page.evaluate(o => nav.findSurface(o), opts)
  const anchorAt = at => page.evaluate(at => nav.anchorAt(...at), at)
  const frame = () => page.evaluate(() => viewerTest.frame())
  const pushMark = () => page.evaluate(() => nav.pushMark())
  const pushed = (from, event) => page.evaluate(([from, event]) => nav.pushed(from, event), [from, event])
  const selected = () => page.evaluate(() => nav.selected())

  const delta = (a, b) => {
    const t = b.target.map((x, i) => x - a.target[i])
    const p = b.position.map((x, i) => x - a.position[i])
    return {az: r(wrap(b.az - a.az)), el: r(b.el - a.el), dist: r(b.dist - a.dist), distRatio: r(b.dist / a.dist, 4), effRatio: r(b.eff / a.eff, 4), zoomRatio: r(b.zoom / a.zoom, 4), targetMm: r(Math.hypot(...t)), positionMm: r(Math.hypot(...p), 3), target: t.map(x => r(x))}
  }
  const dir = c => {
    const d = c.target.map((x, i) => x - c.position[i])
    const n = Math.hypot(...d)
    return d.map(x => x / n)
  }
  // What the input did to the camera (§6): orbit when the view direction turned, zoom when
  // the effective distance changed, pan when the camera moved with neither.
  const action = (a, b) => {
    const turned = (Math.acos(clamp(dir(a).reduce((s, x, i) => s + x * dir(b)[i], 0), -1, 1)) * 180) / Math.PI > 0.5
    const zoomed = Math.abs(b.eff / a.eff - 1) > 0.005
    const moved = Math.hypot(...b.position.map((x, i) => x - a.position[i])) > Math.max(0.5, 0.002 * Math.max(a.eff, b.eff))
    return [turned && "orbit", zoomed && "zoom"].filter(Boolean).join("+") || (moved ? "pan" : "none")
  }
  // Not a hair of difference: position and target within 0.01 mm, zoom unchanged.
  const still = (a, b) => [0, 1, 2].every(i => Math.abs(a.position[i] - b.position[i]) <= 0.01 && Math.abs(a.target[i] - b.target[i]) <= 0.01) && Math.abs(a.zoom - b.zoom) < 1e-4
  const camera = (before, after) => ({before, after, delta: delta(before, after), action: action(before, after)})
  // Drift in px, as a share of the canvas's short side (the baseline's pct) and of the free
  // view's short side (pctFree, what §7's thresholds mean).
  const drift = (a, b) => ({px: r(dist2(a, b), 1), pct: r((dist2(a, b) / env.short) * 100, 1), pctFree: r((dist2(a, b) / env.freeShort) * 100, 2)})
  // Keeps an aim point on the canvas, clear of the bars, chips and rail (the free rect in
  // the shell). Takes and returns client px offsets from the canvas's corner.
  const clampAim = ([x, y]) => {
    if (shell) return [clamp(x + env.left, env.free.left + 20, env.free.right - 20), clamp(y + env.top, env.free.top + 20, env.free.bottom - 20)]
    const [w, h] = env.view
    const [x0, x1] = phone ? [70, w - 130] : [60, w - 60]
    const [y0, y1] = phone ? [60, h - 60] : [70, h - 100]
    return [Math.min(x1, Math.max(x0, x + env.left)), Math.min(y1, Math.max(y0, y + env.top))]
  }
  // A horizontal drag of `px` from `at` that stays on screen: rightwards unless that runs off.
  const across = (at, px) => (at[0] + px < (shell ? env.free.right : env.left + env.view[0]) - 30 ? px : -px)

  // ---- Verdicts.
  const all = ps => (ps.some(p => p === false) ? false : ps.length && ps.every(p => p === true) ? true : null)
  const approx = (x, target, tol) => typeof x === "number" && Number.isFinite(x) && Math.abs(x - target) <= tol
  const within = (x, target, pct) => approx(x, target, Math.abs(target * pct) / 100)
  const decide = (judge, body) => {
    const j = typeof judge === "function" ? judge(tag) : judge
    if (!j) return {criteria: [], threshold: null, pass: null}
    if (!body) return {criteria: j.criteria, threshold: j.threshold, pass: null}
    // A criterion the spec judges on some desktop engines only is reported, not judged, on the rest.
    if (j.engines && !phone && !j.engines.includes(engine)) return {criteria: j.criteria, threshold: j.threshold, pass: null, reason: j.enginesWhy || `the spec judges this on ${j.engines.join(" and ")} only`}
    try {
      const v = j.check(body)
      return {criteria: j.criteria, threshold: j.threshold, pass: v.pass ?? null, value: v.value, ...(v.reason ? {reason: v.reason} : {})}
    } catch (err) {
      return {criteria: j.criteria, threshold: j.threshold, pass: false, reason: `judge: ${String(err.message || err).split("\n")[0]}`}
    }
  }
  // A scenario that threw: whatever it was to judge fails.
  const broken = (judge, error) => {
    const d = decide(judge, null)
    return {...d, pass: d.criteria.length ? false : null, reason: `error: ${error}`}
  }

  const emit = (scenario, body) => lines.push(JSON.stringify({scenario, device, ...body}))
  // In the shell a scenario runs once per sheet and passes when it passes at each.
  const scenario = async (name, devices, why, fn, judge = null, {sheets = ["peek", "half"]} = {}) => {
    if (only.length && !only.some(p => name.startsWith(p))) return
    if (!devices.includes(tag)) {
      const d = decide(judge, null)
      return emit(name, {criteria: d.criteria, threshold: d.threshold, pass: null, reason: "not run on this device", skipped: why})
    }
    if (shell) {
      const bySheet = {}
      const verdicts = {}
      for (const s of sheets) {
        sheet = s
        try {
          await open()
          bySheet[s] = {view: env.view, free: env.free, ...(await fn())}
          verdicts[s] = decide(judge, bySheet[s])
        } catch (err) {
          bySheet[s] = {error: String(err.message || err).split("\n")[0]}
          verdicts[s] = broken(judge, bySheet[s].error)
        }
      }
      sheet = null
      const d = Object.values(verdicts)[0] || decide(judge, null)
      const reasons = Object.entries(verdicts).filter(([, x]) => x.reason).map(([s, x]) => `${s}: ${x.reason}`)
      return emit(name, {criteria: d.criteria, threshold: d.threshold, pass: all(Object.values(verdicts).map(x => x.pass)), value: Object.fromEntries(Object.entries(verdicts).map(([s, x]) => [s, x.value ?? null])), ...(reasons.length ? {reason: reasons.join("; ")} : {}), sheets, bySheet})
    }
    try {
      await open()
      const body = {view: env.view, ...(await fn())}
      emit(name, {...decide(judge, body), ...body})
    } catch (err) {
      const error = String(err.message || err).split("\n")[0]
      emit(name, {...broken(judge, error), error})
    }
  }
  const BOTH = ["desktop", "phone"]
  const NO_TRACKPAD = "no mouse or trackpad on a phone"
  const NO_TOUCH = "touch gestures are measured on the phone"

  // ---- Input. Desktop: Playwright's mouse and keyboard. Phone: synthetic touch pointers.
  const MOD = {shift: "Shift", ctrl: "Control", meta: "Meta", alt: "Alt"}
  // Mod is Cmd on a Mac and Ctrl elsewhere (§2).
  const mod = mac ? "meta" : "ctrl"
  const line = (from, to, steps) => [...Array(steps + 1)].map((_, i) => [from[0] + ((to[0] - from[0]) * i) / steps, from[1] + ((to[1] - from[1]) * i) / steps])

  const mouseDrag = async (from, to, {button = "left", hold = [], steps = 12, spec = null} = {}) => {
    for (const k of hold) await page.keyboard.down(MOD[k])
    await page.mouse.move(...from)
    await page.mouse.down({button})
    const samples = []
    for (const p of line(from, to, steps).slice(1)) {
      await page.mouse.move(...p)
      if (spec) samples.push(await page.evaluate(s => nav.sample(s), spec))
    }
    await page.mouse.up({button})
    await page.evaluate(() => nav.frames.mark())
    for (const k of [...hold].reverse()) await page.keyboard.up(MOD[k])
    return samples
  }
  // A touch drag lifts after the fingers have held still for DRAG_REST_MS, longer than the
  // 60 ms the coast's velocity is measured over, so it ends without a flick: the drag
  // criteria measure the drag, and the coast after a flick (P3) is judged in scenarios of
  // its own. `flick: true` lifts while the fingers still move.
  const DRAG_REST_MS = 100
  const touch = (paths, spec = null, {flick = false, ...opts} = {}) => page.evaluate(([paths, spec, opts]) => nav.touch(paths, spec, opts), [paths, spec, {rest: flick ? 0 : DRAG_REST_MS, ...opts}])
  const pair = ([x, y], spread, [dx, dy], steps = 12) => [line([x - spread / 2, y], [x - spread / 2 + dx, y + dy], steps), line([x + spread / 2, y], [x + spread / 2 + dx, y + dy], steps)]
  const pinchPaths = ([x, y], from, to, steps = 12) => [line([x - from / 2, y], [x - to / 2, y], steps), line([x + from / 2, y], [x + to / 2, y], steps)]
  // Two fingers about a midpoint that moves by `shift`, their gap going span[0] -> span[1]
  // and their angle turn[0] -> turn[1] degrees (clockwise on screen).
  const twoFinger = ([x, y], {span = [60, 60], turn = [0, 0], shift = [0, 0], steps = 12} = {}) => {
    const paths = [[], []]
    for (let i = 0; i <= steps; i++) {
      const t = i / steps
      const [mx, my] = [x + shift[0] * t, y + shift[1] * t]
      const s = (span[0] + (span[1] - span[0]) * t) / 2
      const a = ((turn[0] + (turn[1] - turn[0]) * t) * Math.PI) / 180
      paths[0].push([mx - s * Math.cos(a), my - s * Math.sin(a)])
      paths[1].push([mx + s * Math.cos(a), my + s * Math.sin(a)])
    }
    return paths
  }
  const midpoint = (paths, i) => [(paths[0][i][0] + paths[1][i][0]) / 2, (paths[0][i][1] + paths[1][i][1]) / 2]

  // Orbit: left-drag or one finger. Pan: right-drag or two fingers moving together.
  const orbit = (from, [dx, dy], spec, steps = 12, opts = {}) => (phone ? touch([line(from, [from[0] + dx, from[1] + dy], steps)], spec, opts) : mouseDrag(from, [from[0] + dx, from[1] + dy], {steps, spec}))
  const pan = (from, [dx, dy], spec, steps = 12, opts = {}) => (phone ? touch(pair(from, 60, [dx, dy], steps), spec, opts) : mouseDrag(from, [from[0] + dx, from[1] + dy], {button: "right", steps, spec}))
  // Zoom in about `k` times at the view's centre: wheel notches until the effective distance
  // has shrunk k times, or one pinch.
  const zoomIn = async k => {
    if (phone) return touch(pinchPaths([env.cx, env.cy], 50, 50 * k))
    await page.mouse.move(env.cx, env.cy)
    const e0 = (await cam()).eff
    for (let i = 0; i < 40 && (await cam()).eff > e0 / k; i++) {
      await page.mouse.wheel(0, -100)
      await frame()
    }
  }
  // The usual way to look at a part up close today: pan it to the middle, zoom, repeat
  // until it fills `frac` of the short side, centred.
  const zoomToPart = async (id, frac = 0.6) => {
    for (let i = 0; i < 8; i++) {
      const h = await page.evaluate(id => nav.part(id), id)
      const off = [env.cx - h.centre[0], env.cy - h.centre[1]]
      if (h.sizeFrac === null || (h.sizeFrac >= frac && Math.hypot(...off) < 0.03 * env.short)) return i
      if (Math.hypot(...off) >= 0.03 * env.short) await pan(clampAim([h.centre[0] - env.left, h.centre[1] - env.top]), off)
      else await zoomIn(Math.min(2, (frac + 0.05) / h.sizeFrac))
      await settle()
    }
    return 8
  }
  const tap = async ([x, y]) => {
    await page.touchscreen.tap(x, y)
    await page.waitForTimeout(350)
  }
  const press = async selector => {
    const b = await page.locator(selector).first().boundingBox({timeout: 2000}).catch(() => null)
    if (!b) return false
    if (phone) await tap([b.x + b.width / 2, b.y + b.height / 2])
    else await page.mouse.click(b.x + b.width / 2, b.y + b.height / 2)
    return true
  }
  // A trackpad two-finger scroll: a ramp, a steady stretch and a momentum tail, in
  // fractional pixel deltas that add up to `total`. Playwright's WebKit drops a wheel
  // delta's fraction (13.75 arrives as 13), as Safari's own trackpad deltas are whole
  // pixels, so there the deltas are whole pixels that still add up to `total`.
  const scrollProfile = total => {
    const shape = [0.4, 1.1, 2.3, 4.6, 7.4, 10.2, 12.5, ...Array(8).fill(13.75)]
    for (let d = 12.1; d > 0.2; d *= 0.88) shape.push(d)
    const sum = shape.reduce((a, b) => a + b, 0)
    if (engine !== "webkit") return shape.map(d => Math.round(((d * total) / sum) * 100) / 100)
    let [done, sent] = [0, 0]
    return shape
      .map(d => {
        done += (d * total) / sum
        const step = Math.round(done) - sent
        sent += step
        return step
      })
      .filter(Boolean)
  }
  const MOMENTUM = `Playwright mouse.wheel (trusted wheel events, deltaMode 0) with a trackpad-shaped profile: ramp, steady, momentum tail, ${engine === "webkit" ? "whole-pixel" : "fractional"} deltas`
  const TOUCH = "touch drags are synthetic pointers"
  // Recorded traces, listed from the static server's directory page.
  const traces = dir =>
    page.evaluate(async dir => {
      const res = await fetch(`${dir}/`, {cache: "no-store"}).catch(() => null)
      if (!res?.ok) return []
      const names = [...(await res.text()).matchAll(/href="([^"?#]+\.json)"/g)].map(m => decodeURIComponent(m[1]))
      const out = []
      for (const n of [...new Set(names)]) out.push({name: n, trace: await (await fetch(`${dir}/${n}`, {cache: "no-store"})).json()})
      return out
    }, dir)

  // ---- Measure the orbit rate once: a 100 px drag from the view's centre.
  if (!only.length || only.some(p => !p.startsWith("trace-replay"))) {
    if (shell) sheet = "half"
    await open()
    const c0 = await cam()
    await orbit([env.cx - 50, env.cy], [100, 0], null, 10)
    await settle()
    rate = Math.abs(wrap((await cam()).az - c0.az)) / 100 || null
    sheet = null
  }

  // ================= pivot: does an orbit keep the scene, the selection or the part still?
  const pivotOrbit = async (prePan, label, {from = null} = {}) => {
    const m0 = await model()
    const c0 = await cam()
    const out = {}
    if (prePan) {
      await prePan(out)
      await settle()
    }
    const m1 = await model()
    const c1 = await cam()
    const spec = out.part ? {part: out.part} : {}
    const before = out.part ? await page.evaluate(id => nav.part(id), out.part) : m1
    const start = from ? await from() : [env.cx - env.px90 / 2, env.cy]
    const samples = await orbit(start, [across(start, env.px90), 0], spec)
    await settle()
    const after = out.part ? await page.evaluate(id => nav.part(id), out.part) : await model()
    const c2 = await cam()
    const worst = samples.reduce((w, s) => Math.max(w, dist2(s.centre, before.centre)), 0)
    return {
      synthetic: phone ? TOUCH : false,
      params: {pan: out.pan || null, orbitPx: env.px90, of: label, start: start.map(n => r(n, 1)), selected: out.selected || undefined},
      setup: prePan ? camera(c0, c1) : null,
      camera: camera(c1, c2),
      metrics: {
        orbitDeg: r(wrap(c2.az - c1.az), 1),
        centreBefore: before.centre,
        centreAfter: after.centre,
        drift: drift(before.centre, after.centre),
        maxDriftDuring: drift([0, 0], [worst, 0]),
        inViewAfter: after.centreInView,
        visibleFracAfter: after.visibleFrac,
        minVisibleFracDuring: samples.reduce((m, s) => Math.min(m, s.visibleFrac ?? 0), 1),
        pivotToModelCentreMm: m1.pivotToCentreMm,
        pivotToModelBoxMm: m1.pivotToBoxMm,
        pivotToPartCentreMm: out.part ? before.pivotToCentreMm : undefined,
        pivotSource: samples[Math.floor(samples.length / 2)]?.pivotSource ?? null,
        modelBefore: m0,
      },
    }
  }
  const stays = (criteria, what, extra = null) => ({
    criteria,
    threshold: `${what} drift ≤ 1% of the free view's short side${extra ? `; pivotSource ${extra}` : ""}`,
    // A drag that never turned would leave no drift to see: it must have turned its 90°.
    check: b => ({pass: b.metrics.drift.pctFree <= 1 && Math.abs(Math.abs(b.metrics.orbitDeg) - 90) <= 2 && (!extra || b.metrics.pivotSource === extra), value: `${b.metrics.drift.pctFree}% over ${b.metrics.orbitDeg}°${extra ? `, ${b.metrics.pivotSource}` : ""}`}),
  })
  await scenario("pivot/orbit-90-no-pan", ["desktop", "phone", "shell"], "", () => pivotOrbit(null, "content box"), stays(["P1-01"], "content-centre"))
  await scenario(
    "pivot/orbit-90-after-pan",
    ["desktop", "phone", "shell"],
    "",
    () =>
      pivotOrbit(async out => {
        out.pan = [r(0.3 * env.short), r(0.15 * env.short)]
        await pan([env.cx - out.pan[0] / 2, env.cy - out.pan[1] / 2], out.pan)
      }, "content box"),
    stays(["P1-02"], "content-centre"),
  )
  // The owner's case: pan a part to the middle to look around it, then orbit. Measured, not
  // judged: the whole scene still fits after the pan, so the spec's pivot rule (§3.1) turns
  // about the content's centre, not the part, and the part swings across the view (the
  // phone's round 3: 16.6% of the free view). Whether that needs a criterion is the
  // owner's call.
  await scenario("pivot/orbit-90-after-pan-to-part", BOTH, "", () =>
    pivotOrbit(async out => {
      out.part = "holder"
      const c = await page.evaluate(() => nav.part("holder").centre)
      out.pan = [r(env.cx - c[0]), r(env.cy - c[1])]
      await pan(c, out.pan)
    }, "holder"),
  )
  // The selection is the pivot while its box is in view: pan it to the middle, turn from empty space.
  await scenario(
    "pivot/orbit-90-selected-part",
    BOTH,
    "",
    () =>
      pivotOrbit(
        async out => {
          out.part = "holder"
          await page.evaluate(() => viewerTest.viewer().select("holder"))
          out.selected = await selected()
          const c = await page.evaluate(() => nav.part("holder").centre)
          out.pan = [r(env.cx - c[0]), r(env.cy - c[1])]
          await pan(clampAim([c[0] - env.left, c[1] - env.top]), out.pan)
        },
        "holder",
        {from: () => page.evaluate(() => nav.emptyAt())},
      ),
    stays(["P1-03"], "holder-centre"),
  )
  // Zoomed to the holder, nothing selected, the drag starting on the holder itself.
  await scenario(
    "pivot/orbit-90-zoomed-to-part",
    BOTH,
    "",
    () =>
      pivotOrbit(
        async out => {
          out.part = "holder"
          out.pan = `pan and zoom the holder to the middle at 60% of the short side (${await zoomToPart("holder")} moves)`
        },
        "holder",
        {from: async () => (await page.evaluate(at => nav.partPoint("holder", at), [env.cx - env.px90 / 2, env.cy]))?.at || [env.cx - env.px90 / 2, env.cy]},
      ),
    stays(["P1-04"], "holder-centre", "part"),
  )
  // Five starts 10 px apart over and around the cleat (context): one pivot for all of them.
  await scenario(
    "pivot/start-spread",
    BOTH,
    "",
    async () => {
      const cleat = await page.evaluate(() => nav.part("cleat").centre)
      const runs = []
      for (const k of [-2, -1, 0, 1, 2]) {
        await open()
        const start = [cleat[0] + 10 * k, cleat[1]]
        const m0 = await model()
        const mid = 6
        const samples = await orbit(start, [across(start, env.px90), 0], {cam: true})
        const during = await page.evaluate(() => nav.pivot())
        await settle()
        const m1 = await model()
        runs.push({start: start.map(n => r(n, 1)), pivot: during.point, source: samples[mid]?.pivotSource ?? during.source, drift: drift(m0.centre, m1.centre)})
      }
      let spread = 0
      for (const a of runs) for (const b of runs) spread = Math.max(spread, Math.hypot(...a.pivot.map((x, i) => x - b.pivot[i])))
      return {synthetic: phone ? TOUCH : false, params: {cleatCentre: cleat, orbitPx: env.px90}, metrics: {spreadMm: r(spread, 3), sources: runs.map(x => x.source), maxDriftPctFree: Math.max(...runs.map(x => x.drift.pctFree)), runs}}
    },
    {
      criteria: ["P1-07"],
      threshold: "pivot spread ≤ 0.5 mm over the 5 starts, every pivotSource content; content drift ≤ 1%",
      check: b => ({pass: b.metrics.spreadMm <= 0.5 && b.metrics.sources.every(s => s === "content") && b.metrics.maxDriftPctFree <= 1, value: `spread ${b.metrics.spreadMm} mm, drift ${b.metrics.maxDriftPctFree}%, sources ${[...new Set(b.metrics.sources)].join("/")}`}),
    },
  )
  // The pivot marker follows the pivot while turning and goes after release.
  await scenario(
    "pivot/marker",
    BOTH,
    "",
    async () => {
      const from = [env.cx - env.px90 / 2, env.cy]
      const path = line(from, [from[0] + env.px90, from[1]], 12)
      let mid, late, hiddenMs
      if (phone) {
        ;({mid, late, hiddenMs} = await page.evaluate(async path => {
          const p = nav.pointer(...path[0])
          await viewerTest.frame()
          let mid
          for (let i = 1; i < path.length; i++) {
            p.move(...path[i])
            await viewerTest.frame()
            if (i === 6) mid = {marker: nav.marker(), pivot: nav.pivot()}
          }
          const late = {marker: nav.marker(), pivot: nav.pivot()}
          nav.armHide()
          p.up(...path[path.length - 1])
          return {mid, late, hiddenMs: await nav.hidden}
        }, path))
      } else {
        await page.mouse.move(...from)
        await page.mouse.down()
        for (const p of path.slice(1, 7)) await page.mouse.move(...p)
        await frame()
        mid = await page.evaluate(() => ({marker: nav.marker(), pivot: nav.pivot()}))
        for (const p of path.slice(7)) await page.mouse.move(...p)
        await frame()
        late = await page.evaluate(() => ({marker: nav.marker(), pivot: nav.pivot()}))
        await page.evaluate(() => nav.armHide())
        await page.mouse.up()
        hiddenMs = await page.evaluate(() => nav.hidden)
      }
      const off = s => (s.marker.exists ? r(dist2(s.marker.at, s.pivot.at), 1) : null)
      return {synthetic: phone ? TOUCH : false, params: {orbitPx: env.px90, ring: phone ? 28 : 14}, metrics: {mid, late, offMidPx: off(mid), offLatePx: off(late), ringPx: mid.marker.size?.[0] ?? null, hiddenMs}}
    },
    {
      criteria: ["P1-08"],
      threshold: "marker within 2 px of the pivot while turning; ring 14 px fine, 28 px coarse; hidden ≤ 200 ms (fine), ≤ 800 ms (coarse) after release",
      check: b => {
        const m = b.metrics
        if (!m.mid.marker.exists) return {pass: false, value: "no .cv-pivot"}
        const [ring, limit] = phone ? [28, 800] : [14, 200]
        const pass = m.mid.marker.visible && m.late.marker.visible && Math.max(m.offMidPx, m.offLatePx) <= 2 && approx(m.ringPx, ring, 1) && m.hiddenMs !== null && m.hiddenMs <= limit
        return {pass, value: `off ${Math.max(m.offMidPx, m.offLatePx)} px, ring ${m.ringPx} px, hidden after ${m.hiddenMs} ms`}
      },
    },
  )

  // ================= orbit-about-point: start an orbit over an off-centre surface point.
  const aboutPoint = async ({hold = [], id = null} = {}) => {
    const sp = await findSurface({id})
    if (!sp) throw new Error(`no surface point${id ? ` on ${id}` : ""}`)
    const c0 = await cam()
    const m0 = await model()
    const dx = across(sp.at, env.px90)
    const samples = phone ? await orbit(sp.at, [dx, 0], {cam: true}) : await mouseDrag(sp.at, [sp.at[0] + dx, sp.at[1]], {hold, spec: {cam: true}})
    await settle()
    const p = await point(sp.point)
    const m1 = await model()
    return {
      synthetic: phone ? TOUCH : false,
      params: {grab: sp, orbitPx: dx, hold},
      camera: camera(c0, await cam()),
      metrics: {pointDrift: drift(sp.at, p.at), pointAfter: p, centreDrift: drift(m0.centre, m1.centre), pivotSource: samples[Math.floor(samples.length / 2)]?.pivotSource ?? null, modelAfter: m1},
    }
  }
  const spotStays = criteria => ({criteria, threshold: "the grabbed point drifts ≤ 3 px", check: b => ({pass: b.metrics.pointDrift.px <= 3 && b.camera.action.includes("orbit"), value: `${b.metrics.pointDrift.px} px`})})
  await scenario("orbit-about-point/offcentre-surface", BOTH, "", () => aboutPoint())
  // Close up: the holder at 150% of the short side, so neither it nor the scene fits.
  await scenario(
    "orbit-about-point/close-up-surface",
    BOTH,
    "",
    async () => {
      const moves = await zoomToPart("holder", 1.5)
      return {setup: `holder panned and zoomed to 150% of the short side (${moves} moves)`, ...(await aboutPoint({id: "holder"}))}
    },
    spotStays(["P1-05"]),
  )
  await scenario("orbit-about-point/offcentre-surface-mod", ["desktop"], NO_TRACKPAD, () => aboutPoint({hold: [mod]}), spotStays(["P1-06"]))
  // Magnified as far as it goes at a surface point, then a full turn and ±80° of elevation.
  await scenario(
    "orbit-about-point/close-up-360",
    BOTH,
    "",
    async () => {
      const sp = await findSurface()
      let aim = sp.at
      let steps = 0
      for (; steps < (phone ? 8 : 90); steps++) {
        const c = await cam()
        if (c.zoom >= 250) break
        if (phone) await touch(pinchPaths(aim, 30, 90))
        else {
          await page.mouse.move(...aim)
          await page.mouse.wheel(0, -100)
        }
        await settle()
        const p = await point(sp.point)
        if (p.inView) aim = clampAim([p.at[0] - env.left, p.at[1] - env.top])
      }
      const zoomed = await cam()
      const samples = []
      const turn = async ([dx, dy]) => {
        const p = await point(sp.point)
        const from = p.inView ? clampAim([p.at[0] - env.left, p.at[1] - env.top]) : [env.cx, env.cy]
        samples.push(...(await orbit(from, [across(from, dx), dy], {close: true}, 12)))
        await settle()
      }
      for (let i = 0; i < 4; i++) await turn([env.px90, 0])
      await turn([0, (80 / 90) * env.px90])
      await turn([0, (-160 / 90) * env.px90])
      const inside = samples.filter(s => s.inside)
      const minDepthRatio = Math.min(...samples.map(s => s.pivotDepth / s.near))
      return {synthetic: phone ? TOUCH : false, params: {point: sp, zoomSteps: steps}, zoomed, camera: camera(zoomed, await cam()), metrics: {samples: samples.length, insideSamples: inside.length, insideParts: [...new Set(inside.map(s => s.inside))], minPivotDepthOverNear: r(minDepthRatio, 1)}}
    },
    {
      criteria: ["P1-13"],
      threshold: "camera never inside a part; pivot depth ≥ 100 × camera.near throughout",
      check: b => ({pass: b.metrics.insideSamples === 0 && b.metrics.minPivotDepthOverNear >= 100, value: `${b.metrics.insideSamples} samples inside, pivot depth ${b.metrics.minPivotDepthOverNear} × near`}),
    },
  )

  // ================= zoom-anchor: zoom 2x with the cursor or fingers over an off-centre point.
  const zoomAnchor = async (how, run) => {
    const sp = await findSurface()
    const c0 = await cam()
    const steps = await run(sp, c0)
    await settle()
    const c1 = await cam()
    const p = await point(sp.point)
    const factor = c0.eff / c1.eff
    const d = drift(sp.at, p.at)
    return {
      params: {anchor: sp, how, steps},
      camera: camera(c0, c1),
      metrics: {zoom: r(factor, 3), pointDrift: d, driftPer2xPx: r(d.px / Math.log2(factor), 1), driftPer2xPct: r(d.pct / Math.log2(factor), 2), driftPer2xPctFree: r(d.pctFree / Math.log2(factor), 3), pointAfter: p},
      events: await events(),
    }
  }
  const anchored = limit => ({criteria: ["P1-09"], threshold: `point drift per 2x ≤ ${limit}% of the free view's short side`, check: b => ({pass: b.metrics.driftPer2xPctFree <= limit, value: `${b.metrics.driftPer2xPctFree}% per 2x`})})
  await scenario(
    "zoom-anchor/wheel",
    ["desktop"],
    NO_TRACKPAD,
    async () => ({
      synthetic: false,
      ...(await zoomAnchor("wheel notches of deltaY -100 until the effective distance halves", async (sp, c0) => {
        await page.mouse.move(...sp.at)
        let n = 0
        while (n < 60 && (await cam()).eff > c0.eff / 2) {
          await page.mouse.wheel(0, -100)
          n++
        }
        return n
      })),
    }),
    anchored(0.3),
  )
  await scenario(
    "zoom-anchor/trackpad-pinch",
    ["desktop"],
    NO_TRACKPAD,
    async () => ({
      synthetic: "ctrl+wheel events dispatched on the canvas (a Mac pinch; Playwright can't send ctrlKey without the Control key)",
      ...(await zoomAnchor("ctrl+wheel deltaY -2.5 per frame until the effective distance halves", async (sp, c0) => {
        let n = 0
        while (n < 400 && (await cam()).eff > c0.eff / 2) {
          await page.evaluate(at => nav.wheel(Array(5).fill({dy: -2.5, ctrl: true}), at), sp.at)
          n += 5
        }
        return n
      })),
    }),
    anchored(0.3),
  )
  await scenario(
    "zoom-anchor/touch-pinch",
    ["phone", "shell"],
    NO_TOUCH,
    async () => ({
      synthetic: "pinch is two synthetic touch pointers",
      ...(await zoomAnchor("one pinch, fingers 40 -> 80 px apart, midpoint on the point", async sp => {
        await touch(pinchPaths(sp.at, 40, 80))
        return 1
      })),
    }),
    anchored(0.5),
  )
  // Bambu's steering: notches at one point, the cursor moves 200 px, notches at another.
  await scenario(
    "zoom-anchor/wheel-steer",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      const sp = await findSurface()
      await page.mouse.move(...sp.at)
      for (let i = 0; i < 3; i++) await page.mouse.wheel(0, -100)
      await page.waitForTimeout(100)
      // A surface point about 200 px from the first, as near the centre as possible.
      const second = await page.evaluate(([at, cx, cy]) => {
        let best = null
        for (let i = 0; i < 72; i++) {
          const a = (i / 72) * 2 * Math.PI
          const p = [at[0] + 200 * Math.cos(a), at[1] + 200 * Math.sin(a)]
          const h = viewerTest.viewer().pickAt(...p, {ghosts: false})[0]
          const d = Math.hypot(p[0] - cx, p[1] - cy)
          if (h && document.elementFromPoint(...p) === viewerTest.viewer().renderer.domElement && (!best || d < best.d)) best = {at: p, d}
        }
        return best?.at || [cx, cy]
      }, [sp.at, env.cx, env.cy])
      await page.mouse.move(...second, {steps: 5})
      const a = await anchorAt(second)
      const c0 = await cam()
      for (let i = 0; i < 3; i++) await page.mouse.wheel(0, -100)
      await settle()
      const c1 = await cam()
      const p = await point(a.point)
      const factor = c0.eff / c1.eff
      const d = drift(second, p.at)
      return {synthetic: false, params: {first: sp.at, second: second.map(n => r(n, 1)), anchor: a, notches: [3, 3]}, camera: camera(c0, c1), metrics: {zoom: r(factor, 3), pointDrift: d, driftPer2xPctFree: r(d.pctFree / Math.log2(factor), 3)}, events: await events()}
    },
    {criteria: ["P1-10"], threshold: "the second anchor drifts ≤ 0.3% per 2x", check: b => ({pass: b.metrics.driftPer2xPctFree <= 0.3, value: `${b.metrics.driftPer2xPctFree}% per 2x`})},
  )

  // ================= zoom-reach: zoom at a surface detail as far as it goes.
  const zoomReach = async (step, maxSteps) => {
    const sp = await findSurface()
    const c0 = await cam()
    const p0 = await point(sp.point)
    const trace = [[0, p0.camToTargetMm, p0.camToPointMm, p0.pxPerMm, p0.inView]]
    let aim = clampAim([sp.at[0] - env.left, sp.at[1] - env.top])
    let left = null
    let maxPx = p0.pxPerMm
    let inside = 0
    for (let i = 1; i <= maxSteps; i++) {
      await step(aim)
      await settle()
      const p = await point(sp.point)
      if (await page.evaluate(() => nav.insidePart())) inside++
      trace.push([i, p.camToTargetMm, p.camToPointMm, p.pxPerMm, p.inView])
      if (p.inView && !p.occluded) {
        maxPx = Math.max(maxPx, p.pxPerMm)
        aim = clampAim([p.at[0] - env.left, p.at[1] - env.top])
      } else if (left === null) left = {step: i, zoom: r(c0.dist / p.camToTargetMm, 1), pxPerMm: p.pxPerMm, occluded: p.occluded}
      if (p.camToTargetMm < 0.05) break
      if ((await cam()).zoom >= 250 && i > 3 && trace[i][3] <= trace[i - 1][3] * 1.0001) break
    }
    // Where moving in stops getting closer to the detail: three steps in a row under 0.5%.
    let stall = null
    for (let i = 1; i + 3 < trace.length && stall === null; i++) {
      if ([0, 1, 2].every(k => trace[i + k + 1][2] > trace[i + k][2] * 0.995)) stall = {step: i, camToPointMm: r(trace[i][2], 1)}
    }
    const last = trace[trace.length - 1]
    const m = await model()
    return {
      params: {detail: sp, steps: trace.length - 1},
      camera: camera(c0, await cam()),
      metrics: {
        start: {camToPointMm: p0.camToPointMm, pxPerMm: p0.pxPerMm},
        detailLeftView: left,
        maxPxPerMmInView: r(maxPx),
        minCamToPointMm: r(Math.min(...trace.map(t => t[2])), 1),
        stall,
        stepsWithCameraInsidePart: inside,
        final: {camToTargetMm: last[1], camToPointMm: last[2], pxPerMm: last[3], detailInView: last[4], cameraInsideModel: m.cameraInside},
        // [step, camera-to-pivot mm, camera-to-detail mm, px per mm at the detail, detail in view]
        trace: trace.filter((t, i) => i % 5 === 0 || i === trace.length - 1),
      },
    }
  }
  const reach = (id, px) => ({
    criteria: [id],
    threshold: `the detail stays in view at every step; max ≥ ${px} px/mm; the camera never inside a part`,
    check: b => ({pass: b.metrics.detailLeftView === null && b.metrics.maxPxPerMmInView >= px && b.metrics.stepsWithCameraInsidePart === 0, value: `${b.metrics.maxPxPerMmInView} px/mm, ${b.metrics.detailLeftView ? `left at step ${b.metrics.detailLeftView.step}` : "stayed"}, ${b.metrics.stepsWithCameraInsidePart} steps inside`}),
  })
  await scenario(
    "zoom-reach/wheel",
    ["desktop"],
    NO_TRACKPAD,
    async () => ({
      synthetic: false,
      how: "one wheel notch (deltaY -100) per step, cursor kept on the detail while it's visible",
      ...(await zoomReach(async aim => {
        await page.mouse.move(...aim)
        await page.mouse.wheel(0, -100)
      }, 120)),
    }),
    reach("P1-11", 100),
  )
  await scenario(
    "zoom-reach/touch-pinch",
    ["phone"],
    NO_TOUCH,
    async () => ({
      synthetic: "pinches are synthetic touch pointers",
      how: "pinches of 3x (fingers 30 -> 90 px apart) centred on the detail while it's visible",
      ...(await zoomReach(aim => touch(pinchPaths(aim, 30, 90)), 10)),
    }),
    reach("P1-12", 40),
  )

  // ================= pan-tracking: does the grabbed point stay under the pointer?
  const panTracking = async setup => {
    const how = setup ? await setup() : null
    const sp = await findSurface()
    const near = await page.evaluate(() => nav.nearestSurface())
    const c0 = await cam()
    const p0 = await point(sp.point)
    const move = [r(0.2 * env.short) * (sp.at[0] > env.cx ? -1 : 1), r(0.12 * env.short) * (sp.at[1] > env.cy ? -1 : 1)]
    await pan(sp.at, move)
    await settle()
    const p = await point(sp.point)
    const n = await point(near.point)
    const end = [sp.at[0] + move[0], sp.at[1] + move[1]]
    const nearEnd = [near.at[0] + move[0], near.at[1] + move[1]]
    return {
      synthetic: phone ? "two synthetic touch pointers" : false,
      params: {setup: how, grab: sp, nearest: near, move, with: phone ? "two fingers" : "right-drag"},
      camera: camera(c0, await cam()),
      // followRatio: how far a point moved per pixel the pointer moved (1 = stuck to it).
      metrics: {
        camToPivotMm: c0.dist,
        grabbed: {camToPointMm: p0.camToPointMm, pointerEnd: end, pointAfter: p.at, offPointer: drift(end, p.at), followRatio: r(dist2(sp.at, p.at) / Math.hypot(...move), 3)},
        nearest: {camToPointMm: near.camToPointMm, expected: nearEnd, pointAfter: n.at, offExpected: drift(nearEnd, n.at), followRatio: r(dist2(near.at, n.at) / Math.hypot(...move), 3)},
      },
    }
  }
  // OrbitControls takes each finger's move on its own, so a two-finger pan briefly changes
  // the fingers' gap, dollies, and pans the other finger's half-step at that distance: how
  // far the same swipe pans depends on how many moves it arrives in. overPct is against a
  // pan at the target's depth; anchorOverPct follows the point under the starting midpoint.
  await scenario(
    "pan-tracking/two-finger-step-size",
    ["phone"],
    NO_TOUCH,
    async () => {
      const move = [r(0.3 * env.short), r(0.15 * env.short)]
      const c0 = await cam()
      const nominal = (2 * Math.hypot(...move) * c0.eff * Math.tan((env.fov * Math.PI) / 360)) / env.view[1]
      const out = {}
      for (const steps of [6, 12, 30, 60]) {
        await open()
        const a = await cam()
        const from = [env.cx - move[0] / 2, env.cy - move[1] / 2]
        const anchor = await anchorAt(from)
        await pan(from, move, null, steps)
        await settle()
        const d = delta(a, await cam())
        const p = await point(anchor.point)
        out[steps] = {targetMm: d.targetMm, overPct: r((d.targetMm / nominal - 1) * 100, 1), distRatio: d.distRatio, anchorSurface: anchor.surface, anchorOverPct: r((dist2(from, p.at) / Math.hypot(...move) - 1) * 100, 2), anchorOffPx: r(dist2([from[0] + move[0], from[1] + move[1]], p.at), 1)}
      }
      return {synthetic: "two synthetic touch pointers, each finger's move dispatched in turn as a browser does", params: {move, nominalMm: r(nominal)}, metrics: {bySteps: out}}
    },
    {
      criteria: ["P1-23"],
      threshold: "overshoot ≤ 1% at 6, 12, 30 and 60 steps (the point under the starting midpoint against the fingers' travel)",
      check: b => {
        const worst = Math.max(...Object.values(b.metrics.bySteps).map(x => Math.abs(x.anchorOverPct)))
        return {pass: worst <= 1, value: `worst ${r(worst, 2)}%`}
      },
    },
  )
  const grips = {
    criteria: ["P1-22"],
    threshold: "followRatio 1.00 ± 0.01; the grabbed point ≤ 2 px off the pointer",
    check: b => ({pass: approx(b.metrics.grabbed.followRatio, 1, 0.01) && b.metrics.grabbed.offPointer.px <= 2, value: `${b.metrics.grabbed.followRatio}, ${b.metrics.grabbed.offPointer.px} px off`}),
  }
  await scenario("pan-tracking/grabbed-point", BOTH, "", () => panTracking(null), grips)
  await scenario("pan-tracking/grabbed-point-zoomed-to-part", BOTH, "", () => panTracking(async () => `holder panned and zoomed to the middle (${await zoomToPart("holder")} moves)`), grips)

  // ================= mouse: each button and modifier.
  const mouseCase = (button, hold) => async () => {
    const c0 = await cam()
    const from = [env.cx - 75, env.cy - 50]
    const spot = await anchorAt(from)
    await mouseDrag(from, [from[0] + 150, from[1] + 100], {button, hold})
    await settle()
    const c1 = await cam()
    const cam1 = camera(c0, c1)
    const p = await point(spot.point)
    return {synthetic: false, params: {button, hold, dragPx: [150, 100]}, camera: cam1, metrics: {degPerPxX: r(Math.abs(cam1.delta.az) / 150, 3), degPerPxY: r(Math.abs(cam1.delta.el) / 100, 3), selected: await selected(), spot: {surface: spot.surface, drift: drift(from, p.at)}}, events: await events()}
  }
  const binding = (button, hold) => {
    const keys = hold.join("+")
    const want = button === "left" && (!keys || keys === "alt") ? "orbit" : button === "left" && (keys === "ctrl" || keys === "meta") ? "spot" : "pan"
    const text = {orbit: keys ? "orbits" : "orbits at 0.8°/px ± 2%", spot: "orbits about the spot (≤ 3 px when the press is on a surface)", pan: "pans"}[want]
    return {
      criteria: ["P1-24"],
      threshold: `${[button, ...hold].join("+")} ${text}`,
      check: b => {
        const a = b.camera.action
        if (want === "pan") return {pass: a === "pan", value: a}
        if (want === "orbit") return {pass: a.startsWith("orbit") && (!!keys || within(b.metrics.degPerPxX, 0.8, 2)), value: `${a}, ${b.metrics.degPerPxX}°/px`}
        return {pass: a.startsWith("orbit") && (!b.metrics.spot.surface || b.metrics.spot.drift.px <= 3), value: `${a}, spot ${b.metrics.spot.drift.px} px`, reason: b.metrics.spot.surface ? undefined : "the press missed the model, so the §3.1 rule applies"}
      },
    }
  }
  for (const [name, button, hold] of [
    ["mouse/left-drag", "left", []],
    ["mouse/left-drag-shift", "left", ["shift"]],
    ["mouse/left-drag-ctrl", "left", ["ctrl"]],
    ["mouse/left-drag-meta", "left", ["meta"]],
    ["mouse/left-drag-alt", "left", ["alt"]],
    ["mouse/right-drag", "right", []],
    ["mouse/right-drag-shift", "right", ["shift"]],
    ["mouse/middle-drag", "middle", []],
  ]) {
    await scenario(name, ["desktop"], NO_TRACKPAD, mouseCase(button, hold), binding(button, hold))
  }
  // macOS turns Ctrl+click into a secondary click: button 0 with ctrlKey, or button 2 with ctrlKey.
  await scenario(
    "mouse/mac-ctrl-click",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      const shapes = {}
      for (const [name, button] of [["button0", 0], ["button2", 2]]) {
        await open()
        const sp = await findSurface()
        const c0 = await cam()
        const to = [sp.at[0] + across(sp.at, env.px90), sp.at[1]]
        const {menu} = await page.evaluate(([from, to, button]) => nav.mouseDrag(from, to, {button, mods: {ctrl: true}, contextmenu: true}), [sp.at, to, button])
        await settle()
        const c1 = await cam()
        const p = await point(sp.point)
        shapes[name] = {action: action(c0, c1), delta: delta(c0, c1), spotDrift: drift(sp.at, p.at), contextmenuPrevented: menu.prevented}
      }
      return {synthetic: "pointer events with ctrlKey and the contextmenu a Mac sends, dispatched on the canvas", params: {mac, platform: ua.platform}, metrics: shapes}
    },
    {
      criteria: ["P1-25"],
      threshold: "both shapes orbit about the spot (≤ 3 px); contextmenu prevented",
      check: b => {
        if (!b.params.mac) return {pass: null, reason: "the Ctrl rule applies on a Mac; this browser isn't on one"}
        const ok = s => s.action.startsWith("orbit") && s.spotDrift.px <= 3 && s.contextmenuPrevented
        return {pass: ok(b.metrics.button0) && ok(b.metrics.button2), value: Object.entries(b.metrics).map(([k, s]) => `${k}: ${s.action} ${s.spotDrift.px} px, menu ${s.contextmenuPrevented ? "prevented" : "open"}`).join("; ")}
      },
    },
  )
  // Back and forward buttons over the canvas, and the right-click menu.
  await scenario(
    "mouse/aux-buttons",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      await page.evaluate(() => history.pushState({}, "", `${location.pathname}${location.search}#nav-aux`))
      const url = page.url()
      const at = [env.cx, env.cy]
      const synthetic = await page.evaluate(at => {
        const out = {}
        for (const button of [3, 4]) {
          const p = nav.pointer(...at, {type: "mouse", button})
          const up = p.up(...at)
          const aux = new MouseEvent("auxclick", {bubbles: true, cancelable: true, composed: true, clientX: at[0], clientY: at[1], button})
          p.target.dispatchEvent(aux)
          out[button] = {pointerupPrevented: up.defaultPrevented, auxclickPrevented: aux.defaultPrevented}
        }
        const menu = new MouseEvent("contextmenu", {bubbles: true, cancelable: true, composed: true, clientX: at[0], clientY: at[1], button: 2})
        document.elementFromPoint(...at).dispatchEvent(menu)
        out.contextmenuPrevented = menu.defaultPrevented
        return out
      }, at)
      // Chromium takes real back and forward presses through CDP. Each press is judged on its
      // own, since forward after back would land on the same URL again.
      let trusted = null
      if (engine === "chromium") {
        try {
          const cdp = await page.context().newCDPSession(page)
          const urls = {}
          for (const [button, buttons] of [["back", 8], ["forward", 16]]) {
            await cdp.send("Input.dispatchMouseEvent", {type: "mousePressed", x: at[0], y: at[1], button, buttons, clickCount: 1})
            await cdp.send("Input.dispatchMouseEvent", {type: "mouseReleased", x: at[0], y: at[1], button, buttons: 0, clickCount: 1})
            await page.waitForTimeout(300)
            urls[button] = page.url()
          }
          trusted = {urls, unchanged: Object.values(urls).every(u => u === url)}
          await cdp.detach()
        } catch (err) {
          trusted = {error: String(err.message || err).split("\n")[0]}
        }
      }
      await page.mouse.click(...at, {button: "right"})
      return {synthetic: "pointerup and auxclick with buttons 3 and 4 dispatched on the canvas; Chromium also real presses through CDP", params: {url}, metrics: {synthetic, trusted, urlAfter: page.url()}, events: await events()}
    },
    {
      criteria: ["P1-26"],
      threshold: "buttons 3 and 4 over the canvas leave the URL unchanged (pointerup and auxclick prevented); the right-click menu prevented",
      check: b => {
        const s = b.metrics.synthetic
        const prevented = [3, 4].every(k => s[k].pointerupPrevented && s[k].auxclickPrevented)
        const menu = s.contextmenuPrevented && (b.events.contextmenu ? b.events.contextmenu.prevented === b.events.contextmenu.count : true)
        const url = b.metrics.trusted?.unchanged ?? true
        return {pass: prevented && menu && url, value: `aux ${prevented ? "prevented" : "not prevented"}, menu ${menu ? "prevented" : "open"}, URL ${url ? "kept" : "changed"}`}
      },
    },
  )
  // Wheel steps: a 100 px notch in and back out (real wheel), then a Mac notch, a Firefox
  // line notch and one event carrying 40 Mac notches (dispatched).
  await scenario(
    "mouse/wheel-notch",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      const c0 = await cam()
      await page.mouse.move(env.cx, env.cy)
      await page.mouse.wheel(0, -100)
      await settle()
      const c1 = await cam()
      await page.mouse.wheel(0, 100)
      await settle()
      const c2 = await cam()
      const k = c0.dist / c1.dist
      const ev = await events()
      const step = async (name, e) => {
        const a = await cam()
        await page.evaluate(([e, at]) => nav.wheel([e], at), [e, [env.cx, env.cy]])
        await settle()
        const b = await cam()
        await page.evaluate(([e, at]) => nav.wheel([{...e, dy: -e.dy}], at), [e, [env.cx, env.cy]])
        await settle()
        return [name, r(a.eff / b.eff, 4)]
      }
      const steps = Object.fromEntries([await step("macNotch", {dy: -4.000244140625}), await step("line3", {dy: -3, mode: 1}), await step("macNotchX40", {dy: -40 * 4.000244140625})])
      return {synthetic: "100 px notch through Playwright's wheel; the Mac, line and 40-notch events dispatched", params: {deltaY: [-100, 100]}, camera: camera(c0, c1), metrics: {zoomPerNotch: r(k, 4), effZoomPerNotch: r(c0.eff / c1.eff, 4), notchesPer2x: r(Math.log(2) / Math.log(k), 1), backOutRatio: r(c2.dist / c0.dist, 4), effBackOutRatio: r(c2.eff / c0.eff, 4), ...steps}, events: ev}
    },
    {
      criteria: ["P1-14"],
      threshold: "1.12 ± 0.01 per notch for a 100 px notch, a Mac notch (4.000244140625) and LINE 3; one 40-notch event 1.12^4 ± 1%; back out 1.000 ± 0.002",
      check: b => {
        const m = b.metrics
        return {pass: [m.effZoomPerNotch, m.macNotch, m.line3].every(x => approx(x, 1.12, 0.01)) && within(m.macNotchX40, 1.12 ** 4, 1) && approx(m.effBackOutRatio, 1, 0.002), value: `100 px ${m.effZoomPerNotch}, Mac ${m.macNotch}, line ${m.line3}, 40 notches ${m.macNotchX40}, back ${m.effBackOutRatio}`}
      },
    },
  )
  // A real Mac mouse's slow notches, from recorded traces at each browser zoom.
  await scenario(
    "trace-replay/wheel-notch",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      const list = await traces("wheel-traces")
      const out = []
      for (const {name, trace} of list) {
        await open()
        await page.mouse.move(env.cx, env.cy)
        const events = await page.evaluate(t => nav.replay(t), trace)
        // A slow notch is a wheel event on its own: 150 ms or more from its neighbours.
        const wheels = events.filter(e => e.type === "wheel")
        const slow = wheels.filter((e, i) => !e.ctrl && !e.shift && e.deltaY && (i === 0 || e.t - wheels[i - 1].t >= 150) && (i === wheels.length - 1 || wheels[i + 1].t - e.t >= 150))
        const factors = slow.map(e => r(Math.max(e.effBefore / e.effAfter, e.effAfter / e.effBefore), 4))
        out.push({name, label: trace.label ?? null, browserZoom: trace.browserZoom ?? null, wheelEvents: wheels.length, slowNotches: factors.length, factors})
      }
      return {synthetic: "recorded wheel events dispatched on the canvas with their gaps", params: {traces: list.length}, metrics: {traces: out}}
    },
    {
      criteria: ["P1-15"],
      threshold: "every slow notch zooms 1.12 ± 0.01 on every trace",
      check: b => {
        const t = b.metrics.traces
        const factors = t.flatMap(x => x.factors)
        if (!t.length) return {pass: null, value: "0 traces", reason: "no traces in wheel-traces/ yet (record them with nav-trace.html)"}
        if (!factors.length) return {pass: null, value: `${t.length} traces, 0 slow notches`, reason: "no isolated notches in the traces"}
        return {pass: factors.every(f => approx(f, 1.12, 0.01)), value: `${factors.length} slow notches over ${t.length} traces, ${r(Math.min(...factors), 3)} to ${r(Math.max(...factors), 3)}`}
      },
    },
  )
  const zoomedAndKept = b => `${b.metrics.zoom}x, ${b.metrics.pointDrift.px} px, ${b.metrics.pushes} pushes`
  await scenario(
    "mouse/double-click-surface",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      const sp = await findSurface()
      const c0 = await cam()
      const sel0 = await selected()
      const n = await pushMark()
      await page.mouse.dblclick(...sp.at)
      await page.waitForTimeout(400)
      await settle()
      const c1 = await cam()
      const p = await point(sp.point)
      return {synthetic: false, params: {at: sp}, camera: camera(c0, c1), metrics: {selected: await selected(), selectedBefore: sel0, pushes: await pushed(n, "viewer:selected"), zoom: r(c0.eff / c1.eff, 3), pointDrift: drift(sp.at, p.at)}, events: await events()}
    },
    {
      criteria: ["P1-27"],
      threshold: "2.0 ± 0.05x toward the point, drift ≤ 3 px, selection unchanged, 0 viewer:selected pushes",
      check: b => ({pass: approx(b.metrics.zoom, 2, 0.05) && b.metrics.pointDrift.px <= 3 && b.metrics.selected === b.metrics.selectedBefore && b.metrics.pushes === 0, value: zoomedAndKept(b)}),
    },
  )
  // Matches the fitted iso pose after load, or a fit along the current direction.
  const isFit = (c, ref) => approx(wrap(c.az - ref.az), 0, 0.1) && approx(c.el - ref.el, 0, 0.1) && within(c.eff, ref.eff, 0.5) && Math.hypot(...c.target.map((x, i) => x - ref.target[i])) <= 1
  await scenario(
    "mouse/double-click-empty",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      const h = home
      await pan([env.cx, env.cy], [r(0.25 * env.short), r(0.1 * env.short)])
      await settle()
      const c0 = await cam()
      const at = await page.evaluate(() => nav.emptyAt())
      await page.mouse.dblclick(...at)
      await page.waitForTimeout(400)
      await settle()
      const c1 = await cam()
      return {synthetic: false, params: {at}, camera: camera(c0, c1), metrics: {fitted: await page.evaluate(() => nav.fitted()), matchesHome: isFit(c1, h)}}
    },
    {criteria: ["P1-27"], threshold: "a double-click on empty space fits", check: b => ({pass: b.metrics.fitted && b.metrics.matchesHome, value: b.metrics.matchesHome ? "fitted" : b.camera.action})},
  )
  // A click with 2 or 5 px of jitter, and a tap with 6: turn or select, never both.
  const jitter = async (px, how) => {
    const sp = await findSurface({id: "holder"})
    const c0 = await cam()
    const n = await pushMark()
    if (how === "mouse") {
      await page.mouse.move(...sp.at)
      await page.mouse.down()
      await page.mouse.move(sp.at[0] + px, sp.at[1])
      await page.mouse.up()
    } else {
      await page.evaluate(
        async ([at, px]) => {
          const p = nav.pointer(...at)
          await viewerTest.frame()
          p.move(at[0] + px / 2, at[1])
          await viewerTest.frame()
          p.move(at[0] + px, at[1])
          p.up(at[0] + px, at[1])
        },
        [sp.at, px],
      )
    }
    await page.waitForTimeout(400)
    await settle()
    const c1 = await cam()
    // A click selects at once and tells the server once the double-click window has passed.
    const pushedIds = await page.evaluate(n => viewerTest.pushes.slice(n).filter(p => p.event === "viewer:selected").map(p => p.payload.id), n)
    return {px, at: sp.at, moved: !still(c0, c1), action: action(c0, c1), selected: await selected(), pushedIds}
  }
  const pushedOnce = (x, id) => x.pushedIds.length === 1 && x.pushedIds[0] === id
  await scenario(
    "mouse/click-jitter",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      const two = await jitter(2, "mouse")
      await open()
      const five = await jitter(5, "mouse")
      return {synthetic: false, metrics: {two, five}}
    },
    {
      criteria: ["P1-28"],
      threshold: "2 px: no camera change, selects, and 1 viewer:selected push with its id by 400 ms; 5 px: the camera moves, nothing is selected, 0 pushes",
      check: b => {
        const {two, five} = b.metrics
        return {pass: !two.moved && two.selected === "holder" && pushedOnce(two, "holder") && five.moved && five.selected === null && !five.pushedIds.length, value: `2 px: ${two.action}, selected ${two.selected}, pushed [${two.pushedIds}]; 5 px: ${five.action}, selected ${five.selected}, pushed [${five.pushedIds}]`}
      },
    },
  )
  await scenario(
    "touch/tap-jitter",
    ["phone"],
    NO_TOUCH,
    async () => ({synthetic: "a synthetic touch pointer", metrics: {six: await jitter(6, "touch")}}),
    {criteria: ["P1-28"], threshold: "6 px: no camera change, selects, and 1 viewer:selected push with its id by 400 ms", check: b => ({pass: !b.metrics.six.moved && b.metrics.six.selected === "holder" && pushedOnce(b.metrics.six, "holder"), value: `${b.metrics.six.action}, selected ${b.metrics.six.selected}, pushed [${b.metrics.six.pushedIds}]`})},
  )

  // ================= keyboard.
  await scenario(
    "keyboard/keys",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      const out = {}
      // Keys that return to a framing start from a view moved off it.
      const disturb = new Set(["Home", "0", "7"])
      for (const key of ["ArrowLeft", "ArrowUp", "Equal", "Minus", "Home", "0", "1", "f", "Shift+ArrowLeft", "3", "7", "z"]) {
        await open()
        const h = home
        // The camera keys need the view focused: a click on empty canvas gives it focus.
        await page.mouse.click(...(await page.evaluate(() => nav.emptyAt())))
        if (disturb.has(key)) {
          await pan([env.cx, env.cy], [120, 60])
          await orbit([env.cx - 60, env.cy], [120, 0])
          await settle()
        }
        if (key === "z") {
          // Selecting grows the bottom bars; z frames in the free area they leave.
          await page.evaluate(() => viewerTest.viewer().select("holder"))
          await page.waitForTimeout(400)
        }
        const c0 = await cam()
        await page.mouse.move(env.cx, env.cy)
        await page.evaluate(() => nav.frames.start())
        await page.keyboard.press(key)
        await page.evaluate(() => nav.frames.mark())
        await page.waitForTimeout(100)
        await settle()
        const fr = await page.evaluate(() => nav.frames.stop())
        const c1 = await cam()
        const cm = camera(c0, c1)
        out[key] = {action: cm.action, delta: cm.delta, el: c1.el, az: c1.az, movingFrames: fr.movingFramesAfter, framesAfter: fr.framesAfter, fitted: await page.evaluate(() => nav.fitted())}
        if (disturb.has(key)) out[key].matchesHome = isFit(c1, h)
        if (key === "z") {
          await page.evaluate(() => viewerTest.viewer().focusSelection())
          await settle()
          out[key].matchesFocus = isFit(c1, await cam())
        }
      }
      return {synthetic: false, metrics: {keys: out}}
    },
    {
      criteria: ["P1-29"],
      threshold: "ArrowLeft Δaz 15° ± 0.5°; Shift+ArrowLeft 90° in ≤ 1 frame; ArrowUp Δel 15° ± 0.5°; = and - 1.25x ± 1%; Home, 0, 7 iso fitted; 1 el ≥ 89°; 3 front; z fits the selection",
      check: b => {
        const k = b.metrics.keys
        const checks = {
          ArrowLeft: approx(Math.abs(k.ArrowLeft.delta.az), 15, 0.5),
          "Shift+ArrowLeft": approx(Math.abs(k["Shift+ArrowLeft"].delta.az), 90, 0.5) && k["Shift+ArrowLeft"].movingFrames <= 1,
          ArrowUp: approx(Math.abs(k.ArrowUp.delta.el), 15, 0.5),
          Equal: within(k.Equal.delta.effRatio, 1 / 1.25, 1),
          Minus: within(k.Minus.delta.effRatio, 1.25, 1),
          Home: !!k.Home.matchesHome && k.Home.fitted,
          0: !!k["0"].matchesHome && k["0"].fitted,
          7: !!k["7"].matchesHome && k["7"].fitted,
          1: k["1"].el >= 89,
          3: approx(wrap(k["3"].az + 90), 0, 0.5) && approx(k["3"].el, 0, 0.5),
          z: !!k.z.matchesFocus && k.z.action !== "none",
        }
        const failed = Object.keys(checks).filter(x => !checks[x])
        return {pass: !failed.length, value: failed.length ? `failed: ${failed.join(", ")}` : "all keys"}
      },
    },
  )
  // A focused slider keeps its keys, and so does the page once focus has left the view (a
  // click in the chat leaves it on the body, where arrows scroll the transcript). Each case
  // starts from the view focused by a click.
  await scenario(
    "keyboard/keys-slider-focus",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      const keys = ["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Equal", "Minus", "Home", "1", "7", "z"]
      const press = async focus => {
        await page.mouse.click(...(await page.evaluate(() => nav.emptyAt())))
        await page.waitForTimeout(350)
        await page.evaluate(focus)
        const c0 = await cam()
        for (const key of keys) await page.keyboard.press(key)
        await page.waitForTimeout(100)
        await settle()
        const c1 = await cam()
        return {focus: await page.evaluate(() => document.activeElement?.id || document.activeElement?.tagName), camera: camera(c0, c1), unchanged: still(c0, c1)}
      }
      const slider = await press(() => {
        const s = Object.assign(document.createElement("input"), {type: "range", id: "nav-slider", min: 0, max: 100, value: 50})
        Object.assign(s.style, {position: "fixed", left: "8px", bottom: "8px", zIndex: 99})
        document.body.append(s)
        s.focus()
      })
      await open()
      const body = await press(() => document.activeElement?.blur())
      return {synthetic: false, params: {keys}, camera: slider.camera, metrics: {unchanged: slider.unchanged, slider, body}}
    },
    {criteria: ["P1-29"], threshold: "with a slider focused, or nothing focused (the body), keys change nothing", check: b => ({pass: b.metrics.slider.unchanged && b.metrics.body.unchanged, value: `slider: ${b.metrics.slider.camera.action}; body: ${b.metrics.body.camera.action}`})},
  )

  // ================= orbit limits: how far up and down an orbit goes.
  await scenario(
    "orbit/elevation-range",
    BOTH,
    "",
    async () => {
      const c0 = await cam()
      const reach = phone ? 250 : 600
      const rightZ = () => page.evaluate(() => Math.abs(viewerTest.viewer().camera.matrixWorld.elements[2]))
      for (let i = 0; i < 3; i++) await orbit([env.cx, env.cy + reach / 2], [0, -reach], null, 10)
      await settle()
      const up = await cam()
      const rUp = await rightZ()
      for (let i = 0; i < 5; i++) await orbit([env.cx, env.cy - reach / 2], [0, reach], null, 10)
      await settle()
      const down = await cam()
      const rDown = await rightZ()
      // The bottom named view is an aim, not orbit input: it may reach -90°.
      await page.evaluate(() => viewerTest.viewer().aim({azimuth: -90, elevation: -90}))
      await settle()
      const bottom = await cam()
      await page.evaluate(() => nav.frames.start())
      await page.waitForTimeout(1000)
      const idle = await page.evaluate(() => nav.frames.stop())
      return {
        synthetic: phone ? TOUCH : false,
        params: {dragPx: reach, upDrags: 3, downDrags: 5},
        metrics: {startEl: c0.el, afterDragsUpEl: up.el, afterDragsDownEl: down.el, minEl: Math.min(up.el, down.el), maxEl: Math.max(up.el, down.el), belowBed: Math.min(up.el, down.el) < 0, rightAxisZ: Math.max(rUp, rDown), aimBottomEl: bottom.el, aimBottomIdleFrames: idle.framesDuring},
      }
    },
    {
      criteria: ["P1-30"],
      threshold: "orbit input keeps abs(el) ≤ 89.9°; the right axis ⟂ Z within 1e-6; aim bottom (-90°) reached and idle at 0 frames",
      check: b => {
        const m = b.metrics
        return {pass: m.maxEl <= 89.9 + 1e-3 && m.minEl >= -89.9 - 1e-3 && m.rightAxisZ <= 1e-6 && m.aimBottomEl <= -89.95 && m.aimBottomIdleFrames === 0, value: `el ${m.minEl} to ${m.maxEl}, right.z ${m.rightAxisZ.toExponential(1)}, bottom ${m.aimBottomEl}, ${m.aimBottomIdleFrames} idle frames`}
      },
    },
  )

  // ================= trackpad (desktop): scrolls, pinches and Safari's gesture events.
  const trackpad = (synthetic, params, run, after = null) => async () => {
    await page.mouse.move(env.cx, env.cy)
    const c0 = await cam()
    const m0 = await model()
    const anchor = await anchorAt([env.cx, env.cy])
    await page.evaluate(() => nav.frames.start())
    const info = await run()
    await settle()
    const fr = await page.evaluate(() => nav.frames.stop())
    const c1 = await cam()
    const m1 = await model()
    const cm = camera(c0, c1)
    const a = await point(anchor.point)
    const d = drift([env.cx, env.cy], a.at)
    const factor = c1.eff / c0.eff
    const extra = after ? await after() : {}
    return {
      synthetic,
      params,
      camera: cm,
      metrics: {
        centreDrift: drift(m0.centre, m1.centre),
        sizeFracBefore: m0.sizeFrac,
        sizeFracAfter: m1.sizeFrac,
        dispatched: info || undefined,
        frames: fr,
        anchor: {surface: anchor.surface, drift: d, driftPer2xPctFree: Math.abs(Math.log2(factor)) > 0.01 ? r(d.pctFree / Math.abs(Math.log2(factor)), 3) : null},
        unchanged: still(c0, c1),
        ...extra,
      },
      events: await events(),
    }
  }
  const scroll = (axis, total, hold = []) => async () => {
    for (const k of hold) await page.keyboard.down(MOD[k])
    for (const d of scrollProfile(total)) await page.mouse.wheel(axis === "x" ? d : 0, axis === "y" ? d : 0)
    await page.evaluate(() => nav.frames.mark())
    for (const k of [...hold].reverse()) await page.keyboard.up(MOD[k])
  }
  const zooms = (criteria, target) => ({
    criteria,
    threshold: `effective distance x${target} ± 2%; anchor drift ≤ 0.3% per 2x`,
    check: b => ({pass: within(b.camera.delta.effRatio, target, 2) && b.metrics.anchor.driftPer2xPctFree !== null && b.metrics.anchor.driftPer2xPctFree <= 0.3, value: `x${b.camera.delta.effRatio}, ${b.metrics.anchor.driftPer2xPctFree}% per 2x`}),
  })
  const scrollJudge = {
    "trackpad/scroll-y-plus": zooms(["P1-18"], 1.587),
    "trackpad/scroll-y-minus": zooms(["P1-18"], 0.63),
    "trackpad/scroll-x-plus": {
      criteria: ["P1-19"],
      threshold: "no camera change; 100% of the wheel events prevented",
      check: b => ({pass: b.metrics.unchanged && b.events.wheel?.prevented === b.events.wheel?.count, value: `${b.camera.action}, ${b.events.wheel?.prevented}/${b.events.wheel?.count} prevented`}),
    },
    "trackpad/scroll-y-plus-shift": {
      criteria: ["P1-20"],
      threshold: "pans 400 px ± 1%; zoom 1 ± 0.002",
      check: b => ({pass: within(b.metrics.anchor.drift.px, 400, 1) && approx(b.camera.delta.effRatio, 1, 0.002), value: `${b.metrics.anchor.drift.px} px, x${b.camera.delta.effRatio}`}),
    },
    "trackpad/scroll-y-plus-meta": {criteria: ["P1-21"], threshold: "zoom x1.587 ± 2%", check: b => ({pass: within(b.camera.delta.effRatio, 1.587, 2), value: `x${b.camera.delta.effRatio}`})},
    "trackpad/scroll-y-plus-ctrl": {criteria: ["P1-21"], threshold: "zoom x1.587 ± 2%", check: b => ({pass: within(b.camera.delta.effRatio, 1.587, 2), value: `x${b.camera.delta.effRatio}`})},
  }
  // deltaY > 0 is a page scrolling down: two fingers moving up, with natural scrolling.
  for (const [name, axis, total, hold] of [
    ["trackpad/scroll-y-plus", "y", 400, []],
    ["trackpad/scroll-y-minus", "y", -400, []],
    ["trackpad/scroll-x-plus", "x", 400, []],
    ["trackpad/scroll-y-plus-shift", "y", 400, ["shift"]],
    ["trackpad/scroll-y-plus-meta", "y", 400, ["meta"]],
    ["trackpad/scroll-y-plus-ctrl", "y", 400, ["ctrl"]],
  ]) {
    await scenario(name, ["desktop"], NO_TRACKPAD, trackpad(false, {how: MOMENTUM, axis, total, hold, events: scrollProfile(total).length}, scroll(axis, total, hold)), scrollJudge[name])
  }
  const PINCH = "ctrl+wheel events dispatched on the canvas, as Chromium reports a Mac pinch; Playwright can't send ctrlKey without the Control key"
  // Firefox's pinch delta scale is unverified (§4.3) and it has no gesture events, so P1-16
  // and P1-17 are judged on Chromium and WebKit.
  const PINCH_ENGINES = {engines: ["chromium", "webkit"], enginesWhy: "the spec judges pinch and rotate on Chromium and WebKit; Firefox's pinch delta scale is unverified and it has no gesture events"}
  const pinchTo = target => ({criteria: ["P1-16"], threshold: `effective distance x${target} ± 2%`, ...PINCH_ENGINES, check: b => ({pass: within(b.camera.delta.effRatio, target, 2), value: `x${b.camera.delta.effRatio}`})})
  await scenario("trackpad/pinch-out", ["desktop"], NO_TRACKPAD, trackpad(PINCH, {deltaY: -2.5, events: 40}, () => page.evaluate(at => nav.wheel(Array(40).fill({dy: -2.5, ctrl: true}), at), [env.cx, env.cy])), pinchTo(0.368))
  await scenario("trackpad/pinch-in", ["desktop"], NO_TRACKPAD, trackpad(PINCH, {deltaY: 2.5, events: 40}, () => page.evaluate(at => nav.wheel(Array(40).fill({dy: 2.5, ctrl: true}), at), [env.cx, env.cy])), pinchTo(2.718))
  const GESTURE = "gesturestart/gesturechange/gestureend dispatched on the canvas, as desktop Safari sends for a trackpad pinch or rotate"
  await scenario("trackpad/safari-gesture-pinch", ["desktop"], NO_TRACKPAD, trackpad(GESTURE, {scale: [1, 2]}, () => page.evaluate(at => nav.safariGesture([...Array(20)].map((_, i) => [1 + (i + 1) / 20, 0]), at), [env.cx, env.cy])), pinchTo(0.5))
  await scenario(
    "trackpad/safari-gesture-rotate",
    ["desktop"],
    NO_TRACKPAD,
    trackpad(
      GESTURE,
      {rotationDeg: [0, 45]},
      () => page.evaluate(at => nav.safariGesture([...Array(20)].map((_, i) => [1, ((i + 1) * 45) / 20]), at), [env.cx, env.cy]),
      async () => ({ctrlWheelInGesture: await page.evaluate(at => nav.wheelInGesture(at), [env.cx, env.cy])}),
    ),
    {
      criteria: ["P1-17"],
      threshold: "Δaz +45° ± 2° (the model turns clockwise seen from above); anchor drift ≤ 3 px; every gesture event prevented; ctrl+wheel inside a gesture changes nothing",
      ...PINCH_ENGINES,
      check: b => {
        const m = b.metrics
        return {pass: approx(b.camera.delta.az, 45, 2) && m.anchor.drift.px <= 3 && m.dispatched.prevented === m.dispatched.events && approx(m.ctrlWheelInGesture.effRatio, 1, 0.002), value: `Δaz ${b.camera.delta.az}°, anchor ${m.anchor.drift.px} px, ${m.dispatched.prevented}/${m.dispatched.events} prevented, ctrl+wheel x${m.ctrlWheelInGesture.effRatio}`}
      },
    },
  )

  // ================= touch (phone): one finger, two fingers, taps.
  const touchCase = (params, run) => async () => {
    const c0 = await cam()
    const m0 = await model()
    const anchor = await page.evaluate(at => nav.worldAt(...at), [env.cx, env.cy])
    const spAnchor = await anchorAt([env.cx, env.cy])
    const sel0 = await selected()
    const n = await pushMark()
    const info = await run()
    await settle()
    const c1 = await cam()
    const m1 = await model()
    const a = await point(anchor.point)
    const s = await point(spAnchor.point)
    const cm = camera(c0, c1)
    return {
      synthetic: params.synthetic ?? "synthetic touch pointers",
      params,
      camera: cm,
      metrics: {
        degPerPx: params.px ? r(Math.max(Math.abs(cm.delta.az), Math.abs(cm.delta.el)) / params.px, 3) : undefined,
        midpointAnchor: {surface: anchor.surface, drift: drift([env.cx, env.cy], a.at)},
        anchor: {surface: spAnchor.surface, drift: drift([env.cx, env.cy], s.at)},
        centreDrift: drift(m0.centre, m1.centre),
        selected: await selected(),
        selectedBefore: sel0,
        pushes: await pushed(n, "viewer:selected"),
        ...(info || {}),
      },
    }
  }
  await scenario(
    "touch/one-finger-horizontal",
    ["phone"],
    NO_TOUCH,
    touchCase({px: 100}, () => touch([line([env.cx - 50, env.cy], [env.cx + 50, env.cy], 10)])),
    {criteria: ["P1-33"], threshold: "0.6°/px ± 2%", check: b => ({pass: within(b.metrics.degPerPx, 0.6, 2), value: `${b.metrics.degPerPx}°/px`})},
  )
  await scenario("touch/one-finger-vertical", ["phone"], NO_TOUCH, touchCase({px: 100}, () => touch([line([env.cx, env.cy - 50], [env.cx, env.cy + 50], 10)])))
  await scenario("touch/pinch-out-centre", ["phone"], NO_TOUCH, touchCase({spread: [60, 120]}, () => touch(pinchPaths([env.cx, env.cy], 60, 120))))
  await scenario("touch/pinch-in-centre", ["phone"], NO_TOUCH, touchCase({spread: [120, 60]}, () => touch(pinchPaths([env.cx, env.cy], 120, 60))))
  await scenario("touch/two-finger-pan", ["phone"], NO_TOUCH, touchCase({move: [60, 0]}, () => touch(pair([env.cx, env.cy], 60, [60, 0]))))
  await scenario(
    "touch/two-finger-twist",
    ["phone"],
    NO_TOUCH,
    touchCase({rotateDeg: 45, radius: 50}, () => {
      const arc = sign =>
        [...Array(13)].map((_, i) => {
          const a = (sign < 0 ? Math.PI : 0) + (i / 12) * (Math.PI / 4)
          return [env.cx + 50 * Math.cos(a), env.cy + 50 * Math.sin(a)]
        })
      return touch([arc(-1), arc(1)])
    }),
    {
      criteria: ["P3-01"],
      threshold: "Δaz +45° ± 3° (clockwise fingers turn the model clockwise seen from above); zoom 1 ± 1%; the anchor under the midpoint ≤ 3 px",
      check: b => ({pass: approx(b.camera.delta.az, 45, 3) && approx(b.camera.delta.effRatio, 1, 0.01) && b.metrics.anchor.drift.px <= 3, value: `Δaz ${b.camera.delta.az}°, x${b.camera.delta.effRatio}, anchor ${b.metrics.anchor.drift.px} px`}),
    },
  )
  // Maps tilts with two fingers dragged up or down together; Clay pans.
  await scenario(
    "touch/two-finger-vertical-drag",
    ["phone"],
    NO_TOUCH,
    touchCase({move: [0, -80]}, () => touch(pair([env.cx, env.cy + 40], 60, [0, -80]))),
    {criteria: ["P1-33"], threshold: "two fingers dragged up pan with Δel 0", check: b => ({pass: b.camera.action === "pan" && Math.abs(b.camera.delta.el) < 0.01, value: `${b.camera.action}, Δel ${b.camera.delta.el}°`})},
  )
  // A pinch whose fingers wander 8° doesn't twist (the 12° gate).
  await scenario(
    "touch/pinch-with-wobble",
    ["phone"],
    NO_TOUCH,
    touchCase({span: [60, 120], strayDeg: 8}, () => touch(twoFinger([env.cx, env.cy], {span: [60, 120], turn: [0, 8]}))),
    {criteria: ["P3-02"], threshold: "abs(Δaz) < 0.5°", check: b => ({pass: Math.abs(b.camera.delta.az) < 0.5, value: `Δaz ${b.camera.delta.az}°`})},
  )
  // Pan, pinch and twist at once: the point first under the midpoint stays under it.
  await scenario(
    "touch/pan-pinch-twist",
    ["phone"],
    NO_TOUCH,
    async () => {
      const paths = twoFinger([env.cx - 20, env.cy - 15], {span: [60, 100], turn: [0, 30], shift: [40, 30], steps: 15})
      const start = midpoint(paths, 0)
      const a = await anchorAt(start)
      const c0 = await cam()
      const samples = await touch(paths, {point: a.point})
      await settle()
      const c1 = await cam()
      const offs = samples.map((s, i) => ({travel: r(dist2(start, midpoint(paths, i + 1)), 1), off: r(dist2(s.at, midpoint(paths, i + 1)), 1)}))
      const latched = offs.filter(o => o.travel > 8)
      return {synthetic: "two synthetic touch pointers", params: {shift: [40, 30], span: [60, 100], turnDeg: 30, anchor: a}, camera: camera(c0, c1), metrics: {maxOffPx: Math.max(...offs.map(o => o.off)), maxOffAfterSlopPx: latched.length ? Math.max(...latched.map(o => o.off)) : null, steps: offs}}
    },
    {
      criteria: ["P3-03"],
      threshold: "the anchor within 3 px of the midpoint throughout (judged once the midpoint has passed the 8 px slop)",
      check: b => ({pass: b.metrics.maxOffAfterSlopPx !== null && b.metrics.maxOffAfterSlopPx <= 3, value: `${b.metrics.maxOffAfterSlopPx} px after the slop, ${b.metrics.maxOffPx} px overall`}),
    },
  )
  // The twist's direction doesn't depend on the elevation.
  await scenario(
    "touch/twist-elevation",
    ["phone"],
    NO_TOUCH,
    async () => {
      const out = {}
      for (const el of [10, 60]) {
        await open()
        await page.evaluate(el => viewerTest.viewer().aim({elevation: el}), el)
        await settle()
        const c0 = await cam()
        await touch(twoFinger([env.cx, env.cy], {span: [100, 100], turn: [0, 45]}))
        await settle()
        const c1 = await cam()
        out[el] = {el: c0.el, daz: r(wrap(c1.az - c0.az), 2)}
      }
      return {synthetic: "two synthetic touch pointers", params: {turnDeg: 45}, metrics: out}
    },
    {criteria: ["P3-04"], threshold: "the same turn direction seen from above at 10° and 60°", check: b => ({pass: Math.abs(b.metrics[10].daz) >= 1 && Math.sign(b.metrics[10].daz) === Math.sign(b.metrics[60].daz), value: `Δaz ${b.metrics[10].daz}° at 10°, ${b.metrics[60].daz}° at 60°`})},
  )
  await scenario(
    "touch/double-tap",
    ["phone"],
    NO_TOUCH,
    async () => {
      const sp = await findSurface()
      const c0 = await cam()
      const sel0 = await selected()
      const n = await pushMark()
      await page.touchscreen.tap(...sp.at)
      await page.waitForTimeout(120)
      await page.touchscreen.tap(...sp.at)
      await page.waitForTimeout(500)
      await settle()
      const c1 = await cam()
      const p = await point(sp.point)
      return {synthetic: "real taps (Playwright touchscreen)", params: {at: sp, gapMs: 120}, camera: camera(c0, c1), metrics: {selected: await selected(), selectedBefore: sel0, pushes: await pushed(n, "viewer:selected"), zoom: r(c0.eff / c1.eff, 3), pointDrift: drift(sp.at, p.at)}}
    },
    {
      criteria: ["P3-05"],
      threshold: "2.0 ± 0.05x toward the point, drift ≤ 3 px, selection unchanged, 0 viewer:selected pushes",
      check: b => ({pass: approx(b.metrics.zoom, 2, 0.05) && b.metrics.pointDrift.px <= 3 && b.metrics.selected === b.metrics.selectedBefore && b.metrics.pushes === 0, value: zoomedAndKept(b)}),
    },
  )
  await scenario(
    "touch/double-tap-empty",
    ["phone"],
    NO_TOUCH,
    async () => {
      const h = home
      await pan([env.cx, env.cy], [r(0.25 * env.short), r(0.1 * env.short)])
      await settle()
      const c0 = await cam()
      const at = await page.evaluate(() => nav.emptyAt())
      await page.touchscreen.tap(...at)
      await page.waitForTimeout(120)
      await page.touchscreen.tap(...at)
      await page.waitForTimeout(500)
      await settle()
      const c1 = await cam()
      return {synthetic: "real taps after a synthetic two-finger pan", params: {at}, camera: camera(c0, c1), metrics: {fitted: await page.evaluate(() => nav.fitted()), matchesHome: isFit(c1, h)}}
    },
    {criteria: ["P3-05"], threshold: "a double-tap on empty space fits", check: b => ({pass: b.metrics.fitted && b.metrics.matchesHome, value: b.metrics.matchesHome ? "fitted" : b.camera.action})},
  )
  // Maps zooms with one finger: double-tap and drag.
  await scenario(
    "touch/double-tap-drag",
    ["phone"],
    NO_TOUCH,
    touchCase({synthetic: "first tap real, the drag a synthetic pointer", move: [0, 80]}, async () => {
      await page.touchscreen.tap(env.cx, env.cy)
      await page.waitForTimeout(100)
      await touch([line([env.cx, env.cy], [env.cx, env.cy + 80], 10)])
    }),
    {
      criteria: ["P3-06"],
      threshold: "80 px down zooms out x1.32 ± 3% with abs(Δaz) and abs(Δel) < 0.5°",
      check: b => ({pass: within(b.camera.delta.effRatio, 1.32, 3) && Math.abs(b.camera.delta.az) < 0.5 && Math.abs(b.camera.delta.el) < 0.5, value: `x${b.camera.delta.effRatio}, Δaz ${b.camera.delta.az}°, Δel ${b.camera.delta.el}°`}),
    },
  )
  await scenario(
    "touch/tap-then-horizontal-drag",
    ["phone"],
    NO_TOUCH,
    touchCase({synthetic: "first tap real, the drag a synthetic pointer", gapMs: 200, move: [100, 0]}, async () => {
      await page.touchscreen.tap(env.cx, env.cy)
      await page.waitForTimeout(200)
      await touch([line([env.cx, env.cy], [env.cx + 100, env.cy], 10)])
    }),
    {criteria: ["P3-06"], threshold: "a tap then a horizontal drag orbits with zoom 1 ± 0.002", check: b => ({pass: b.camera.action === "orbit" && approx(b.camera.delta.effRatio, 1, 0.002), value: `${b.camera.action}, x${b.camera.delta.effRatio}`})},
  )
  // Maps zooms out on a two-finger tap.
  await scenario(
    "touch/two-finger-tap",
    ["phone"],
    NO_TOUCH,
    touchCase({}, async () => {
      const c0 = await cam()
      const samples = await touch(pair([env.cx, env.cy], 80, [0, 0], 1), {cam: true})
      return {targetBeforeZoomMm: r(Math.hypot(...samples[0].target.map((x, i) => x - c0.target[i])), 3)}
    }),
    {
      criteria: ["P3-07"],
      threshold: "zooms out 2.0 ± 3%; the target moves ≤ 0.5 mm before the zoom",
      check: b => ({pass: within(b.camera.delta.effRatio, 2, 3) && b.metrics.targetBeforeZoomMm <= 0.5, value: `x${b.camera.delta.effRatio}, target ${b.metrics.targetBeforeZoomMm} mm before`}),
    },
  )
  // Finger changes mid-gesture.
  await scenario(
    "touch/lift-one-finger",
    ["phone"],
    NO_TOUCH,
    async () => {
      const out = await page.evaluate(async ([cx, cy]) => {
        const [a, b] = [nav.pointer(cx - 30, cy), nav.pointer(cx + 30, cy)]
        for (let i = 1; i <= 6; i++) {
          await viewerTest.frame()
          a.move(cx - 30 + 6 * i, cy)
          b.move(cx + 30 + 6 * i, cy)
        }
        await viewerTest.frame()
        a.up(cx + 6, cy)
        await viewerTest.frame()
        const before = nav.cam()
        for (let i = 1; i <= 8; i++) {
          b.move(cx + 66 + 10 * i, cy + 4 * i)
          await viewerTest.frame()
        }
        const after = nav.cam()
        b.up(cx + 146, cy + 32)
        return {before, after}
      }, [env.cx, env.cy])
      await settle()
      return {synthetic: "two synthetic touch pointers", camera: camera(out.before, out.after), metrics: {leftoverMoved: !still(out.before, out.after)}}
    },
    {criteria: ["P1-31"], threshold: "the finger left after a lift changes nothing", check: b => ({pass: !b.metrics.leftoverMoved, value: b.camera.action})},
  )
  await scenario(
    "touch/finger-add",
    ["phone"],
    NO_TOUCH,
    async () => {
      const run = async from => {
        await open()
        return page.evaluate(
          async ([cx, cy, from]) => {
            const one = nav.pointer(cx - 40, cy)
            let other = null
            if (from === 2) other = nav.pointer(cx + 40, cy)
            for (let i = 1; i <= 6; i++) {
              await viewerTest.frame()
              one.move(cx - 40 + 5 * i, cy)
              other?.move(cx + 40 + 5 * i, cy)
            }
            await viewerTest.frame()
            if (other) {
              other.up(cx + 70, cy)
              await viewerTest.frame()
            }
            // A finger lands: the point under the new midpoint must stay under it.
            const [ax, ay] = [cx - 10, cy]
            const [bx, by] = [cx + 50, cy + 30]
            const mid = [(ax + bx) / 2, (ay + by) / 2]
            const anchor = nav.anchorAt(...mid)
            const two = nav.pointer(bx, by)
            await viewerTest.frame()
            await viewerTest.frame()
            const jump = Math.hypot(...nav.point(anchor.point).at.map((x, i) => x - mid[i]))
            for (let i = 1; i <= 6; i++) {
              one.move(ax + 5 * i, ay + 3 * i)
              two.move(bx + 5 * i, by + 3 * i)
              await viewerTest.frame()
            }
            const end = [mid[0] + 30, mid[1] + 18]
            const follow = Math.hypot(...nav.point(anchor.point).at.map((x, i) => x - end[i]))
            one.up(ax + 30, ay + 18)
            two.up(bx + 30, by + 18)
            return {anchor, jumpPx: Math.round(jump * 10) / 10, followPx: Math.round(follow * 10) / 10}
          },
          [env.cx, env.cy, from],
        )
      }
      return {synthetic: "synthetic touch pointers", metrics: {"1-2": await run(1), "2-1-2": await run(2)}}
    },
    {
      criteria: ["P1-31"],
      threshold: "adding a finger moves the anchor ≤ 2 px (1 to 2 fingers, and 2-1-2)",
      check: b => {
        const worst = Math.max(...Object.values(b.metrics).flatMap(x => [x.jumpPx, x.followPx]))
        return {pass: worst <= 2, value: `worst ${worst} px`}
      },
    },
  )
  // iOS cancels a touch for its own gestures: the gesture stops where it is.
  await scenario(
    "touch/pointercancel",
    ["phone"],
    NO_TOUCH,
    async () => {
      const out = {}
      for (const [name, paths] of [
        ["mid-orbit", [line([env.cx - 30, env.cy], [env.cx + 50, env.cy], 8)]],
        ["mid-pinch", pinchPaths([env.cx, env.cy], 60, 110, 8)],
      ]) {
        await open()
        const sel0 = await selected()
        const n = await pushMark()
        await page.evaluate(() => nav.frames.start())
        await touch(paths, null, {end: "cancel"})
        const marker = await page.evaluate(() => nav.marker())
        await page.waitForTimeout(800)
        const fr = await page.evaluate(() => nav.frames.stop())
        out[name] = {framesAfterCancel: fr.framesAfter, movingFramesAfter: fr.movingFramesAfter, markerShownAfterAFrame: marker.visible, markerExists: marker.exists, selectionChanged: (await selected()) !== sel0, pushes: await pushed(n, "viewer:selected")}
      }
      return {synthetic: "synthetic touch pointers ended with pointercancel", metrics: out}
    },
    {
      criteria: ["P1-32"],
      threshold: "≤ 1 frame after the cancel; 0 taps; the marker hidden within 1 frame",
      check: b => {
        const ok = x => x.framesAfterCancel <= 1 && !x.selectionChanged && x.pushes === 0 && !x.markerShownAfterAFrame
        return {pass: Object.values(b.metrics).every(ok), value: Object.entries(b.metrics).map(([k, x]) => `${k}: ${x.framesAfterCancel} frames, marker ${x.markerShownAfterAFrame ? "shown" : x.markerExists ? "hidden" : "absent"}`).join("; ")}
      },
    },
  )

  // ================= recovery: once the model is lost, which single action brings it back?
  const LOST = {
    "panned-off": async () => {
      for (let i = 0; i < 6 && (await model()).visibleFrac > 0; i++) await pan([env.left + (phone ? 60 : 200), env.cy], [phone ? 220 : 1000, 0])
    },
    "zoomed-in-through": async () => {
      if (phone) for (let i = 0; i < 5; i++) await touch(pinchPaths([env.cx, env.cy], 30, 90))
      else {
        await page.mouse.move(env.cx, env.cy)
        for (let i = 0; i < 90; i++) await page.mouse.wheel(0, -100)
      }
    },
    "zoomed-out-far": async () => {
      if (phone) for (let i = 0; i < 5; i++) await touch(pinchPaths([env.cx, env.cy], 120, 30))
      else {
        await page.mouse.move(env.cx, env.cy)
        for (let i = 0; i < 90; i++) await page.mouse.wheel(0, 100)
      }
    },
    "zoomed-panned-orbited": async () => {
      await zoomToPart("holder")
      await pan([env.cx, env.cy], [r(0.35 * env.short), r(0.2 * env.short)])
      await settle()
      // 180°; the shell's free rect is too narrow for one drag that long.
      if (shell) for (let i = 0; i < 2; i++) await orbit([env.cx - env.px90 / 2, env.cy], [env.px90, 0])
      else await orbit([env.cx - env.px90, env.cy], [2 * env.px90, 0])
    },
  }
  // An action that can't apply to a lost view is skipped there, with the reason.
  const NO_EMPTY = {skip: "the model fills the view: no empty canvas"}
  const doubleTapEmpty = async () => {
    const at = await page.evaluate(() => nav.emptyAt(true))
    if (!at) return NO_EMPTY
    await page.touchscreen.tap(...at)
    await page.waitForTimeout(100)
    await page.touchscreen.tap(...at)
  }
  // The Fit chip shows only while under half the content box is in the free rect (§5.4).
  // A view lost the other way, zoomed far out with the model small but in the free rect,
  // has no chip to press.
  const fitChip = async () => {
    const [chip, m] = [await page.evaluate(() => nav.chip()), await model()]
    if (!chip.visible && m.freeFrac !== null && m.freeFrac >= 0.5) return {skip: `no chip: ${Math.round(m.freeFrac * 100)}% of the content box is in the free rect`}
    return press("#cv-fit-chip")
  }
  const ACTIONS = phone
    ? {"tap:fit-button": () => press("#viewer .cv-btn[data-tool=fit]"), "tap:axis-gizmo": () => press("#viewer .cv-gizmo"), "double-tap:empty-canvas": doubleTapEmpty, "tap:fit-chip": () => fitChip()}
    : {
        "key:f": () => page.keyboard.press("f"),
        "key:Home": () => page.keyboard.press("Home"),
        "key:Escape": () => page.keyboard.press("Escape"),
        "key:0": () => page.keyboard.press("0"),
        "key:7": () => page.keyboard.press("7"),
        "click:fit-button": () => press("#viewer .cv-btn[data-tool=fit]"),
        "click:axis-gizmo": () => press("#viewer .cv-gizmo"),
        "double-click:empty-canvas": async () => {
          const at = await page.evaluate(() => nav.emptyAt(true))
          return at ? page.mouse.dblclick(...at) : NO_EMPTY
        },
        "click:fit-chip": () => fitChip(),
      }
  // Escape isn't a recovery path in §5.3; it stays in the table for comparison.
  const RECOVERY = Object.keys(ACTIONS).filter(k => k !== "key:Escape")
  const recovered = m => m.centreInView && !m.cameraInside && m.visibleFrac !== null && m.visibleFrac >= 0.95 && m.sizeFrac >= 0.2 && m.sizeFrac <= 1.3
  // Zoomed out to maxDistance (10 extents), the model still spans about 30% of the shell's
  // 390 px width, more than recovered()'s 20%: zooming out can't lose it there.
  const LOST_ON = {"zoomed-out-far": [["desktop", "phone"], "zooming out to maxDistance leaves the model 30% of the shell's width: it can't be lost that way"]}
  for (const [lost, makeLost] of Object.entries(LOST)) {
    const [devices, why] = LOST_ON[lost] || [["desktop", "phone", "shell"], ""]
    await scenario(
      `recovery/${lost}`,
      devices,
      why,
      async () => {
        await page.evaluate(() => nav.watchStart())
        await makeLost()
        await settle()
        await page.waitForTimeout(450)
        const watched = await page.evaluate(() => nav.watchStop())
        const lostModel = await model()
        const lostCam = await cam()
        const actions = {}
        for (const [name, act] of Object.entries(ACTIONS)) {
          await open()
          await makeLost()
          await settle()
          await page.waitForTimeout(450)
          const c0 = await cam()
          const t0 = Date.now()
          const done = await act()
          if (done?.skip) {
            actions[name] = {skipped: done.skip}
            continue
          }
          await page.waitForTimeout(50)
          await settle()
          const ms = Date.now() - t0
          const m = await model()
          const c1 = await cam()
          actions[name] = {recovered: recovered(m), ms, action: action(c0, c1), chipAfter: (await page.evaluate(() => nav.chip())).visible, model: {centreInView: m.centreInView, visibleFrac: m.visibleFrac, sizeFrac: m.sizeFrac, cameraInside: m.cameraInside}}
        }
        const expected = lostModel.freeFrac === null || lostModel.freeFrac < 0.5
        return {
          synthetic: phone ? "lost by synthetic touch drags and pinches; taps are real" : false,
          params: {recoveredMeans: "model centre in view, >= 95% of its box on screen, 0.2-1.3 of the short side, camera outside"},
          lost: {camera: lostCam, model: lostModel, isLost: !recovered(lostModel), chip: {expected, ...watched}},
          metrics: {recoveredBy: Object.keys(actions).filter(k => actions[k].recovered), actions},
        }
      },
      {
        criteria: ["P1-34"],
        threshold: "every recovery action recovers (Escape excepted); the Fit chip shows in the first frame after the gesture ends when under 50% of the content box is in the free rect, and is hidden after the fit",
        check: b => {
          // A setup that never lost the model would let every action "recover" it.
          if (!b.lost.isLost) return {pass: false, value: "the setup didn't lose the model"}
          const a = b.metrics.actions
          const failed = RECOVERY.filter(k => !a[k]?.recovered && !a[k]?.skipped)
          const skipped = RECOVERY.filter(k => a[k]?.skipped)
          const c = b.lost.chip
          const chipOk = c.expected ? c.firstFrameChip === true : !c.chipNow
          const hidden = RECOVERY.filter(k => a[k]?.recovered && a[k].chipAfter)
          return {pass: !failed.length && chipOk && !hidden.length, value: `${failed.length ? `not recovered by ${failed.join(", ")}` : "all recover"}${skipped.length ? ` (skipped: ${skipped.join(", ")})` : ""}; chip ${c.expected ? (c.firstFrameChip ? "shown" : "missing") : c.chipNow ? "shown unasked" : "not needed"}`}
        },
      },
    )
  }

  // ================= frames: idle draws nothing; how long a gesture's tail runs.
  await scenario(
    "frames/idle",
    BOTH,
    "",
    async () => {
      await page.evaluate(() => nav.frames.start())
      await page.waitForTimeout(1500)
      return {synthetic: false, params: {ms: 1500}, metrics: await page.evaluate(() => nav.frames.stop())}
    },
    {criteria: ["P1-37"], threshold: "0 frames while idle", check: b => ({pass: b.metrics.framesDuring === 0, value: `${b.metrics.framesDuring} frames`})},
  )
  const tail = (params, run) => async () => {
    const c0 = await cam()
    await page.evaluate(() => nav.frames.start())
    await run()
    const settleMs = await settle()
    const fr = await page.evaluate(() => nav.frames.stop())
    return {synthetic: phone ? TOUCH : false, params, camera: camera(c0, await cam()), metrics: {...fr, settleMs}}
  }
  const tailAtMost = n => ({criteria: ["P1-35"], threshold: `≤ ${n} frame${n > 1 ? "s" : ""} after release`, check: b => ({pass: b.metrics.framesAfter <= n, value: `${b.metrics.framesAfter} frames`})})
  // On the phone a flick coasts (P3): the last moving frame comes within 600 ms + 1 frame.
  const coastEnds = {criteria: ["P3-09"], threshold: "after a flick, a coast whose last moving frame is ≤ 600 ms + 1 frame after release", check: b => ({pass: b.metrics.movingFramesAfter > 0 && b.metrics.lastMoveMs <= 617, value: `${b.metrics.lastMoveMs} ms, ${b.metrics.movingFramesAfter} moving frames`})}
  await scenario("frames/orbit-release-tail", BOTH, "", tail({px: 150}, () => orbit([env.cx - 75, env.cy], [150, 0], null, 10, {flick: true})), t => (t === "desktop" ? tailAtMost(1) : coastEnds))
  await scenario("frames/pan-release-tail", BOTH, "", tail({px: 100}, () => pan([env.cx - 50, env.cy], [100, 0], null, 10, {flick: true})), t => (t === "desktop" ? tailAtMost(1) : null))
  await scenario(
    "frames/wheel-notch",
    ["desktop"],
    NO_TRACKPAD,
    tail({deltaY: -100}, async () => {
      await page.mouse.move(env.cx, env.cy)
      await page.mouse.wheel(0, -100)
      await page.evaluate(() => nav.frames.mark())
    }),
    tailAtMost(2),
  )
  await scenario(
    "frames/pinch",
    BOTH,
    "",
    tail(phone ? {spread: [60, 120]} : {ctrlWheel: [40, -2.5]}, () => (phone ? touch(pinchPaths([env.cx, env.cy], 60, 120)) : page.evaluate(at => nav.wheel(Array(40).fill({dy: -2.5, ctrl: true}), at), [env.cx, env.cy]))),
    t => (t === "desktop" ? tailAtMost(1) : null),
  )
  // How much of a quick drag's turn has landed when the button or finger comes up.
  await scenario(
    "frames/orbit-applied-at-release",
    BOTH,
    "",
    async () => {
      const c0 = await cam()
      const px = 200
      const from = [env.cx - px / 2, env.cy]
      await page.evaluate(() => nav.atRelease())
      if (phone) await page.evaluate(([from, px]) => nav.quickDrag(from, px), [from, px])
      else {
        await page.mouse.move(...from)
        await page.mouse.down()
        await page.mouse.move(from[0] + px, from[1], {steps: 6})
        await page.mouse.up()
      }
      const atUp = await page.evaluate(() => nav.released)
      await settle()
      const c1 = await cam()
      const expected = px * rate
      return {synthetic: phone ? TOUCH : false, params: {px, degPerPx: r(rate, 4), expectedDeg: r(expected, 1)}, camera: camera(c0, c1), metrics: {atReleaseDeg: r(Math.abs(wrap(atUp.az - c0.az)), 2), finalDeg: r(Math.abs(wrap(c1.az - c0.az)), 2), applied: r(Math.abs(wrap(atUp.az - c0.az)) / expected, 3)}}
    },
    {criteria: ["P1-36"], threshold: "≥ 99% of the drag's turn applied by button or finger up", check: b => ({pass: b.metrics.applied >= 0.99, value: `${r(b.metrics.applied * 100, 1)}%`})},
  )
  // A flick's coast at 120 Hz and 60 Hz: update(t) driven by hand at 8.3 and 16.7 ms. The
  // page's clock is stood in for while it runs, so both rates get the same flick: a flick
  // timed by setTimeout varies by a few ms a move, and its coast with it.
  await scenario(
    "frames/inertia-rate",
    ["phone"],
    NO_TOUCH,
    async () => {
      const out = {}
      for (const dt of [1000 / 120, 1000 / 60]) {
        await open()
        out[r(dt, 1)] = await page.evaluate(
          async ([from, dt]) => {
            const v = viewerTest.viewer()
            // Take the clock and the frames: update(t) by hand.
            const now = performance.now
            let clock = now.call(performance)
            performance.now = () => clock
            const requestRender = v.requestRender
            v.requestRender = () => {}
            if (v.frame) cancelAnimationFrame(v.frame)
            v.frame = null
            try {
              // 15 px every 8 ms, a frame after each move, and the finger lifts still moving.
              const p = nav.pointer(...from)
              for (let i = 1; i <= 8; i++) {
                clock += 8
                p.move(from[0] + 15 * i, from[1])
                v.controls.update(clock)
              }
              p.up(from[0] + 120, from[1])
              const t0 = clock
              const az0 = nav.cam().az
              let at100 = null
              let last = az0
              let calls = 0
              // Frame i at i·dt: 12 frames of 8.3 ms and 6 of 16.7 ms both land on 100 ms,
              // where a running sum of dt falls a hair short and samples a frame late.
              for (let i = 1, t = dt; t <= 1200; i++, t = i * dt) {
                clock = t0 + t
                const busy = v.controls.update(clock)
                calls++
                last = nav.cam().az
                if (at100 === null && t >= 100 - 1e-6) at100 = last
                if (busy === false && t > 50) break
              }
              const turn = a => Math.round(Math.abs(((((a - az0 + 180) % 360) + 360) % 360) - 180) * 1000) / 1000
              return {coastDeg: turn(last), at100msDeg: turn(at100 ?? last), calls}
            } finally {
              performance.now = now
              v.requestRender = requestRender
            }
          },
          [[env.cx - 60, env.cy], dt],
        )
      }
      return {synthetic: "a synthetic flick on a stand-in clock, then controls.update(t) called by hand", metrics: out}
    },
    {
      criteria: ["P3-09"],
      threshold: "coast angles equal within 2% at 120 Hz and 60 Hz (in total and at 100 ms)",
      check: b => {
        const [a, c] = Object.values(b.metrics)
        // The phone coasts after a flick, so a flick that didn't coast fails.
        if (Math.max(a.coastDeg, c.coastDeg) < 0.5) return {pass: false, value: `${a.coastDeg}° and ${c.coastDeg}°`, reason: "no coast after the flick to compare"}
        return {pass: within(a.coastDeg, c.coastDeg, 2) && within(a.at100msDeg, c.at100msDeg, 2), value: `${a.coastDeg}° vs ${c.coastDeg}° in all, ${a.at100msDeg}° vs ${c.at100msDeg}° at 100 ms`}
      },
    },
  )
  // A two-finger pan coasts only when its fingers lift within 50 ms of each other: they lift
  // `gap` ms apart after a fast pan, and the moving frames after the first lift count.
  const liftApart = gap =>
    page.evaluate(
      async ([cx, cy, gap]) => {
        const [a, b] = [nav.pointer(cx - 90, cy), nav.pointer(cx - 30, cy)]
        for (let i = 1; i <= 6; i++) {
          await viewerTest.frame()
          a.move(cx - 90 + 20 * i, cy)
          b.move(cx - 30 + 20 * i, cy)
        }
        await viewerTest.frame()
        nav.frames.start()
        a.up(cx + 30, cy)
        nav.frames.mark()
        await new Promise(resolve => setTimeout(resolve, gap))
        b.up(cx + 90, cy)
        await new Promise(resolve => setTimeout(resolve, 800))
        return nav.frames.stop()
      },
      [env.cx, env.cy, gap],
    )
  await scenario(
    "frames/two-finger-lift-order",
    ["phone"],
    NO_TOUCH,
    async () => ({synthetic: "two synthetic touch pointers", metrics: await liftApart(120)}),
    {criteria: ["P3-10"], threshold: "0 coast frames when the fingers lift 120 ms apart", check: b => ({pass: b.metrics.movingFramesAfter === 0, value: `${b.metrics.movingFramesAfter} moving frames`})},
  )
  await scenario(
    "frames/two-finger-lift-together",
    ["phone"],
    NO_TOUCH,
    async () => ({synthetic: "two synthetic touch pointers", metrics: await liftApart(10)}),
    {criteria: ["P3-10"], threshold: "a fast two-finger pan whose fingers lift 10 ms apart coasts: moving frames after the second lift", check: b => ({pass: b.metrics.movingFramesAfter > 0, value: `${b.metrics.movingFramesAfter} moving frames`})},
  )
  // Under reduced motion nothing coasts, eases or fades.
  await scenario(
    "frames/reduced-motion",
    BOTH,
    "",
    async () => {
      await page.emulateMedia({reducedMotion: "reduce"})
      try {
        await open()
        const out = {reduced: await page.evaluate(() => matchMedia("(prefers-reduced-motion: reduce)").matches)}
        // A flick: a move per frame, so the release adds nothing but a coast.
        out.flick = await page.evaluate(async ([from, type]) => {
          nav.frames.start()
          const p = nav.pointer(...from, {type})
          for (let i = 1; i <= 6; i++) {
            await viewerTest.frame()
            p.move(from[0] + 25 * i, from[1])
          }
          await viewerTest.frame()
          const marker = nav.marker()
          p.up(from[0] + 150, from[1])
          nav.frames.mark()
          await new Promise(resolve => setTimeout(resolve, 800))
          return {...nav.frames.stop(), markerTransition: marker.exists ? marker.transition : null}
        }, [[env.cx - 75, env.cy], phone ? "touch" : "mouse"])
        await settle()
        // A double-tap or double-click on a surface: the zoom lands in one frame.
        const sp = await findSurface()
        out.doubleTap = await page.evaluate(async ([at, type]) => {
          await nav.tapAt(...at, {type})
          await new Promise(resolve => setTimeout(resolve, 80))
          nav.frames.start()
          await nav.tapAt(...at, {type})
          nav.frames.mark()
          await new Promise(resolve => setTimeout(resolve, 600))
          return nav.frames.stop()
        }, [sp.at, phone ? "touch" : "mouse"])
        out.doubleTapZoomed = (await cam()).eff < home.eff * 0.9
        // A twist past its gate applies the whole angle at once.
        if (phone) {
          await open()
          out.twist = await page.evaluate(async ([cx, cy]) => {
            const az0 = nav.cam().az
            const at = deg => {
              const a = (deg * Math.PI) / 180
              return [
                [cx - 50 * Math.cos(a), cy - 50 * Math.sin(a)],
                [cx + 50 * Math.cos(a), cy + 50 * Math.sin(a)],
              ]
            }
            const [a, b] = at(0).map(p => nav.pointer(...p))
            const steps = []
            for (let d = 3; d <= 24; d += 3) {
              const [pa, pb] = at(d)
              a.move(...pa)
              b.move(...pb)
              await viewerTest.frame()
              steps.push({fingerDeg: d, daz: Math.round((((((nav.cam().az - az0 + 180) % 360) + 360) % 360) - 180) * 100) / 100})
            }
            a.up(...at(24)[0])
            b.up(...at(24)[1])
            const first = steps.find(s => Math.abs(s.daz) > 0.5)
            return {steps, latchedAt: first?.fingerDeg ?? null, lagDeg: first ? Math.round(Math.abs(Math.abs(first.daz) - first.fingerDeg) * 100) / 100 : null}
          }, [env.cx, env.cy])
        }
        return {synthetic: phone ? "synthetic touch pointers" : "synthetic mouse pointers", params: {reducedMotion: "reduce"}, metrics: out}
      } finally {
        await page.emulateMedia({reducedMotion: "no-preference"})
      }
    },
    {
      criteria: ["P3-11"],
      threshold: "phone orbit tail 0 frames; a double-tap or double-click zoom lands in ≤ 1 frame; the marker has no transition; twist catch-up immediate",
      check: b => {
        const m = b.metrics
        const parts = [
          phone ? m.flick.movingFramesAfter === 0 : null,
          m.doubleTapZoomed ? m.doubleTap.movingFramesAfter <= 1 : false,
          m.flick.markerTransition === null ? null : m.flick.markerTransition.split(",").every(x => parseFloat(x) === 0),
          phone ? m.twist.latchedAt !== null && m.twist.lagDeg <= 1 : null,
        ]
        const value = `tail ${m.flick.movingFramesAfter} frames, double-tap ${m.doubleTapZoomed ? `${m.doubleTap.movingFramesAfter} frames` : "no zoom"}, marker transition ${m.flick.markerTransition ?? "absent"}${phone ? `, twist lag ${m.twist.lagDeg}°` : ""}`
        if (!phone) parts.splice(0, 1)
        return {pass: all(parts.filter(p => p !== null)) ?? null, value, reason: parts.includes(null) ? "parts not judged here: the marker transition without a marker, or the phone-only tail and twist" : undefined}
      },
    },
  )

  // ================= insets: a bare click keeps the view fitted; refits keep a close-up.
  await scenario(
    "insets/click-keeps-fitted",
    ["desktop", "shell"],
    "the phone frame has no shell insets",
    async () => {
      const fitted0 = await page.evaluate(() => nav.fitted())
      const at = await page.evaluate(() => nav.emptyAt())
      if (phone) await tap(at)
      else {
        await page.mouse.click(...at)
        await page.waitForTimeout(350)
      }
      return {synthetic: false, params: {at}, metrics: {fittedBefore: fitted0, fittedAfter: await page.evaluate(() => nav.fitted())}}
    },
    {criteria: ["P1-38"], threshold: "a bare click leaves fitted true", check: b => ({pass: b.metrics.fittedAfter === true, value: `fitted ${b.metrics.fittedAfter}`})},
    {sheets: ["peek", "half", "large"]},
  )
  await scenario(
    "insets/refit-keeps-closeup",
    BOTH,
    "",
    async () => {
      const moves = await zoomToPart("holder", 1.5)
      const m0 = await model()
      const c0 = await cam()
      const manifest = await page.evaluate(async () => (await fetch("fixtures/scene.json", {cache: "no-store"})).json())
      // Moves the parts (holder, tape, clip) by dx mm along X; the wall and cleat are context.
      const shifted = dx => ({...manifest, objects: manifest.objects.map(o => (["part", "fixture"].includes(o.role) ? {...o, matrix: o.matrix.map((x, i) => (i === 3 ? x + dx : x))} : o))})
      const push = async m => {
        await page.evaluate(m => viewerTest.push("viewer:scene", m), m)
        await page.waitForFunction(() => !viewerTest.viewer().state.loading, null, {timeout: 30000})
        await page.waitForTimeout(100)
        await settle()
      }
      await push(shifted(3))
      const c1 = await cam()
      await push(shifted(5000))
      // The refit can start after push() has settled: it waits for a load still landing, or
      // for the end of a gesture. Give it 3 s to start, then let it land.
      await page.waitForFunction(() => viewerTest.viewer().fitted, null, {timeout: 3000}).catch(() => {})
      await settle()
      const c2 = await cam()
      const m2 = await model()
      return {synthetic: false, params: {setup: `holder zoomed to 150% (${moves} moves)`, small: "parts moved 3 mm", far: "parts moved 5000 mm"}, metrics: {cornerOutBefore: m0.visibleFrac !== null ? m0.visibleFrac < 1 : true, smallChange: {unchanged: still(c0, c1), action: action(c0, c1)}, farChange: {fitted: await page.evaluate(() => nav.fitted()), visibleFrac: m2.visibleFrac, action: action(c1, c2)}}}
    },
    {
      criteria: ["P1-39"],
      threshold: "a box change under 10% with a corner out of frame leaves the pose unchanged; a box moved fully out refits",
      check: b => ({pass: b.metrics.smallChange.unchanged && b.metrics.farChange.fitted && b.metrics.farChange.visibleFrac >= 0.95, value: `small change: ${b.metrics.smallChange.action}; far: ${b.metrics.farChange.fitted ? "refit" : b.metrics.farChange.action}`}),
    },
  )

  // ================= modes: paint schemes, claims and flicks.
  const COLORS = {on: true, object: "holder", base: {color: "#e8e8e8", material: "pla"}, current: {color: "#1d4ed8", material: "pla", name: "PLA Basic Blue"}, strokes: [], locked: [], show: true, busy: false, command: null}
  const SPLIT = {on: true, object: "holder", step: "mark", method: "tap", sign: "take", snap: true, params: {}, busy: false, command: null}
  const TEXTURE = {on: true, object: "holder", base: "nav-check", params: {}, tile: null, tool: "brush", brush: 6, busy: false, command: null}
  // Opens a mode by its server event and waits until it can take presses.
  const openMode = async (event, payload, ready) => {
    await page.evaluate(([e, p]) => viewerTest.push(e, p), [event, payload])
    const ok = await page.waitForFunction(ready, null, {timeout: 30000}).then(
      () => true,
      () => false,
    )
    await settle()
    return ok
  }
  const paintOps = () => page.evaluate(() => {
    const c = viewerTest.viewer().colors
    return (c.strokes?.length || 0) + (c.history?.length || 0) + viewerTest.pushes.filter(p => p.event === "viewer:color_strokes").length
  })
  await scenario(
    "modes/paint-forced-orbit",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      if (!(await openMode("viewer:color", COLORS, () => !!viewerTest.viewer().colors.prep))) throw new Error("Colors didn't open on the holder")
      const sp = await findSurface({id: "holder"})
      const ops0 = await paintOps()
      const c0 = await cam()
      await mouseDrag(sp.at, [sp.at[0] + across(sp.at, env.px90), sp.at[1]], {hold: [mod]})
      await settle()
      const c1 = await cam()
      return {synthetic: false, params: {at: sp, hold: mod}, camera: camera(c0, c1), metrics: {paintOps: (await paintOps()) - ops0}}
    },
    {criteria: ["P1-40"], threshold: "in Colors, Mod+drag on the part orbits with 0 paint ops", check: b => ({pass: b.camera.action.startsWith("orbit") && b.metrics.paintOps === 0, value: `${b.camera.action}, ${b.metrics.paintOps} paint ops`})},
  )
  await scenario(
    "modes/scheme-restore",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      if (!(await openMode("viewer:color", COLORS, () => !!viewerTest.viewer().colors.prep))) throw new Error("Colors didn't open on the holder")
      await page.evaluate(() => viewerTest.push("viewer:color", {on: false}))
      await settle()
      const out = {}
      for (const button of ["middle", "right"]) {
        const c0 = await cam()
        await mouseDrag([env.cx - 60, env.cy - 40], [env.cx + 60, env.cy + 40], {button})
        await settle()
        out[button] = action(c0, await cam())
      }
      const c = await page.evaluate(() => ({scheme: viewerTest.viewer().controls.scheme ?? null, enabled: viewerTest.viewer().controls.enabled}))
      return {synthetic: false, metrics: {...out, ...c}}
    },
    {criteria: ["P1-40"], threshold: "after Colors closes, middle and right drags pan", check: b => ({pass: b.metrics.middle === "pan" && b.metrics.right === "pan", value: `middle ${b.metrics.middle}, right ${b.metrics.right}, scheme ${b.metrics.scheme}`})},
  )
  await scenario(
    "modes/texture-touch-empty",
    ["phone"],
    NO_TOUCH,
    async () => {
      if (!(await openMode("viewer:texture", TEXTURE, () => !!viewerTest.viewer().texture.tool()))) throw new Error("Texture didn't take a tool")
      const at = await page.evaluate(() => nav.emptyAt())
      const n = await pushMark()
      const c0 = await cam()
      await touch([line(at, [at[0] + across(at, 100), at[1]], 10)])
      await settle()
      const c1 = await cam()
      return {synthetic: TOUCH, params: {at}, camera: camera(c0, c1), metrics: {orbited: !still(c0, c1), paintPushes: await pushed(n, "viewer:texture_paint")}}
    },
    {criteria: ["P1-40"], threshold: "with a Texture tool, one finger on empty space paints and doesn't orbit", check: b => ({pass: !b.metrics.orbited, value: `${b.camera.action}, ${b.metrics.paintPushes} paint pushes`})},
  )
  await scenario(
    "modes/colors-quick-drag",
    ["phone"],
    NO_TOUCH,
    async () => {
      if (!(await openMode("viewer:color", COLORS, () => !!viewerTest.viewer().colors.prep))) throw new Error("Colors didn't open on the holder")
      const sp = await findSurface({id: "holder"})
      const ops0 = await paintOps()
      const c0 = await cam()
      // 12 px in the first 48 ms, well inside the 120 ms hold, then on to 100 px.
      const dx = across(sp.at, 100)
      await page.evaluate(
        async ([at, dx]) => {
          const p = nav.pointer(...at)
          const s = Math.sign(dx)
          for (const [ms, x] of [[16, 4], [16, 8], [16, 12]]) {
            await new Promise(resolve => setTimeout(resolve, ms))
            p.move(at[0] + s * x, at[1])
          }
          for (let i = 1; i <= 8; i++) {
            await viewerTest.frame()
            p.move(at[0] + s * (12 + 11 * i), at[1])
          }
          p.up(at[0] + s * 100, at[1])
        },
        [sp.at, dx],
      )
      await page.waitForTimeout(300)
      await settle()
      const c1 = await cam()
      return {synthetic: TOUCH, params: {at: sp}, camera: camera(c0, c1), metrics: {paintOps: (await paintOps()) - ops0}}
    },
    {criteria: ["P1-40"], threshold: "in Colors, a finger moving 8 px within 120 ms orbits with 0 paint ops", check: b => ({pass: b.camera.action.startsWith("orbit") && b.metrics.paintOps === 0, value: `${b.camera.action}, ${b.metrics.paintOps} paint ops`})},
  )
  // A tap that lands during a coast stops it and does nothing else.
  await scenario(
    "touch/coast-stop-tap",
    ["phone"],
    NO_TOUCH,
    async () => {
      const out = {}
      for (const mode of ["default", "colors", "split"]) {
        await open()
        if (mode === "colors" && !(await openMode("viewer:color", COLORS, () => !!viewerTest.viewer().colors.prep))) {
          out[mode] = {error: "Colors didn't open"}
          continue
        }
        if (mode === "split" && !(await openMode("viewer:curve_split", SPLIT, () => !!viewerTest.viewer().split.prep))) {
          out[mode] = {error: "Curve split didn't open"}
          continue
        }
        const sp = await findSurface({id: "holder"})
        const from = await page.evaluate(() => nav.emptyAt())
        const sel0 = await selected()
        const ops0 = await paintOps()
        const n = await pushMark()
        const run = await page.evaluate(
          async ([from, tapAt]) => {
            const p = nav.pointer(...from)
            const dx = from[0] + 150 < innerWidth - 20 ? 1 : -1
            for (let i = 1; i <= 6; i++) {
              await new Promise(resolve => setTimeout(resolve, 8))
              p.move(from[0] + dx * 25 * i, from[1])
            }
            p.up(from[0] + dx * 150, from[1])
            await viewerTest.frame()
            const k0 = nav.camKey()
            await viewerTest.frame()
            const coasting = nav.camKey() !== k0
            nav.frames.start()
            nav.frames.mark()
            await nav.tapAt(...tapAt)
            await new Promise(resolve => setTimeout(resolve, 500))
            return {coasting, ...nav.frames.stop()}
          },
          [from, sp.at],
        )
        out[mode] = {coasting: run.coasting, movingFramesAfterTap: run.movingFramesAfter, selectionChanged: (await selected()) !== sel0, paintOps: (await paintOps()) - ops0, marks: await pushed(n, "viewer:curve_split_mark")}
      }
      return {synthetic: "a synthetic flick, then a synthetic tap on the holder", metrics: out}
    },
    {
      criteria: ["P3-08"],
      threshold: "a tap during a coast: 0 selection changes, 0 paint ops, 0 marks; the coast stops in ≤ 1 frame",
      check: b => {
        const runs = Object.entries(b.metrics)
        const judged = runs.filter(([, x]) => !x.error && x.coasting)
        const ok = x => !x.selectionChanged && x.paintOps === 0 && x.marks === 0 && x.movingFramesAfterTap <= 1
        const value = runs.map(([k, x]) => (x.error ? `${k}: ${x.error}` : `${k}: ${x.coasting ? "" : "no coast, "}${x.movingFramesAfterTap} frames, ${x.selectionChanged ? "selected" : "kept"}, ${x.paintOps} paint, ${x.marks} marks`)).join("; ")
        // The flick must leave a coast for the tap to stop, in every mode.
        if (judged.some(([, x]) => !ok(x))) return {pass: false, value}
        return {pass: judged.length === runs.length, value, reason: judged.length === runs.length ? undefined : "no coast was running when the tap landed, or the mode didn't open"}
      },
    },
  )
  // Print mode and the guide page on a touch flick only, and only on one still fast at release.
  // `dir` fixes the flick's direction (1: to the right, the page before) where only one way
  // has a page to turn to.
  const flicks = async (count, setup, {dir: fixed = null} = {}) => {
    const out = {}
    const px = env.touchPx90
    for (const [name, type, profile] of [
      ["slowing-touch-drag", "touch", "slow"],
      ["touch-flick", "touch", "fast"],
      ["mouse-flick", "mouse", "fast"],
    ]) {
      await setup()
      const at = await page.evaluate(() => nav.emptyAt())
      const dir = fixed ?? Math.sign(across(at, 150))
      const n = await pushMark()
      await page.evaluate(
        async ([at, dir, type, profile, px]) => {
          const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))
          const p = nav.pointer(...at, {type})
          // The finger's travel over time, [ms, px]. slow: 90° of turn, most of it fast, the
          // last 96 ms at 0.125 px/ms; fast: 0.8 px/ms to release. Each move goes where the
          // plan has the finger at the real time, and past the end the finger keeps the last
          // speed: a late timer (Firefox's run 15 ms steps 21 ms apart) would otherwise
          // release the 0.8 px/ms flick at 0.56.
          const plan = profile === "slow" ? [[0, 0], [200, px - 12], [296, px]] : [[0, 0], [150, 120]]
          const xAt = t => {
            let i = 1
            while (i < plan.length - 1 && t > plan[i][0]) i++
            const [[t0, x0], [t1, x1]] = [plan[i - 1], plan[i]]
            return x0 + ((x1 - x0) * (t - t0)) / (t1 - t0)
          }
          const start = performance.now()
          let x = 0
          for (let t = 0; t < plan[plan.length - 1][0]; ) {
            await sleep(16)
            t = performance.now() - start
            x = xAt(t)
            p.move(at[0] + dir * x, at[1])
          }
          p.up(at[0] + dir * x, at[1])
        },
        [at, dir, type, profile, px],
      )
      await page.waitForTimeout(300)
      out[name] = await pushed(n, count)
    }
    return out
  }
  const flickJudge = {
    criteria: ["P3-12"],
    threshold: "a 90° touch drag that slows below 0.3 px/ms before release keeps the page; a 0.8 px/ms touch flick pages; a mouse flick never pages",
    check: b => {
      const m = b.metrics
      return {pass: m["slowing-touch-drag"] === 0 && m["touch-flick"] >= 1 && m["mouse-flick"] === 0, value: `slowing drag ${m["slowing-touch-drag"]}, touch flick ${m["touch-flick"]}, mouse flick ${m["mouse-flick"]} page turns`}
    },
  }
  await scenario(
    "modes/print-flick",
    BOTH,
    "",
    async () => {
      const layout = await page.evaluate(async () => {
        const res = await fetch("fixtures/plates-layout.json", {cache: "no-store"})
        return res.ok ? res.json() : null
      })
      if (!layout) return {metrics: null, missing: "fixtures/plates.json and plates-layout.json (make_fixtures.py)"}
      // On the last plate a flick to the right turns back a plate; emptyAt looks from the
      // left, so the flick has room there.
      const metrics = await flicks(
        "plates_pick",
        async () => {
          await open({scene: "plates", count: 5})
          await page.evaluate(l => viewerTest.push("viewer:plates", {...structuredClone(l), plate: l.plates.length}), layout)
          await page.waitForTimeout(1200)
          await settle()
        },
        {dir: 1},
      )
      return {synthetic: "synthetic touch and mouse pointers", metrics}
    },
    {...flickJudge, check: b => (b.metrics ? flickJudge.check(b) : {pass: null, reason: `missing ${b.missing}`})},
  )
  await scenario(
    "modes/guide-flick",
    BOTH,
    "",
    async () => {
      const metrics = await flicks("viewer:guide_tap", async () => {
        await open()
        await page.evaluate(() => viewerTest.push("viewer:guide", {on: true, step: 2, total: 3, title: "Hang the holder", shown: ["holder", "tape", "clip"], ghost: [], current: [], focus: ["holder"], highlight: []}))
        await page.waitForTimeout(500)
        await settle()
      })
      return {synthetic: "synthetic touch and mouse pointers", metrics}
    },
    flickJudge,
  )
  // A second tap on a gizmo handle is the handle's: no double-tap zoom.
  await scenario(
    "modes/gizmo-double-tap",
    ["phone"],
    NO_TOUCH,
    async () => {
      // The gizmo keeps its size on screen and a finger's handles are fat: at home they
      // cover the whole holder. Close up, the holder shows round them.
      const moves = await zoomToPart("holder", 0.8)
      await page.evaluate(() => {
        viewerTest.viewer().select("holder")
        viewerTest.viewer().tool("move")
      })
      await settle()
      const handles = await page.evaluate(() => viewerTest.hitMap(2, false))
      const handle = handles.X || handles.Y || handles.Z
      if (!handle) throw new Error("no gizmo handle on screen")
      // Two taps 14 px apart, inside the double-tap's 24 px: the first on the selected part
      // just off the handle (a tap on empty space or another part would move the selection
      // and the gizmo with it), the second 6 px inside the handle's edge. The edge is found
      // by walking out from the handle's deepest point, which lies more than 24 px inside it.
      const spots = await page.evaluate(([x, y]) => {
        const v = viewerTest.viewer()
        const t = v.transform
        const r = v.renderer.domElement.getBoundingClientRect()
        const type = v.pointerType
        v.pointerType = "touch"
        const axisAt = p => {
          t.pointerHover({x: ((p[0] - r.left) / r.width) * 2 - 1, y: -((p[1] - r.top) / r.height) * 2 + 1, button: 0})
          return t.axis
        }
        const onPart = p => document.elementFromPoint(...p) === v.renderer.domElement && axisAt(p) === null && v.pickAt(...p)[0]?.entry.id === v.state.selected
        let found = null
        for (let i = 0; i < 32 && !found; i++) {
          const a = (i / 32) * 2 * Math.PI
          const at = d => [x + d * Math.cos(a), y + d * Math.sin(a)]
          let edge = 0
          while (edge < 300 && axisAt(at(edge + 2)) !== null) edge += 2
          const [second, first] = [at(Math.max(0, edge - 6)), at(edge + 8)]
          if (axisAt(second) !== null && onPart(first)) found = {first, second}
        }
        t.axis = null
        v.pointerType = type
        return found
      }, handle.at)
      if (!spots) throw new Error("no spot on the part within 14 px of a handle's edge")
      const {first, second} = spots
      const c0 = await cam()
      const res = await page.evaluate(
        async ([first, at]) => {
          const v = viewerTest.viewer()
          const e = v.objects.get(v.state.selected)
          const before = e.group.matrix.elements.slice(12, 15)
          await nav.tapAt(...first)
          await new Promise(resolve => setTimeout(resolve, 100))
          const p = nav.pointer(...at)
          const grabbed = v.transform.dragging
          for (let i = 1; i <= 6; i++) {
            await viewerTest.frame()
            p.move(at[0] + 7 * i, at[1])
          }
          p.up(at[0] + 42, at[1])
          await viewerTest.frame()
          const after = e.group.matrix.elements.slice(12, 15)
          return {grabbed, objectMovedMm: Math.hypot(...after.map((x, i) => x - before[i]))}
        },
        [first, second],
      )
      await page.waitForTimeout(400)
      await settle()
      const c1 = await cam()
      return {synthetic: "synthetic touch pointers", params: {setup: `holder zoomed to 80% of the short side (${moves} moves)`, handle: handle.at, first, second}, camera: camera(c0, c1), metrics: {...res, zoomed: !approx(c1.eff / c0.eff, 1, 0.002)}}
    },
    {criteria: ["P3-13"], threshold: "a second tap on a handle: no zoom; the handle drag wins", check: b => ({pass: !b.metrics.zoomed && b.metrics.grabbed && b.metrics.objectMovedMm > 0.1, value: `${b.metrics.zoomed ? "zoomed" : "no zoom"}, ${b.metrics.grabbed ? "handle grabbed" : "handle missed"}, object moved ${r(b.metrics.objectMovedMm, 1)} mm`})},
  )

  // ================= perf, snapshot and real-phone traces.
  // Pick cost on a generated 1M-triangle part: the press's own handling (pointerdown, where
  // the spec picks) and a plain pickAt.
  await scenario(
    "perf/pick-1m",
    BOTH,
    "",
    async () => {
      const made = await page.evaluate(async () => {
        const n = 708
        const size = 200
        const tris = 2 * n * n
        const buf = new ArrayBuffer(84 + 50 * tris)
        const dv = new DataView(buf)
        dv.setUint32(80, tris, true)
        let o = 84
        const z = (i, j) => 30 + 8 * Math.sin(i * 0.07) * Math.cos(j * 0.05)
        const put = (i, j) => {
          dv.setFloat32(o, (i / n - 0.5) * size, true)
          dv.setFloat32(o + 4, (j / n - 0.5) * size, true)
          dv.setFloat32(o + 8, z(i, j), true)
          o += 12
        }
        for (let i = 0; i < n; i++) {
          for (let j = 0; j < n; j++) {
            for (const tri of [[[i, j], [i + 1, j], [i + 1, j + 1]], [[i, j], [i + 1, j + 1], [i, j + 1]]]) {
              o += 12
              for (const [a, b] of tri) put(a, b)
              o += 2
            }
          }
        }
        const url = `${URL.createObjectURL(new Blob([buf]))}#.stl`
        viewerTest.push("viewer:scene", {version: 1, objects: [{id: "big", name: "1M triangles", role: "part", visible: true, parent: null, url, matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1], bbox: {min: [-100, -100, 22], max: [100, 100, 38], size: [200, 200, 16]}}], collisions: []})
        return tris
      })
      await page.waitForFunction(() => viewerTest.viewer().state.count === 1 && !viewerTest.viewer().state.loading, null, {timeout: 120000})
      await page.evaluate(() => viewerTest.viewer().fit(undefined, undefined, {animate: false}))
      await settle()
      const times = await page.evaluate(async type => {
        const v = viewerTest.viewer()
        const R = v.renderer.domElement.getBoundingClientRect()
        const pts = []
        for (const fx of [0.35, 0.45, 0.5, 0.55, 0.65]) for (const fy of [0.4, 0.5, 0.6]) pts.push([R.left + fx * R.width, R.top + fy * R.height])
        const down = []
        const pick = []
        let hits = 0
        for (const [x, y] of pts) {
          let t = performance.now()
          hits += v.pickAt(x, y).length ? 1 : 0
          pick.push(performance.now() - t)
          t = performance.now()
          const p = nav.pointer(x, y, {type})
          down.push(performance.now() - t)
          p.cancel(x, y)
          await viewerTest.frame()
          await new Promise(resolve => setTimeout(resolve, 40))
        }
        const median = a => [...a].sort((x, y) => x - y)[Math.floor(a.length / 2)]
        return {presses: pts.length, hits, pointerdownMs: Math.round(median(down) * 100) / 100, pickAtMs: Math.round(median(pick) * 100) / 100, firstPickAtMs: Math.round(pick[0] * 100) / 100}
      }, phone ? "touch" : "mouse")
      return {synthetic: "synthetic presses on a generated STL; emulated phones run on this machine's CPU", params: {triangles: made}, metrics: times}
    },
    {
      criteria: ["P1-41"],
      threshold: "median pick at pointerdown ≤ 8 ms phone, ≤ 4 ms desktop (the press's handling and a plain pickAt)",
      check: b => {
        const limit = phone ? 8 : 4
        const m = b.metrics
        return {pass: m.hits > 0 && m.pointerdownMs <= limit && m.pickAtMs <= limit, value: `pointerdown ${m.pointerdownMs} ms, pickAt ${m.pickAtMs} ms`}
      },
    },
  )
  await scenario(
    "snapshot/zoom",
    ["desktop"],
    NO_TRACKPAD,
    async () => {
      const sp = await findSurface()
      await page.mouse.move(...sp.at)
      for (let i = 0; i < 30; i++) await page.mouse.wheel(0, -100)
      await settle()
      const out = await page.evaluate(() => {
        const v = viewerTest.viewer()
        const s = v.snapshot()
        return {snapshotZoom: s.camera.zoom ?? null, cameraZoom: v.camera.zoom}
      })
      return {synthetic: false, metrics: out}
    },
    {criteria: ["P1-42"], threshold: "snapshot().camera.zoom equals camera.zoom (the view_note half is a mix test)", check: b => ({pass: b.metrics.snapshotZoom !== null && Math.abs(b.metrics.snapshotZoom - b.metrics.cameraZoom) < 1e-3, value: `snapshot ${b.metrics.snapshotZoom}, camera ${b.metrics.cameraZoom}`})},
  )
  // Real iPhone touch traces, each with the gesture it records (nav-trace.html's `expect`).
  const EXPECT = {
    orbit: c => c.action.startsWith("orbit"),
    pan: c => c.action === "pan",
    pinch: c => c.action.includes("zoom"),
    twist: c => Math.abs(c.delta.az) > 0.5 && Math.abs(c.delta.el) < 0.5,
    "double-tap": c => c.delta.effRatio < 0.9 && !c.action.includes("orbit"),
    "double-tap-drag": c => c.action === "zoom",
    "two-finger-tap": c => c.delta.effRatio > 1.5,
    "double-tap-empty": (c, f) => f.fitted,
    "flick-tap": (c, f) => !f.selectionChanged,
    none: c => c.action === "none",
  }
  await scenario(
    "trace-replay/touch",
    ["phone"],
    NO_TOUCH,
    async () => {
      const list = await traces("touch-traces")
      const out = []
      for (const {name, trace} of list) {
        await open()
        const c0 = await cam()
        const sel0 = await selected()
        await page.evaluate(t => nav.replay(t), trace)
        await page.waitForTimeout(700)
        await settle()
        const c1 = await cam()
        const facts = {fitted: await page.evaluate(() => nav.fitted()), selectionChanged: (await selected()) !== sel0}
        const cm = camera(c0, c1)
        const expect = trace.expect ?? null
        out.push({name, expect, action: cm.action, delta: cm.delta, ...facts, ok: expect && EXPECT[expect] ? EXPECT[expect](cm, facts) : null})
      }
      return {synthetic: "recorded touch pointers dispatched on the canvas with their gaps", params: {traces: list.length}, metrics: {traces: out}}
    },
    {
      criteria: ["P3-14"],
      threshold: "100% of recorded traces replay correctly; 12/12 iPhone checklist items pass (by hand)",
      check: b => {
        const t = b.metrics.traces
        const judged = t.filter(x => x.ok !== null)
        const value = `${judged.filter(x => x.ok).length}/${judged.length} traces as recorded${t.length > judged.length ? `, ${t.length - judged.length} without an expected gesture` : ""}`
        if (judged.some(x => !x.ok)) return {pass: false, value}
        return {pass: null, value, reason: t.length ? "the 12-item iPhone checklist is done by hand" : "no traces in touch-traces/ yet (record them with nav-trace.html); the checklist is done by hand"}
      },
    },
  )

  // No regressions: the other checks and the unit tests run on their own, so this line only
  // names them for the report.
  const others = "regressions/other-checks"
  if (!only.length || only.some(p => others.startsWith(p))) {
    emit(others, {
      criteria: ["P1-43"],
      threshold: "touch-check.js (pinch on effective distance), coloring-check.js (scheme assertion), plates-check.js, curve-split-check.js, curve-split-drag-check.js, selection-check.js and make viewer-unit all pass",
      pass: null,
      reason: "judged outside nav-check: make viewer-check for each check (its header names the device), and make viewer-unit",
    })
  }

  return lines.join("\n")
}
