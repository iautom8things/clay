import test from 'node:test'
import assert from 'node:assert/strict'
import * as THREE from '../node_modules/three/build/three.module.js'
import {Stage} from '../js/viewer/stage.js'
import {Feed} from '../js/viewer/feed.js'
import {View} from '../js/viewer/view.js'
globalThis.window = {matchMedia: () => ({matches: false})}
const {Viewer} = await import('../js/viewer/viewer.js')
import {ROLES, rowColor} from '../js/viewer/objects.js'

const theme = (color = '#117744') => ({
  roles: Object.fromEntries(Object.keys(ROLES).map(role => [role, new THREE.Color(color)])),
  tint: new THREE.Color('#1177cc'), agent: new THREE.Color('#7711bb'), fail: new THREE.Color('#cc3311'),
})
const feed = () => new Feed({}, theme())
function boundary() {
  const calls = [], pending = new Map()
  let id = 0
  const domElement = Object.assign(new EventTarget(), {setAttribute() {}})
  const methods = names => Object.fromEntries(names.map(name => [name, (...args) => calls.push([name, ...args])]))
  const renderer = {
    domElement, shadowMap: {},
    state: {buffers: {
      color: methods(['setMask']), depth: methods(['setMask']),
      stencil: methods(['setMask', 'setTest', 'setClear']),
    }},
    ...methods(['setPixelRatio', 'setClearColor', 'setSize', 'resetState', 'setRenderTarget', 'setViewport', 'setScissor', 'setScissorTest', 'clear', 'render', 'dispose', 'forceContextLoss']),
  }
  const stage = new Stage({prepend: canvas => assert.equal(canvas, domElement)}, {
    renderer,
    requestFrame: fn => {pending.set(++id, fn); return id},
    cancelFrame: id => pending.delete(id),
  })
  const next = () => {
    const [id, fn] = pending.entries().next().value
    pending.delete(id)
    fn()
  }
  return {stage, renderer, calls, pending, next}
}
function mesh(f, id = 'part', resource = {geometry: new THREE.BoxGeometry(10, 20, 30).toNonIndexed()}) {
  resource.geometry.computeBoundingBox()
  resource.box = resource.geometry.boundingBox.clone()
  f.objects.commit([{kind: 'object', id, role: 'part', url: '/part.stl'}], new Map([['/part.stl', resource]]))
  f.objects.refresh()
  return f.objects.get(id)
}

// @tag spec: "clay.stage.one_renderer"
test('Stage draws view projections through its sole renderer and clears stencil before every pass', () => {
  const b = boundary(), f = feed(), v = new View({}, f)
  v.resize(390, 844)
  b.stage.bind(v, () => b.stage.draw(v))
  assert.equal(v.camera.aspect, 390 / 844)
  b.stage.draw(v, {shadowDirty: true})
  assert.equal(b.renderer.shadowMap.needsUpdate, true)
  b.stage.draw(v)
  assert.equal(b.renderer.shadowMap.needsUpdate, false)
  assert.equal(b.stage.frames, 2)
  assert.deepEqual(b.calls.filter(c => c[0] === 'setScissor'), [['setScissor', 0, 0, 390, 844], ['setScissor', 0, 0, 390, 844]])
  assert.equal(b.calls.filter(c => c[0] === 'resetState').length, 2)
  const draw = b.calls.findIndex(c => c[0] === 'render')
  assert.ok(b.calls.findIndex(c => c[0] === 'clear' && c.slice(1).every(Boolean)) < draw)
  assert.ok(b.calls.findIndex(c => c[0] === 'setMask' && c[1] === 0xff) < draw)
  assert.equal(b.calls[draw][1], f.scene)
  assert.equal(b.calls[draw][2], v.camera)
  b.stage.destroy()
  f.dispose()
})

// @tag spec: "clay.stage.no_idle_frames"
test('demand scheduling coalesces invalidations and never reschedules a settled draw', () => {
  const b = boundary(), f = feed(), v = new View({}, f)
  b.stage.bind(v, () => b.stage.draw(v))
  for (let n = 0; n < 100; n++) b.stage.requestRender()
  assert.equal(b.pending.size, 1)
  b.next()
  assert.equal(b.stage.callbacks, 1)
  assert.equal(b.stage.frames, 1)
  assert.equal(b.pending.size, 0)
  assert.equal(b.stage.timer, null)
  b.stage.destroy()
  b.stage.requestRender()
  assert.equal(b.pending.size, 0)
  f.dispose()
})

