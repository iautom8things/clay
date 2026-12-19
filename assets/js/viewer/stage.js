import * as THREE from "three"
import {Multicam, gridRect} from "../studio/multicam.js"
import {attributeUploader, byteLength, buffers, LARGE_UPLOAD, uploadGeometry} from "./mesh_prepare.js"
import {Feed, FeedCache} from "./feed.js"
import {View} from "./view.js"
import {SceneObjects} from "./objects.js"
import {buildGrid, buildShadow} from "./helpers.js"
import {IDPicker} from "./id_pick.js"
import {meshStore} from "./mesh_store.js"

// The only WebGL owner. Viewer supplies the compatible mode/update pass.
export class Stage {
  constructor(root, {renderer, requestFrame = fn => requestAnimationFrame(fn), cancelFrame = id => cancelAnimationFrame(id)} = {}) {
    this.renderer = renderer || new THREE.WebGLRenderer({antialias: true, alpha: true, stencil: true})
    this.requestFrame = requestFrame
    this.cancelFrame = cancelFrame
    this.frame = null
    this.timer = null
    this.contextGeneration = 0
    this.uploads = new Map()
    this.drawnGeometries = new WeakSet()
    this.gpuBytes = 0
    this.uploadBytes = 0
    this.uploadedBytes = 0
    this.frames = 0
    this.callbacks = 0
    const r = this.renderer
    r.setPixelRatio(Math.min(globalThis.devicePixelRatio || 1, 2))
    r.localClippingEnabled = true
    r.setClearColor(0x000000, 0)
    r.toneMapping = THREE.NeutralToneMapping
    r.shadowMap.enabled = true
    r.shadowMap.type = THREE.PCFShadowMap
    r.shadowMap.autoUpdate = false
    r.autoClear = false
    r.domElement.tabIndex = 0
    r.domElement.setAttribute("aria-label", "Model view")
    root.prepend(r.domElement)
    this.onLost = event => {
      event.preventDefault()
      this.contextLost = true
      this.contextGeneration++
      this.checkReplay?.clear()
      this.view?.feed.objects.arrivals.clear()
      this.drawnGeometries = new WeakSet()
      this.cancel()
      this.clearUploads()
      this.picker?.dispose()
      this.picker = null
      this.suspend?.()
      for (const record of this.cache?.records.values() || []) {
        if (record.id === "main") continue
        record.generation++
        record.feed?.gpuAbort?.abort()
        record.feed?.loseContext()
      }
    }
    // Three registers first and reconstructs its GL caches before our retained data pass.
    this.onRestored = () => {
      if (this.destroyed) return
      this.restore?.()
      this.contextLost = false
      if ([...this.cache?.records.values() || []].some(r => r.id !== "main" && r.feed)) return this.restoreFeeds()
      const resources = [...this.view.feed.objects.entries.values()].map(e => e.resource)
      const needsUpload = resources.some(resource => [resource?.geometry, resource?.edges].some(g => g && byteLength(g.attributes) > LARGE_UPLOAD))
      this.clearUploads()
      if (!needsUpload) return this.requestRender()
      this.restoring = true
      this.prepareResources(resources, () => !this.destroyed && !this.contextLost)
        .finally(() => { this.restoring = false; this.requestRender() }).catch(error => console.error("[viewer] restore upload", error))
    }
    r.domElement.addEventListener("webglcontextlost", this.onLost)
    r.domElement.addEventListener("webglcontextrestored", this.onRestored)
  }

  bind(view, render, restore, suspend) {
    this.view = view
    this.render = render
    this.restore = restore
    this.suspend = suspend
    this.phone = globalThis.matchMedia?.("(pointer: coarse)").matches || false
    this.feedViews = new Map([["main", view]])
    this.visible = ["main"]
    this.cache = new FeedCache({
      create: id => this.createFeed(id),
      load: (record, valid) => {
        const task = (this.feedQueue || Promise.resolve()).then(() => valid() ? this.loadFeed(record, valid) : undefined)
        this.feedQueue = task.catch(() => {})
        return task
      },
      bytes: () => this.resources,
      cpuLimit: (this.phone ? 96 : 512) * 1e6,
      gpuLimit: (this.phone ? 128 : 512) * 1e6,
    })
    const main = this.cache.register("main", null, view.feed)
    main.refs = 1
    this.countAllocation = () => { if (globalThis.__studioPerf || globalThis.__clayPerf) this.resources }
    meshStore.observers.add(this.countAllocation)
    view.feed.id = "main"
    view.feed.objects.prepareResources = (resources, valid) => this.prepareResources(resources, valid)
    view.feed.objects.compileMaterials = () => this.renderer.compileAsync?.(view.feed.scene, view.camera)
    view.feed.objects.invalidate = () => this.requestRender()
    queueMicrotask(() => { if (!this.destroyed && globalThis.document) this.multicam = new Multicam(this) })
  }

