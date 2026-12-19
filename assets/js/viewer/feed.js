import * as THREE from "three"
import {SceneObjects} from "./objects.js"
import {Presence} from "../studio/presence.js"
import {readTheme, restoreGPUResources, releaseShadowTargets, disposeObject} from "./helpers.js"

// A part cue replaces a row where it was. Moving it to the tail would change
// draw order and invalidate an otherwise unchanged feed.
export function withPart(manifest, row) {
  const objects = manifest.objects.slice()
  const i = objects.findIndex(o => o.id === row.id)
  objects[i < 0 ? objects.length : i] = row
  return {...manifest, objects}
}

// Main and resident feeds use the same world-space cut face placement.
export function placeSectionCaps(objects, box, axis, position) {
  if (box.isEmpty()) return
  const a = {x: 0, y: 1, z: 2}[axis], caps = objects.caps
  caps.position.copy(box.getCenter(new THREE.Vector3())).setComponent(a, position)
  caps.rotation.set(a === 1 ? Math.PI / 2 : 0, a === 0 ? Math.PI / 2 : 0, 0)
  const size = box.getSize(new THREE.Vector3()).length() * 1.5 + 10
  caps.scale.set(size, size, 1)
}

// Mutable scene state belongs to a feed, never to a renderer or shared resource.
export class Feed {
  constructor(callbacks = {}, theme = readTheme()) {
    this.state = {
      scene: false,
      hasContent: false,
      count: 0,
      movable: false,
      hasRef: false,
      refVisible: true,
      hasPhoto: false,
      photo: false,
      wireframe: false,
      section: false,
      sectionAxis: "z",
      sectionPos: 0,
      sectionFlip: false,
      sectionRange: null,
      measure: false,
      move: false,
      moveMode: "translate",
      moveNote: "",
      explode: false,
      explodeF: 0.5,
      motion: false,
      hasMotion: false,
      motionNews: false,
      t: 0,
      corners: [],
      playing: false,
      labels: false,
      bedVolume: false,
      printer: null,
      bedFit: null,
      canArrange: !!callbacks.onArrange,
      canQuickColor: !!callbacks.onQuickColor,
      dims: true,
      full: false,
      selected: null,
      selectedIds: [],
      selection: null,
      multiSelection: [],
      multiMovable: false,
      multiBooleanable: false,
      snapFace: false,
      snapFaceNote: "",
      selectionMovable: false,
      selectionHideable: true,
      selectionIsVolume: false,
      selectionCanFlatten: false,
      isolated: null,
      canHide: !!callbacks.onHide,
      canMove: !!callbacks.onMove,
      canEdit: !!(callbacks.onDuplicate || callbacks.onDropToBed || callbacks.onMirror),
      multicam: false,
      directed: false,
      canSurface: false,
      surface: false,
      canColor: false,
      colors: false,
      canSplit: false,
      split: false,
      texture: false,
      guide: false,
      measured: false,
      stepLabel: "",
      sizes: null,
      collisions: [],
      canSend: !!callbacks.onSnapshot,
      sending: false,
      loading: 0,
      rendering: false,
      undrawn: false,
      error: null,
      notice: null,
      noticeKind: null,
      hint: null,
      fitChip: false,
      reverseWheel: false,
    }
    this.scene = new THREE.Scene()
    this.plane = new THREE.Plane(new THREE.Vector3(0, 0, -1), 1e9)
    this.objects = new SceneObjects(this.scene, this.plane)
    this.presence = new Presence(this)
    this.theme = theme
    this.objects.setTheme(this.theme)
    this.legacy = {model: null, ref: null}
    this.manifest = null
    this.points = []
    this.playDir = 1
  }

  loseContext() {
    this.objects.arrivals.clear()
    this.presence.clear()
    // Remove Three's old dispose listeners while their context is still lost.
    // CPU attributes and images remain available for the restoration pass.
    releaseShadowTargets(this.scene)
    const geometries = new Set(this.gpuGeometries || []), materials = new Set(), textures = new Set()
    this.scene.traverse(object => {
      if (object.geometry) geometries.add(object.geometry)
      for (const material of [object.material, object.userData.ghost, object.userData.photo, object.customDepthMaterial, object.customDistanceMaterial].flat().filter(Boolean)) materials.add(material)
    })
    for (const material of materials) {
      for (const value of Object.values(material)) if (value?.isTexture) textures.add(value)
      for (const uniform of Object.values(material.uniforms || {})) if (uniform.value?.isTexture) textures.add(uniform.value)
      material.dispose()
    }
    for (const geometry of geometries) geometry.dispose()
    for (const texture of textures) texture.dispose()
  }

  restore() {
    // Keep mesh identities so active mode handles and in-flight generations stay valid.
    restoreGPUResources(this.scene)
  }

