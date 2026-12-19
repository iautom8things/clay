import * as THREE from "three"

const vector = a => Array.isArray(a) && a.length === 3 && a.every(n => Number.isFinite(n) && Math.abs(n) <= 10000)
const vec = a => new THREE.Vector3(...a)

export function validateSheet(sheet) {
  if (sheet?.version !== 1 || !Number.isFinite(sheet.scale_px_per_mm) || sheet.scale_px_per_mm <= 0 ||
      !Array.isArray(sheet.views) || !sheet.views.length || sheet.views.length > 4) throw new Error("Invalid sheet")
  for (const view of sheet.views) {
    if (!vector(view.origin) || !vector(view.plane?.u) || !vector(view.plane?.v) ||
        Math.abs(vec(view.plane.u).length() - 1) > 1e-6 || Math.abs(vec(view.plane.v).length() - 1) > 1e-6 ||
        Math.abs(vec(view.plane.u).dot(vec(view.plane.v))) > 1e-6 ||
        !Array.isArray(view.crop) || view.crop.length !== 4 || !view.crop.every(Number.isFinite) ||
        view.crop[0] < 0 || view.crop[1] < 0 || view.crop[2] <= 0 || view.crop[2] > 1200 || view.crop[3] <= 0 || view.crop[3] > 2400 ||
        !Array.isArray(view.pixel_origin) || view.pixel_origin.length !== 2 || !view.pixel_origin.every(Number.isFinite) ||
        view.body_bounds != null && (!Array.isArray(view.body_bounds) || view.body_bounds.length !== 4 || !view.body_bounds.every(Number.isFinite))) throw new Error("Invalid sheet placement")
  }
  return sheet
}

// Compare the drawing's body, never its annotations or swept clearance envelope.
export function registration(view, box, matrix = new THREE.Matrix4()) {
  const bounds = view.body_bounds
  if (!bounds || box.isEmpty()) return {ok: false}
  const u = vec(view.plane.u), v = vec(view.plane.v), origin = vec(view.origin), normal = u.clone().cross(v)
  const depths = []
  const points = []
  for (const x of [box.min.x, box.max.x]) for (const y of [box.min.y, box.max.y]) for (const z of [box.min.z, box.max.z]) {
    const p = new THREE.Vector3(x, y, z).applyMatrix4(matrix).sub(origin)
    points.push([p.dot(u), p.dot(v)])
    depths.push(p.dot(normal))
  }
  const actual = [Math.min(...points.map(p => p[0])), Math.min(...points.map(p => p[1])), Math.max(...points.map(p => p[0])), Math.max(...points.map(p => p[1]))]
  const faces = [Math.min(...depths), Math.max(...depths)]
  const nearest = faces.reduce((a, b) => Math.abs(a) <= Math.abs(b) ? a : b)
  // A view drawn through the middle of the part (a centred side view) is still that part's
  // view. Its pane stands at the far face, behind the part from the side its labels face.
  const through = Math.abs(nearest) > 3 && faces[0] <= 0 && faces[1] >= 0
  const depth = through ? faces[0] : nearest
  const error = Math.max(through ? 0 : Math.abs(nearest), ...actual.map((n, i) => Math.abs(n - bounds[i])))
  const relative = Math.max(...[0, 1].map(i => {
    const expected = bounds[i + 2] - bounds[i]
    return expected > 0 ? Math.abs(actual[i + 2] - actual[i] - expected) / expected : Infinity
  }))
  const offset = u.multiplyScalar((actual[0] + actual[2] - bounds[0] - bounds[2]) / 2)
    .add(v.multiplyScalar((actual[1] + actual[3] - bounds[1] - bounds[3]) / 2)).addScaledVector(normal, depth)
  return {ok: error <= 3 + 1e-9 && relative <= 0.05 + 1e-9, error, relative, offset}
}

// A fixture, a probe or a small second part is not what the sheet drew. Only a part of
// about the drawn size can settle the sheet, or prove that it differs.
const SUBJECT = 0.25
const drawable = row => row.role == null || row.role === "part"

