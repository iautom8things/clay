import assert from "node:assert/strict"
import {test} from "node:test"
import {worker} from "./mesh-worker-node.mjs"
import {createServer} from "node:http"
import {Stage} from "../js/viewer/stage.js"
import {createHash} from "node:crypto"
import * as THREE from "three"
import {MeshStore} from "../js/viewer/mesh_store.js"
import {serveMeshes} from "../js/viewer/mesh_worker.js"
import {prepareSTL, hydrateMesh, buffers, byteLength, uploadGeometry, UPLOAD_CHUNK, trackModeCache} from "../js/viewer/mesh_prepare.js"
import {SceneObjects} from "../js/viewer/objects.js"
import * as parts from "../js/viewer/parts.js"
import {meshStore} from "../js/viewer/mesh_store.js"
globalThis.window = {matchMedia: () => ({matches: false})}
const {ModelViewer, Viewer} = await import("../js/viewer/index.js")


function stl(count = 4) {
  const buffer = new ArrayBuffer(84 + count * 50), view = new DataView(buffer)
  view.setUint32(80, count, true)
  const faces = [
    [0, 0, 0, 0, 3, 0, 2, 0, 0],
    [0, 0, 0, 2, 0, 0, 0, 0, 5],
    [0, 0, 0, 0, 0, 5, 0, 3, 0],
    [2, 0, 0, 0, 3, 0, 0, 0, 5],
  ]
  for (let f = 0; f < count; f++) {
    const p = faces[f % 4]
    for (let k = 0; k < 9; k++) view.setFloat32(84 + f * 50 + 12 + k * 4, p[k], true)
  }
  return buffer
}
const url = (buffer, fragment = "") => `data:application/octet-stream;base64,${Buffer.from(buffer).toString("base64")}#${fragment}`
const objects = store => new SceneObjects(new THREE.Scene(), new THREE.Plane(new THREE.Vector3(0, 0, -1), 1e9), {store})
const row = url => ({kind: "object", id: "same", role: "part", url})
const empty = store => {
  assert.deepEqual({...store.stats, parses: 0}, {resources: 0, leases: 0, workers: 0, parses: 0, cpuBytes: 0, sourceBytes: 0})
}

const startup = (store, url, bytes) => {
  const scene = objects(store)
  const viewer = Object.assign(Object.create(Viewer.prototype), {
    objects: scene, state: {loading: 0},
    set(values) { Object.assign(this.state, values) },
    afterContentChange() {},
  })
  const meshes = new Map([[url, bytes]])
  return {...ModelViewer, viewer, el: {dataset: {sceneUrl: "/scene.json"}},
    prefetchedScene: {url: "/scene.json", promise: Promise.resolve({objects: [row(url)]})},
    meshPrefetch: {meshes, getMesh: url => meshes.get(url)}}
}

// @tag spec: "clay.stage.hash_resources"
test("production startup transfers early bytes into worker leases and shares prepared content across feeds", async () => {
  const store = new MeshStore({worker}), bytes = stl()
  // These URLs cannot be fetched. Success requires reuse of the early transfers.
  const a = startup(store, "http://127.0.0.1:1/a.stl", Promise.resolve(bytes))
  const b = startup(store, "http://127.0.0.1:1/b.stl", Promise.resolve(bytes.slice(0)))
  try {
    await Promise.all([a.load(), b.load()])
    const ra = a.viewer.objects.get("same").resource, rb = b.viewer.objects.get("same").resource
    assert.equal(ra, rb)
    assert.equal(store.stats.parses, 1)
    assert.match(ra.key, /^stl-facets-2:[a-f0-9]{64}$/)
    assert.equal(ra.prepared.F, 4)
    assert.ok(ra.prepared.bvh)
    assert.ok(ra.edges.attributes.position.count > 0)
    assert.equal(bytes.byteLength, 0)
    assert.equal(typeof a.viewer.objects.cache.values().next().value.release, "function")
    assert.equal(a.meshPrefetch.meshes.size, 0)
    let disposed = 0
    ra.geometry.addEventListener("dispose", () => disposed++)
    a.viewer.objects.dispose()
    assert.equal(disposed, 0)
    assert.equal(rb.prepared.F, 4)
    b.viewer.objects.dispose()
    assert.equal(disposed, 1)
  } finally { a.viewer.objects.dispose(); b.viewer.objects.dispose() }
  empty(store)
})

