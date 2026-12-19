import assert from "node:assert/strict"
import {test} from "node:test"
import * as THREE from "three"
import {worker} from "./mesh-worker-node.mjs"
import {MeshStore} from "../js/viewer/mesh_store.js"
import {IDPicker} from "../js/viewer/id_pick.js"
import {SceneObjects} from "../js/viewer/objects.js"
import {prepareSTL, hydrateMesh} from "../js/viewer/mesh_prepare.js"
import {Director} from "../js/studio/director.js"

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

test("MeshStore LRU retains released meshes for instant versioned re-acquire and evicts cleanly", async () => {
  const store = new MeshStore({worker, lruBytes: 1024 * 1024})
  const urlA = "http://127.0.0.1:1/part.stl?v=abc123"
  const leaseA = store.acquire(urlA, {source: Promise.resolve(stl(4))})
  try {
    const resA = await leaseA.promise
    let disposed = 0
    resA.geometry.addEventListener("dispose", () => disposed++)
    leaseA.release()
    // Retained in LRU instead of immediately disposed.
    assert.equal(disposed, 0)
    assert.equal(store.lru.size, 1)

    // Re-acquiring the same versioned URL promotes immediately without worker parse.
    const leaseA2 = store.acquire(urlA)
    const resA2 = await leaseA2.promise
    assert.equal(resA2, resA)
    assert.equal(store.stats.parses, 1)
    assert.equal(store.lru.size, 0)
    leaseA2.release()
    assert.equal(disposed, 0)

    store.clearCache()
    assert.equal(disposed, 1)
    assert.equal(store.lru.size, 0)
  } finally {
    store.clearCache()
  }
})

test("MeshStore keeps an idle worker warm across sequential tasks", async () => {
  let spawns = 0
  let terminates = 0
  const store = new MeshStore({
    concurrency: 1,
    idleWorkerMs: 5_000,
    worker: async () => {
      spawns++
      const w = await worker()
      const orig = w.terminate
      w.terminate = () => { terminates++; return orig() }
      return w
    },
  })
  const u1 = `data:application/octet-stream;base64,${Buffer.from(stl(4)).toString("base64")}#1`
  const u2 = `data:application/octet-stream;base64,${Buffer.from(stl(8)).toString("base64")}#2`
  const l1 = store.acquire(u1)
  try {
    await l1.promise
    assert.equal(spawns, 1)
    assert.equal(terminates, 0)
    assert.equal(store.idle.length, 1)

    const l2 = store.acquire(u2)
    await l2.promise
    // Reused the warm worker without spawning a second one.
    assert.equal(spawns, 1)
    assert.equal(terminates, 0)
    l2.release()
  } finally {
    l1.release()
    store.disposeIdle()
  }
  assert.equal(terminates, 1)
})

test("IDPicker reuses ShaderMaterial per side across picks and skips normal pass when requested", () => {
  let renderCalls = 0
  const renderer = {
    shadowMap: {enabled: true},
    getRenderTarget: () => null,
    getViewport: v => v.set(0, 0, 100, 100),
    getScissor: v => v.set(0, 0, 100, 100),
    getScissorTest: () => false,
    getClearColor: c => c.set(0),
    getClearAlpha: () => 1,
    resetState() {},
    setRenderTarget() {},
    setScissorTest() {},
    setClearColor() {},
    clear() {},
    render(scene) {
      renderCalls++
      scene.traverse(o => { if (o.isMesh && o.onBeforeRender) o.onBeforeRender() })
    },
    readRenderTargetPixels(_t, _x, _y, _w, _h, out) {
      out[0] = 1; out[1] = 0; out[2] = 0; out[3] = 255
    },
    setViewport() {},
    setScissor() {},
  }
  const picker = new IDPicker(renderer)
  const geometry = new THREE.BoxGeometry(10, 10, 10)
  const material = new THREE.MeshStandardMaterial({side: THREE.FrontSide})
  const mesh = new THREE.Mesh(geometry, material)
  const entry = {key: "object:box", id: "box", row: {role: "part"}, group: {visible: true}, meshes: [mesh]}
  const view = {
    rect: {w: 100, h: 100},
    camera: new THREE.PerspectiveCamera(45, 1, 0.1, 1000),
    feed: {
      id: "main",
      plane: new THREE.Plane(new THREE.Vector3(0, 0, -1), 1e9),
      scene: {updateMatrixWorld() {}},
      objects: {entries: new Map([[entry.key, entry]])},
    },
  }
  try {
    const hit1 = picker.pick(view, 50, 50)
    assert.equal(hit1.entry, entry)
    assert.equal(picker.materials.size, 1)
    assert.equal(renderCalls, 3)
    const matRef = picker.materials.get(THREE.FrontSide)

    renderCalls = 0
    const hit2 = picker.pick(view, 50, 50, g => g, {normal: false})
    assert.equal(hit2.entry, entry)
    // Exact same ShaderMaterial instance reused, and normal pass skipped (2 passes instead of 3).
    assert.equal(picker.materials.get(THREE.FrontSide), matRef)
    assert.equal(renderCalls, 2)
  } finally {
    picker.dispose()
    geometry.dispose()
    material.dispose()
  }
  assert.equal(picker.materials.size, 0)
})

