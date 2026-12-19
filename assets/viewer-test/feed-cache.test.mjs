import test from 'node:test'
import assert from 'node:assert/strict'
import * as THREE from '../node_modules/three/build/three.module.js'
import {worker} from './mesh-worker-node.mjs'
import {Feed, FeedCache} from '../js/viewer/feed.js'
import {Stage} from '../js/viewer/stage.js'
import {View} from '../js/viewer/view.js'
import {MeshStore} from '../js/viewer/mesh_store.js'
import {ROLES} from '../js/viewer/objects.js'
import {byteLength} from '../js/viewer/mesh_prepare.js'
globalThis.window = {matchMedia: () => ({matches: false})}
const {Viewer} = await import('../js/viewer/viewer.js')
const theme = () => ({roles: Object.fromEntries(Object.keys(ROLES).map(r => [r, new THREE.Color('#61a6a6')])),
  tint: new THREE.Color('#1177cc'), agent: new THREE.Color('#7711bb'), fail: new THREE.Color('#cc3311')})
const feed = () => new Feed({}, theme())
function stl(scale = 1) {
  const buffer = new ArrayBuffer(84 + 50), view = new DataView(buffer)
  view.setUint32(80, 1, true)
  ;[0, 0, 0, scale, 0, 0, 0, scale, 0].forEach((v, i) => view.setFloat32(96 + i * 4, v, true))
  return buffer
}
const url = scale => `http://fixtures.local/mesh.stl?v=${scale}`
const rows = scale => [{kind: 'object', id: 'same', role: 'part', url: url(scale)}]
async function loadRows(f, input) {
  for (const row of input) f.objects.resource(row.url, {source: stl(Number(new URL(row.url).searchParams.get('v')))})
  assert.deepEqual(await f.objects.apply(input), [])
}

// @tag spec: "clay.stage.resident_views"
// @tag spec: "clay.stage.hash_resources"
test('twenty actual feed eviction flips retain the survivor and release shared worker leases', async () => {
  const store = new MeshStore({worker}), survivor = feed()
  survivor.objects.store = store
  await loadRows(survivor, rows(1))
  const cache = new FeedCache({create: () => { const f = feed(); f.objects.store = store; return f },
    load: record => loadRows(record.feed, record.manifest.objects), bytes: () => ({cpuBytes: store.stats.cpuBytes, gpuBytes: 0}), cpuLimit: 0})
  try {
    cache.register('draft', {objects: rows(1)})
    for (let i = 0; i < 20; i++) {
      const lease = await cache.acquire('draft')
      assert.equal(lease.record.feed.objects.get('same').resource, survivor.objects.get('same').resource)
      assert.equal(cache.evict(lease.record), false)
      lease.release(); assert.equal(cache.trim(), false) // survivor remains outside cache
      assert.equal(lease.record.feed, null)
      assert.equal(store.stats.leases, 1)
      assert.equal(survivor.objects.get('same').resource.geometry.attributes.position.array[3], 1)
    }
    assert.equal(store.parses, 1)
  } finally { cache.dispose(); survivor.dispose() }
  assert.equal(store.stats.cpuBytes, 0)
  assert.equal(store.stats.leases, 0)
})

// @tag spec: "clay.stage.feed_isolation"
// @tag spec: "clay.drafting_views.live_updates"
test('hidden feed updates preserve Main and selection, and same IDs with different geometry differ by verified hash', async () => {
  const store = new MeshStore({worker}), main = feed()
  main.objects.store = store
  const cache = new FeedCache({create: () => {const f = feed(); f.objects.store = store; return f}, load: record => loadRows(record.feed, record.manifest.objects)})
  try {
    await loadRows(main, rows(1))
    const record = cache.register('draft', {objects: rows(1)}), lease = await cache.acquire('draft')
    lease.release()
    record.feed.state.selected = 'same'
    await cache.update('draft', {objects: rows(2)})
    assert.deepEqual([...record.feed.differences(main)], ['same'])
    assert.equal(record.feed.state.selected, 'same')
    assert.equal(main.objects.get('same').resource.geometry.attributes.position.array[3], 1)
    record.feed.setSection({axis: 'x', position: 1})
    assert.equal(main.objects.style.section, false)
    assert.notEqual(record.feed.objects.get('same').meshes[0].material, main.objects.get('same').meshes[0].material)
  } finally { cache.dispose(); main.dispose() }
  assert.equal(store.stats.leases, 0)
})

