import * as THREE from "three"

const vec3 = a => Array.isArray(a) && a.length === 3 && a.every(Number.isFinite) ? new THREE.Vector3(a[0], a[1], a[2]) : null
const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v))
const NOTE_LABELS = {measurement: "Measure", decision: "Decision", assumption: "Assumed", problem: "Problem"}
// A note card keeps a reading width wherever its anchor lands, and scrolls past its height cap.
const NOTE_WIDTH = 320, NOTE_MAX_HEIGHT = 220, NOTE_MIN_HEIGHT = 72, NOTE_GAP = 12, NOTE_STACK = 8, EDGE = 12
const overlap = (a, b) =>
  Math.max(0, Math.min(a.x + a.w, b.x + b.w) - Math.max(a.x, b.x)) * Math.max(0, Math.min(a.y + a.h, b.y + b.h) - Math.max(a.y, b.y))

// Where a note card goes: above and right of its anchor, flipped to whichever side
// has room, then clamped inside `bounds` so it never runs under the header or panel.
// Off what is already `placed` (cards and stage chrome), it takes that spot or one just
// below or above a placed box, whichever covers least (weighted), the nearest on a tie.
function placeNote(anchor, size, bounds, placed) {
  let x = anchor.x + NOTE_GAP
  if (x + size.w > bounds.right && anchor.x - NOTE_GAP - size.w >= bounds.left) x = anchor.x - NOTE_GAP - size.w
  let y = anchor.y - NOTE_GAP - size.h
  if (y < bounds.top && anchor.y + NOTE_GAP + size.h <= bounds.bottom) y = anchor.y + NOTE_GAP
  x = clamp(x, bounds.left, bounds.right - size.w)
  y = clamp(y, bounds.top, bounds.bottom - size.h)
  const at = top => ({x, y: top, w: size.w, h: size.h})
  const cost = top => placed.reduce((sum, box) => sum + overlap(at(top), box) * (box.weight || 1), 0)
  let best = {top: y, cost: cost(y)}
  for (const box of placed) {
    for (const top of [box.y + box.h + NOTE_STACK, box.y - NOTE_STACK - size.h]) {
      if (top < bounds.top || top + size.h > bounds.bottom) continue
      const c = cost(top)
      if (c < best.cost || (c === best.cost && Math.abs(top - y) < Math.abs(best.top - y))) best = {top, cost: c}
    }
  }
  return at(best.top)
}

// 3D stage overlays for live agent watching: measurement dimension lines + mm badges,
// anchored violet agent note callouts, and the Agent View indicator when `look` runs.
export class StageOverlays {
  constructor(viewer, {now = () => performance.now()} = {}) {
    this.viewer = viewer
    this.now = now
    this.state = {}
    this.measures = []
    this.notes = []
    this.lookPill = null
    this.lookUntil = 0
    this.group = new THREE.Group()
    this.group.name = "studio-overlays"
    this.viewer?.scene?.add(this.group)
    this.dom = typeof document !== "undefined" && typeof document.createElement === "function"
    if (this.dom) {
      this.layer = document.createElement("div")
      this.layer.className = "studio-overlays"
      this.layer.setAttribute("aria-live", "polite")
      this.viewer?.root?.append(this.layer)
      this.lookEl = document.createElement("div")
      this.lookEl.id = "studio-agent-view"
      this.lookEl.className = "studio-agent-view"
      this.lookEl.hidden = true
      this.lookEl.innerHTML = `<span class="studio-agent-view-dot" aria-hidden="true"></span><span class="studio-agent-view-text"></span>`
      this.viewer?.root?.append(this.lookEl)
    }
  }

  update(state = {}) {
    const boundary = state.project_id !== this.state.project_id || state.turn_id !== this.state.turn_id
    const feedChanged = state.feed_id !== this.state.feed_id
    this.state = state
    if (boundary || !state.running) {
      this.clear()
      return
    }
    if (feedChanged) this.syncVisibility()
  }

