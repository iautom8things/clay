import * as THREE from "three"

const stl = row => row.kind === "object" && row.role === "part" && row.h && !row.ghost && /\.stl(?:[?#]|$)/i.test(row.url || "")

// Only committed, loaded geometry enters this queue. Every draw restores its materials.
export class Arrivals {
  constructor(objects, {now = () => performance.now(), reduced = () => globalThis.matchMedia?.("(prefers-reduced-motion: reduce)").matches} = {}) {
    Object.assign(this, {objects, now, reduced})
    this.active = new Map()
  }

  capture(entry, row, resource) {
    if (row.ghost) {
      this.finish(row.id)
      return null
    }
    if (!resource || !stl(row) || resource.key?.split(":").at(-1) !== row.h || !resource.geometry) return null
    // A pending row can show the last good mesh. It doesn't undo its arrival.
    if (entry.arrivedHash === row.h) return null
    const print = !entry.arrivedHash || !entry.content
    entry.arrivedHash = row.h
    this.finish(row.id)
    if (this.reduced() || (!print && entry.resource === resource)) return null
    const effect = {start: this.now(), duration: print ? 800 : 200, print}
    if (!effect.print) {
      const old = effect.old = new THREE.Group()
      old.matrixAutoUpdate = false
      old.matrix.copy(entry.group.matrix)
      entry.group.updateWorldMatrix(true, true)
      for (const mesh of [...entry.meshes, entry.edges].filter(Boolean)) {
        const copy = mesh.isLineSegments ? new THREE.LineSegments(mesh.geometry, mesh.material.clone()) : new THREE.Mesh(mesh.geometry, mesh.material.clone())
        copy.matrixAutoUpdate = false
        copy.matrix.copy(entry.group.matrixWorld).invert().multiply(mesh.matrixWorld)
        copy.material.transparent = true
        copy.material.depthWrite = false
        copy.userData.opacity = copy.material.opacity
        copy.raycast = () => {}
        old.add(copy)
      }
      if (entry.resource?.geometry?.attributes.position?.isGLBufferAttribute && this.objects.leaseGPU) {
        // A phone drops CPU copies. Keep outgoing buffers until this fade ends,
        // separately from the replacement scene's lifetime.
        for (const copy of old.children) copy.userData.arrivalLease = true
        effect.lease = {release: this.objects.leaseGPU(old.children.map(copy => copy.geometry))}
      } else if (!this.objects.gpuOnly && entry.resource?.key && this.objects.store?.acquire) {
        effect.lease = this.objects.store.acquire(new URL(entry.url, globalThis.location?.href || "http://localhost/").href)
        effect.lease.promise.catch(() => {})
      }
      this.objects.root.add(old)
    }
    return effect
  }

  publish(entry, effect) {
    if (!effect) return
    effect.entry = entry
    effect.url = entry.url
    effect.box = entry.box.clone().applyMatrix4(entry.base)
    effect.plane = new THREE.Plane(new THREE.Vector3(0, 0, -1), effect.box.min.z)
    effect.uniforms = {uArrivalZ: {value: effect.box.min.z}, uArrivalWidth: {value: Math.max(0.02, (effect.box.max.z - effect.box.min.z) * 0.015)}, uArrivalColor: {value: this.objects.agentColor}}
    this.active.set(entry.id, effect)
    this.objects.invalidate?.()
  }

  before(now = this.now()) {
    const restores = []
    for (const [id, effect] of this.active) {
      const e = effect.entry, k = Math.min(1, (now - effect.start) / effect.duration)
      if (k >= 1 || this.reduced() || this.objects.get(id) !== e || e.url !== effect.url) { this.finish(id); continue }
      if (effect.old) {
        effect.old.visible = e.group.visible
        for (const mesh of effect.old.children) mesh.material.opacity = mesh.userData.opacity * (1 - k)
      }
      if (effect.print) {
        const z = THREE.MathUtils.lerp(effect.box.min.z, effect.box.max.z, k)
        effect.plane.constant = z
        effect.uniforms.uArrivalZ.value = z
      }
      e.content.traverse(object => {
        const material = object.material
        if (!material || Array.isArray(material)) return
        const saved = {clippingPlanes: material.clippingPlanes, opacity: material.opacity, transparent: material.transparent, depthWrite: material.depthWrite, onBeforeCompile: material.onBeforeCompile, customProgramCacheKey: material.customProgramCacheKey}
        if (effect.print) {
          material.clippingPlanes = [...(material.clippingPlanes || []), effect.plane]
          const key = material.customProgramCacheKey()
          material.customProgramCacheKey = () => `${key}:arrival`
          material.onBeforeCompile = shader => {
            saved.onBeforeCompile.call(material, shader)
            Object.assign(shader.uniforms, effect.uniforms)
            shader.vertexShader = shader.vertexShader.replace("#include <common>", "#include <common>\nvarying float vArrivalZ;")
              .replace("#include <project_vertex>", "#include <project_vertex>\nvArrivalZ = (modelMatrix * vec4(transformed, 1.0)).z;")
            shader.fragmentShader = shader.fragmentShader.replace("#include <common>", "#include <common>\nvarying float vArrivalZ;\nuniform float uArrivalZ;\nuniform float uArrivalWidth;\nuniform vec3 uArrivalColor;")
              .replace("#include <dithering_fragment>", "#include <dithering_fragment>\nfloat edge = 1.0 - smoothstep(0.0, uArrivalWidth, abs(vArrivalZ - uArrivalZ));\ngl_FragColor.rgb = mix(gl_FragColor.rgb, uArrivalColor, edge);")
          }
        }
        else { material.transparent = true; material.depthWrite = false; material.opacity *= k }
        material.needsUpdate = true
        restores.push(() => { Object.assign(material, saved); material.needsUpdate = true })
      })
    }
    return () => restores.reverse().forEach(restore => restore())
  }

  finish(id) {
    const effect = this.active.get(id)
    if (!effect) return
    effect.old?.removeFromParent()
    for (const mesh of effect.old?.children || []) mesh.material.dispose()
    effect.lease?.release()
    this.active.delete(id)
  }
  clear() { for (const id of this.active.keys()) this.finish(id) }
}