// @tag spec: "clay.stage.resident_views"
test('LRU respects visible leases and invalidates an in-flight hidden update before publication', async () => {
  let complete
  const cache = new FeedCache({create: feed, load: () => new Promise(resolve => {complete = resolve}), cpuLimit: 0,
    bytes: () => ({cpuBytes: [...cache.records.values()].filter(r => r.feed).length, gpuBytes: 0})})
  const record = cache.register('old', {objects: []}, feed())
  const pending = cache.update('old', {objects: []})
  await Promise.resolve()
  assert.equal(cache.trim(), true)
  complete()
  await assert.rejects(pending, {name: 'AbortError'})
  assert.equal(record.feed, null)
  cache.dispose()
})

// @tag spec: "clay.stage.one_renderer"
// @tag spec: "clay.stage.feed_isolation"
test('four rect projections follow one pose and reset draw state separately', () => {
  const calls = [], main = new View({}, feed())
  const stage = Object.assign(Object.create(Stage.prototype), {view: main, visible: ['main', 'a', 'b', 'c'], width: 390, height: 844,
    feedViews: new Map([['main', main], ...['a', 'b', 'c'].map(id => [id, new View({}, feed())])]),
    drawView: (view, options) => {calls.push([view, options]); return true}})
  main.camera.position.set(5, -20, 10); main.camera.lookAt(0, 0, 0)
  stage.layout(); stage.draw(main, {shadowDirty: true})
  assert.equal(calls.length, 4)
  assert.deepEqual([...stage.feedViews.values()].map(v => v.rect), [
    {x: 0, y: 422, w: 195, h: 422}, {x: 195, y: 422, w: 195, h: 422},
    {x: 0, y: 0, w: 195, h: 422}, {x: 195, y: 0, w: 195, h: 422}])
  for (const v of stage.feedViews.values()) {
    assert.ok(v.camera.position.equals(main.camera.position))
    assert.equal(v.camera.aspect, 195 / 422)
    v.feed.dispose()
  }
})

// @tag spec: "clay.stage.primary_modes"
test('mode entry releases tile leases, binds Main and invalidates pending layout', () => {
  let released = 0, drawn = 0, laid = 0
  const v = Object.assign(Object.create(Viewer.prototype), {stage: {visible: ['draft', 'other'], layoutGeneration: 3,
    feedLeases: [{release: () => released++}], layout: () => laid++, requestRender: () => drawn++}})
  v.mainForMode()
  assert.deepEqual(v.stage.visible, ['main'])
  assert.equal(v.stage.layoutGeneration, 4)
  assert.equal(released, 1); assert.equal(drawn, 1); assert.equal(laid, 1)
})

// @tag spec: "clay.stage.resident_views"
// @tag spec: "clay.perf_budgets.resource_accounting"
test('phone GPU conversion drops every CPU array and releases GL buffers at feed disposal', async () => {
  const f = feed(), geometry = new THREE.BoxGeometry(1, 2, 3).toNonIndexed()
  geometry.computeBoundingBox()
  const resource = {key: 'verified-hash:v1', geometry, box: geometry.boundingBox}
  f.objects.commit([{kind: 'object', id: 'same', role: 'part', url: '/same.stl'}], new Map([['/same.stl', resource]]))
  let released = 0
  f.objects.cache.set('/same.stl', Object.assign(Promise.resolve(resource), {release: () => released++}))
  const allocations = new Set(), gl = {ARRAY_BUFFER: 1, ELEMENT_ARRAY_BUFFER: 2, FLOAT: 3, UNSIGNED_INT: 4, UNSIGNED_SHORT: 5, STATIC_DRAW: 6,
    createBuffer: () => {const b = {}; allocations.add(b); return b}, deleteBuffer: b => allocations.delete(b), bindBuffer() {}, bufferData() {}, bufferSubData() {}}
  const stage = Object.assign(Object.create(Stage.prototype), {renderer: {getContext: () => gl, resetState() {}}, requestFrame: fn => queueMicrotask(fn)})
  await stage.freezeFeed(f, () => true)
  assert.equal(f.objects.gpuOnly, true)
  assert.equal(f.objects.cache.size, 0)
  assert.equal(released, 1)
  assert.equal(byteLength([...f.objects.entries.values()].map(e => e.resource)), 0)
  f.scene.traverse(o => { if (o.geometry) assert.equal(byteLength(o.geometry.attributes), 0) })
  assert.ok(allocations.size > 0)
  assert.equal(stage.pendingGPUBytes, 0)
  f.dispose()
  assert.equal(allocations.size, 0)
})