  cue(cue) {
    if (!cue || !this.state.running) return
    if (cue.project_id && cue.project_id !== this.state.project_id) return
    if (cue.turn_id && cue.turn_id !== this.state.turn_id) return
    if (cue.kind === "measure") this.addMeasure(cue)
    else if (cue.kind === "note") this.addNote(cue)
    else if (cue.kind === "look") this.showLook(cue)
  }

  addMeasure(cue) {
    if (!this.dom) return
    const res = cue.result || {}
    const a = vec3(res.a), b = vec3(res.b)
    const min = vec3(res.min), max = vec3(res.max)
    if (!a && !min) return
    const tone = res.tone || "agent"
    const color = this.colorFor(tone)
    const obj = new THREE.Group()
    obj.userData.feed = cue.feed_id
    const lineMat = new THREE.LineBasicMaterial({color, depthTest: false, transparent: true, opacity: 0.95})
    const dotGeo = new THREE.SphereGeometry(0.9, 10, 10)
    const dotMat = new THREE.MeshBasicMaterial({color, depthTest: false, transparent: true, opacity: 0.95})

    let anchor
    if (res.kind === "object" && min && max) {
      // Draw crisp L-shaped 3-axis dimension edges along the bounding box.
      const pts = [
        min, new THREE.Vector3(max.x, min.y, min.z),
        min, new THREE.Vector3(min.x, max.y, min.z),
        min, new THREE.Vector3(min.x, min.y, max.z),
      ]
      const line = new THREE.LineSegments(new THREE.BufferGeometry().setFromPoints(pts), lineMat)
      line.renderOrder = 100010
      obj.add(line)
      for (const p of [min, new THREE.Vector3(max.x, min.y, min.z), new THREE.Vector3(min.x, max.y, min.z), new THREE.Vector3(min.x, min.y, max.z)]) {
        const dot = new THREE.Mesh(dotGeo, dotMat)
        dot.position.copy(p)
        dot.renderOrder = 100011
        obj.add(dot)
      }
      anchor = new THREE.Vector3((min.x + max.x) / 2, min.y, max.z)
    } else if (a && b) {
      const line = new THREE.Line(new THREE.BufferGeometry().setFromPoints([a, b]), lineMat)
      line.renderOrder = 100010
      obj.add(line)
      for (const p of [a, b]) {
        const dot = new THREE.Mesh(dotGeo, dotMat)
        dot.position.copy(p)
        dot.renderOrder = 100011
        obj.add(dot)
      }
      anchor = a.clone().add(b).multiplyScalar(0.5)
    } else {
      lineMat.dispose(); dotGeo.dispose(); dotMat.dispose()
      return
    }

    this.group.add(obj)
    const el = document.createElement("div")
    el.className = "studio-measure-badge"
    el.dataset.tone = tone
    el.textContent = res.label || (Number.isFinite(res.mm) ? `${res.mm} mm` : "Measured")
    this.layer.append(el)
    const entry = {
      feed: cue.feed_id,
      obj,
      el,
      anchor,
      expires: this.now() + 20_000,
      dispose: () => {
        this.group.remove(obj)
        obj.traverse(o => { o.geometry?.dispose?.(); o.material?.dispose?.() })
        el.remove()
      },
    }
    this.measures.push(entry)
    while (this.measures.length > 3) this.measures.shift().dispose()
    this.syncVisibility()
    this.viewer?.requestRender?.()
  }

