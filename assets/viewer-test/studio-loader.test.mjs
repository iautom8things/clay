import test from 'node:test'
import assert from 'node:assert/strict'
import {readFile} from 'node:fs/promises'
import {runInNewContext} from 'node:vm'
import {spawnSync} from 'node:child_process'
import {SceneObjects} from '../js/viewer/objects.js'
import * as THREE from '../node_modules/three/build/three.module.js'
import harness from '../perf/studio/harness.js'
import {createServer} from 'node:http'
import {MeshStore} from '../js/viewer/mesh_store.js'
import {worker} from './mesh-worker-node.mjs'
// The assets directory is CommonJS for the performance runner. Load this ESM source unchanged.
const source = await readFile(new URL('../js/studio_loader.js', import.meta.url), 'utf8')
const {lazyHook, viewerEvents} = await import(`data:text/javascript;base64,${Buffer.from(source.split("// Shell bootstrap.")[0]).toString('base64')}`)
const entry = await readFile(new URL('../js/app.js', import.meta.url), 'utf8')
// Import the prefetch function without executing the browser theme bootstrap.
const prefetchStart = entry.indexOf('function clayPrefetchScene(')
const prefetchEnd = entry.indexOf('// Start transfers before importing')
assert.ok(prefetchStart >= 0 && prefetchEnd > prefetchStart, 'production prefetch boundaries exist')
const prefetchSource = entry.slice(prefetchStart, prefetchEnd) + '\nexport {clayPrefetchScene as prefetchScene}'
const {prefetchScene} = await import(`data:text/javascript;base64,${Buffer.from(prefetchSource).toString('base64')}`)
const deferred = () => {
  let resolve, reject
  const promise = new Promise((yes, no) => {resolve = yes; reject = no})
  return {promise, resolve, reject}
}
function mount(loading) {
  const registered = new Map(), seen = []
  const hook = Object.assign({handleEvent: (event, callback) => registered.set(event, callback)}, lazyHook(() => loading.promise, viewerEvents))
  hook.mounted()
  return {hook, registered, seen}
}
function studio(seen) {
  return {
    mounted() {
      seen.push('mount')
      this.viewer = {destroy() {seen.push('destroy')}}
      this.handleEvent('viewer:scene', value => seen.push(['scene', value]))
      this.handleEvent('viewer:show', value => seen.push(['show', value]))
    },
    updated() {seen.push('update')},
    reconnected() {seen.push('reconnect')},
    destroyed() {this.viewer?.destroy()},
  }
}

test('early scene/show and lifecycle updates replay once in arrival order', async () => {
  const loading = deferred(), {hook, registered, seen} = mount(loading)
  assert.equal(registered.size, viewerEvents.length)
  registered.get('viewer:scene')({objects: ['first']})
  hook.updated()
  registered.get('viewer:show')({object: 'first'})
  hook.reconnected()
  loading.resolve(studio(seen))
  await hook.studioReady
  assert.deepEqual(seen, ['mount', ['scene', {objects: ['first']}], 'update', ['show', {object: 'first'}], 'reconnect'])
  registered.get('viewer:scene')({objects: ['next']})
  assert.deepEqual(seen.at(-1), ['scene', {objects: ['next']}])
  hook.destroyed()
  assert.equal(seen.at(-1), 'destroy')
})

test('imports resolving out of order stay with their own page and discard a destroyed queue', async () => {
  const a = deferred(), b = deferred(), first = mount(a), second = mount(b)
  first.registered.get('viewer:show')({object: 'old'})
  first.hook.destroyed()
  second.registered.get('viewer:scene')({objects: ['new']})
  b.resolve(studio(second.seen))
  await second.hook.studioReady
  a.resolve(studio(first.seen))
  await first.hook.studioReady
  assert.deepEqual(first.seen, [])
  assert.deepEqual(second.seen, ['mount', ['scene', {objects: ['new']}]])
  second.hook.destroyed()
})