// @tag spec: "clay.stage.resident_views"
// @tag spec: "clay.studio_sheets.arrival"
test('editing one frozen phone part keeps the other and leases outgoing buffers only for its fade', async () => {
  const allocations = new Set()
  const gl = {ARRAY_BUFFER: 1, ELEMENT_ARRAY_BUFFER: 2, FLOAT: 3, UNSIGNED_INT: 4, UNSIGNED_SHORT: 5, STATIC_DRAW: 6,
    createBuffer: () => {const b = {}; allocations.add(b); return b}, deleteBuffer: b => allocations.delete(b),
    bindBuffer() {}, bufferData() {}, bufferSubData() {}}
  const stage = Object.assign(Object.create(Stage.prototype), {phone: true, renderer: {getContext: () => gl, resetState() {}},
    uploads: new Map(), requestFrame: fn => queueMicrotask(fn), requestRender() {}, enforceLimits() {}, measure: async () => 0,
    layout() {}, feedViews: new Map()})
  const f = feed()
  stage.cache = new FeedCache({load: (record, valid) => stage.loadFeed(record, valid)})
  const record = stage.cache.register('draft', null, f)
  record.refs = 1
  f.objects.worldBox = () => new THREE.Box3()
  f.objects.leaseGPU = geometries => stage.leaseGPU(geometries)
  f.objects.arrivals.now = () => 0
  const part = (id, h) => ({id, role: 'part', url: '/' + h + '.stl', h: h.repeat(64)})
  const loaded = []
  f.objects.resource = async url => {
    loaded.push(url)
    const geometry = new THREE.BoxGeometry(5, 7, 9).toNonIndexed()
    geometry.computeBoundingBox()
    return {key: 'verified:' + url[1].repeat(64), geometry, box: geometry.boundingBox}
  }
  const fixed = part('fixed', 'a')
  const apply = h => stage.updateFeed('draft', {objects: [fixed, part('lid', h)]})
  try {
    await apply('b')
    f.objects.arrivals.clear()
    const kept = f.objects.get('fixed').meshes[0]
    const buffer = () => f.objects.get('lid').resource.geometry.attributes.position.buffer
    const first = buffer()
    await apply('c')
    assert.equal(record.feed, f)
    assert.equal(f.objects.get('fixed').meshes[0], kept)
    assert.deepEqual(loaded, ['/a.stl', '/b.stl', '/c.stl'])
    assert.deepEqual([...f.objects.arrivals.active.keys()], ['lid'])
    const fade = f.objects.arrivals.active.get('lid')
    assert.equal(fade.duration, 200)
    assert.equal(allocations.has(first), true)
    f.objects.arrivals.before(fade.start + 200)()
    assert.equal(allocations.has(first), false)
    assert.equal(allocations.has(buffer()), true)
    await apply('d')
    assert.equal(f.objects.arrivals.active.size, 1)
  } finally { stage.cache.dispose() }
  assert.equal(allocations.size, 0)
  assert.equal(stage.gpuOwners.size, 0)
})

// @tag spec: "clay.stage.resident_views"
test('phone refuses a measured over-40 MB round before any worker or GPU work', async () => {
  const original = globalThis.fetch
  globalThis.fetch = async () => ({ok: true, headers: new Map([['content-length', String(41 * 1024 ** 2)]])})
  const stage = Object.assign(Object.create(Stage.prototype), {cache: {records: new Map([['draft', {manifest: {objects: [{url: '/large.stl'}]}}]])}})
  try { await assert.rejects(stage.admit(['draft']), /40 MB.*Open one feed/) }
  finally { globalThis.fetch = original }
})

// @tag spec: "clay.drafting_views.live_updates"
test('the production cue consumer rejects foreign turns and stale rows without selecting a hidden feed', async () => {
  const cache = new FeedCache()
  cache.register('draft', {objects: [{id: 'same', url: '/old.stl'}]})
  const updates = []
  const v = Object.assign(Object.create(Viewer.prototype), {feedScope: {project_id: 'p', turn_id: 't', running: true},
    stage: {cache, visible: ['main']}, updateFeed: async (id, manifest) => { updates.push(id); cache.register(id, manifest) }})
  const cue = {project_id: 'p', turn_id: 't', feed_id: 'draft', generation: 3, seq: 20, kind: 'part_completed', result: {id: 'same', url: '/new.stl'}}
  const page = {project_id: 'p', turn_id: 't', cues: [cue]}
  await v.applyFeedCues({...page, project_id: 'foreign'})
  await v.applyFeedCues({...page, turn_id: 'old'})
  assert.deepEqual(updates, [])
  await v.applyFeedCues(page)
  await v.applyFeedCues(page)
  await v.applyFeedCues({...page, cues: [{...cue, seq: 21, generation: 2, result: {id: 'same', url: '/stale.stl'}}]})
  assert.deepEqual(updates, ['draft'])
  assert.equal(cache.records.get('draft').manifest.objects[0].url, '/new.stl')
  assert.deepEqual(v.stage.visible, ['main'])
})