  addNote(cue) {
    if (!this.dom) return
    const res = cue.result || {}
    const text = typeof res.text === "string" ? res.text.trim() : ""
    if (!text) return
    const anchor = res.anchor || {}
    const objectId = anchor.object || (Array.isArray(cue.targets) && cue.targets[0]) || null
    if (!objectId) return
    const point = vec3(anchor.point)
    const kind = res.note || "decision"
    const el = document.createElement("div")
    el.className = "studio-note-callout"
    el.dataset.kind = kind
    el.dataset.object = objectId
    const dot = document.createElement("i")
    dot.className = "studio-note-dot"
    const box = document.createElement("div")
    box.className = "studio-note-box"
    const badge = document.createElement("span")
    badge.className = "studio-note-kind"
    badge.textContent = NOTE_LABELS[kind] || "Note"
    const body = document.createElement("p")
    body.className = "studio-note-text"
    body.textContent = text
    const close = document.createElement("button")
    close.type = "button"
    close.className = "studio-note-close"
    close.setAttribute("aria-label", "Dismiss note")
    close.textContent = "×"
    const head = document.createElement("div")
    head.className = "studio-note-head"
    head.append(badge, close)
    box.append(head, body)
    el.append(dot, box)
    this.layer.append(el)

    // Replace an existing note on the exact same object+kind so notes stay tidy.
    const idx = this.notes.findIndex(n => n.feed === cue.feed_id && n.objectId === objectId && n.kind === kind)
    if (idx >= 0) this.notes.splice(idx, 1)[0].dispose()

    const entry = {
      feed: cue.feed_id,
      objectId,
      point,
      kind,
      el,
      dot,
      box,
      dispose: () => el.remove(),
    }
    close.addEventListener("click", () => {
      const i = this.notes.indexOf(entry)
      if (i >= 0) this.notes.splice(i, 1)
      entry.dispose()
    })
    this.notes.push(entry)
    while (this.notes.length > 4) this.notes.shift().dispose()
    this.syncVisibility()
    this.viewer?.requestRender?.()
  }

  showLook(cue) {
    if (!this.lookEl) return
    const label = cue.result?.label || "Inspecting view"
    const span = this.lookEl.querySelector(".studio-agent-view-text")
    if (span) span.textContent = `Agent view · ${label}`
    this.lookEl.hidden = false
    this.lookUntil = this.now() + 4500
    clearTimeout(this.lookTimer)
    this.lookTimer = setTimeout(() => { this.lookEl.hidden = true }, 4500)
  }

  colorFor(tone) {
    const theme = this.viewer?.theme
    if (tone === "fail") return (theme?.fail || new THREE.Color("#d33a3c")).clone()
    if (tone === "pass") return new THREE.Color(getComputedStyle(document.documentElement).getPropertyValue("--k-pass").trim() || "#228f61")
    return (theme?.agent || new THREE.Color("#834cd4")).clone()
  }

  syncVisibility() {
    const feed = this.state.feed_id
    for (const m of this.measures) {
      const show = !feed || m.feed === feed
      m.obj.visible = show
      m.el.hidden = !show
    }
    for (const n of this.notes) n.el.hidden = !(!feed || n.feed === feed)
  }