// @tag spec: "clay.stage.feed_isolation"
test('same-ID feeds keep materials, role theme, section, selection and sweep uniforms local', () => {
  const a = feed(), b = feed(), ea = mesh(a), eb = mesh(b, 'part', ea.resource)
  a.state.selected = 'part'
  a.plane.constant = 12
  a.objects.setStyle({selected: 'part', section: true})
  a.objects.sweep.uRender.value = 1
  a.objects.setTheme({...theme('#ff0000'), tint: new THREE.Color('#0000ff')})
  assert.equal(b.state.selected, null)
  assert.equal(b.objects.style.selected, null)
  assert.equal(b.objects.style.section, false)
  assert.equal(b.plane.constant, 1e9)
  assert.equal(b.objects.sweep.uRender.value, 0)
  assert.notEqual(ea.meshes[0].material.color.getHex(), eb.meshes[0].material.color.getHex())
  assert.notEqual(a.objects.roles.part.color, b.objects.roles.part.color)
  assert.equal(rowColor(ea.row), a.objects.rowColor(ea.row))
  assert.equal(rowColor(eb.row), b.objects.rowColor(eb.row))
  assert.notEqual(rowColor(ea.row), rowColor(eb.row))
  const shader = () => ({uniforms: {}, vertexShader: '', fragmentShader: ''})
  const sa = shader(), sb = shader()
  ea.meshes[0].material.onBeforeCompile(sa)
  eb.meshes[0].material.onBeforeCompile(sb)
  assert.equal(sa.uniforms.uRender, a.objects.sweep.uRender)
  assert.equal(sb.uniforms.uRender, b.objects.sweep.uRender)
  assert.notEqual(sa.uniforms.uRender, sb.uniforms.uRender)
  assert.notEqual(ea.group.matrix, eb.group.matrix)
  assert.equal(ea.meshes[0].geometry, eb.meshes[0].geometry)
  const labels = new Uint8Array(ea.resource.geometry.attributes.position.count / 3).fill(1)
  const painted = {...ea.row, paint: {url: '/paint.bin', colors: ['#ffcc00']}, marks: {url: '/marks.stl', color: '#111111'}}
  a.objects.commit([painted], new Map([['/part.stl', ea.resource], ['/paint.bin', {labels}], ['/marks.stl', ea.resource]]))
  assert.ok(ea.film)
  assert.ok(ea.marks)
  assert.equal(eb.film, null)
  assert.equal(eb.marks, null)
  ea.base.makeTranslation(30, 40, 50)
  a.objects.pose(0, 0)
  b.objects.pose(0, 0)
  assert.notDeepEqual(ea.group.matrix.toArray(), eb.group.matrix.toArray())
  assert.equal(eb.group.matrix.elements[12], 0)
  assert.equal(eb.meshes[0].material.clippingPlanes[0], b.plane)
  assert.equal(ROLES.part.color, '#61a6a6')
  a.dispose(); b.dispose()
})