// @tag spec: "clay.stage.resident_views"
// @tag spec: "clay.perf_budgets.resource_accounting"
test('GPU buffer owners protect a survivor and pending eviction frees partial allocations immediately', async () => {
  const allocations = new Set(), gl = {ARRAY_BUFFER: 1, FLOAT: 3, STATIC_DRAW: 6,
    createBuffer: () => {const b = {}; allocations.add(b); return b}, deleteBuffer: b => allocations.delete(b), bindBuffer() {}, bufferData() {}, bufferSubData() {}}
  let next
  const stage = Object.assign(Object.create(Stage.prototype), {renderer: {getContext: () => gl, resetState() {}}, requestFrame: fn => {next = fn}})
  const geometry = new THREE.BufferGeometry().setAttribute('position', new THREE.BufferAttribute(new Float32Array([0,0,0, 1,0,0, 0,1,0]), 3))
  const controller = new AbortController()
  const pending = stage.gpuGeometry(geometry, () => true, controller.signal)
  assert.equal(allocations.size, 1)
  controller.abort()
  assert.equal(allocations.size, 0)
  assert.equal(stage.pendingGPUBytes, 0)
  next()
  await assert.rejects(pending, {name: 'AbortError'})
  stage.requestFrame = fn => queueMicrotask(fn)
  const gpu = await stage.gpuGeometry(geometry, () => true)
  const a = feed(), b = feed()
  stage.retainGPU(a, new Set([gpu])); stage.retainGPU(b, new Set([gpu]))
  a.dispose()
  assert.equal(allocations.size, 1)
  b.dispose()
  assert.equal(allocations.size, 0)
  assert.equal(stage.gpuOwners.size, 0)
  geometry.dispose()
})

// @tag spec: "clay.stage.resident_views"
test('numeric LRU CPU and GPU limits evict oldest hidden feeds while preserving the visible lease', async () => {
  const cache = new FeedCache({create: feed, load: () => {}, cpuLimit: 96e6, gpuLimit: 128e6,
    bytes: () => ({cpuBytes: [...cache.records.values()].filter(r => r.feed).length * 40e6,
      gpuBytes: [...cache.records.values()].filter(r => r.feed).length * 50e6})})
  for (const id of ['old', 'new', 'visible']) cache.register(id, {objects: []}, feed())
  const lease = await cache.acquire('visible')
  assert.equal(cache.trim(), true)
  assert.equal(cache.records.get('old').feed, null)
  assert.ok(cache.records.get('new').feed)
  assert.ok(cache.records.get('visible').feed)
  assert.equal(cache.trim({gpuReserve: 90e6}), false)
  assert.ok(cache.records.get('visible').feed)
  lease.release(); cache.dispose()
})

// @tag spec: "clay.stage.context_restore"
test('context loss releases old geometry handles before restoration without dropping CPU data or leases', () => {
  const f = feed(), geometry = new THREE.BoxGeometry(1, 2, 3).toNonIndexed()
  geometry.computeBoundingBox()
  f.objects.commit([{kind:'object', id:'same', role:'part', url:'/same.stl'}], new Map([['/same.stl', {geometry, box:geometry.boundingBox}]]))
  let disposed = 0
  geometry.addEventListener('dispose', () => disposed++)
  const positions = geometry.attributes.position.array
  f.loseContext()
  assert.equal(disposed, 1)
  assert.equal(geometry.attributes.position.array, positions)
  f.restore()
  assert.equal(f.objects.get('same').resource.geometry, geometry)
  assert.equal(geometry.attributes.position.array, positions)
  f.dispose()
})

// @tag spec: "clay.stage.context_restore"
test('a suspended draw or hidden Main preserves its pending shadow rebuild', () => {
  const f = feed()
  const v = Object.assign(Object.create(Viewer.prototype), {state:f.state, objects:f.objects, markers:[], view:{}, shadowDirty:true,
    camera: new THREE.PerspectiveCamera(), controls:{update:()=>false, placeMarker(){}},
    renderer:{domElement:{width:390,height:844},getPixelRatio:()=>1},
    stage:{visible:['main'], draw:()=>false}, guide:{tick:()=>false}, plates:{tick:()=>false},
    colors:{beforeRender(){},place(){}}, split:{tick:()=>false,beforeRender(){},place(){}},
    reduceMotion:{matches:false}, updateGizmo(){},positionLabel(){},placeTags(){}})
  assert.equal(v.renderFrame(), false)
  assert.equal(v.shadowDirty, true)
  v.stage.draw = () => true
  v.stage.visible = ['draft']
  v.renderFrame()
  assert.equal(v.shadowDirty, true)
  v.stage.visible = ['main']
  v.renderFrame()
  assert.equal(v.shadowDirty, false)
  f.dispose()
})

