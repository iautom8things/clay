import * as THREE from "three"
import {decomposeFrames, fromRowMajor, sampleFrames} from "../viewer/helpers.js"

const close = (a, b) => a?.length === b?.length && a.every((n, i) => Number.isFinite(n) && Math.abs(n - b[i]) < 0.0002)
const finite = value => typeof value === "number" ? Number.isFinite(value) : Array.isArray(value) ? value.every(finite) : value && typeof value === "object" ? Object.values(value).every(finite) : true
const matrix = value => Array.isArray(value) && value.length === 16 && value.every(Number.isFinite) && close(value.slice(12), [0, 0, 0, 1]) && Math.abs(fromRowMajor(value).determinant() - 1) < 0.001
const vector = value => Array.isArray(value) && value.length === 3 && value.every(Number.isFinite)
const ordered = times => Array.isArray(times) && times.length > 0 && times[0] === 0 && times.at(-1) === 1 && times.every((t, i) => Number.isFinite(t) && (i === 0 || t > times[i - 1]))
const rowMajor = m => m.clone().transpose().toArray()
const identity = row => JSON.stringify([row.h, row.url, row.matrix, row.frames, row.times, row.instances, row.ghost])
const digest = async bytes => [...new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))].map(n => n.toString(16).padStart(2, "0")).join("")

// Transient draw poses. No replay writes row matrices, base matrices or motion state.
export class CheckReplay {
  constructor(viewer, {now = () => performance.now(), reduced = () => viewer.reduceMotion?.matches, identity: scope = () => this.scope || {}} = {}) {
    Object.assign(this, {viewer, now, reduced, scopeIdentity: scope})
    viewer.stage.checkReplay = this
    this.epoch = 0
    this.active = null
    this.abort = new AbortController()
    if (globalThis.document) document.addEventListener("click", event => {
      const button = event.target.closest?.("[data-check-replay]")
      if (!button) return
      let target
      try { target = JSON.parse(button.dataset.checkReplay) } catch { return }
      this.viewer.onCameraInput?.()
      this.load(target)
    }, {signal: this.abort.signal})
  }

  update(state) {
    if (this.scope && ["project_id", "turn_id", "feed_id"].some(k => state[k] !== this.scope[k])) this.clear()
    this.scope = state
  }

  owned(url, project) {
    if (!url || !project) return false
    const parsed = new URL(url, globalThis.location?.href || "http://localhost/")
    return parsed.origin === new URL(globalThis.location?.href || "http://localhost/").origin &&
      parsed.pathname.startsWith(`/files/${encodeURIComponent(project)}/`) && !/%2f|%5c|%2e/i.test(parsed.pathname)
  }

  // A click in Checks explains a replay it cannot show. An automatic load (`quiet`) from a
  // live cue or a recorded step shows nothing instead. `scope` names a recorded stage.
  async load(target, {quiet = false, scope = this.scopeIdentity()} = {}) {
    this.clear()
    const epoch = this.epoch
    const refuse = () => quiet ? false : this.unknown()
    if (target?.project !== scope.project_id || target.feed !== scope.feed_id || !this.owned(target.url, scope.project_id)) return refuse()
    const feed = this.viewer.feed
    const snapshots = new Map(feed.objects.list().map(e => [e.id, identity(e.row)]))
    const controller = this.fetchAbort = new AbortController()
    try {
      const response = await fetch(target.url, {credentials: "same-origin", signal: controller.signal})
      if (!response.ok) throw new Error("Missing check")
      const bytes = await response.arrayBuffer()
      const hash = target.h || new URL(target.url, globalThis.location?.href || "http://localhost/").pathname.match(/([a-f0-9]{64})\.json$/)?.[1]
      if (!hash || await digest(bytes) !== hash) throw new Error("Changed check")
      let data = JSON.parse(new TextDecoder().decode(bytes))
      if (target.object && data.version === 1 && !data.kind) data = {
        version: 1, state: "measured", kind: "printability",
        objects: [{id: target.object, h: data.mesh_h}], facet_mask: data,
      }
      if (epoch !== this.epoch || feed !== this.viewer.feed) return false
      for (const e of feed.objects.list()) if (snapshots.get(e.id) !== identity(e.row)) throw new Error("Changed geometry")
      const collisions = new Map()
      for (const pair of data.pairs || []) if (pair.status === "interferes") {
        if (!this.owned(pair.collision?.url, scope.project_id)) throw new Error("Missing collision")
        const resource = await feed.objects.resource(pair.collision.url)
        if (resource?.key?.split(":").at(-1) !== pair.collision.h) throw new Error("Changed collision")
        collisions.set(pair, resource)
      }
      if (epoch !== this.epoch || feed !== this.viewer.feed) return false
      return this.play(data, {feed, snapshots, collisions, pair: target.pair, printTransform: target.print_transform, quiet})
    } catch (error) {
      if (epoch === this.epoch && error.name !== "AbortError") return refuse()
      return false
    }
  }