// @tag spec: "clay.stage.context_restore"
test('loss cancels pending work, suppresses draws, then restores retained GPU data before one invalidation', () => {
  const b = boundary(), f = feed(), v = new View({}, f), entry = mesh(f)
  f.state.selected = 'part'
  f.state.section = true
  f.plane.constant = 7
  const geometry = entry.meshes[0].geometry, material = entry.meshes[0].material
  const texture = material.map = new THREE.DataTexture(new Uint8Array([255, 0, 0, 255]), 1, 1)
  const versions = [geometry.attributes.position.version, material.version, texture.version]
  const light = new THREE.DirectionalLight()
  light.castShadow = true
  light.shadow.map = new THREE.WebGLRenderTarget(8, 8)
  f.scene.add(light)
  b.stage.bind(v, () => b.stage.draw(v), () => f.restore(), () => f.loseContext())
  b.stage.requestRender()
  const lost = new Event('webglcontextlost', {cancelable: true})
  b.renderer.domElement.dispatchEvent(lost)
  assert.equal(lost.defaultPrevented, true)
  assert.equal(b.pending.size, 0)
  assert.equal(b.stage.draw(v), false)
  b.stage.requestRender()
  assert.equal(b.pending.size, 0)
  b.renderer.domElement.dispatchEvent(new Event('webglcontextrestored'))
  assert.equal(b.pending.size, 1)
  assert.equal(light.shadow.map, null)
  assert.ok(geometry.attributes.position.version > versions[0])
  assert.ok(material.version > versions[1])
  assert.ok(texture.version > versions[2])
  assert.equal(f.objects.get('part'), entry)
  assert.equal(f.state.selected, 'part')
  assert.equal(f.plane.constant, 7)
  b.next()
  assert.equal(b.stage.frames, 1)
  assert.equal(b.pending.size, 0)
  b.stage.destroy()
  b.renderer.domElement.dispatchEvent(new Event('webglcontextrestored'))
  assert.equal(b.pending.size, 0)
  texture.dispose(); f.dispose()
})

// @tag spec: "clay.stage.context_restore"
test('destroying a feed invalidates a pending generation before its resource resolves', async () => {
  const f = feed()
  let resolve
  const pending = new Promise(yes => {resolve = yes})
  const geometry = new THREE.BoxGeometry()
  geometry.computeBoundingBox()
  f.objects.cache.set('/slow.stl', pending)
  const applying = f.objects.apply([{id: 'slow', kind: 'object', role: 'part', url: '/slow.stl'}])
  f.dispose()
  resolve({geometry, box: geometry.boundingBox})
  assert.equal(await applying, null)
  assert.equal(f.objects.entries.size, 0)
  assert.equal(f.objects.cache.size, 0)
})

// Use the real Viewer update pass, replacing mode/DOM boundaries only.
function frameViewer() {
  const f = feed(), v = new View({}, f), b = boundary()
  const viewer = Object.assign(Object.create(Viewer.prototype), {
    feed: f, view: v, stage: b.stage, renderer: b.renderer, state: f.state,
    objects: f.objects, camera: v.camera, markers: [],
    controls: {update: () => false, placeMarker() {}},
    guide: {tick: () => false}, plates: {tick: () => false},
    split: {tick: () => false, beforeRender() {}, place() {}},
    colors: {beforeRender() {}, place() {}},
    reduceMotion: {matches: false},
    updateGizmo() {}, positionLabel() {}, placeTags() {},
  })
  b.renderer.domElement.width = 390
  b.renderer.domElement.height = 844
  b.renderer.getPixelRatio = () => 1
  b.stage.bind(v, () => viewer.renderFrame())
  return {viewer, f, ...b}
}

// @tag spec: "clay.studio_director.handoff"
test('a running turn needs an immediate first fit unless the page already owns a camera', () => {
  const {viewer} = frameViewer()
  const box = new THREE.Box3(new THREE.Vector3(75, 80, 0), new THREE.Vector3(390, 285, 130))
  const fitted = []
  viewer.directed = true
  viewer.fit = (dir, target, options) => fitted.push([target, options])
  viewer.frameFirstContent(box)
  assert.deepEqual(fitted, [[box, {animate: false}]])
  viewer.restoredCamera = true
  viewer.frameFirstContent(box)
  viewer.restoredCamera = false
  viewer.controls.inputAt = 1
  viewer.frameFirstContent(box)
  assert.equal(fitted.length, 1)
})