// @tag spec: "clay.perf_budgets.resource_accounting"
test("early source buffers count while queued for a worker and cancel without transferring", async () => {
  let startWorker, stopped
  const terminated = new Promise(resolve => { stopped = resolve })
  const store = new MeshStore({concurrency: 1, worker: () => new Promise(resolve => {
    startWorker = () => resolve({terminate: stopped})
  })})
  const first = stl(), second = stl(8)
  const a = store.acquire("http://127.0.0.1:1/a.stl", {source: Promise.resolve(first)})
  const b = store.acquire("http://127.0.0.1:1/b.stl", {source: Promise.resolve(second)})
  await Promise.resolve()
  assert.equal(store.stats.sourceBytes, first.byteLength + second.byteLength)
  assert.equal(store.stats.cpuBytes, first.byteLength + second.byteLength)
  b.release()
  assert.equal(store.stats.sourceBytes, first.byteLength)
  a.release()
  await Promise.all([assert.rejects(a.promise, {name: "AbortError"}), assert.rejects(b.promise, {name: "AbortError"})])
  startWorker()
  await terminated
  empty(store)
  assert.equal(first.byteLength, 284)
  assert.equal(second.byteLength, 484)
})

// @tag spec: "clay.stage.worker_facet_order"
test("startup cancellation releases a lease waiting for early bytes and a stale manifest cannot publish", async () => {
  const store = new MeshStore({worker})
  let resolveBytes, resolveManifest
  const bytes = new Promise(resolve => { resolveBytes = resolve })
  const hook = startup(store, "http://127.0.0.1:1/slow.stl", bytes)
  const loading = hook.load()
  await Promise.resolve()
  assert.equal(store.stats.leases, 1)
  await hook.viewer.setScene({objects: []})
  resolveBytes(stl())
  await loading
  assert.equal(hook.viewer.objects.entries.size, 0)
  empty(store)
  hook.prefetchedScene = {url: "/scene.json", promise: new Promise(resolve => { resolveManifest = resolve })}
  const stale = hook.load()
  hook.el.dataset.sceneUrl = null
  await hook.load()
  resolveManifest({objects: [row("http://127.0.0.1:1/stale.stl")]})
  await stale
  assert.equal(hook.viewer.objects.entries.size, 0)
  empty(store)
  const destroyed = startup(store, "http://127.0.0.1:1/destroyed.stl", bytes)
  const pending = destroyed.load()
  await Promise.resolve()
  destroyed.viewer.objects.dispose()
  destroyed.viewer = null
  await pending
  empty(store)
})

// @tag spec: "clay.perf_budgets.resource_accounting"
test("ledger unions retained hardware and unpublished edges, preparation and mode allocations", () => {
  const resource = hydrateMesh(prepareSTL(stl(1), "one"), "one")
  const scene = objects(meshStore)
  const stage = Object.assign(Object.create(Stage.prototype), {
    uploads: new Map(), gpuBytes: 0, uploadBytes: 0, uploadedBytes: 0,
    view: {feed: {scene: scene.root, objects: scene}},
  })
  const entry = {resource}
  meshStore.content.set("one", entry)
  try {
    const bytes = 316 + 9 // one triangle with three signed bytes per outline normal
    assert.equal(resource.cpuBytes, bytes)
    assert.equal(stage.resources.cpuBytes, bytes)
    const extra = new Uint8Array(17)
    trackModeCache(resource.geometry, "test", {extra, shared: resource.prepared.position})
    assert.equal(stage.resources.cpuBytes, bytes + extra.byteLength)
    assert.equal(meshStore.stats.cpuBytes, bytes + extra.byteLength)
    scene.commit([{...row("/hardware.stl"), role: "hardware"}], new Map([["/hardware.stl", resource]]))
    assert.ok(!scene.get("same").edges)
    assert.equal(stage.resources.cpuBytes, bytes + extra.byteLength)
    assert.equal(stage.resources.gpuBytes, byteLength(resource.geometry.attributes))
  } finally { scene.dispose(); meshStore.content.delete("one"); resource.geometry.dispose(); resource.edges.dispose() }
  assert.equal(stage.resources.cpuBytes, 0)
})