test("SceneObjects recolor and patchStyle update materials in place without rebuilding content", () => {
  const store = new MeshStore({worker})
  const scene = new SceneObjects(new THREE.Scene(), new THREE.Plane(new THREE.Vector3(0, 0, -1), 1e9), {store})
  const resource = hydrateMesh(prepareSTL(stl(4), "recolor-key"), "recolor-key")
  const row = {kind: "object", id: "box", name: "Box", role: "part", color: "#336699", visible: true, url: "/box.stl"}
  try {
    const rebuilt1 = scene.commit([row], new Map([["/box.stl", resource]]))
    assert.equal(rebuilt1, true)
    const e = scene.get("box")
    const originalContent = e.content
    const originalMat = e.meshes[0].material

    // Color-only commit mutates material color in place without rebuilding.
    const rebuilt2 = scene.commit([{...row, color: "#ff5500"}], new Map([["/box.stl", resource]]))
    assert.equal(rebuilt2, false)
    assert.equal(e.content, originalContent)
    assert.equal(e.meshes[0].material, originalMat)
    assert.equal(e.meshes[0].material.color.getHexString(), "ff5500")

    // Optimistic patchStyle updates visibility, color, and name directly.
    assert.equal(scene.patchStyle("box", {color: "#00aa44", visible: false, name: "Lid"}), true)
    assert.equal(e.content, originalContent)
    assert.equal(e.meshes[0].material.color.getHexString(), "00aa44")
    assert.equal(e.group.visible, false)
    assert.equal(e.row.name, "Lid")
  } finally {
    scene.dispose()
    resource.geometry.dispose()
    resource.edges.dispose()
  }
})

test("Director.hold coalesces repeated wheel ticks while already locally held", () => {
  const sent = []
  const viewer = {cancelCamera() {}, moveCamera() {}, requestRender() {}}
  const director = new Director({
    viewer,
    send: (event, payload) => sent.push([event, payload]),
    changed: () => {},
  })
  director.update({running: true, project_id: "p1", turn_id: "t1", feed_id: "main", held: false})
  director.hold()
  director.hold()
  director.hold()
  assert.equal(sent.filter(([e]) => e === "hold").length, 1)
})

test("Navigation.placeMarker accepts precomputed CSS dimensions without forcing layout reads", async () => {
  const {Navigation} = await import("../js/viewer/navigation.js")
  let layoutReads = 0
  const canvas = {
    get clientWidth() { layoutReads++; return 800 },
    get clientHeight() { layoutReads++; return 600 },
  }
  const marker = {style: {transform: ""}}
  const nav = Object.create(Navigation.prototype)
  nav.canvas = canvas
  nav.marker = marker
  nav.markerAt = new THREE.Vector3(0, 0, 0)
  nav.ndc = () => ({x: 0, y: 0})

  nav.placeMarker(800, 600)
  assert.equal(layoutReads, 0)
  assert.equal(marker.style.transform, "translate(400px, 300px)")
})