  validate(data, feed, expected = {}) {
    if (!data || data.version !== 1 || data.state !== "measured" || !finite(data) || !data.objects?.length || this.viewer.state.loading) return false
    if (new Set(data.objects.map(o => o.id)).size !== data.objects.length) return false
    for (const obj of data.objects) {
      const e = feed.objects.get(obj.id)
      if (!e || e.row.ghost || !obj.h || e.row.h !== obj.h || e.resource?.key?.split(":").at(-1) !== obj.h) return false
      const frames = obj.frames || obj.copies
      if (data.kind !== "printability" && (!frames?.length || !frames.every(matrix) || !close(frames[0], rowMajor(e.base)))) return false
      if (obj.copies) {
        const copies = (e.row.instances || [rowMajor(new THREE.Matrix4())]).map(m => rowMajor(e.base.clone().multiply(fromRowMajor(m))))
        if (copies.length !== obj.copies.length || !copies.every((m, i) => close(m, obj.copies[i]))) return false
      }
      const checked = data.kind === "fit" ? {times: data.times, matrices: obj.frames} : data.frames?.[obj.id]
      if (data.kind !== "printability" && !this.matchMotion(e, checked)) return false
    }
    if (data.kind === "fit") {
      return ordered(data.times) && Array.isArray(data.joints) && Array.isArray(data.pairs) && data.pairs.length > 0 && data.pairs.every(p => {
        const ids = [p.other, p.part]
        return ids.every(id => data.objects.some(o => o.id === id)) && ["ok", "tight", "interferes"].includes(p.status) &&
          Number.isFinite(p.worst_t) && p.worst_t >= 0 && p.worst_t <= 1 &&
          Object.keys(p.worst_frames || {}).length === 2 && ids.every(id => matrix(p.worst_frames[id]) && close(p.worst_frames[id], this.sample(data.objects.find(o => o.id === id).frames, data.times, p.worst_t))) &&
          (p.status !== "interferes" || !!p.collision?.h && expected.collisions?.get(p)?.key?.split(":").at(-1) === p.collision.h)
      })
    }
    if (data.kind === "assembly") return data.sequence?.ok === true && Array.isArray(data.joints) && data.sequence.steps?.length > 0 && data.sequence.steps.every(step =>
      step.objects?.length && step.objects.every(id => data.objects.some(o => o.id === id)) &&
      Number.isFinite(step.distance_mm) && step.distance_mm >= 0 && (step.distance_mm === 0 || vector(step.direction) ||
        step.path && Number.isFinite(step.path.from_t) && step.path.from_t >= 0 && step.path.from_t <= 1 && step.objects.every(id => data.frames?.[id])) &&
      (!step.then || vector(step.then.direction) && Number.isFinite(step.then.distance_mm) && step.then.distance_mm >= 0))
    if (data.kind !== "printability" || data.objects.length !== 1) return false
    const mask = data.facet_mask, e = feed.objects.get(data.objects[0].id), count = e.resource.geometry.attributes.position.count / 3
    if (!mask || mask.mesh_h !== e.row.h || mask.facet_count !== count || !matrix(mask.print_transform) || !vector(mask.rotate) || !Array.isArray(mask.facets) || new Set(mask.facets).size !== mask.facets.length ||
      mask.normals?.length !== mask.facets.length || mask.angles_deg?.length !== mask.facets.length ||
      expected.printTransform && !close(mask.print_transform, expected.printTransform)) return false
    const rotation = new THREE.Matrix4().makeRotationFromEuler(new THREE.Euler(...mask.rotate.map(n => THREE.MathUtils.degToRad(n)), "ZYX"))
    const checkedRotation = fromRowMajor(mask.print_transform).clone().setPosition(0, 0, 0)
    if (!close(rowMajor(rotation), rowMajor(checkedRotation))) return false
    return mask.facets.every((f, i) => Number.isInteger(f) && f >= 0 && f < count && vector(mask.normals[i]) &&
      Math.abs(new THREE.Vector3(...mask.normals[i]).length() - 1) < 0.0001 && Number.isFinite(mask.angles_deg[i]) && mask.angles_deg[i] >= 0 && mask.angles_deg[i] <= 90 &&
      Math.abs(Math.sin(THREE.MathUtils.degToRad(mask.angles_deg[i])) + mask.normals[i][2]) < 0.0001)
  }