  render() {
    const stage = this.viewer?.stage
    if (!stage?.view || !this.viewer?.root) return
    const now = this.now()
    // Expire old measurements cleanly.
    for (let i = this.measures.length - 1; i >= 0; i--) {
      if (now > this.measures[i].expires) {
        this.measures[i].dispose()
        this.measures.splice(i, 1)
      }
    }
    if (this.lookUntil && now > this.lookUntil) {
      this.lookEl.hidden = true
      this.lookUntil = 0
    }
    if (!this.measures.length && !this.notes.length) return
    const view = stage.view
    const canvasRect = stage.renderer.domElement.getBoundingClientRect()
    const rootRect = this.viewer.root.getBoundingClientRect()
    if (!canvasRect.width || !canvasRect.height) return
    const feed = this.state.feed_id
    const project = world => {
      const p = world.clone().project(view.camera)
      if (p.z < -1 || p.z > 1) return null
      const sx = view.rect.x + (p.x + 1) / 2 * view.rect.w
      const sy = stage.height - view.rect.y - (p.y + 1) / 2 * view.rect.h
      const x = canvasRect.left - rootRect.left + sx * canvasRect.width / stage.width
      const y = canvasRect.top - rootRect.top + sy * canvasRect.height / stage.height
      if (x < -40 || y < -40 || x > rootRect.width + 40 || y > rootRect.height + 40) return null
      return {x: clamp(x, 12, rootRect.width - 12), y: clamp(y, 12, rootRect.height - 12)}
    }

    // Keep measure endpoint spheres crisp regardless of zoom.
    const camPos = view.camera.position
    for (const m of this.measures) {
      const visible = (!feed || m.feed === feed) && !stage.multicam?.round
      m.obj.visible = visible
      if (!visible) { m.el.hidden = true; continue }
      const d = camPos.distanceTo(m.anchor)
      const s = Math.max(0.4, d * 0.009)
      m.obj.traverse(o => { if (o.isMesh) o.scale.setScalar(s) })
      const pos = project(m.anchor)
      if (!pos) { m.el.hidden = true; continue }
      m.el.hidden = false
      m.el.style.transform = `translate(${Math.round(pos.x)}px, ${Math.round(pos.y)}px) translate(-50%, -130%)`
    }

    const shown = []
    for (const n of this.notes) {
      const visible = (!feed || n.feed === feed) && !stage.multicam?.round
      if (!visible) { n.el.hidden = true; continue }
      const entry = this.viewer.objects?.get(n.objectId)
      if (!entry) { n.el.hidden = true; continue }
      let world
      if (n.point) {
        world = n.point.clone().applyMatrix4(entry.group.matrixWorld)
      } else {
        const box = this.viewer.objects.worldBox(entry)
        if (!box || box.isEmpty()) { n.el.hidden = true; continue }
        const center = box.getCenter(new THREE.Vector3())
        world = new THREE.Vector3(center.x, center.y, box.max.z)
      }
      const pos = project(world)
      if (!pos) { n.el.hidden = true; continue }
      shown.push({n, pos})
    }
    if (!shown.length) return

    // Shown notes share the free height, so on a phone's short stage they can all fit.
    const bounds = this.noteBounds(rootRect)
    const width = Math.round(Math.min(NOTE_WIDTH, Math.max(0, bounds.right - bounds.left)))
    const room = (bounds.bottom - bounds.top - NOTE_STACK * (shown.length - 1)) / shown.length
    const maxHeight = Math.round(Math.max(NOTE_MIN_HEIGHT, Math.min(NOTE_MAX_HEIGHT, room)))
    const fit = `${width}x${maxHeight}`
    // The view cube, the gizmo and the stage's other chrome count as boxes already placed.
    const placed = (this.viewer.ui?.obstacles?.() || []).map(el => {
      const r = el.getBoundingClientRect()
      return {x: r.left - rootRect.left, y: r.top - rootRect.top, w: r.width, h: r.height}
    })
    for (const {n, pos} of shown) {
      n.el.hidden = false
      if (n.fit !== fit) {
        n.box.style.width = `${width}px`
        n.box.style.maxHeight = `${maxHeight}px`
        n.fit = fit
      }
      const at = placeNote(pos, {w: n.box.offsetWidth || width, h: n.box.offsetHeight}, bounds, placed)
      // Covering another note costs more than covering chrome.
      placed.push({...at, weight: 2})
      n.dot.style.transform = `translate(${Math.round(pos.x)}px, ${Math.round(pos.y)}px)`
      n.box.style.transform = `translate(${Math.round(at.x)}px, ${Math.round(at.y)}px)`
    }
  }

  // The free stage a note card keeps inside, in px from the viewer's top left: clear
  // of the shell's header, panel and sheet, the chips along the top and the tool dock.
  noteBounds(rootRect) {
    const ui = this.viewer.ui
    const inset = ui?.insets?.() || {t: 0, r: 0, b: 0, l: 0}
    const bounds = {left: inset.l + EDGE, top: inset.t + EDGE, right: rootRect.width - inset.r - EDGE, bottom: rootRect.height - inset.b - EDGE}
    for (const el of ui?.fixedTop?.() || []) bounds.top = Math.max(bounds.top, el.getBoundingClientRect().bottom - rootRect.top + EDGE)
    for (const el of ui?.fixedBottom?.() || []) bounds.bottom = Math.min(bounds.bottom, el.getBoundingClientRect().top - rootRect.top - EDGE)
    return bounds
  }

  clear() {
    while (this.measures.length) this.measures.pop().dispose()
    while (this.notes.length) this.notes.pop().dispose()
    clearTimeout(this.lookTimer)
    if (this.lookEl) this.lookEl.hidden = true
    this.lookUntil = 0
    this.viewer?.requestRender?.()
  }

  destroy() {
    this.clear()
    this.group.removeFromParent()
    this.layer?.remove()
    this.lookEl?.remove()
  }
}