// @tag spec: "clay.perf_budgets.resource_accounting"
test("Texture uTile and shader uniforms count texture CPU/GPU storage once alongside material maps", () => {
  const texture = new THREE.DataTexture(new Uint8Array(16 * 16 * 4), 16, 16)
  const material = new THREE.MeshStandardMaterial()
  material.userData.uniforms = {uTile: {value: texture}}
  const scene = new THREE.Scene(), object = new THREE.Mesh(new THREE.BufferGeometry(), material)
  scene.add(object)
  const stage = Object.assign(Object.create(Stage.prototype), {
    uploads: new Map(), gpuBytes: 0, uploadBytes: 0, uploadedBytes: 0, view: {feed: {scene}},
  })
  try {
    assert.equal(stage.resources.cpuBytes, 1024)
    assert.equal(stage.resources.targetBytes, 1024)
    assert.equal(stage.resources.gpuBytes, 1024)
    material.map = texture
    const shader = new THREE.ShaderMaterial({uniforms: {tiles: {value: [texture, texture]}}})
    scene.add(new THREE.Mesh(object.geometry, shader))
    assert.equal(stage.resources.cpuBytes, 1024)
    assert.equal(stage.resources.gpuBytes, 1024)
    shader.dispose()
  } finally { material.dispose(); texture.dispose(); object.geometry.dispose() }
})

// @tag spec: "clay.stage.worker_facet_order"
test("real STL buffers transfer exact facet positions, prepared trees, pick indices and crease edges", () => {
  const source = stl(), hash = createHash("sha256").update(Buffer.from(source)).digest("hex")
  const data = prepareSTL(source, hash)
  const position = data.attributes.position.array.slice()
  const expected = parts.prepare(position)
  const bytes = byteLength(data)
  const transferred = structuredClone(data, {transfer: [...buffers(data)]})
  assert.equal(data.attributes.position.array.byteLength, 0)
  assert.equal(byteLength(transferred), bytes)
  const res = hydrateMesh(transferred, hash)
  assert.deepEqual(res.geometry.attributes.position.array, position)
  const rim = res.geometry.attributes.smoothNormal
  assert.equal(rim.count, position.length / 3)
  assert.equal(rim.array.byteLength, position.length)
  // Three perpendicular faces meet at the origin, with one shared outward normal.
  for (const i of [0, 3, 6]) {
    const n = new THREE.Vector3().fromBufferAttribute(rim, i)
    assert.ok(n.distanceTo(new THREE.Vector3(-1, -1, -1).normalize()) < 0.01)
  }
  assert.deepEqual(res.prepared.tree.faceOrder, expected.faceOrder)
  assert.deepEqual(res.prepared.tree.leaf, expected.leaf)
  assert.equal(res.prepared.tree.sha256, hash)
  assert.equal(parts.bvhFor(res.prepared.position), res.prepared.bvh)
  const hit = parts.raycast(res.prepared.bvh, position, [0.2, 0.2, 10], [0, 0, -1])
  assert.equal(hit.face, 3)
  assert.ok(res.edges.attributes.position.count > 0)
  assert.equal(res.cpuBytes, bytes)
})

// @tag spec: "clay.stage.hash_resources"
test("different authenticated URL identities with identical bytes share one worker parse and last lease disposes", async () => {
  const store = new MeshStore({worker})
  const buffer = stl(), a = store.acquire(url(buffer, "one")), b = store.acquire(url(buffer, "two"))
  try {
    const [ra, rb] = await Promise.all([a.promise, b.promise])
    assert.equal(ra, rb)
    assert.equal(store.stats.parses, 1)
    assert.equal(store.stats.leases, 2)
    assert.equal(store.stats.cpuBytes, ra.cpuBytes)
    let disposals = 0
    ra.geometry.addEventListener("dispose", () => disposals++)
    a.release()
    assert.equal(disposals, 0)
    assert.equal(rb.geometry.attributes.position.count, 12)
    b.release()
    assert.equal(disposals, 1)
    b.release()
    empty(store)
  } finally { a.release(); b.release() }
})

// @tag spec: "clay.perf_budgets.resource_accounting"
test("the hash reply detaches the worker's source before the store can reuse it", async () => {
  const replies = []
  const port = {postMessage: (message, transfer) => replies.push(structuredClone(message, {transfer}))}
  serveMeshes(port)
  const source = stl()
  await port.onmessage({data: {type: "source", source}})
  assert.equal(source.byteLength, 0)
  assert.equal(replies.at(-1).type, "hash")
  assert.deepEqual(replies.at(-1).source, stl())
})