  createFeed(id) {
    const feed = new Feed({}, this.view.feed.theme)
    feed.id = id
    feed.objects.invalidate = () => this.requestRender()
    feed.objects.leaseGPU = geometries => this.leaseGPU(geometries)
    feed.environment = []
    const view = new View(this.view.root, feed)
    // Camera-local key/fill lighting and feed-local shadow targets.
    for (const child of this.view.camera.children) view.camera.add(child.clone())
    for (const child of this.view.feed.scene.children) if (child.isLight) feed.scene.add(child.clone())
    feed.onDispose = () => {
      if (this.feedViews.get(id)?.feed === feed) this.feedViews.delete(id)
    }
    this.feedViews.set(id, view)
    return feed
  }

  async loadFeed(record, valid) {
    const feed = record.feed, manifest = record.manifest
    const rows = [...(manifest?.objects || []).map(o => ({...o, kind: "object"})),
      ...(manifest?.collisions || []).map(o => ({...o, kind: "collision", role: "collision"}))]
    feed.state.loading++
    let releaseReused
    try {
      const raw = await this.measure(record.manifest)
      // Reserve preparation/transfer working space before starting any worker.
      // Actual retained buffers are checked again before GPU allocation.
      if (!this.cache.trim({cpuReserve: raw * 8, gpuReserve: raw * 4 + 9e6})) throw new Error("These views exceed the memory budget. Open one feed or step through them.")
      if (!valid()) return
      const reusable = this.phone && !feed.objects.gpuOnly && this.gpuResources(rows)
      // Own reused buffers before applyGPU, trimming, or any upload can yield.
      if (reusable) releaseReused = feed.pendingGPURelease = this.leaseGPU(new Set(
        [...reusable.values()].flatMap(resource => [resource.geometry, resource.edges]).filter(Boolean)))
      const errors = reusable ? (feed.objects.applyGPU(rows, reusable), []) : await feed.objects.apply(rows)
      if (!valid() || errors === null) return
      if (errors.length) throw new Error(`Couldn't load ${errors.map(e => e.name).join(", ")}`)
      feed.manifest = manifest
      feed.objects.pose(feed.state.t, 0)
      feed.setSection({axis: feed.state.sectionAxis, position: feed.state.sectionPos, flip: feed.state.sectionFlip, on: feed.state.section})
      const box = new THREE.Box3()
      for (const entry of feed.objects.list()) box.union(feed.objects.worldBox(entry))
      if (!box.isEmpty()) {
        for (const object of feed.environment) { feed.scene.remove(object); object.traverse(o => { o.geometry?.dispose(); o.material?.dispose(); o.shadow?.map?.dispose() }) }
        feed.environment = [buildGrid(box, feed.theme.grid, feed.theme.gridAlpha), buildShadow(box, feed.theme)]
        feed.scene.add(...feed.environment)
      }
      feed.shadowDirty = true
      feed.state.hasContent = feed.objects.entries.size > 0
      feed.state.error = null
      this.enforceLimits()
      if (record.diff) await this.applyDiff(record, valid)
      this.enforceLimits()
      if (!valid()) return
      if (this.phone) await this.freezeFeed(feed, valid)
      else await this.prepareResources([...feed.objects.entries.values()].map(e => e.resource), valid)
      if (valid()) await this.renderer.compileAsync?.(feed.scene, this.feedViews.get(record.id).camera)
    } catch (error) {
      if (valid()) feed.state.error = error.message
      throw error
    } finally {
      releaseReused?.()
      if (feed.pendingGPURelease === releaseReused) feed.pendingGPURelease = null
      feed.state.loading--; this.requestRender()
    }
  }