  setSection({axis = "z", position = 0, flip = false, on = true} = {}) {
    const normal = new THREE.Vector3()
    normal[axis] = (axis === "y" ? 1 : -1) * (flip ? -1 : 1)
    this.plane.set(normal, on ? -position * normal[axis] : 1e9)
    Object.assign(this.state, {section: on, sectionAxis: axis, sectionPos: position, sectionFlip: flip})
    this.objects.setStyle({section: on})
    this.ghosts?.setStyle({section: on})
    for (const objects of [this.objects, this.ghosts].filter(Boolean)) {
      const box = new THREE.Box3()
      for (const entry of objects.list()) box.union(objects.worldBox(entry))
      placeSectionCaps(objects, box, axis, position)
    }
    this.shadowDirty = true
  }

  comparisonKey() {
    return JSON.stringify(this.objects.list().map(e => [e.resource?.key, e.row]))
  }

  differences(main) {
    const identity = e => e && JSON.stringify([
      e.resource?.key || e.url, e.row.role, e.row.color, e.row.visible,
      e.row.matrix, e.row.instances, e.row.parent, e.row.frames, e.row.times, e.row.hardware,
      e.paintUrl, e.paintColors, e.marksUrl, e.row.marks?.color,
    ])
    const ids = new Set([...main.objects.list(), ...this.objects.list()].map(e => e.id))
    return new Set([...ids].filter(id => identity(main.objects.get(id)) !== identity(this.objects.get(id))))
  }

  dispose() {
    this.presence.clear()
    this.gpuAbort?.abort()
    this.pendingGPURelease?.()
    this.objects.dispose()
    this.ghosts?.dispose()
    if (this.releaseGPU) this.releaseGPU()
    else for (const geometry of this.gpuGeometries || []) geometry.dispose()
    this.gpuGeometries?.clear()
    for (const object of this.environment || []) disposeObject(object)
    releaseShadowTargets(this.scene)
    this.scene.clear()
    this.onDispose?.()
  }
}

// Manifests outlive residency. A view lease protects a feed from LRU eviction;
// eviction also invalidates a load that has not reached its commit yet.
export class FeedCache {
  constructor({create = () => new Feed(), load, bytes = () => ({cpuBytes: 0, gpuBytes: 0}),
    cpuLimit = 512 * 1024 ** 2, gpuLimit = cpuLimit} = {}) {
    Object.assign(this, {create, load, bytes, cpuLimit, gpuLimit})
    this.records = new Map()
    this.clock = 0
  }

  register(id, manifest, feed = null) {
    let record = this.records.get(id)
    if (!record) {
      record = {id, manifest, feed, refs: 0, generation: 0, used: ++this.clock}
      this.records.set(id, record)
    } else record.manifest = manifest
    return record
  }

  async acquire(id) {
    const record = this.records.get(id)
    if (!record) throw new Error(`Unknown feed: ${id}`)
    record.refs++
    record.used = ++this.clock
    let released = false
    const release = () => {
      if (released) return
      released = true
      record.refs--
      record.used = ++this.clock
    }
    try {
      await this.ensure(record)
      if (this.records.get(id) !== record || !record.feed) throw new DOMException('Feed evicted', 'AbortError')
      return {record, release}
    } catch (error) { release(); throw error }
  }

  ensure(record) {
    if (record.loading) return record.loading
    if (record.feed) return record.error ? this.reload(record) : Promise.resolve(record.feed)
    record.feed = this.create(record.id)
    return this.reload(record)
  }

  reload(record) {
    const generation = ++record.generation, feed = record.feed
    const valid = () => record.generation === generation && record.feed === feed
    const loading = Promise.resolve().then(() => this.load(record, valid)).then(() => {
      if (!valid()) throw new DOMException('Feed evicted', 'AbortError')
      record.error = null
      return feed
    }).catch(error => { if (valid()) record.error = error; throw error }).finally(() => { if (record.loading === loading) record.loading = null })
    record.loading = loading
    return loading
  }

  update(id, manifest) {
    const record = this.register(id, manifest)
    record.used = ++this.clock
    return record.feed ? this.reload(record) : Promise.resolve()
  }

  evict(record) {
    if (record.refs || !record.feed) return false
    record.generation++
    record.loading = null
    record.feed.dispose()
    record.feed = null
    return true
  }

  trim({cpuReserve = 0, gpuReserve = 0} = {}) {
    const fits = () => {
      const {cpuBytes, gpuBytes} = this.bytes()
      return cpuBytes + cpuReserve <= this.cpuLimit && gpuBytes + gpuReserve <= this.gpuLimit
    }
    for (const record of [...this.records.values()].sort((a, b) => a.used - b.used)) {
      if (fits()) return true
      this.evict(record)
    }
    return fits()
  }

  dispose() {
    for (const record of this.records.values()) {
      record.generation++
      record.feed?.dispose()
      record.feed = null
    }
    this.records.clear()
  }
}