test('navigation while import is pending drops late events and handles import rejection', async () => {
  const loading = deferred(), {hook, registered, seen} = mount(loading)
  hook.destroyed()
  registered.get('viewer:scene')({objects: ['late']})
  loading.reject(new Error('offline'))
  await hook.studioReady
  assert.deepEqual(hook.pendingStudio, [])
  assert.deepEqual(seen, [])
})

// @tag spec: "clay.studio_feedback.startup"
test('the bootstrap restores only the matching Main preview before importing Studio', () => {
  const img = {hidden: true, isConnected: true, removeAttribute(name) { delete this[name] }}
  const root = {dataset: {theme: 'dark'}}
  const el = {dataset: {project: 'a', sceneUrl: '/scene?v=1'}, querySelector: () => img}
  const storage = new Map()
  const context = {
    document: {documentElement: root}, window: new EventTarget(), innerWidth: 1280, innerHeight: 800,
    AbortController, fetch: async () => ({ok: false}), localStorage: {getItem: key => storage.get(key)},
    MutationObserver: class {observe() {} disconnect() {}},
  }
  runInNewContext(entry.slice(prefetchStart, prefetchEnd), context)
  const {clayPrepareStudio: prepare, clayPosterKey: key, clayPosterSlot: slot} = context
  const image = 'data:image/webp;base64,AAAA'
  storage.set(slot(el), JSON.stringify({key: key(el), image}))
  for (const change of [{area: 'draft'}, {sceneUrl: '/scene?v=2'}, {project: 'b'}, {agentRunning: 'true'}]) {
    prepare({...el, dataset: {...el.dataset, ...change}})
    assert.equal(img.src, undefined)
  }
  root.dataset.theme = 'light'
  prepare(el)
  assert.equal(img.src, undefined)
  root.dataset.theme = 'dark'
  const owner = prepare(el)
  assert.equal(owner.poster, undefined)
  assert.equal(img.src, image)
  img.onload()
  assert.equal(img.hidden, false)
  assert.equal(owner.poster, key(el))
  context.innerWidth = 940
  context.window.dispatchEvent(new Event('resize'))
  assert.equal(img.hidden, true)
  assert.equal(owner.poster, null)
  assert.equal(img.src, undefined)
  assert.equal(owner.stopPoster, null)
  context.localStorage.getItem = () => {throw new Error('denied')}
  assert.ok(prepare(el).scene)
})

test('manifest fetch starts immediately, prefetches meshes, and respects cancellation', async () => {
  const manifest = deferred(), requests = [], controller = new AbortController()
  const fetched = prefetchScene({dataset: {sceneUrl: '/manifest'}}, {
    signal: controller.signal,
    fetcher: (url, options) => {requests.push([url, options]); return url === '/manifest' ? manifest.promise : Promise.resolve({ok: true, arrayBuffer: async () => new ArrayBuffer(0)})},
  })
  assert.equal(requests[0][0], '/manifest')
  assert.equal(requests[0][1].signal, controller.signal)
  manifest.resolve({ok: true, json: async () => ({objects: [{url: '/mesh.stl'}]})})
  assert.deepEqual(await fetched.promise, {objects: [{url: '/mesh.stl'}]})
  assert.equal(requests[1][0], '/mesh.stl')
  assert.equal(requests[1][1].cache, 'force-cache')
  controller.abort()
  assert.equal(requests[1][1].signal.aborted, true)
  assert.equal(prefetchScene({dataset: {area: 'draft', sceneUrl: '/main'}}), null)
})

// Replace only the WebGL boundary. Exercise the production hook's scene/show and frame logic.
const viewerSource = (await readFile(new URL('../js/viewer/index.js', import.meta.url), 'utf8'))
  .replace(/from "(\.\.\/studio\/[^"]+)"/g, (_, relative) => `from "${new URL(relative, new URL('../js/viewer/index.js', import.meta.url)).href}"`)
  .replace('import {Viewer} from "./viewer.js"', 'const Viewer = globalThis.__studioTestViewer')