// @tag spec: "clay.studio_feedback.startup"
test('a scheduled draw cannot expose the first mesh from the startup camera during compilation', async () => {
  const {viewer, f, renderer, next, stage} = frameViewer()
  const geometry = new THREE.BoxGeometry(350, 220, 75).toNonIndexed().translate(200, 100, 40)
  geometry.computeBoundingBox()
  const compiling = Promise.withResolvers(), compiled = Promise.withResolvers(), frames = []
  f.objects.resource = async () => ({geometry, box: geometry.boundingBox.clone()})
  f.objects.compileMaterials = () => { compiling.resolve(); return compiled.promise }
  renderer.render = (_, camera) => frames.push(camera.position.clone())
  Object.assign(viewer, {
    set(patch) {Object.assign(this.state, patch); this.requestRender()},
    hintOnce() {}, rebuildGrid() {}, refreshSelection() {}, syncTags() {}, offerFit() {},
    updatePose() { f.objects.refresh() },
    freeRect: () => ({cx: 0, cy: 0, w: 1, h: 1}),
  })
  viewer.plates.rescene = () => {}
  Object.assign(viewer.controls, {
    coarse: {matches: false}, stopCoast() {}, forgetPivot() {},
    placement: (position, target) => ({position, target, zoom: 1}),
    setPose({position}) {viewer.camera.position.copy(position)},
  })
  const start = viewer.camera.position.clone()
  viewer.state.awaitingScene = true
  const load = viewer.setScene({objects: [{id: 'box', role: 'part', url: '/box.stl'}]})
  await compiling.promise
  assert.equal(viewer.state.awaitingScene, false)
  assert.equal(viewer.state.loading, 1)
  next()
  assert.deepEqual(frames, [])
  assert.equal(stage.firstContentAt, undefined)
  compiled.resolve()
  await load
  next()
  assert.equal(frames.length, 1)
  assert.equal(viewer.fitted, true)
  assert.ok(frames[0].distanceTo(geometry.boundingBox.getCenter(new THREE.Vector3())) > start.length())
  assert.ok(frames[0].equals(viewer.camera.position))

  // The last fitted view must remain interactive while a replacement loads.
  viewer.state.loading = 1
  viewer.requestRender()
  next()
  assert.equal(frames.length, 2)
  stage.destroy()
  f.dispose()
})

// @tag spec: "clay.perf_budgets.idle"
// @tag spec: "clay.stage.no_idle_frames"
test('held presence requests at most 30 fps then becomes static at thirty seconds, including reduced motion', () => {
  const b = frameViewer(), {viewer: v} = b
  mesh(b.f)
  v.state.hasContent = true
  v.state.rendering = true
  // A held job at 60 seconds has a stable tint and no moving band.
  v.sweepStart = performance.now() - 60_000
  v.objects.sweep.uRender.value = 1
  v.renderFrame()
  assert.equal(b.pending.size, 0)
  assert.equal(b.stage.timer, null)
  assert.equal(v.objects.sweep.uPhase.value, -1)
  // The live band uses the production scheduler delay.
  v.sweepStart = performance.now()
  v.renderFrame()
  assert.notEqual(b.stage.timer, null)
  assert.equal(b.pending.size, 0)
  b.stage.cancel()
  // Reduced motion is still immediately.
  v.reduceMotion.matches = true
  v.renderFrame()
  assert.equal(b.stage.timer, null)
  assert.equal(b.pending.size, 0)
  assert.equal(v.objects.sweep.uPhase.value, -1)
  b.stage.destroy(); b.f.dispose()
})

// @tag spec: "clay.stage.one_renderer"
test('personal camera updates keep full cadence while presence is moving', () => {
  const b = frameViewer(), v = b.viewer
  v.controls.update = () => true
  v.state.hasContent = v.state.rendering = true
  v.sweepStart = performance.now()
  v.objects.sweep.uRender.value = 1
  v.renderFrame()
  assert.equal(b.pending.size, 1)
  assert.equal(b.stage.timer, null)
  b.stage.destroy(); b.f.dispose()
})

// @tag spec: "clay.scene.world_transform_chain"
// @tag spec: "clay.stage.one_renderer"
test('server scene matrices retain their world pose in the Stage', () => {
  // ExUnit supplies Scene.world_matrix output. The standalone viewer run uses the
  // same row-major fixture so both entry points check the world-space convention.
  const matrix = JSON.parse(process.env.CLAY_STAGE_MATRIX || '[0,-1,0,98,1,0,0,1,0,0,1,5.4,0,0,0,1]')
  const f = feed(), b = boundary(), v = new View({}, f), e = mesh(f)
  f.objects.commit([{...e.row, matrix}], new Map([['/part.stl', e.resource]]))
  f.objects.pose(0, 0)
  f.scene.updateMatrixWorld(true)
  const at = new THREE.Vector3().setFromMatrixPosition(e.group.matrixWorld)
  assert.ok(at.distanceTo(new THREE.Vector3(98, 1, 5.4)) < 1e-8)
  b.stage.draw(v)
  assert.equal(b.calls.find(c => c[0] === 'render')[1], f.scene)
  const before = e.group.matrixWorld.clone()
  f.restore()
  assert.ok(before.equals(e.group.matrixWorld))
  b.stage.destroy(); f.dispose()
})