// @tag spec: "clay.stage.resident_views"
test('admission measures the existing authenticated raw download path instead of compressed wire length', async () => {
  const original = globalThis.fetch, requests = []
  globalThis.fetch = async (url, options) => { requests.push({url, options}); return {ok:true,headers:new Map([['content-length','6800000']])} }
  const stage = Object.create(Stage.prototype)
  try {
    assert.equal(await stage.measure({objects:[{url:'/files/owned/mesh.stl?v=7'}]}), 6800000)
    const requested = new URL(requests[0].url)
    assert.equal(requested.pathname, '/files/owned/mesh.stl')
    assert.equal(requested.searchParams.get('v'), '7')
    assert.equal(requested.searchParams.get('download'), '1')
    assert.equal(requests[0].options.method, 'HEAD')
    assert.equal(requests[0].options.credentials, 'same-origin')
  } finally { globalThis.fetch = original }
})

// @tag spec: "clay.stage.feed_isolation"
// @tag spec: "clay.stage.context_restore"
test('a restored selected tile builds from verified GPU geometry without reading CPU triangle arrays', () => {
  const f = feed(), geometry = new THREE.BufferGeometry(), edges = new THREE.BufferGeometry()
  geometry.setAttribute('position', new THREE.GLBufferAttribute({}, 5126, 3, 4, 36))
  geometry.setAttribute('normal', new THREE.GLBufferAttribute({}, 5126, 3, 4, 36))
  edges.setAttribute('position', new THREE.GLBufferAttribute({}, 5126, 3, 4, 24))
  geometry.boundingBox = new THREE.Box3(new THREE.Vector3(-1,-1,-1), new THREE.Vector3(1,1,1))
  geometry.boundingSphere = new THREE.Sphere(new THREE.Vector3(), 2)
  f.objects.style.selected = 'same'
  f.objects.applyGPU([{kind:'object',id:'same',role:'part',url:'/verified.stl'}], new Map([['/verified.stl', {key:'verified:hash',geometry,edges,box:geometry.boundingBox}]]))
  assert.equal(f.objects.gpuOnly, true)
  assert.equal(f.objects.get('same').meshes[0].material.emissive.getHexString(), f.objects.selectColor.getHexString())
  assert.equal(geometry.attributes.position.array, undefined)
  f.dispose(); geometry.dispose(); edges.dispose()
})

// @tag spec: "clay.stage.feed_isolation"
// @tag spec: "clay.stage.resident_views"
test('admission leases shared phone buffers before caps upload, transfers ownership and releases on failure or cancellation', async () => {
  const {meshStore} = await import('../js/viewer/mesh_store.js')
  for (const outcome of ['complete', 'failure', 'cancel']) {
    const allocations = new Set(), gl = {ARRAY_BUFFER: 1, ELEMENT_ARRAY_BUFFER: 2, FLOAT: 3, UNSIGNED_INT: 4, UNSIGNED_SHORT: 5, STATIC_DRAW: 6,
      createBuffer: () => {const b = {}; allocations.add(b); return b}, deleteBuffer: b => allocations.delete(b),
      isBuffer: b => allocations.has(b), bindBuffer() {}, bufferData() {}, bufferSubData() {}}
    const a = feed(), b = feed(), cache = new FeedCache({bytes: () => ({cpuBytes: 0, gpuBytes: 0})})
    const stage = Object.assign(Object.create(Stage.prototype), {phone: true, cache, uploads: new Map(), renderer: {getContext: () => gl, resetState() {}},
      requestFrame: fn => queueMicrotask(fn), requestRender() {}, enforceLimits() {}, measure: async () => 0})
    const geometry = new THREE.BoxGeometry(8, 8, 8).toNonIndexed()
    geometry.computeBoundingBox()
    const row = {kind: 'object', id: 'same', role: 'part', url: 'http://fixtures.local/leased.stl'}
    const resource = {key: 'verified:lease', geometry, box: geometry.boundingBox}
    a.objects.commit([row], new Map([[row.url, resource]]))
    await stage.freezeFeed(a, () => true)
    const buffer = a.objects.get('same').resource.geometry.attributes.position.buffer
    meshStore.identities.set(row.url, resource.key)
    const source = cache.register('source', {objects: [row]}, a), destination = cache.register('destination', {objects: [row]}, b)
    // Keep the fixture box empty only to avoid environment lighting setup. Caps still upload.
    b.objects.worldBox = () => new THREE.Box3()
    let releaseUpload, reachedUpload
    const boundary = new Promise(resolve => {reachedUpload = resolve})
    const original = stage.gpuGeometry
    stage.gpuGeometry = async function(...args) {
      reachedUpload()
      await new Promise(resolve => {releaseUpload = resolve})
      this.gpuGeometry = original
      if (outcome === 'failure') throw new Error('upload failed')
      return original.apply(this, args)
    }
    const pending = stage.loadFeed(destination, () => destination.feed === b)
    await boundary
    assert.equal(gl.isBuffer(buffer), true)
    assert.equal(cache.evict(source), true)
    assert.equal(gl.isBuffer(buffer), true, 'source eviction must preserve the admission lease')
    if (outcome === 'cancel') {
      cache.evict(destination)
      assert.equal(gl.isBuffer(buffer), false, 'cancellation releases the temporary lease immediately')
    }
    releaseUpload()
    if (outcome === 'complete') {
      await pending
      assert.equal(gl.isBuffer(buffer), true, 'completed feed owns buffers without a release gap')
    } else await assert.rejects(pending, outcome === 'failure' ? /upload failed/ : {name: 'AbortError'})
    cache.dispose(); geometry.dispose(); meshStore.identities.delete(row.url)
    assert.equal(allocations.size, 0)
    assert.equal(stage.gpuOwners.size, 0)
  }
})