globalThis.window = {location: {href: 'http://studio.test/'}, addEventListener() {}, removeEventListener() {}}
globalThis.document = Object.assign(new EventTarget(), {activeElement: null})
globalThis.ProgressEvent = class extends Event { constructor(type, init) {super(type); Object.assign(this, init)} }
const {Viewer: RealViewer} = await import('../js/viewer/viewer.js')
globalThis.__studioTestViewer = class {
  constructor() {
    this.state = {hasContent: false, loading: 0, error: null}
    this.seen = []
  }
  cancelCamera() {}
  editMode() {return false}
  contentBox() {return new THREE.Box3()}
  setReadOnly() {}
  setRendering() {}
  setUndrawn() {}
  setScene(manifest) {this.seen.push(['scene', manifest]); return this.loading?.promise}
  show(view) {this.seen.push(['show', view])}
  renderFrame() {this.seen.push('draw')}
  destroy() {this.seen.push('destroy')}
}
const production = await import(`data:text/javascript;base64,${Buffer.from(viewerSource).toString('base64')}`)
function mountedViewer(prefetchedScene) {
  const events = new Map(), frames = []
  const hook = Object.assign({
    el: {dataset: {sceneUrl: '/old'}}, prefetchedScene,
    liveSocket: {isConnected: () => true, main: {isConnected: () => true}},
    handleEvent: (event, callback) => events.set(event, callback),
    firstFrame: () => frames.push('frame'),
  }, production.ModelViewer)
  // DOM controls are covered by director-check; this harness isolates WebGL/loading.
  hook.mountDirector = () => {}
  hook.mounted()
  return {hook, events, frames, viewer: hook.viewer}
}

test('a newer pushed scene supersedes the early manifest and show waits for that scene', async () => {
  const old = deferred(), next = deferred()
  const {hook, events, viewer} = mountedViewer({url: '/old', promise: old.promise})
  viewer.loading = next
  events.get('viewer:scene')({objects: ['new']})
  const showing = events.get('viewer:show')({object: 'new'})
  old.resolve({objects: ['old']})
  await Promise.resolve()
  assert.deepEqual(viewer.seen, [['scene', {objects: ['new']}]])
  next.resolve()
  await showing
  assert.deepEqual(viewer.seen.at(-1), ['show', {object: 'new'}])
  hook.destroyed()
})

test('a LiveView scene push supplies its URL patch without another fetch', async t => {
  const {hook, events, viewer} = mountedViewer({url: '/old', promise: Promise.resolve({objects: []})})
  t.after(() => hook.destroyed())
  await hook.sceneLoad
  const fetch = t.mock.method(globalThis, 'fetch', async () => ({ok: true, json: async () => ({objects: ['latest']})}))
  hook.el.dataset.sceneUrl = '/pushed'
  hook.updated()
  await events.get('viewer:scene')({objects: ['pushed']})
  assert.equal(fetch.mock.callCount(), 0)
  assert.deepEqual(viewer.seen.at(-1), ['scene', {objects: ['pushed']}])

  hook.el.dataset.sceneUrl = '/superseded'
  hook.updated()
  hook.el.dataset.sceneUrl = '/latest'
  hook.updated()
  await hook.sceneLoad
  assert.equal(fetch.mock.callCount(), 1)
  assert.equal(fetch.mock.calls[0].arguments[0], '/latest')
  assert.deepEqual(viewer.seen.at(-1), ['scene', {objects: ['latest']}])
})

// @tag spec: "clay.studio_feedback.startup"
test('the first visible frame clears progress but only the fully assembled model becomes a poster', async () => {
  const {hook, viewer, frames} = mountedViewer({url: '/old', promise: Promise.resolve({objects: []})})
  await hook.sceneLoad
  viewer.objects = {arrivals: {active: new Map([['lid', {}]])}}
  viewer.state.hasContent = true
  hook.savePoster = () => viewer.state.rendering ? false : frames.push('poster')
  viewer.renderFrame()
  assert.deepEqual(frames, ['frame'])
  viewer.objects.arrivals.active.clear()
  viewer.state.rendering = true
  viewer.renderFrame()
  assert.deepEqual(frames, ['frame'])
  viewer.state.rendering = false
  viewer.renderFrame()
  viewer.renderFrame()
  assert.deepEqual(frames, ['frame', 'poster'])
  hook.destroyed()
})