// @tag spec: "clay.stage.context_restore"
test('a load superseded during context loss cannot replace the current restored generation', async () => {
  const f = feed(), b = boundary(), v = new View({}, f)
  let resolve
  const old = new Promise(yes => {resolve = yes})
  f.objects.cache.set('/old.stl', old)
  const current = new THREE.BoxGeometry(2, 3, 4)
  current.computeBoundingBox()
  f.objects.cache.set('/current.stl', Promise.resolve({geometry: current, box: current.boundingBox}))
  const stale = f.objects.apply([{id: 'part', kind: 'object', role: 'part', url: '/old.stl'}])
  b.stage.bind(v, () => b.stage.draw(v), () => f.restore(), () => f.loseContext())
  b.renderer.domElement.dispatchEvent(new Event('webglcontextlost', {cancelable: true}))
  await f.objects.apply([{id: 'part', kind: 'object', role: 'part', url: '/current.stl'}])
  b.renderer.domElement.dispatchEvent(new Event('webglcontextrestored'))
  const entry = f.objects.get('part')
  resolve({geometry: current, box: current.boundingBox})
  assert.equal(await stale, null)
  assert.equal(f.objects.get('part'), entry)
  assert.equal(entry.url, '/current.stl')
  b.next()
  assert.equal(b.stage.frames, 1)
  b.stage.destroy(); f.dispose()
})

// @tag spec: "agents.proposals_multicam.tile_live"
test('tileView keeps a contender feed on screen while reloading and never flashes Main', () => {
  const contenderView = {id: 'contender-view'}
  const seedView = {id: 'seed-view', seed: true}
  const f = feed()
  const record = {id: 'a', feed: f, loading: Promise.resolve()}
  const stage = Object.assign(Object.create(Stage.prototype), {
    cache: {records: new Map([['a', record]])},
    feedViews: new Map([['a', contenderView]]),
    seedViews: new Map([['a', seedView]]),
  })
  // Before the first manifest lands, the seed view (Main) stands in.
  f.state.loading = 1
  assert.equal(stage.tileView('a'), seedView)

  // Once the contender has loaded once, subsequent reloads keep its last valid frame on screen.
  f.manifest = {objects: [{id: 'part'}]}
  assert.equal(stage.tileView('a'), contenderView)

  // If the feed itself is in an error state, fall back cleanly.
  f.state.error = 'Failed'
  assert.equal(stage.tileView('a'), seedView)
  f.dispose()
})

test('measure runs HEAD requests in parallel and caches lengths per versioned URL', async () => {
  const original = globalThis.fetch
  let inFlight = 0, maxInFlight = 0, calls = 0
  globalThis.fetch = async () => {
    calls++
    inFlight++
    maxInFlight = Math.max(maxInFlight, inFlight)
    await new Promise(resolve => setTimeout(resolve, 10))
    inFlight--
    return {ok: true, headers: new Map([['content-length', '1000']])}
  }
  const stage = Object.create(Stage.prototype)
  try {
    const m = {objects: [{url: '/files/p/a.stl?v=1'}, {url: '/files/p/b.stl?v=1'}, {url: '/files/p/c.stl?v=1'}]}
    assert.equal(await stage.measure(m), 3000)
    assert.equal(maxInFlight, 3, 'all three HEAD requests ran in parallel')
    assert.equal(calls, 3)

    // Re-measuring the same versioned URLs (e.g., color-only edit) hits cache with zero HEADs.
    assert.equal(await stage.measure(m), 3000)
    assert.equal(calls, 3)
  } finally {
    globalThis.fetch = original
  }
})