  gpuResources(rows) {
    // Reuse only worker-verified identities. Paint/marks take the ordinary loader
    // so their facet films are built before CPU data is released.
    if (rows.some(r => r.paint || r.marks)) return null
    const resources = new Map()
    for (const row of rows.filter(r => r.role !== "volume" && r.url)) {
      const key = meshStore.identities.get(new URL(row.url, globalThis.location?.href || "http://localhost/").href)
      if (!key) return null
      let resource
      for (const record of this.cache.records.values()) {
        if (!record.feed?.objects.gpuOnly || record.loading || record.error) continue
        resource = [...record.feed.objects.entries.values()].find(e => e.resource?.key === key)?.resource
        if (resource) break
      }
      if (!resource) return null
      resources.set(row.url, resource)
    }
    return resources
  }

  leaseGPU(geometries) {
    geometries = new Set(geometries)
    this.gpuOwners ||= new Map()
    const owner = {}
    for (const geometry of geometries) {
      const owners = this.gpuOwners.get(geometry) || new Set()
      owners.add(owner)
      this.gpuOwners.set(geometry, owners)
    }
    let released = false
    return () => {
      if (released) return
      released = true
      for (const geometry of geometries) {
        const owners = this.gpuOwners.get(geometry)
        owners?.delete(owner)
        if (!owners?.size) { this.gpuOwners.delete(geometry); geometry.dispose() }
      }
    }
  }

  retainGPU(feed, geometries) {
    const release = this.leaseGPU(geometries)
    feed.releaseGPU?.()
    feed.gpuGeometries = geometries
    feed.releaseGPU = release
  }

  // Convert every scene buffer, including paint, caps and outlines, before releasing
  // URL leases. No closure in the retained GL geometry captures a CPU attribute.
  async freezeFeed(feed, valid) {
    feed.presence.clear()
    feed.gpuAbort?.abort()
    const controller = feed.gpuAbort = new AbortController()
    const sources = new Set(), converted = new Map(), owned = new Set()
    const cancel = () => { for (const geometry of converted.values()) geometry.dispose() }
    controller.signal.addEventListener("abort", cancel, {once: true})
    feed.scene.traverse(object => {
      if (object.userData.arrivalLease) return
      if (object.geometry?.attributes.position?.isGLBufferAttribute) owned.add(object.geometry)
      else if (object.geometry) sources.add(object.geometry)
    })
    const releaseReused = this.leaseGPU(owned)
    controller.signal.addEventListener("abort", releaseReused, {once: true})
    try {
      for (const source of sources) {
        const geometry = await this.gpuGeometry(source, valid, controller.signal)
        converted.set(source, geometry)
        owned.add(geometry)
      }
      if (!valid()) throw new DOMException("Feed evicted", "AbortError")
      feed.scene.traverse(object => { if (converted.has(object.geometry)) object.geometry = converted.get(object.geometry) })
      for (const geometry of owned) this.gpuPrepared?.delete(geometry)
      this.retainGPU(feed, owned)
      const shared = new Set([...meshStore.content.values()].flatMap(e => [e.resource?.geometry, e.resource?.edges]))
      feed.objects.dropCPU(converted)
      feed.ghosts?.dropCPU(converted)
      // Non-store source geometry belongs to paint, caps, grid and outlines.
      for (const source of sources) if (!shared.has(source)) source.dispose()
      controller.signal.removeEventListener("abort", cancel)
    } catch (error) { for (const geometry of converted.values()) geometry.dispose(); throw error }
    finally {
      releaseReused()
      controller.signal.removeEventListener("abort", releaseReused)
      controller.signal.removeEventListener("abort", cancel)
    }
  }