  matchMotion(entry, checked) {
    if (!checked) return !entry.frames
    const frames = checked.matrices
    if (!frames?.length || !frames.every(matrix)) return false
    if (frames.length === 1) return !entry.frames && close(frames[0], rowMajor(entry.base))
    if (!ordered(checked.times) || frames.length !== checked.times.length || !entry.frames) return false
    const times = [...new Set([...checked.times, ...(entry.row.times || [])])]
    return times.every(t => {
      const current = new THREE.Matrix4()
      sampleFrames(entry.frames, t, current, entry.times)
      return close(rowMajor(current), this.sample(frames, checked.times, t))
    })
  }
  sample(frames, times, t) {
    if (frames.length === 1) return frames[0]
    const out = new THREE.Matrix4()
    sampleFrames(decomposeFrames(frames), t, out, times)
    return rowMajor(out)
  }

  play(data, {feed = this.viewer.feed, snapshots = new Map(feed.objects.list().map(e => [e.id, identity(e.row)])), ...options} = {}) {
    this.clear()
    if (!this.validate(data, feed, options)) return options.quiet ? false : this.unknown()
    const pair = data.kind === "fit" ? data.pairs.find(p => options.pair === `${p.other}__${p.part}`) || data.pairs.find(p => p.status === "interferes") || data.pairs[0] : null
    const active = this.active = {data, feed, snapshots, pair, start: this.now(), overlays: []}
    if (pair?.status === "interferes") {
      const resource = options.collisions.get(pair)
      const material = new THREE.MeshBasicMaterial({color: feed.theme.fail, transparent: true, opacity: 0.7, depthTest: false, depthWrite: false, clippingPlanes: [feed.plane]})
      const mesh = new THREE.Mesh(resource.geometry, material)
      mesh.raycast = () => {}
      mesh.renderOrder = 60001
      mesh.visible = false
      const contour = new THREE.LineSegments(resource.edges, new THREE.LineBasicMaterial({color: feed.theme.label || 0xffffff, depthTest: false, clippingPlanes: [feed.plane]}))
      mesh.add(contour)
      active.overlays.push(mesh)
      feed.scene.add(mesh)
    }
    if (data.kind === "printability") {
      this.mask(active)
      // The mask holds until dismissed after a click. During a turn it steps aside for the next step.
      if (options.quiet) this.holdTimer = setTimeout(() => { if (this.active === active) this.clear() }, 3000)
    }
    const label = data.kind === "fit" ? pair.status === "ok" ? "Checked fit · no collision" : pair.status === "tight" ? "Checked fit · tight" : "Checked fit · collision at worst pose" : data.kind === "assembly" ? "Measured assembly order" : `Print orientation · overhang up to ${data.facet_mask.angles_deg.reduce((max, n) => Math.max(max, n), 0).toFixed(0)}°`
    this.label(label)
    this.viewer.requestRender()
    return true
  }