// @tag spec: "clay.studio_sheets.arrival"
test('a matching poster hands off to the complete model without suppressing a later arrival', async () => {
  const {hook, viewer, frames} = mountedViewer({url: '/old', promise: Promise.resolve({objects: []})})
  await hook.sceneLoad
  const active = new Map([['lid', {}]])
  viewer.objects = {arrivals: {active, clear: () => active.clear()}}
  hook.hasPoster = () => true
  viewer.state.hasContent = true
  viewer.renderFrame()
  assert.deepEqual(frames, ['frame'])
  assert.equal(active.size, 0)
  active.set('handle', {})
  viewer.renderFrame()
  assert.ok(active.has('handle'))
  hook.destroyed()
})

// @tag spec: "clay.studio_sheets.arrival"
test('a recovered camera leaves the arrival of a new part intact', async () => {
  const {hook, viewer} = mountedViewer({url: '/old', promise: Promise.resolve({objects: []})})
  await hook.sceneLoad
  const active = new Map([['new-part', {}]])
  viewer.objects = {arrivals: {active, clear: () => active.clear()}}
  viewer.restoredCamera = true
  viewer.state.hasContent = true
  viewer.renderFrame()
  assert.ok(active.has('new-part'))
  hook.destroyed()
})

test('progress completes only after a real content draw, and late show cannot run after destruction', async () => {
  const old = deferred(), next = deferred()
  const {hook, events, frames, viewer} = mountedViewer({url: '/old', promise: old.promise})
  viewer.renderFrame()
  assert.deepEqual(frames, [])
  viewer.state.hasContent = true
  viewer.state.loading = 1
  viewer.renderFrame()
  assert.deepEqual(frames, [])
  viewer.state.loading = 0
  viewer.renderFrame()
  viewer.renderFrame()
  assert.deepEqual(frames, ['frame'])
  viewer.loading = next
  events.get('viewer:scene')({objects: ['new']})
  const showing = events.get('viewer:show')({object: 'new'})
  hook.destroyed()
  next.resolve()
  old.resolve({objects: ['old']})
  await showing
  assert.equal(viewer.seen.filter(row => Array.isArray(row) && row[0] === 'show').length, 0)
})


test('the production cache consumes prefetched STL bytes once and releases the raw transfer', async () => {
  const bytes = new TextEncoder().encode(`solid test
facet normal 0 0 1
outer loop
vertex 0 0 0
vertex 2 0 0
vertex 0 3 0
endloop
endfacet
endsolid test`).buffer
  const requests = []
  const manifest = {objects: [{id: 'part', url: '/part.stl?v=one'}]}
  const prefetch = prefetchScene({dataset: {sceneUrl: '/manifest'}}, {
    fetcher: async url => {
      requests.push(url)
      return {ok: true, json: async () => manifest, arrayBuffer: async () => bytes}
    },
  })
  await prefetch.promise
  const store = new MeshStore({worker})
  const objects = new SceneObjects(new THREE.Scene(), new THREE.Plane(), {store})
  const viewer = {objects, destroyed: false}
  production.primePrefetchedMeshes(viewer, prefetch, manifest)
  const resource = await viewer.objects.cache.get('/part.stl?v=one')
  assert.deepEqual(resource.box.min.toArray(), [0, 0, 0])
  assert.deepEqual(resource.box.max.toArray(), [2, 3, 0])
  production.primePrefetchedMeshes(viewer, prefetch, manifest)
  assert.deepEqual(requests, ['/manifest', '/part.stl?v=one'])
  assert.equal(prefetch.meshes.size, 0)
  assert.equal(resource.prepared.F, 1)
  assert.equal(store.stats.parses, 1)
  assert.equal(bytes.byteLength, 0)
  objects.dispose()
  assert.equal(store.stats.leases, 0)
})