  async gpuGeometry(source, valid, signal) {
    const gl = this.renderer.getContext(), geometry = new THREE.BufferGeometry(), allocated = []
    source.computeBoundingBox()
    source.computeBoundingSphere()
    geometry.boundingBox = source.boundingBox
    geometry.boundingSphere = source.boundingSphere
    this.gpuPrepared ||= new Set()
    let total = 0, pending = true, disposed = false
    const dispose = () => {
      if (disposed) return
      disposed = true
      signal?.removeEventListener("abort", dispose)
      this.gpuPrepared.delete(geometry)
      for (const buffer of allocated) gl.deleteBuffer(buffer)
      if (pending) this.pendingGPUBytes -= total
    }
    geometry.addEventListener("dispose", dispose)
    signal?.addEventListener("abort", dispose, {once: true})
    this.pendingGPUBytes ||= 0
    const transfer = attributeUploader(this.renderer, allocated, {
      nextFrame: () => new Promise(resolve => this.requestFrame(resolve)),
      valid: () => !disposed && !signal?.aborted && valid() && !this.destroyed && !this.contextLost,
      progress: bytes => { total += bytes; this.pendingGPUBytes += bytes },
    })
    const upload = (attribute, target) => {
      if (this.cache && this.resources.gpuBytes + attribute.array.byteLength > this.cache.gpuLimit) throw new Error("These views exceed the GPU budget. Open one feed or step through them.")
      return transfer(attribute, target)
    }
    try {
      for (const [name, attribute] of Object.entries(source.attributes)) geometry.setAttribute(name, await upload(attribute, gl.ARRAY_BUFFER))
      if (source.index) geometry.setIndex(await upload(source.index, gl.ELEMENT_ARRAY_BUFFER))
      geometry.userData.gpuBytes = total
      this.pendingGPUBytes -= total; pending = false
      this.gpuPrepared.add(geometry)
      signal?.removeEventListener("abort", dispose)
      return geometry
    } catch (error) { geometry.dispose(); throw error }
  }

  registerFeed(id, manifest) {
    if (id === "main") throw new Error("Main updates use Viewer.setScene")
    if (!id || !Array.isArray(manifest?.objects)) throw new Error("Feed needs an ID and a manifest")
    return this.cache.register(id, manifest)
  }

  async setDiff(id, {onlyChanges = false, ghosts = false} = {}) {
    const record = this.cache.records.get(id)
    if (!record || id === "main") throw new Error("Choose a resident draft for differences")
    record.diff = {onlyChanges, ghosts}
    return this.updateFeed(id, record.manifest, {refreshDiff: true})
  }

  async applyDiff(record, valid) {
    const feed = record.feed, main = this.view.feed, changed = feed.differences(main)
    feed.comparedWith = record.diff.onlyChanges || record.diff.ghosts ? main.comparisonKey() : null
    feed.objects.setStyle({changes: record.diff.onlyChanges ? changed : null})
    feed.ghosts ||= new SceneObjects(feed.scene, feed.plane)
    const rows = record.diff.ghosts ? main.objects.list().filter(e => changed.has(e.id)).map(e => ({...e.row, role: "context", color: feed.objects.roles.reference.color})) : []
    const raw = await this.measure({objects: rows})
    if (!this.cache.trim({cpuReserve: raw * 4, gpuReserve: raw * 4})) throw new Error("These ghosts exceed the memory budget. Open one feed or step through them.")
    if (!valid()) return
    const errors = await feed.ghosts.apply(rows)
    if (!valid() || errors === null) return
    if (errors.length) throw new Error("Couldn't load Main ghosts")
    feed.ghosts.pose(0, 0)
    feed.setSection({axis: feed.state.sectionAxis, position: feed.state.sectionPos, flip: feed.state.sectionFlip, on: feed.state.section})
  }

  replaceFeed(record) {
    const state = {...record.feed.state, loading: 0}
    record.feed.dispose()
    record.feed = this.createFeed(record.id)
    Object.assign(record.feed.state, state)
    record.feed.objects.style.selected = state.selected
  }

  async updateFeed(id, manifest, {refreshDiff = false} = {}) {
    const record = this.cache.records.get(id)
    if (!record || id === "main") throw new Error("Unknown resident feed")
    // Several cues can carry the same rows. Keep the new version and tile label
    // without measuring every file or dropping a phone's resident GL buffers.
    const previous = record.feed?.manifest
    if (!refreshDiff && !record.error && !record.loading && previous && manifest &&
        JSON.stringify(previous.objects) === JSON.stringify(manifest.objects) &&
        JSON.stringify(previous.collisions) === JSON.stringify(manifest.collisions)) {
      record.manifest = record.feed.manifest = manifest
      this.layout()
      return
    }
    await this.cache.update(id, manifest)
    this.enforceLimits()
    this.layout()
  }