  mask(active) {
    const {data, feed} = active, e = feed.objects.get(data.objects[0].id), source = e.resource.geometry.attributes.position
    const positions = new Float32Array(data.facet_mask.facets.length * 9)
    data.facet_mask.facets.forEach((f, i) => { for (let j = 0; j < 3; j++) positions.set([source.getX(f * 3 + j), source.getY(f * 3 + j), source.getZ(f * 3 + j)], i * 9 + j * 3) })
    const geometry = new THREE.BufferGeometry().setAttribute("position", new THREE.BufferAttribute(positions, 3))
    const amber = feed.theme.warn || globalThis.getComputedStyle?.(document.documentElement).getPropertyValue("--k-warn").trim()
    const mesh = new THREE.Mesh(geometry, new THREE.MeshBasicMaterial({color: amber, side: THREE.DoubleSide, transparent: true, opacity: 0.75, depthWrite: false, polygonOffset: true, polygonOffsetFactor: -2, polygonOffsetUnits: -2}))
    const edges = new THREE.LineSegments(new THREE.EdgesGeometry(geometry), new THREE.LineBasicMaterial({color: feed.theme.label || 0xffffff}))
    mesh.add(edges)
    mesh.matrixAutoUpdate = false
    mesh.matrix.copy(fromRowMajor(data.facet_mask.print_transform))
    mesh.raycast = () => {}
    active.overlays.push(mesh)
    active.maskGeometry = geometry
    active.maskEdges = edges.geometry
    feed.scene.add(mesh)
  }

  valid(active) {
    return active.feed === this.viewer.feed && !this.viewer.state.loading && [...active.snapshots].every(([id, value]) => identity(active.feed.objects.get(id)?.row || {}) === value)
  }
  moving(feed) { return !!this.active && this.active.feed === feed && !this.reduced() && this.active.data.kind !== "printability" }
  before(feed, now = this.now()) {
    this.placeLabel()
    const a = this.active
    if (!a || a.feed !== feed) return
    // The geometry moved on, so the replay ends. It is not an error to report.
    if (!this.valid(a)) { this.clear({redraw: false}); return }
    const still = this.reduced(), age = now - a.start
    const duration = a.data.kind === "fit" ? 1500 : a.data.kind === "assembly" ? a.data.sequence.steps.length * 700 : Infinity
    if (!still && age >= duration) { this.clear({redraw: false}); return }
    a.drawn = true
    const saved = []
    const hidden = feed.objects.list("collision").map(e => [e.group, e.group.visible])
    for (const [group] of hidden) group.visible = false
    const pose = (id, m) => {
      const e = feed.objects.get(id)
      saved.push([e.group, e.group.matrix.clone()])
      e.group.matrix.copy(fromRowMajor(m))
      e.group.matrixWorldNeedsUpdate = true
    }
    if (a.data.kind === "fit") {
      const holdAt = 600 * a.pair.worst_t
      const worst = still || age >= holdAt && age < holdAt + 300
      const t = still || worst ? a.pair.worst_t : age < holdAt ? age / 600 : age < 900 ? (age - 300) / 600 : Math.max(0, 1 - (age - 900) / 600)
      for (const obj of a.data.objects) pose(obj.id, worst && a.pair.worst_frames[obj.id] || this.sample(obj.frames, a.data.times, t))
      for (const mesh of a.overlays) mesh.visible = worst
      this.lastPose = {t, worst, matrices: Object.fromEntries(a.data.objects.map(o => [o.id, rowMajor(feed.objects.get(o.id).group.matrix)]))}
    } else if (a.data.kind === "assembly") {
      const steps = a.data.sequence.steps
      const step = still ? steps.find(step => step.distance_mm > 0 || step.path) || steps.at(-1) : steps[Math.min(steps.length - 1, Math.floor(age / 700))]
      const k = still ? 1 : 1 - Math.abs((age % 700) / 350 - 1)
      for (const obj of a.data.objects) {
        let m = fromRowMajor(obj.copies[0])
        if (step.objects.includes(obj.id)) {
          if (step.path && a.data.frames[obj.id]) m = fromRowMajor(this.sample(a.data.frames[obj.id].matrices, a.data.frames[obj.id].times, step.path.from_t * k))
          else if (vector(step.direction)) {
            const first = step.then ? Math.max(0, 2 * k - 1) : k
            const shift = new THREE.Vector3(...step.direction).multiplyScalar(-step.distance_mm * first)
            // Separation reverses the measured insertion stages, then settle retraces them.
            if (step.then) shift.addScaledVector(new THREE.Vector3(...step.then.direction), -step.then.distance_mm * Math.min(1, 2 * k))
            m.premultiply(new THREE.Matrix4().makeTranslation(shift))
          }
        }
        pose(obj.id, rowMajor(m))
      }
      this.lastPose = {step: step.n, separation: k}
    } else pose(a.data.objects[0].id, a.data.facet_mask.print_transform)
    return () => {
      for (const [group, m] of saved) { group.matrix.copy(m); group.matrixWorldNeedsUpdate = true; group.updateWorldMatrix(true, true) }
      for (const [group, visible] of hidden) group.visible = visible
    }
  }