for (const next of ["prepares", "cancels", "fails to load", "fails to parse"]) {
  // @tag spec: "clay.stage.hash_resources"
  test(`after a duplicate the worker stops when the next mesh ${next}`, {timeout: 10_000}, async t => {
    const events = []
    const store = new MeshStore({concurrency: 1, worker: async () => {
      const w = await worker()
      events.push("start")
      const terminate = w.terminate
      t.after(terminate)
      w.terminate = () => { events.push("stop"); return terminate() }
      return w
    }})
    const first = store.acquire(url(stl(), "first"))
    const duplicate = store.acquire(url(stl(), "duplicate"))
    const pending = Promise.withResolvers()
    const last = store.acquire("/last.stl", {source: pending.promise})
    try {
      const [a, b] = await Promise.all([first.promise, duplicate.promise])
      assert.equal(a, b)
      assert.equal(store.stats.sourceBytes, 0)
      assert.deepEqual(events, ["start"])
      if (next === "prepares") {
        pending.resolve(stl(8))
        const changed = await last.promise
        assert.equal(changed.prepared.F, 8)
        assert.notEqual(changed.key, a.key)
        assert.equal(store.stats.parses, 2)
      } else if (next === "cancels") {
        last.release()
        await assert.rejects(last.promise, {name: "AbortError"})
      } else if (next === "fails to load") {
        pending.reject(new Error("missing STL"))
        await assert.rejects(last.promise, /missing STL/)
      } else {
        pending.resolve(stl().slice(0, 32))
        await assert.rejects(last.promise, /offset|bounds|length/i)
        assert.equal(a.prepared.F, 4)
        assert.equal(store.stats.sourceBytes, 0)
      }
      assert.deepEqual(events, ["start", "stop"])
      assert.equal(store.stats.workers, 0)
    } finally { first.release(); duplicate.release(); last.release() }
    empty(store)
  })
}

// @tag spec: "clay.stage.hash_resources"
test("a new URL version with different bytes never aliases an existing resource", async () => {
  const store = new MeshStore({worker}), a = store.acquire(url(stl(), "v=1")), b = store.acquire(url(stl(8), "v=2"))
  try {
    const [ra, rb] = await Promise.all([a.promise, b.promise])
    assert.notEqual(ra.key, rb.key)
    assert.equal(store.stats.parses, 2)
    assert.equal(rb.prepared.F, 8)
  } finally { a.release(); b.release() }
  empty(store)
})

// @tag spec: "clay.stage.worker_facet_order"
test("destroy during worker preparation cancels unpublished buffers and leaves a surviving lease valid", async () => {
  let hashSeen
  const hashed = new Promise(resolve => { hashSeen = resolve })
  const store = new MeshStore({worker: async () => {
    const w = await worker()
    return {
      set onmessage(fn) { w.onmessage = event => { fn(event); if (event.data.type === "hash") hashSeen() } },
      set onerror(fn) { w.onerror = fn },
      postMessage: data => w.postMessage(data), terminate: () => w.terminate(),
    }
  }})
  const lease = store.acquire(url(stl(16000)))
  await hashed
  lease.release()
  await assert.rejects(lease.promise, {name: "AbortError"})
  empty(store)
  const a = store.acquire(url(stl())), b = store.acquire(url(stl()))
  a.release()
  assert.equal((await b.promise).prepared.F, 4)
  b.release()
  empty(store)
})

// @tag spec: "clay.stage.worker_facet_order"
test("superseding and destroying SceneObjects invalidates old generations without leaked leases", async () => {
  const store = new MeshStore({worker}), scene = objects(store)
  const server = createServer((req, res) => { res.end(Buffer.from(req.url.includes("slow") ? stl(16000) : stl())) })
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve))
  const base = `http://127.0.0.1:${server.address().port}`
  try {
  const old = scene.apply([row(`${base}/slow.stl`)])
  const current = scene.apply([row(`${base}/current.stl`)])
  assert.deepEqual(await current, [])
  assert.equal(await old, null)
  assert.equal(scene.get("same").resource.prepared.F, 4)
  scene.dispose()
  empty(store)
  const pending = scene.apply([row(`${base}/slow.stl`)])
  scene.dispose()
  assert.equal(await pending, null)
  empty(store)
  } finally { scene.dispose(); server.closeAllConnections(); await new Promise(resolve => server.close(resolve)) }
})