  async showFeeds(ids) {
    if (this.destroyed || this.contextLost || this.restoring) throw new Error("Model views are recovering. Try again when the model returns.")
    if (!Array.isArray(ids) || !ids.length || ids.length > 4 || new Set(ids).size !== ids.length) throw new Error("Choose one to four distinct feeds")
    const generation = this.layoutGeneration = (this.layoutGeneration || 0) + 1
    // Keep the current views intact until admission and every load succeeds.
    if (ids.length > 1 && this.phone) await this.admit(ids)
    const leases = []
    try {
      for (const id of ids) {
        if (generation !== this.layoutGeneration || this.destroyed) throw new DOMException("View changed", "AbortError")
        if (id !== "main") {
          this.enforceLimits()
          leases.push(await this.cache.acquire(id))
        }
      }
      if (generation !== this.layoutGeneration || this.destroyed) throw new DOMException("View changed", "AbortError")
      if (!(ids.length === 1 && ids[0] === "main") && !this.cache.trim()) throw new Error("These views exceed the memory budget. Open one feed or step through them.")
      this.feedLeases?.forEach(lease => lease.release())
      this.feedLeases = leases
      this.visible = [...ids]
      this.layout()
      this.requestRender()
      return true
    } catch (error) {
      leases.forEach(lease => lease.release())
      this.cache.trim()
      throw error
    }
  }

  urls(manifest) {
    return [...new Set([...(manifest?.objects || []), ...(manifest?.collisions || [])]
      .filter(o => o.role !== "volume").flatMap(o => [o.url, o.paint?.url, o.marks?.url]).filter(Boolean))]
  }

