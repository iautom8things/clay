import * as THREE from "three"
import {STLLoader} from "three/examples/jsm/loaders/STLLoader.js"
import {prepareLines} from "./helpers.js"
import * as parts from "./parts.js"

// Bump whenever a worker changes the prepared mesh format.
export const MESH_VERSION = "stl-facets-2"

export function buffers(value, found = new Set(), seen = new Set()) {
  if (!value || typeof value !== "object" || seen.has(value)) return found
  seen.add(value)
  if (ArrayBuffer.isView(value)) found.add(value.buffer)
  else if (value instanceof ArrayBuffer) found.add(value)
  else if (value instanceof Map || value instanceof Set) for (const v of value.values()) buffers(v, found, seen)
  else for (const v of Object.values(value)) buffers(v, found, seen)
  return found
}
export const byteLength = value => [...buffers(value)].reduce((n, b) => n + b.byteLength, 0)

export function prepareSTL(buffer, hash) {
  const start = performance.now()
  const geometry = new STLLoader().parse(buffer)
  geometry.computeBoundingBox()
  geometry.computeBoundingSphere()
  const position = geometry.attributes.position.array
  const tree = parts.prepare(position)
  tree.sha256 = hash
  const bvh = parts.bvhFor(position)
  const {edges, smoothNormal} = prepareLines(geometry)
  geometry.setAttribute("smoothNormal", smoothNormal)
  const order = new Uint32Array(3 * tree.F)
  for (let k = 0; k < tree.F; k++) for (let j = 0; j < 3; j++) order[3 * k + j] = 3 * tree.faceOrder[k] + j
  return {
    attributes: Object.fromEntries(Object.entries(geometry.attributes).map(([name, a]) => [name, {array: a.array, itemSize: a.itemSize, normalized: a.normalized}])),
    box: [...geometry.boundingBox.min.toArray(), ...geometry.boundingBox.max.toArray()],
    sphere: {center: geometry.boundingSphere.center.toArray(), radius: geometry.boundingSphere.radius},
    edges, tree, bvh, order, plane: parts.mirror(tree), ms: performance.now() - start,
  }
}

export function hydrateMesh(data, key) {
  const geometry = new THREE.BufferGeometry()
  for (const [name, a] of Object.entries(data.attributes)) geometry.setAttribute(name, new THREE.BufferAttribute(a.array, a.itemSize, a.normalized))
  geometry.boundingBox = new THREE.Box3(new THREE.Vector3(...data.box.slice(0, 3)), new THREE.Vector3(...data.box.slice(3)))
  geometry.boundingSphere = new THREE.Sphere(new THREE.Vector3(...data.sphere.center), data.sphere.radius)
  const edges = new THREE.BufferGeometry().setAttribute("position", new THREE.BufferAttribute(data.edges, 3))
  edges.boundingBox = geometry.boundingBox
  edges.boundingSphere = geometry.boundingSphere
  const prep = {geometry, position: geometry.attributes.position.array, tree: data.tree, bvh: data.bvh, order: data.order, plane: data.plane, F: data.tree.F, ms: data.ms}
  geometry.userData.prepared = prep
  parts.installBVH(prep.position, prep.bvh)
  const resource = {key, geometry, edges, box: geometry.boundingBox, prepared: prep, cpuBytes: byteLength(data)}
  return resource
}

export function disposeMesh(resource) {
  // Drop the cycle as well as GL buffers. Weak mode caches then lose their keys.
  delete resource.geometry.userData.prepared
  delete resource.geometry.userData.modeCaches
  resource.geometry.dispose()
  resource.edges.dispose()
}

export function trackModeCache(geometry, name, cache) {
  geometry.userData.modeCaches ||= new Map()
  geometry.userData.modeCaches.set(name, cache)
}

export const UPLOAD_CHUNK = 1024 * 1024
export const LARGE_UPLOAD = 4 * 1024 * 1024

const glTypes = new Map([
  [Float32Array, "FLOAT"], [Int8Array, "BYTE"], [Uint8Array, "UNSIGNED_BYTE"],
  [Int16Array, "SHORT"], [Uint16Array, "UNSIGNED_SHORT"], [Uint32Array, "UNSIGNED_INT"],
])

// Share the frame's byte budget across a geometry's attributes. A small normal
// buffer should not make every part wait for another frame.
export function attributeUploader(renderer, allocated, {nextFrame, valid, progress}) {
  const gl = renderer.getContext()
  let remaining = 0
  return async (attribute, target = gl.ARRAY_BUFFER) => {
    if (!valid()) throw new DOMException("Upload cancelled", "AbortError")
    const data = attribute.array
    const type = glTypes.get(data.constructor)
    if (!type) throw new Error("Unsupported mesh attribute type")
    const buffer = gl.createBuffer()
    allocated.push(buffer)
    gl.bindBuffer(target, buffer)
    gl.bufferData(target, data.byteLength, gl.STATIC_DRAW)
    renderer.resetState()
    progress(data.byteLength, 0)
    for (let offset = 0; offset < data.byteLength;) {
      if (!remaining) {
        await nextFrame()
        remaining = UPLOAD_CHUNK
      }
      if (!valid()) throw new DOMException("Upload cancelled", "AbortError")
      const length = Math.min(remaining, data.byteLength - offset)
      gl.bindBuffer(target, buffer)
      gl.bufferSubData(target, offset, new Uint8Array(data.buffer, data.byteOffset + offset, length))
      renderer.resetState()
      progress(0, length)
      offset += length
      remaining -= length
    }
    return new THREE.GLBufferAttribute(buffer, gl[type], attribute.itemSize, data.BYTES_PER_ELEMENT, attribute.count, attribute.normalized)
  }
}

// The draw geometry uses external GL buffers; tools keep the original immutable
// BufferAttributes and STL facet indices. Each context owns its own draw geometry.
export async function uploadGeometry(renderer, source, {nextFrame = () => new Promise(requestAnimationFrame), valid = () => true, progress = () => {}, signal} = {}) {
  const gl = renderer.getContext()
  const geometry = new THREE.BufferGeometry()
  geometry.boundingBox = source.boundingBox
  geometry.boundingSphere = source.boundingSphere
  const allocated = []
  let disposed = false
  const dispose = () => {
    if (disposed) return
    disposed = true
    source.removeEventListener("dispose", dispose)
    signal?.removeEventListener("abort", dispose)
    geometry.dispose()
    for (const buffer of allocated) gl.deleteBuffer(buffer)
  }
  source.addEventListener("dispose", dispose)
  signal?.addEventListener("abort", dispose, {once: true})
  const upload = attributeUploader(renderer, allocated, {nextFrame, progress, valid: () => !disposed && !signal?.aborted && valid()})
  try {
    for (const [name, attribute] of Object.entries(source.attributes)) {
      geometry.setAttribute(name, await upload(attribute))
    }
    return {geometry, dispose}
  } catch (error) { dispose(); throw error }
}