// @tag spec: "clay.stage.feed_isolation"
test("shared facets keep object paint films, burn marks, materials and sections independent", async () => {
  const store = new MeshStore({worker}), lease = store.acquire(url(stl()))
  const a = objects(store), b = objects(store)
  try {
    const resource = await lease.promise
    const labels = new Uint8Array([0, 2, 1, 0]), r = {...row("part.stl"), paint: {url: "paint.bin", colors: ["#ff0000", "#0000ff"]}, marks: {url: "marks.stl", color: "#222222"}}
    const resources = new Map([[r.url, resource], [r.paint.url, {labels}], [r.marks.url, resource]])
    a.commit([r], resources)
    b.commit([{...r, paint: {...r.paint, colors: ["#00ff00", "#ffffff"]}}], new Map([[r.url, resource], [r.paint.url, {labels}], [r.marks.url, resource]]))
    const ea = a.get("same"), eb = b.get("same")
    assert.equal(ea.meshes[0].geometry, eb.meshes[0].geometry)
    assert.notEqual(ea.meshes[0].material, eb.meshes[0].material)
    assert.notEqual(ea.film.material, eb.film.material)
    const pos = resource.geometry.attributes.position.array
    assert.deepEqual(ea.film.geometry.attributes.position.array, new Float32Array([...pos.slice(9, 18), ...pos.slice(18, 27)]))
    const film = ea.film
    a.commit([structuredClone(r)], resources)
    assert.equal(ea.film, film)
    const alias = {...r, url: "part.stl?v=other"}
    resources.set(alias.url, resource)
    a.commit([alias], resources)
    assert.equal(ea.url, alias.url)
    assert.equal(ea.film, film)
    a.commit([{...r, paint: {...r.paint, colors: ["#00ff00", "#ffffff"]}}], resources)
    assert.notEqual(ea.film, film)
    assert.deepEqual(ea.film.geometry.attributes.color.array.slice(-3), new Float32Array([0, 1, 0]))
    a.setStyle({section: true, selected: "same"})
    assert.equal(a.outlines.get(ea.key).hulls[0].geometry, ea.meshes[0].geometry)
    assert.equal(eb.stencil.visible, false)
    assert.equal(eb.meshes[0].material.clippingPlanes[0], b.plane)
    const old = ea.content, unmarked = row("new.stl")
    a.commit([unmarked], new Map())
    assert.equal(ea.content, old)
    assert.equal(ea.row.marks.color, "#222222")
    a.commit([unmarked], new Map([[unmarked.url, resource]]))
    assert.notEqual(ea.content, old)
    assert.equal(ea.marks, null)
    a.dispose()
    assert.equal(eb.film.geometry.attributes.position.count, 6)
  } finally { a.dispose(); b.dispose(); lease.release() }
  empty(store)
})

function glBoundary() {
  const writes = [], allocated = new Set(), bound = new Map()
  const gl = {
    ARRAY_BUFFER: 1, STATIC_DRAW: 2, FLOAT: 3, BYTE: 4, ELEMENT_ARRAY_BUFFER: 5, UNSIGNED_SHORT: 6,
    createBuffer() { const b = {}; allocated.add(b); return b },
    deleteBuffer(b) { allocated.delete(b) },
    bindBuffer(target, buffer) { bound.set(target, buffer) },
    bufferData(target, size) { Object.assign(bound.get(target), {target, bytes: new Uint8Array(size)}) },
    bufferSubData(target, offset, data) {
      bound.get(target).bytes.set(data, offset)
      writes.push({offset, length: data.byteLength})
    },
  }
  return {gl, writes, allocated, renderer: {getContext: () => gl, resetState() {}}}
}