// The loaded part the sheet registers to, or the closest part of the drawn size that
// disagrees with it. Null while nothing on stage is the drawn part.
export function choose(views, entries) {
  let best = null
  for (const entry of entries) {
    if (!drawable(entry.row)) continue
    const matches = views.map(v => registration(v, entry.box, entry.group.matrix))
    if (matches.some(m => !(m.relative <= SUBJECT))) continue
    const ok = matches.every(m => m.ok), error = Math.max(...matches.map(m => m.error))
    if (!best || ok && !best.ok || ok === best.ok && error < best.error) best = {entry, matches, ok, error}
  }
  return best
}

// The feed's own sheet, or the turn's latest: a sheet drawn on Main stays up while the
// stage follows the same turn's draft.
export function shown(records, feed) {
  const own = records.get(feed)
  if (own?.data) return own
  let latest = null
  for (const record of records.values()) if (record.data && (!latest || record.seq > latest.seq)) latest = record
  return latest
}

function ownedURL(value) {
  const url = new URL(value, location.href)
  if (url.origin !== location.origin || !/^\/(files|project-assets)\//.test(url.pathname)) throw new Error("Invalid sheet URL")
  return url.href
}

function roundedRectPath(ctx, x, y, w, h, r) {
  const radius = Math.min(r, w / 2, h / 2)
  ctx.beginPath()
  ctx.moveTo(x + radius, y)
  ctx.arcTo(x + w, y, x + w, y + h, radius)
  ctx.arcTo(x + w, y + h, x, y + h, radius)
  ctx.arcTo(x, y + h, x, y, radius)
  ctx.arcTo(x, y, x + w, y, radius)
  ctx.closePath()
}

function alphaKeyBlueprint(image, sx, sy, sw, sh, {annotations = [], frameGlass = false, tint = null, boost = 1} = {}) {
  const w = Math.ceil(sw), h = Math.ceil(sh)
  const canvas = document.createElement("canvas")
  canvas.width = w
  canvas.height = h
  const context = canvas.getContext("2d")
  context.drawImage(image, sx, sy, sw, sh, 0, 0, sw, sh)
  for (const label of annotations) {
    const [left, top, right, bottom] = label.box
    context.clearRect(left - sx, top - sy, right - left, bottom - top)
  }
  const pixels = context.getImageData(0, 0, w, h)
  const tr = tint ? Math.round(tint.r * 255) : 255
  const tg = tint ? Math.round(tint.g * 255) : 255
  const tb = tint ? Math.round(tint.b * 255) : 255
  let minX = w, minY = h, maxX = -1, maxY = -1
  for (let i = 0; i < pixels.data.length; i += 4) {
    const rawAlpha = 1 - Math.min(pixels.data[i], pixels.data[i + 1], pixels.data[i + 2]) / 255
    // Drop faint background/fill washes so only crisp linework draws on the glass box.
    const alpha = rawAlpha < 0.09 ? 0 : rawAlpha
    const outA = Math.min(255, Math.round(pixels.data[i + 3] * alpha * boost))
    pixels.data[i + 3] = outA
    pixels.data[i] = tr
    pixels.data[i + 1] = tg
    pixels.data[i + 2] = tb
    if (frameGlass && outA > 18) {
      const px = (i >> 2) % w
      const py = (i >> 2) / w | 0
      if (px < minX) minX = px
      if (py < minY) minY = py
      if (px > maxX) maxX = px
      if (py > maxY) maxY = py
    }
  }
  context.putImageData(pixels, 0, 0)
  if (frameGlass && w > 12 && h > 12 && maxX >= minX && maxY >= minY) {
    context.save()
    context.globalCompositeOperation = "destination-over"
    const pad = 12
    const gx = Math.max(1.5, minX - pad)
    const gy = Math.max(1.5, minY - pad)
    const gw = Math.min(w - 1.5, maxX + pad) - gx
    const gh = Math.min(h - 1.5, maxY + pad) - gy
    if (gw > 10 && gh > 10) {
      const radius = Math.min(14, Math.max(6, Math.min(gw, gh) * 0.05))
      roundedRectPath(context, gx, gy, gw, gh, radius)
      context.fillStyle = "rgba(255, 255, 255, 0.03)"
      context.fill()
      context.lineWidth = 1.5
      context.strokeStyle = "rgba(255, 255, 255, 0.30)"
      context.stroke()
    }
    context.restore()
  }
  return canvas
}

export class Sheets {
  constructor(viewer) {
    this.viewer = viewer
    viewer.sheets = this
    this.records = new Map()
    this.abort = new AbortController()
    this.state = {}
  }
  mountLink() {
    this.link = document.createElement("a")
    this.link.id = `${this.viewer.root.id}-drawing-zoom`
    this.link.className = "k-btn k-btn-plain studio-sheet-zoom"
    this.link.textContent = "Drawing · Zoom"
    this.link.target = "_blank"
    this.link.rel = "noopener"
    this.link.setAttribute("aria-label", "Open original dimensioned drawing to zoom")
    this.link.hidden = true
    this.viewer.root.append(this.link)
  }
  update(state) {
    if (state.project_id !== this.state.project_id || state.turn_id !== this.state.turn_id) this.clear()
    const changed = state.feed_id !== this.state.feed_id
    this.state = state
    if (changed) this.refresh()
  }
  cues(page) {
    const task = (this.queue || Promise.resolve()).then(() => this.ingest(page))
    this.queue = task.catch(() => {})
    return task
  }
  async ingest(page) {
    const scope = this.state, epoch = this.epoch
    if (!scope.running || page.project_id !== scope.project_id || page.turn_id !== scope.turn_id) return
    for (const cue of page.cues || []) {
      if (cue.project_id !== scope.project_id || cue.turn_id !== scope.turn_id) continue
      let record = this.records.get(cue.feed_id)
      if (this.epoch !== epoch || this.abort.signal.aborted) return
      if (record && (cue.generation < record.generation || cue.seq <= record.seq)) continue
      if (!record && cue.kind === "part_completed" && cue.result?.url && cue.result?.h && drawable(cue.result)) {
        // Parts landing in another feed of the turn can settle the turn's sheet. Feeds
        // count generations separately, so only the turn's sequence orders them.
        const host = shown(this.records, cue.feed_id)
        if (host) (host.candidates ||= new Map()).set(`${cue.feed_id}:${cue.result.id}`, cue.result)
        continue
      }
      if (cue.kind === "sheet" && cue.result?.sheet) {
        if (record) this.remove(record)
        record = {seq: cue.seq, generation: cue.generation, status: "loading"}
        this.records.set(cue.feed_id, record)
        try {
          const sheetURL = ownedURL(cue.result.sheet), imageURL = ownedURL(cue.result.image)
          const response = await fetch(sheetURL, {signal: this.abort.signal, credentials: "same-origin"})
          if (!response.ok) throw new Error("Drawing data unavailable")
          const data = validateSheet(await response.json())
          const image = new Image()
          image.src = imageURL
          await image.decode()
          if (this.records.get(cue.feed_id) !== record || this.abort.signal.aborted) continue
          Object.assign(record, {data, image, imageURL, status: "pending"})
        } catch (error) {
          if (error.name !== "AbortError") record.status = "unavailable"
        }
      } else if (record && cue.kind === "part_completed" && cue.result?.url && cue.result?.h && drawable(cue.result)) {
        // Only a published, successfully loaded STL can settle the drawing.
        record.candidates ||= new Map()
        record.candidates.set(`${cue.feed_id}:${cue.result.id}`, cue.result)
      }
      if (record) { record.seq = cue.seq; record.generation = cue.generation }
    }
    await this.viewer.feedCueQueue
    if (!this.abort.signal.aborted) this.refresh()
  }
  refresh() {
    const record = shown(this.records, this.state.feed_id)
    for (const r of this.records.values()) {
      if (r.group) r.group.visible = r === record && r.status !== "fallback"
      if (r.pane) r.pane.hidden = r !== record
    }
    if (this.link) this.link.hidden = !record?.data
    const empty = this.viewer.root?.querySelector?.(".cv-empty")
    if (empty) empty.style.display = record?.data ? "none" : ""
    if (!record?.data) return
    if (empty) empty.hidden = true
    if (!this.link) this.mountLink()
    this.link.hidden = false
    this.link.href = record.imageURL
    if (!record.group) this.build(record)
    // A sheet beside the stage returns to it when a later part of the turn agrees with it.
    if (!["pending", "fallback"].includes(record.status) || this.viewer.state.loading || this.viewer.state.error) return
    const entries = [...(record.candidates?.values() || [])].map(arrival =>
      this.viewer.objects.list().find(e => e.row.id === arrival.id && e.row.kind === "object" &&
        e.resource && !e.row.ghost && e.row.h === arrival.h && e.row.url === arrival.url)
    ).filter(Boolean)
    const choice = choose(record.data.views, entries)
    if (!choice) return
    const matches = choice.matches
    if (!choice.ok) {
      if (record.status === "fallback") return
      record.status = "fallback"
      record.group.visible = false
      this.fallback(record)
    } else {
      record.pane?.remove()
      record.pane = null
      record.group.visible = true
      record.status = "registering"
      const start = performance.now()
      const duration = this.viewer.reduceMotion?.matches ? 0 : 400
      const tick = now => {
        if (this.abort.signal.aborted || !record.group) return
        const t = duration ? Math.min(1, (now - start) / duration) : 1
        record.group.children.forEach((mesh, i) => {
          mesh.position.copy(mesh.userData.origin).addScaledVector(matches[i].offset, t)
          const baseOpacity = 0.40 - 0.16 * t
          mesh.userData.baseOpacity = baseOpacity
          mesh.material.opacity = baseOpacity
        })
        this.viewer.requestRender()
        if (t < 1) record.frame = requestAnimationFrame(tick)
        else { record.frame = null; record.status = "registered" }
      }
      tick(start)
    }
  }
  build(record) {
    const group = record.group = new THREE.Group()
    for (const view of record.data.views) {
      const [x, y, rawWidth, rawHeight] = view.crop, scale = record.data.scale_px_per_mm
      const w = Math.ceil(rawWidth), h = Math.ceil(rawHeight)
      if (x + rawWidth > record.image.width + 1 || y + rawHeight > record.image.height + 1) throw new Error("Sheet crop outside image")
      const u = vec(view.plane.u), v = vec(view.plane.v), n = u.clone().cross(v)
      const isSideGlass = Math.abs(n.z) < 0.5
      // Geometry stays in the plane. Front-facing labels face the reader.
      const canvas = alphaKeyBlueprint(record.image, x, y, rawWidth, rawHeight, {
        annotations: view.annotations || [],
        frameGlass: isSideGlass,
      })
      const texture = new THREE.CanvasTexture(canvas)
      texture.colorSpace = THREE.SRGBColorSpace
      const planeW = w / scale, planeH = h / scale
      const planeDiag = Math.hypot(planeW, planeH)
      const mesh = new THREE.Mesh(
        new THREE.PlaneGeometry(planeW, planeH),
        new THREE.MeshBasicMaterial({map: texture, side: THREE.DoubleSide, transparent: true, opacity: 0.40, depthWrite: false, polygonOffset: true, polygonOffsetFactor: -1}),
      )
      mesh.userData.baseOpacity = 0.40
      mesh.onBeforeRender = (_renderer, _scene, camera) => {
        mesh.material.color.copy(this.viewer.theme.agent)
        const base = mesh.userData.baseOpacity ?? 0.40
        // Fade the 3D glass plane cleanly when the camera zooms inside or close across
        // it (e.g. close-up look shots or a tiny reference part) so it never fills the viewport.
        if (camera && planeDiag > 0) {
          const center = mesh.getWorldPosition(new THREE.Vector3())
          const camDist = camera.position.distanceTo(center)
          const nearFade = Math.max(0, Math.min(1, (camDist / planeDiag - 0.55) / 0.55))
          mesh.material.opacity = base * nearFade
        } else {
          mesh.material.opacity = base
        }
      }
      mesh.quaternion.setFromRotationMatrix(new THREE.Matrix4().makeBasis(u, v, n))
      mesh.position.copy(vec(view.origin)).addScaledVector(u, (x + w / 2 - view.pixel_origin[0]) / scale)
        .addScaledVector(v, (view.pixel_origin[1] - y - h / 2) / scale)
      mesh.userData.origin = mesh.position.clone()
      for (const label of view.annotations || []) {
        const [left, top, right, bottom] = label.box
        const text = document.createElement("canvas")
        text.width = Math.ceil(right - left); text.height = Math.ceil(bottom - top)
        const ink = text.getContext("2d")
        const map = new THREE.CanvasTexture(text)
        map.colorSpace = THREE.SRGBColorSpace
        let palette
        const paint = () => {
          const theme = this.viewer.theme, key = theme.label + theme.surface.getStyle()
          if (palette === key) return
          palette = key
          ink.clearRect(0, 0, text.width, text.height)
          ink.fillStyle = theme.surface.getStyle()
          ink.fillRect(0, 0, text.width, text.height)
          ink.font = "40px system-ui"
          ink.textAlign = "center"; ink.textBaseline = "middle"
          ink.fillStyle = theme.label
          const lines = label.lines || [label.text]
          lines.forEach((line, i) => ink.fillText(line, text.width / 2, text.height / 2 + (i - (lines.length - 1) / 2) * 46))
          map.needsUpdate = true
        }
        paint()
        const sprite = new THREE.Sprite(new THREE.SpriteMaterial({map, sizeAttenuation: false, depthTest: true, depthWrite: false, alphaTest: 0.01}))
        sprite.userData.text = label.text
        sprite.position.set((label.point[0] - x - w / 2) / scale, (y + h / 2 - label.point[1]) / scale, 0)
        sprite.onBeforeRender = (_renderer, _scene, camera) => {
          paint()
          const normal = new THREE.Vector3(0, 0, 1).transformDirection(mesh.matrixWorld)
          const towardCamera = camera.position.clone().sub(mesh.getWorldPosition(new THREE.Vector3()))
          sprite.material.opacity = normal.dot(towardCamera) > 0 && mesh.material.opacity > 0.04 ? 1 : 0
          const pixels = Math.max(1, this.viewer.view.rect.h)
          const height = text.height * 16 / 40
          const size = 2 * height / (pixels * camera.projectionMatrix.elements[5])
          sprite.scale.set(size * text.width / text.height, size, 1)
          sprite.updateMatrixWorld(true)
        }
        mesh.add(sprite)
      }
      group.add(mesh)
    }
    this.viewer.scene.add(group)
    this.viewer.requestRender()
  }
  // With parts on stage, only a sheet that has not settled onto one widens the frame.
  box(settled = true) {
    const record = shown(this.records, this.state.feed_id), group = record?.group
    const box = new THREE.Box3()
    if (!group?.visible || !settled && !["pending", "registering"].includes(record.status)) return box
    group.updateWorldMatrix(true, true)
    // Plane crops include the sweep, leaders and dimension labels. Sprite bounds
    // depend on the camera, so only the measured planes contribute to framing.
    for (const mesh of group.children) {
      mesh.geometry.computeBoundingBox()
      box.union(mesh.geometry.boundingBox.clone().applyMatrix4(mesh.matrixWorld))
    }
    return box
  }
  fallback(record) {
    const image = record.pane = document.createElement("img")
    image.className = "studio-sheet-fallback"
    let src = record.imageURL
    try {
      if (record.image?.width > 0 && record.image?.height > 0) {
        const canvas = alphaKeyBlueprint(record.image, 0, 0, record.image.width, record.image.height, {
          tint: this.viewer.theme?.agent,
          boost: 1.5,
        })
        src = canvas.toDataURL("image/png")
      }
    } catch {
      src = record.imageURL
    }
    image.src = src
    image.alt = "Drawing differs from the first part. Open Drawing to zoom."
    Object.assign(image.style, {width: "30%", opacity: "0.3"})
    this.viewer.root.append(image)
    this.viewer.requestRender()
  }
  remove(record) {
    if (record.frame != null) cancelAnimationFrame(record.frame)
    record.pane?.remove()
    record.group?.removeFromParent()
    record.group?.traverse(mesh => { mesh.geometry?.dispose(); mesh.material?.map?.dispose(); mesh.material?.dispose() })
    record.group = null
  }
  clear() {
    this.epoch = (this.epoch || 0) + 1
    for (const r of this.records.values()) this.remove(r)
    this.records.clear()
    const empty = this.viewer.root?.querySelector?.(".cv-empty")
    if (empty) {
      empty.style.display = ""
      empty.hidden = this.viewer.state.hasContent || this.viewer.state.loading > 0
    }
    if (this.link) this.link.hidden = true
  }
  destroy() { this.abort.abort(); this.clear(); this.link?.remove() }
}