// @tag spec: "clay.stage.feed_isolation"
test('nonzero X/Y/Z sections place object and ghost caps and invalidate shadows', async () => {
  const {SceneObjects} = await import('../js/viewer/objects.js')
  const f = feed(), main = feed(), geometry = new THREE.BoxGeometry(10, 12, 14)
  geometry.computeBoundingBox()
  const row = {kind: 'object', id: 'same', role: 'part', url: '/box.stl'}
  const resource = {key: 'box', geometry, box: geometry.boundingBox}
  f.objects.commit([row], new Map([[row.url, resource]])); f.objects.pose(0, 0)
  f.ghosts = new SceneObjects(f.scene, f.plane)
  f.ghosts.commit([row], new Map([[row.url, resource]])); f.ghosts.pose(0, 0)
  const viewer = Object.assign(Object.create(Viewer.prototype), {state: f.state, plane: main.plane, objects: main.objects,
    contentBox: () => geometry.boundingBox})
  for (const axis of ['x', 'y', 'z']) {
    f.shadowDirty = false
    f.setSection({axis, position: 3})
    viewer.updatePlane()
    for (const objects of [f.objects, f.ghosts]) {
      assert.deepEqual(objects.caps.position.toArray(), main.objects.caps.position.toArray())
      assert.deepEqual(objects.caps.rotation.toArray(), main.objects.caps.rotation.toArray())
      assert.deepEqual(objects.caps.scale.toArray(), main.objects.caps.scale.toArray())
    }
    assert.equal(f.shadowDirty, true)
  }
  f.dispose(); main.dispose(); geometry.dispose()
})

// @tag spec: "clay.drafting_views.live_updates"
test('overlapping cue pages across two feeds cannot publish an older row after a newer page', async () => {
  const cache = new FeedCache()
  for (const id of ['a', 'b']) cache.register(id, {objects: [{id: 'same', url: '/initial.stl'}]})
  let unblock, entered
  const boundary = new Promise(resolve => {entered = resolve}), publications = []
  const v = Object.assign(Object.create(Viewer.prototype), {feedScope: {project_id: 'p', turn_id: 't', running: true}, stage: {cache},
    updateFeed: async (id, manifest) => {
      if (id === 'a') {entered(); await new Promise(resolve => {unblock = resolve})}
      publications.push([id, manifest.objects[0].url]); cache.register(id, manifest)
    }})
  const cue = (feed_id, seq, url) => ({project_id: 'p', turn_id: 't', feed_id, seq, generation: 1,
    kind: 'part_completed', result: {id: 'same', url}})
  const page = cues => ({project_id: 'p', turn_id: 't', cues})
  const first = v.applyFeedCues(page([cue('a', 1, '/a.stl'), cue('b', 2, '/old.stl')]))
  await boundary
  const second = v.applyFeedCues(page([cue('b', 3, '/new.stl')]))
  const third = v.applyFeedCues(page([cue('b', 2, '/stale.stl')]))
  unblock()
  await Promise.all([first, second, third])
  assert.deepEqual(publications, [['a', '/a.stl'], ['b', '/old.stl'], ['b', '/new.stl']])
  assert.equal(cache.records.get('b').manifest.objects[0].url, '/new.stl')
  assert.equal(cache.records.get('b').cueSeq, 3)
  cache.dispose()
})