// @tag spec: "clay.stage.worker_facet_order"
test("large real attribute buffers upload one bounded chunk per frame and dispose on source release", async () => {
  const boundary = glBoundary(), geometry = new THREE.BufferGeometry()
  const array = new Float32Array(1400004)
  array[1200000] = 31
  geometry.setAttribute("position", new THREE.BufferAttribute(array, 3))
  let frames = 0, allocated = 0, written = 0
  const upload = await uploadGeometry(boundary.renderer, geometry, {
    nextFrame: async () => { frames++ },
    progress: (a, w) => { allocated += a; written += w },
  })
  assert.equal(frames, Math.ceil(array.byteLength / UPLOAD_CHUNK))
  assert.ok(boundary.writes.every(w => w.length <= UPLOAD_CHUNK))
  assert.equal(written, array.byteLength)
  assert.equal(allocated, written)
  assert.equal(geometry.attributes.position.array, array)
  assert.equal(upload.geometry.attributes.position.count, geometry.attributes.position.count)
  assert.deepEqual(upload.geometry.attributes.position.buffer.bytes, new Uint8Array(array.buffer))
  geometry.dispose()
  assert.equal(boundary.allocated.size, 0)
})

// @tag spec: "clay.stage.worker_facet_order"
test("outline normals share the position upload frame and remain normalized on the GPU", async () => {
  const boundary = glBoundary()
  const {geometry} = hydrateMesh(prepareSTL(stl(), "rim"), "rim")
  let frames = 0
  const upload = await uploadGeometry(boundary.renderer, geometry, {nextFrame: async () => { frames++ }})
  const {smoothNormal} = upload.geometry.attributes
  assert.equal(frames, 1)
  assert.equal(smoothNormal.type, boundary.gl.BYTE)
  assert.equal(smoothNormal.normalized, true)
  assert.equal(smoothNormal.elementSize, 1)
  geometry.dispose()
  assert.equal(boundary.allocated.size, 0)
})

// @tag spec: "clay.stage.worker_facet_order"
test("phone uploads respect typed views, frame capacity and the index target", async () => {
  const boundary = glBoundary(), source = new THREE.BoxGeometry()
  const normals = new Int8Array(new ArrayBuffer(UPLOAD_CHUNK + 16), 5, UPLOAD_CHUNK + 2)
  for (let i = 0; i < normals.length; i++) normals[i] = i % 255 - 127
  source.setAttribute("smoothNormal", new THREE.BufferAttribute(normals, 3, true))
  const frames = []
  const stage = Object.assign(Object.create(Stage.prototype), {renderer: boundary.renderer,
    requestFrame: next => {frames.push(boundary.writes.length); next()}})
  const gpu = await stage.gpuGeometry(source, () => true)
  assert.equal(frames.length, 2)
  const {smoothNormal} = gpu.attributes
  assert.equal(smoothNormal.buffer.target, boundary.gl.ARRAY_BUFFER)
  assert.deepEqual(smoothNormal.buffer.bytes, new Uint8Array(normals.buffer, normals.byteOffset, normals.byteLength))
  assert.equal(gpu.index.buffer.target, boundary.gl.ELEMENT_ARRAY_BUFFER)
  assert.deepEqual(gpu.index.buffer.bytes, new Uint8Array(source.index.array.buffer))
  assert.equal(boundary.writes.slice(frames[0], frames[1]).reduce((s, w) => s + w.length, 0), UPLOAD_CHUNK)
  gpu.dispose()
  source.dispose()
  assert.equal(boundary.allocated.size, 0)
})

// @tag spec: "clay.perf_budgets.resource_accounting"
test("cancelled uploads free temporary GL allocations; cache ledger counts shared ArrayBuffers once", async () => {
  const boundary = glBoundary(), geometry = new THREE.BufferGeometry()
  const array = new Float32Array(1400004)
  geometry.setAttribute("position", new THREE.BufferAttribute(array, 3))
  let valid = true, frames = 0
  await assert.rejects(uploadGeometry(boundary.renderer, geometry, {
    valid: () => valid, nextFrame: async () => { if (++frames === 2) valid = false },
  }), {name: "AbortError"})
  assert.equal(boundary.allocated.size, 0)
  const cache = {array, subset: array.subarray(0, 50), mask: new Uint8Array(100)}
  trackModeCache(geometry, "texture", cache)
  assert.equal(byteLength([geometry.attributes, geometry.userData.modeCaches]), array.byteLength + 100)
})