test('a destroyed viewer never parses or retries an aborted prefetched transfer', async () => {
  const bytes = deferred(), url = '/part.stl'
  const prefetch = {meshes: new Map([[url, bytes.promise]]), getMesh: () => bytes.promise}
  const store = new MeshStore({worker})
  const objects = new SceneObjects(new THREE.Scene(), new THREE.Plane(), {store})
  const viewer = {objects, destroyed: false}
  production.primePrefetchedMeshes(viewer, prefetch, {objects: [{url}]})
  const pending = viewer.objects.cache.get(url)
  viewer.destroyed = true
  objects.dispose()
  bytes.resolve(null)
  await assert.rejects(pending, {name: 'AbortError'})
  assert.equal(prefetch.meshes.size, 0)
})


test('a confirmed empty scene hides the old poster without claiming a 3D frame', async () => {
  const loaded = deferred()
  const {hook, frames} = mountedViewer({url: '/old', promise: loaded.promise})
  const poster = {hidden: false}
  hook.startupStatus = {textContent: 'Loading model…'}
  hook.el.querySelector = () => poster
  loaded.resolve({objects: []})
  await hook.sceneLoad
  await Promise.resolve()
  assert.equal(poster.hidden, true)
  assert.equal(hook.startupStatus.textContent, 'No model yet')
  assert.deepEqual(frames, [])
  hook.destroyed()
})


test('navigation cancels prefetched bytes through production SceneObjects.dispose without unhandled rejection', () => {
  // Run in a child so a disposal rejection is reported by Node's strict handler.
  const probe = spawnSync(process.execPath, ['--unhandled-rejections=strict', '--input-type=module', '-e', `
    import assert from 'node:assert/strict';
    import {SceneObjects} from './assets/js/viewer/objects.js';
    import * as THREE from './assets/node_modules/three/build/three.module.js';
    const production = await import(${JSON.stringify(`data:text/javascript;base64,${Buffer.from(viewerSource).toString('base64')}`)});
    let resolve;
    const bytes = new Promise(yes => {resolve = yes});
    const url = '/pending.stl';
    const objects = new SceneObjects(new THREE.Scene(), new THREE.Plane());
    const viewer = {objects, destroyed: false};
    const prefetch = {meshes: new Map([[url, bytes]]), getMesh: () => bytes};
    production.primePrefetchedMeshes(viewer, prefetch, {objects: [{url}]});
    viewer.destroyed = true;
    objects.dispose();
    resolve(null);
    await new Promise(yes => setImmediate(yes));
    assert.equal(objects.cache.size, 0);
    assert.equal(prefetch.meshes.size, 0);
  `], {cwd: new URL('../../', import.meta.url), encoding: 'utf8'})
  assert.equal(probe.status, 0, probe.stderr)
})