// @tag spec: "clay.stage.feed_isolation"
// @tag spec: "clay.drafting_views.live_updates"
test('a resident HEAD failure still publishes a hidden sibling and consumes only published sequences', async () => {
  const store = new MeshStore({worker}), originalFetch = globalThis.fetch, heads = []
  const cache = new FeedCache({load: (record, valid) => stage.loadFeed(record, valid)})
  const stage = Object.assign(Object.create(Stage.prototype), {cache, uploads: new Map(), renderer: {},
    visible: ['main', 'a'], requestRender() {}})
  const v = Object.assign(Object.create(Viewer.prototype), {stage, feedScope: {project_id: 'p', turn_id: 't', running: true}})
  const cue = (feed_id, seq, next) => ({project_id: 'p', turn_id: 't', feed_id, seq, generation: 1,
    kind: 'part_completed', result: {id: 'same', role: 'part', url: next}})
  const page = cues => ({project_id: 'p', turn_id: 't', cues})
  globalThis.fetch = async (input, options) => {
    assert.equal(options.method, 'HEAD'); heads.push(input)
    return {ok: !input.endsWith('/failed.stl'), headers: new Map([['content-length', '134']])}
  }
  try {
    for (const id of ['main', 'a', 'b', 'other']) {
      const f = feed(); f.objects.store = store
      Object.assign(f.theme, {grid: new THREE.Color('#888888'), gridAlpha: 0.2, lights: {key: '#ffffff'}, shadow: 0.2})
      await loadRows(f, rows(1))
      cache.register(id, {objects: rows(1)}, f).refs = id === 'b' ? 0 : 1
    }
    const a = cache.records.get('a'), b = cache.records.get('b'), main = cache.records.get('main'), other = cache.records.get('other')
    const mainManifest = main.manifest, otherManifest = other.manifest
    const mainObject = main.feed.objects.get('same'), otherObject = other.feed.objects.get('same')
    b.feed.objects.resource(url(2), {source: stl(2)})
    await assert.rejects(v.applyFeedCues(page([cue('a', 1, 'http://fixtures.local/failed.stl'), cue('b', 2, url(2))])), /Can't measure these views/)
    assert.equal(a.manifest.objects[0].url, 'http://fixtures.local/failed.stl')
    assert.equal(a.cueSeq, 1, 'a load failure follows manifest publication')
    assert.ok(a.error)
    assert.equal(b.manifest.objects[0].url, url(2))
    assert.equal(b.feed.manifest, b.manifest)
    assert.equal(b.feed.objects.get('same').resource.geometry.attributes.position.array[3], 2)
    assert.equal(b.cueSeq, 2)
    const published = b.manifest, generation = b.generation, measured = heads.length
    await v.applyFeedCues(page([cue('b', 2, url(3))]))
    assert.equal(b.manifest, published); assert.equal(b.generation, generation); assert.equal(heads.length, measured)
    assert.equal(main.manifest, mainManifest); assert.equal(main.feed.objects.get('same'), mainObject)
    assert.equal(other.manifest, otherManifest); assert.equal(other.feed.objects.get('same'), otherObject)
    assert.equal(main.cueSeq, undefined); assert.equal(other.cueSeq, undefined)
    assert.deepEqual(stage.visible, ['main', 'a'])
  } finally { globalThis.fetch = originalFetch; cache.dispose() }
  assert.equal(store.stats.leases, 0)
})

// @tag spec: "clay.drafting_views.live_updates"
test('publication refusals do not consume sequences and all sibling errors are reported after publication', async () => {
  const cache = new FeedCache(), refused = new Error('publication refused'), failed = new Error('load failed')
  for (const id of ['a', 'b', 'c']) cache.register(id, {objects: []})
  const v = Object.assign(Object.create(Viewer.prototype), {stage: {cache}, feedScope: {project_id: 'p', turn_id: 't', running: true},
    updateFeed: async (id, manifest) => {
      if (id === 'a') throw refused
      cache.update(id, manifest)
      if (id === 'c') throw failed
    }})
  const cue = (feed_id, seq, id = 'same') => ({project_id: 'p', turn_id: 't', feed_id, seq, generation: 1,
    kind: 'part_completed', result: {id, url: `/${seq}.stl`}})
  const page = {project_id: 'p', turn_id: 't', cues: [cue('a', 1), cue('c', 2), cue('b', 4), cue('b', 3), cue('b', 5, 'second')]}
  await assert.rejects(v.applyFeedCues(page), error => error instanceof AggregateError &&
    error.errors[0] === refused && error.errors[1] === failed)
  assert.equal(cache.records.get('a').cueSeq, undefined)
  assert.deepEqual(cache.records.get('a').manifest.objects, [])
  assert.equal(cache.records.get('c').cueSeq, 2)
  const b = cache.records.get('b')
  assert.equal(b.cueSeq, 5)
  assert.deepEqual(b.manifest.objects.map(row => row.url), ['/4.stl', '/5.stl'])
  v.updateFeed = (id, manifest) => cache.update(id, manifest)
  await v.applyFeedCues({...page, cues: [cue('a', 1)]})
  assert.equal(cache.records.get('a').cueSeq, 1)
  cache.dispose()
})

// @tag spec: "clay.stage.hash_resources"
// @tag spec: "clay.stage.feed_isolation"
test('changes include explicit appearance and placement with the same verified mesh, independent of temporary styling', async () => {
  const store = new MeshStore({worker}), main = feed(), draft = feed()
  main.objects.store = store; draft.objects.store = store
  try {
    const original = {...rows(1)[0], color: '#ff0000'}
    await loadRows(main, [original]); await loadRows(draft, [original])
    main.objects.setStyle({selected: 'same', wireframe: true})
    draft.objects.setStyle({section: true})
    assert.equal(draft.differences(main).size, 0)
    for (const patch of [{color: '#0000ff'}, {visible: false}, {role: 'context'}, {marks: {color: '#000000'}},
      {matrix: new THREE.Matrix4().makeTranslation(3, 0, 0).toArray()}, {instances: [new THREE.Matrix4().toArray(), new THREE.Matrix4().makeTranslation(4, 0, 0).toArray()]},
      {frames: [new THREE.Matrix4().toArray(), new THREE.Matrix4().makeTranslation(2, 0, 0).toArray()], times: [0, 1]}]) {
      await loadRows(draft, [{...original, ...patch}])
      assert.equal(draft.objects.get('same').resource.key, main.objects.get('same').resource.key)
      assert.deepEqual([...draft.differences(main)], ['same'])
    }
  } finally { main.dispose(); draft.dispose() }
})

// @tag spec: "clay.stage.resident_views"
test('a tile keeps its camera projection while rotation leaves it without pixels', () => {
  const f = feed(), v = new View({}, f)
  try {
    v.resize(390, 244)
    const aspect = v.camera.aspect
    const projection = v.camera.projectionMatrix.elements.slice()
    for (const [w, h] of [[227, 0], [0, 122], [0, 0]]) {
      v.resize(w, h)
      assert.equal(v.camera.aspect, aspect)
      assert.deepEqual(v.camera.projectionMatrix.elements, projection)
      assert.ok(v.camera.projectionMatrixInverse.elements.every(Number.isFinite))
      assert.equal(Stage.prototype.drawView.call({view: v, renderer: {}}, v), false)
    }
    v.resize(422, 120)
    assert.equal(v.camera.aspect, 422 / 120)
    assert.ok(v.camera.projectionMatrix.elements.every(Number.isFinite))
  } finally { f.dispose() }
})

// @tag spec: "agents.proposals_multicam.shared_camera"
test('Fit contains the same box in a narrow Lead tile and a wider Main thumbnail', () => {
  const camera = new THREE.PerspectiveCamera(35, 195 / 170.75, 0.1, 10000)
  camera.up.set(0, 0, 1)
  camera.position.set(150, -150, 120)
  const tiles = [
    {rect: {w: 390, h: 512.25}, camera: new THREE.PerspectiveCamera(35, 390 / 512.25, 0.1, 10000)},
    {rect: {w: 195, h: 170.75}, camera},
  ]
  const v = Object.assign(Object.create(Viewer.prototype), {camera,
    controls: {target: new THREE.Vector3()}, freeRect: () => ({w: 0.96, h: 0.82, cx: 0, cy: 0.02}),
    stage: {multicam: {round: {}}, visible: [0, 1], tileView: id => tiles[id]},
  })
  const box = new THREE.Box3(new THREE.Vector3(-30, -20, 0), new THREE.Vector3(30, 20, 22))
  const pose = v.framing(null, box)
  for (const tile of tiles) {
    tile.camera.up.copy(camera.up)
    tile.camera.position.copy(pose.position)
    tile.camera.lookAt(pose.target)
    tile.camera.updateMatrixWorld()
    for (let i = 0; i < 8; i++) {
      const p = new THREE.Vector3(i & 1 ? box.max.x : box.min.x, i & 2 ? box.max.y : box.min.y, i & 4 ? box.max.z : box.min.z).project(tile.camera)
      assert.ok(Math.abs(p.x) < 1 && Math.abs(p.y) < 1, JSON.stringify(p))
    }
  }
})