// @tag spec: "clay.perf_budgets.resource_accounting"
test("Stage counters include pending uploads, shared CPU mode buffers and targets, then release to zero", async () => {
  const boundary = glBoundary(), scene = new THREE.Scene(), geometry = new THREE.BufferGeometry()
  const array = new Float32Array(1400004)
  geometry.setAttribute("position", new THREE.BufferAttribute(array, 3))
  geometry.setAttribute("normal", new THREE.BufferAttribute(new Float32Array(array.length), 3))
  const mask = new Uint8Array(101)
  trackModeCache(geometry, "mask", {mask, shared: array})
  scene.add(new THREE.Mesh(geometry), new THREE.Mesh(geometry))
  const stage = Object.assign(Object.create(Stage.prototype), {
    renderer: boundary.renderer, uploads: new Map(), gpuBytes: 0, uploadBytes: 0, uploadedBytes: 0,
    view: {feed: {scene}},
  })
  const frames = [], original = globalThis.requestAnimationFrame
  globalThis.requestAnimationFrame = callback => frames.push(callback)
  try {
    const uploading = stage.prepareResources([{geometry}], () => true)
    await Promise.resolve()
    assert.equal(stage.resources.pendingUploadBytes, array.byteLength)
    assert.equal(stage.resources.cpuBytes, array.byteLength * 2 + mask.byteLength)
    assert.equal(stage.resources.gpuBytes, array.byteLength)
    const bytes = array.byteLength * 2
    for (let written = 0; written < bytes; written += UPLOAD_CHUNK) {
      assert.equal(frames.length, 1)
      frames.shift()()
      await new Promise(setImmediate)
      assert.equal(stage.resources.uploadedBytes, Math.min(written + UPLOAD_CHUNK, bytes))
    }
    assert.equal(frames.length, 0)
    await uploading
    assert.equal(stage.resources.pendingUploadBytes, 0)
    assert.equal(stage.resources.uploadedBytes, array.byteLength * 2)
    assert.equal(stage.resources.gpuBytes, array.byteLength * 2)
    geometry.dispose()
    scene.clear()
    assert.equal(stage.resources.cpuBytes, 0)
    assert.equal(stage.resources.gpuBytes, 0)
    assert.equal(boundary.allocated.size, 0)
  } finally { globalThis.requestAnimationFrame = original; stage.clearUploads() }
})

// @tag spec: "clay.perf_budgets.resource_accounting"
test("split graph prepares on demand in a worker, counts its transfer copy and caches the result", async () => {
  const store = new MeshStore({worker}), lease = store.acquire(url(stl()))
  try {
    const resource = await lease.promise
    assert.equal(resource.prepared.g, undefined)
    const before = store.stats.cpuBytes
    const pending = resource.prepared.loadGraph()
    assert.equal(store.stats.sourceBytes, resource.prepared.position.byteLength)
    const g = await pending
    assert.equal(g.F, 4)
    assert.equal(g.open.length, 0)
    assert.equal(resource.prepared.g, g)
    assert.equal(store.stats.sourceBytes, 0)
    assert.equal(store.stats.workers, 0)
    assert.equal(store.stats.cpuBytes, before + byteLength(g))
    assert.equal(await resource.prepared.loadGraph(), g)
  } finally { lease.release() }
  empty(store)
})

// @tag spec: "clay.stage.worker_facet_order"
test("last-lease release cancels an in-flight split graph and its temporary transfer bytes", async () => {
  const store = new MeshStore({worker}), lease = store.acquire(url(stl()))
  const resource = await lease.promise
  const pending = resource.prepared.loadGraph()
  assert.ok(store.stats.sourceBytes > 0)
  lease.release()
  await assert.rejects(pending, {name: "AbortError"})
  empty(store)
})

// @tag spec: "clay.stage.worker_facet_order"
test("context cancellation frees partial uploads before the next frame can run", async () => {
  const boundary = glBoundary(), geometry = new THREE.BufferGeometry(), controller = new AbortController()
  geometry.setAttribute("position", new THREE.BufferAttribute(new Float32Array(1400004), 3))
  let next
  const upload = uploadGeometry(boundary.renderer, geometry, {
    signal: controller.signal, nextFrame: () => new Promise(resolve => {next = resolve}),
  })
  assert.equal(boundary.allocated.size, 1)
  controller.abort()
  assert.equal(boundary.allocated.size, 0)
  next()
  await assert.rejects(upload, {name: "AbortError"})
})