test('startup settles when one of several real mesh requests fails, with or without partial geometry', async () => {
  const realError = console.error
  const stl = new TextEncoder().encode('solid test\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 2 0 0\nvertex 0 3 0\nendloop\nendfacet\nendsolid test').buffer
  try {
    console.error = () => {}
    for (const partial of [true, false]) {
      const requests = []
      const server = createServer((req, res) => {
        requests.push(req.url)
        res.writeHead(partial && req.url === '/good.stl' ? 200 : 404)
        res.end(Buffer.from(stl))
      })
      await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
      const base = `http://127.0.0.1:${server.address().port}`
      try {
        const old = deferred(), {hook, viewer, frames} = mountedViewer({url: '/old', promise: old.promise})
        const objects = new SceneObjects(new THREE.Scene(), new THREE.Plane(), {store: new MeshStore({worker})})
        viewer.objects = objects
        viewer.applyRows = RealViewer.prototype.applyRows
        viewer.set = values => Object.assign(viewer.state, values)
        viewer.afterContentChange = (_first, error) => Object.assign(viewer.state, {hasContent: objects.list().length > 0, error})
        viewer.setScene = () => viewer.applyRows([
          {kind: 'object', id: 'good', name: 'Good', role: 'part', url: `${base}/good.stl`},
          {kind: 'object', id: 'bad', name: 'Bad', role: 'part', url: `${base}/bad.stl`},
        ])
        hook.startupStatus = {textContent: 'Loading model…'}
        hook.el.querySelector = () => ({hidden: false})
        old.resolve({objects: []})
        await hook.sceneLoad
        await Promise.resolve()
        viewer.renderFrame()
        assert.deepEqual(requests.sort(), ['/bad.stl', '/good.stl'])
        assert.equal(viewer.state.loading, 0)
        assert.equal(objects.list().length, partial ? 1 : 0)
        assert.match(viewer.state.error, /Couldn't load .*Bad/)
        assert.equal(hook.startupStatus.textContent, "Couldn't load the model")
        assert.deepEqual(frames, [])
        hook.destroyed()
        objects.dispose()
      } finally { await new Promise(resolve => server.close(resolve)) }
    }
  } finally {
    console.error = realError
  }
})

test('wire accounting includes bootstrap, shell and shared imports, and requires every gzip measurement', () => {
  const urls = ['app.js', 'studio/studio_loader-abc.js', 'studio/chunk-shared.js', 'studio/index-abc.js'].map(p => `http://localhost/assets/js/${p}`)
  const sizes = [700, 55000, 337, 287500]
  const sample = {
    shell_js_urls: urls.slice(0, 3), required_js_urls: [urls[3], urls[2]],
    resources: urls.map((url, i) => ({url, encoded: sizes[i]})),
    http: urls.map(url => ({url, encoding: 'gzip'})),
  }
  assert.equal(harness.bundleMetrics(structuredClone(sample)).app_gzip_bytes, 56037)
  assert.equal(harness.bundleMetrics(structuredClone(sample)).studio_gzip_bytes, 287500)
  for (const key of ['shell_js_urls', 'required_js_urls']) {
    assert.equal(harness.bundleMetrics({...sample, [key]: null})[key === 'shell_js_urls' ? 'app_gzip_bytes' : 'studio_gzip_bytes'], null)
  }
  for (let i = 0; i < urls.length; i++) {
    const http = sample.http.map((r, j) => i === j ? {...r, encoding: ''} : r)
    const resources = sample.resources.filter((_, j) => i !== j)
    const key = i < 3 ? 'app_gzip_bytes' : 'studio_gzip_bytes'
    assert.equal(harness.bundleMetrics({...sample, http})[key], null)
    assert.equal(harness.bundleMetrics({...sample, resources})[key], null)
  }
})


test('the lazy hook delivers disconnects before and after Studio loads', async () => {
  const loading = deferred(), seen = []
  const lazy = lazyHook(() => loading.promise, [])
  const context = {...lazy}
  context.mounted()
  context.disconnected()
  loading.resolve({mounted() {}, disconnected() { seen.push('down') }, reconnected() { seen.push('up') }})
  await context.studioReady
  context.reconnected()
  context.disconnected()
  assert.deepEqual(seen, ['down', 'up', 'down'])
  context.destroyed()
})

// @tag spec: "clay.studio_feedback.startup"
test('director authority and cue pages survive lazy Studio imports in order', async () => {
  const loading = deferred(), {hook, registered, seen} = mount(loading)
  const state = {project_id: 'owned', turn_id: 'asked', feed_id: 'draft', held: true}
  const cues = {project_id: 'owned', turn_id: 'asked', through_seq: 5, cues: []}
  registered.get('studio:state')(state)
  registered.get('studio:cues')(cues)
  loading.resolve({
    mounted() {
      this.handleEvent('studio:state', state => seen.push(['state', state]))
      this.handleEvent('studio:cues', cues => seen.push(['cues', cues]))
    },
  })
  await hook.studioReady
  assert.deepEqual(seen, [['state', state], ['cues', cues]])
  registered.get('studio:state')({...state, held: false})
  assert.deepEqual(seen.at(-1), ['state', {...state, held: false}])
  hook.destroyed()
  registered.get('studio:cues')(cues)
  assert.equal(seen.length, 3)
})