  async measure(manifest, seen = new Set()) {
    this.measuredLengths ||= new Map()
    const base = globalThis.location?.href || "http://localhost/"
    const pending = []
    let raw = 0
    for (const url of this.urls(manifest)) {
      const resolved = new URL(url, base).href
      const identity = meshStore.identities.get(resolved) || url
      if (seen.has(identity)) continue
      seen.add(identity)
      const measured = new URL(url, base)
      // The existing authenticated download path bypasses STL gzip. Its HEAD
      // reports raw length without downloading or retaining the mesh bytes.
      if (/^\/(files|project-assets)\//.test(measured.pathname)) measured.searchParams.set("download", "1")
      const cached = this.measuredLengths.get(measured.href)
      if (Number.isFinite(cached)) raw += cached
      else pending.push(measured.href)
    }
    if (!pending.length) return raw
    const lengths = await Promise.all(pending.map(async href => {
      const response = await fetch(href, {method: "HEAD", credentials: "same-origin"})
      const length = Number(response.headers.get("content-length"))
      if (!response.ok || !length || response.headers.get("content-encoding")) {
        throw new Error("Can't measure these views. Open one feed or step through them.")
      }
      this.measuredLengths.set(href, length)
      return length
    }))
    for (const length of lengths) raw += length
    return raw
  }

  async admit(ids) {
    // Retain URL/version identity until the worker verifies the content hash.
    let raw = 0
    const seen = new Set()
    for (const id of ids) {
      const record = this.cache.records.get(id)
      if (!record) throw new Error(`Unknown feed: ${id}`)
      raw += await this.measure(id === "main" ? this.view.feed.manifest : record.manifest, seen)
      if (raw > 40e6) throw new Error("Multicam exceeds 40 MB on this phone. Open one feed or step through them.")
    }
  }

  enforceLimits() {
    if (!this.cache.trim()) throw new Error("These views exceed the memory budget. Open one feed or step through them.")
  }

  tileView(id) {
    const record = this.cache?.records.get(id)
    // Keep a contender's last valid 3D frame on screen while an updated feed loads,
    // so property edits and new renders never flash Main on the tile.
    if (record?.feed && !record.feed.state.error && (record.feed.manifest || (!record.loading && !record.feed.state.loading))) {
      return this.feedViews.get(id)
    }
    return this.seedViews?.get(id) || this.feedViews.get(id)
  }

  seedTile(id) {
    this.seedViews ||= new Map()
    if (!this.seedViews.has(id)) {
      const view = new View(this.view.root, this.view.feed)
      view.seed = true
      this.seedViews.set(id, view)
    }
  }

  layout() {
    this.layoutDirty = true
    if (!this.visible || !this.width || !this.height) return
    const count = this.visible.length
    const area = this.multicam?.round ? this.multicam.bounds() : {x: 0, y: 0, w: this.width, h: this.height}
    for (let i = 0; i < count; i++) {
      const view = this.tileView(this.visible[i])
      if (!view) continue
      const rect = this.multicam?.round ? this.multicam.rect(i, count, area) : gridRect(i, count, area)
      view.resize(rect.w, rect.h, rect.x, rect.y)
    }
    this.multicam?.layoutHUD()
  }

  pick(clientX, clientY, options) {
    if (this.destroyed || this.contextLost || this.restoring) return null
    const bounds = this.renderer.domElement.getBoundingClientRect()
    const x = (clientX - bounds.left) * this.width / bounds.width, y = (clientY - bounds.top) * this.height / bounds.height
    const view = this.visible.map(id => this.tileView(id)).find(v => v && x >= v.rect.x && x < v.rect.x + v.rect.w && this.height - y >= v.rect.y && this.height - y < v.rect.y + v.rect.h)
    if (!view) return null
    if (view !== this.view) view.follow(this.view.camera)
    this.picker ||= new IDPicker(this.renderer)
    const hit = this.picker.pick(view, x - view.rect.x, y - (this.height - view.rect.y - view.rect.h), g => this.uploads.get(g)?.upload?.geometry || g, options)
    return hit ? {...hit, feed: this.visible.find(id => this.tileView(id) === view)} : null
  }

  async restoreFeeds() {
    this.restoring = true
    try {
      const ids = [...this.cache.records.values()].filter(r => r.id !== "main" && r.feed).map(r => r.id)
      // Invalidate every old context identity before a survivor can reuse a tile.
      for (const id of ids) this.replaceFeed(this.cache.records.get(id))
      for (const id of ids) await this.cache.reload(this.cache.records.get(id))
      const resources = [...this.view.feed.objects.entries.values()].map(e => e.resource)
      await this.prepareResources(resources, () => !this.destroyed && !this.contextLost)
      this.layout()
    } catch (error) { if (!this.destroyed) console.error("[viewer] restore feeds", error) }
    finally { this.restoring = false; this.requestRender() }
  }

  prepareResources(resources, valid) {
    const upload = (this.uploadQueue || Promise.resolve()).then(() => this.uploadResources(resources, valid))
    this.uploadQueue = upload.catch(() => {})
    return upload
  }

  async uploadResources(resources, valid) {
    if (this.destroyed || this.contextLost || !valid()) return
    const generation = this.contextGeneration
    for (const resource of new Set(resources)) for (const geometry of [resource?.geometry, resource?.edges]) {
      if (!geometry || this.uploads.has(geometry) || byteLength(geometry.attributes) <= LARGE_UPLOAD) continue
      let bytes = 0, uploaded = 0
      const controller = new AbortController()
      const record = {bytes: 0}
      this.uploads.set(geometry, record)
      const release = () => {
        if (this.uploads.get(geometry) !== record) return
        controller.abort()
        record.upload?.dispose()
        this.gpuBytes -= bytes
        this.uploadBytes -= bytes - uploaded
        this.uploads.delete(geometry)
        geometry.removeEventListener("dispose", release)
      }
      record.release = release
      geometry.addEventListener("dispose", release)
      record.promise = uploadGeometry(this.renderer, geometry, {
        signal: controller.signal,
        valid: () => !this.destroyed && !this.contextLost && generation === this.contextGeneration && valid(),
        progress: (allocated, written) => {
          bytes += allocated; uploaded += written
          record.bytes = bytes
          this.gpuBytes += allocated
          this.uploadBytes += allocated - written
          this.uploadedBytes += written
        },
      })
      try { record.upload = await record.promise }
      catch (error) { release(); if (valid() && !this.destroyed && !this.contextLost && generation === this.contextGeneration) throw error }
    }
    // A concurrent generation may already be uploading this same resource.
    await Promise.all([...this.uploads.values()].map(record => record.promise))
  }

  clearUploads() {
    for (const record of [...this.uploads.values()]) record.release()
  }

  get resources() {
    const cpu = new Set(), gpu = new Set(), textures = new Set(), targets = new Set()
    const retainGeometry = geometry => {
      if (!geometry) return
      buffers(geometry.attributes, cpu)
      buffers(geometry.index, cpu)
      buffers(geometry.userData.prepared, cpu)
      buffers(geometry.userData.modeCaches, cpu)
    }
    const retainResource = resource => {
      retainGeometry(resource?.geometry)
      retainGeometry(resource?.edges)
      buffers(resource?.prepared, cpu)
      buffers(resource?.labels, cpu)
    }
    const uniformTextures = (value, seen = new Set()) => {
      if (!value || typeof value !== "object" || seen.has(value)) return
      seen.add(value)
      if (value.isTexture) textures.add(value)
      else if (!ArrayBuffer.isView(value)) for (const item of Object.values(value)) uniformTextures(item, seen)
    }
    let targetBytes = 0, reservedTargetBytes = 0
    const feeds = new Set([this.view?.feed, ...[...this.cache?.records.values() || []].map(r => r.feed)].filter(Boolean))
    const gpuOnly = new Set(this.gpuPrepared || [])
    for (const feed of feeds) feed.scene.traverse(object => {
      if (object.geometry) {
        retainGeometry(object.geometry)
        if (object.geometry.userData.gpuBytes) gpuOnly.add(object.geometry)
        if (!this.uploads.has(object.geometry) && (!this.drawnGeometries || this.drawnGeometries.has(object.geometry))) {
          buffers(object.geometry.attributes, gpu)
          buffers(object.geometry.index, gpu)
        }
      }
      for (const material of [object.material].flat().filter(Boolean)) {
        for (const value of Object.values(material)) if (value?.isTexture) textures.add(value)
        uniformTextures(material.uniforms)
        uniformTextures(material.userData?.uniforms)
      }
      if (object.shadow?.map) targets.add(object.shadow.map)
      else if (object.castShadow && object.shadow?.mapSize) reservedTargetBytes += object.shadow.mapSize.x * object.shadow.mapSize.y * 8
    })
    for (const feed of feeds) for (const entry of feed.objects?.entries.values() || []) {
      for (const resource of [entry.resource, entry.paint, entry.marks]) retainResource(resource)
    }
    for (const texture of textures) {
      buffers(texture.image?.data, cpu)
      // Uploaded texture storage, including the mip chain when generated.
      const image = texture.image
      if (image?.width && image?.height) targetBytes += Math.ceil(image.width * image.height * 4 * (texture.generateMipmaps ? 4 / 3 : 1))
    }
    if (this.picker) targets.add(this.picker.target)
    for (const target of targets) targetBytes += target.width * target.height * 8
    const bytes = items => [...items].reduce((n, buffer) => n + buffer.byteLength, 0)
    // Shared mesh CPU allocations are counted once in the process-wide store;
    // union them with mode/cache arrays rather than counting scene instances.
    for (const entry of meshStore.content.values()) retainResource(entry.resource)
    const current = {cpuBytes: bytes(cpu) + meshStore.sourceBytes, gpuBytes: bytes(gpu) + this.gpuBytes + [...gpuOnly].reduce((n, g) => n + g.userData.gpuBytes, 0) + (this.pendingGPUBytes || 0) + targetBytes + reservedTargetBytes,
      pendingUploadBytes: this.uploadBytes + (this.pendingGPUBytes || 0), uploadedBytes: this.uploadedBytes, targetBytes, reservedTargetBytes, store: meshStore.stats}
    this.memoryPeak = {cpuBytes: Math.max(this.memoryPeak?.cpuBytes || 0, current.cpuBytes),
      gpuBytes: Math.max(this.memoryPeak?.gpuBytes || 0, current.gpuBytes)}
    return {...current, cpuPeakBytes: this.memoryPeak.cpuBytes, gpuPeakBytes: this.memoryPeak.gpuBytes}
  }

  resize(w, h) {
    this.width = w; this.height = h
    this.renderer.setSize(w, h, false)
    this.layout()
  }

  requestRender(delay = 0) {
    if (this.destroyed || this.contextLost || this.frame !== null) return
    if (this.timer !== null) {
      if (delay) return
      clearTimeout(this.timer)
      this.timer = null
    }
    if (delay) {
      this.timer = setTimeout(() => {
        this.timer = null
        this.requestRender()
      }, delay)
      return
    }
    this.frame = this.requestFrame(() => {
      this.frame = null
      this.callbacks++
      if (!this.destroyed && !this.contextLost) { this.beforeFrame?.(); this.render() }
    })
  }

  draw(view, options = {}) {
    if (this.destroyed || this.contextLost || this.restoring) return false
    if (view !== this.view || !this.visible || this.visible.length === 1 && this.visible[0] === "main") return this.drawView(view, options)
    if (this.layoutDirty && this.renderer) {
      const r = this.renderer
      r.resetState()
      r.setRenderTarget(null)
      r.setScissorTest(false)
      r.state.buffers.color.setMask(true)
      r.state.buffers.depth.setMask(true)
      r.state.buffers.stencil.setMask(0xff)
      r.clear(true, true, true)
      this.layoutDirty = false
    }
    let drawn = false
    const views = []
    for (const id of this.visible) {
      const tile = this.tileView(id)
      if (!tile) continue
      if (tile !== this.view) tile.follow(this.view.camera)
      const result = this.drawView(tile, tile.feed === this.view.feed ? options : {shadowDirty: !!tile.feed.shadowDirty})
      if (result) views.push(id)
      drawn = result || drawn
      if (result) tile.feed.shadowDirty = false
    }
    if (drawn) this.onBatch?.(views)
    return drawn
  }

  drawView(view, {shadowDirty = false, beforeRender = () => {}} = {}) {
    if (this.destroyed || this.contextLost || this.restoring || view !== this.view && view.feed.state.loading) return false
    const r = this.renderer
    const {x, y, w, h} = view.rect
    if (w <= 0 || h <= 0) return false
    // A section pass leaves stencil masks behind. A draw always starts with writable
    // color/depth/stencil and its own shadow decision, including after a snapshot.
    r.resetState()
    r.setRenderTarget(null)
    r.setViewport(x, y, w, h)
    r.setScissor(x, y, w, h)
    r.setScissorTest(true)
    r.state.buffers.color.setMask(true)
    r.state.buffers.depth.setMask(true)
    r.state.buffers.stencil.setMask(0xff)
    r.state.buffers.stencil.setTest(false)
    r.state.buffers.stencil.setClear(0)
    r.clear(true, true, true)
    r.shadowMap.needsUpdate = shadowDirty
    beforeRender()
    const now = performance.now()
    const presence = view.feed.presence.before(now)
    const restoreArrival = view.feed.objects.arrivals.before(now)
    const restoreReplay = this.checkReplay?.before(view.feed, now)
    const swapped = []
    view.feed.scene.traverse(object => {
      if (object.geometry) this.drawnGeometries?.add(object.geometry)
      const draw = this.uploads.get(object.geometry)?.upload?.geometry
      if (draw) { swapped.push([object, object.geometry]); object.geometry = draw }
    })
    try { r.render(view.feed.scene, view.camera) }
    finally {
      for (const [object, geometry] of swapped) object.geometry = geometry
      restoreReplay?.()
      restoreArrival()
    }
    if (presence || view.feed.objects.arrivals.active.size || this.checkReplay?.moving(view.feed)) this.requestRender(1000 / 30)
    r.setScissorTest(false)
    this.frames++
    if (this.firstContentAt === undefined && view.feed.objects.entries.size) this.firstContentAt = performance.now()
    return true
  }

  cancel() {
    if (this.frame !== null) this.cancelFrame(this.frame)
    if (this.timer !== null) clearTimeout(this.timer)
    this.frame = this.timer = null
  }

  destroy() {
    if (this.destroyed) return
    this.destroyed = true
    this.cancel()
    this.clearUploads()
    this.feedLeases?.forEach(lease => lease.release())
    this.multicam?.destroy()
    this.checkReplay?.destroy()
    for (const view of this.seedViews?.values() || []) view.feed.scene.remove(view.camera)
    this.seedViews?.clear()
    this.cache?.dispose()
    this.feedViews?.clear()
    this.picker?.dispose()
    meshStore.observers.delete(this.countAllocation)
    meshStore.clearCache()
    const r = this.renderer
    r.domElement.removeEventListener("webglcontextlost", this.onLost)
    r.domElement.removeEventListener("webglcontextrestored", this.onRestored)
    r.dispose()
    r.forceContextLoss()
    this.view = this.render = this.restore = this.suspend = null
    this.beforeFrame = null
  }
}