  label(text) {
    if (!globalThis.document || !this.viewer.root) return
    this.hud?.remove()
    this.hud = document.createElement("div")
    this.hud.id = `${this.viewer.root.id}-check-replay`
    this.hud.className = "k-badge"
    this.hud.setAttribute("role", "status")
    Object.assign(this.hud.style, {position: "absolute", left: "var(--k-gutter)", bottom: "calc(2 * var(--k-control) + 2 * var(--k-gutter))", maxWidth: "calc(100% - 2 * var(--k-gutter))", height: "auto", padding: "var(--k-gap)", whiteSpace: "normal", flexWrap: "wrap", background: "var(--k-glass-strong)", color: "var(--k-label)", borderRadius: "var(--k-r-control)", boxShadow: "var(--k-glass-edge)", zIndex: "2"})
    this.hud.append(document.createTextNode(text))
    const close = document.createElement("button")
    close.className = "k-btn k-btn-plain"
    close.textContent = "Back to model"
    close.addEventListener("click", () => this.clear())
    this.hud.append(close)
    const dock = this.viewer.root.querySelector(".cv-dock")
    if (dock) {
      Object.assign(this.hud.style, {position: "relative", left: "auto", bottom: "auto", maxWidth: "100%"})
      dock.prepend(this.hud)
    } else this.viewer.root.append(this.hud)
    this.placeLabel()
  }
  placeLabel() {
    if (!this.hud || !globalThis.document || this.hud.parentElement?.classList.contains("cv-dock")) return
    const caption = document.getElementById("studio-caption")?.getBoundingClientRect()
    const root = this.viewer.root.getBoundingClientRect()
    const safe = this.viewer.freeRect?.()
    const inset = safe ? root.height * (1 + safe.cy - safe.h) / 2 : 0
    if (!safe && !caption?.height) return
    this.hud.style.bottom = `calc(${Math.max(inset, caption?.height ? root.bottom - caption.top : 0)}px + var(--k-gutter))`
  }
  unknown() { this.label("Check unavailable for this geometry. Run it again."); return false }
  clear({redraw = true} = {}) {
    const drawn = this.active?.drawn
    this.epoch++
    this.fetchAbort?.abort()
    clearTimeout(this.holdTimer)
    for (const mesh of this.active?.overlays || []) {
      mesh.removeFromParent()
      mesh.traverse(o => o.material?.dispose())
    }
    this.active?.maskGeometry?.dispose()
    this.active?.maskEdges?.dispose()
    this.active = null
    this.lastPose = null
    this.hud?.remove()
    this.hud = null
    if (redraw && drawn) this.viewer.requestRender()
  }
  destroy() { this.clear({redraw: false}); this.abort.abort() }
}
