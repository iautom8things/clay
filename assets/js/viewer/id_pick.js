import * as THREE from "three"

const VERTEX_SHADER = 'varying vec3 worldPoint; void main() { worldPoint = (modelMatrix * vec4(position, 1.0)).xyz; gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0); }'
const FRAGMENT_SHADER = `#include <packing>
  uniform vec3 idColor; uniform vec4 clipPlane; uniform bool depthPass; uniform bool normalPass; varying vec3 worldPoint;
  void main() { if (dot(clipPlane.xyz, worldPoint) + clipPlane.w < -0.001) discard;
    vec3 n = normalize(cross(dFdx(worldPoint), dFdy(worldPoint)));
    if (!gl_FrontFacing) n = -n;
    gl_FragColor = normalPass ? vec4(n * 0.5 + 0.5, 1.0) : depthPass ? packDepthToRGBA(gl_FragCoord.z) : vec4(idColor, 1.0); }`

// A one-pixel ID/depth pass works without retaining triangle positions on phones.
// It uses Stage's context, never an auxiliary renderer or a readback of the canvas.
// Reuses one ShaderMaterial per face side across picks to avoid program recompilation.
export class IDPicker {
  constructor(renderer) {
    this.renderer = renderer
    this.target = new THREE.WebGLRenderTarget(1, 1, {depthBuffer: true, minFilter: THREE.NearestFilter, magFilter: THREE.NearestFilter})
    this.pixel = new Uint8Array(4)
    this.materials = new Map()
  }

  materialFor(side) {
    let material = this.materials.get(side)
    if (!material) {
      material = new THREE.ShaderMaterial({
        uniforms: {
          idColor: {value: new THREE.Vector3()},
          clipPlane: {value: new THREE.Vector4()},
          depthPass: {value: false},
          normalPass: {value: false},
        },
        vertexShader: VERTEX_SHADER,
        fragmentShader: FRAGMENT_SHADER,
        side,
        blending: THREE.NoBlending,
        toneMapped: false,
      })
      this.materials.set(side, material)
    }
    return material
  }

  pick(view, x, y, geometryFor = g => g, {ghosts = true, volumes = false, normal: wantNormal = true} = {}) {
    const r = this.renderer, scene = new THREE.Scene(), entries = [null], used = new Set()
    const plane = view.feed.plane
    view.feed.scene.updateMatrixWorld(true)
    for (const entry of view.feed.objects.entries.values()) {
      if (!entry.group.visible || (!ghosts && entry.row.role === "reference") || (!volumes && entry.row.role === "volume")) continue
      const id = entries.push(entry) - 1
      const cr = (id & 255) / 255, cg = ((id >> 8) & 255) / 255, cb = ((id >> 16) & 255) / 255
      for (const source of entry.meshes) {
        if (!source.visible) continue
        const material = this.materialFor(source.material.side)
        if (!used.has(material)) {
          material.uniforms.clipPlane.value.set(plane.normal.x, plane.normal.y, plane.normal.z, plane.constant)
          material.uniforms.depthPass.value = false
          material.uniforms.normalPass.value = false
          material.uniformsNeedUpdate = true
          used.add(material)
        }
        const proxy = new THREE.Mesh(geometryFor(source.geometry), material)
        proxy.matrixAutoUpdate = false
        proxy.matrix.copy(source.matrixWorld)
        proxy.frustumCulled = false
        proxy.onBeforeRender = () => {
          material.uniforms.idColor.value.set(cr, cg, cb)
          material.uniformsNeedUpdate = true
        }
        scene.add(proxy)
      }
    }
    const camera = view.camera.clone()
    const {w, h} = view.rect
    const px = Math.min(w - 1, Math.max(0, Math.floor(x))), py = Math.min(h - 1, Math.max(0, Math.floor(y)))
    // A framed tile (View.frame) draws the view through a window of its own: the
    // pixel is a pixel of that window.
    const o = camera.view?.enabled ? camera.view : {fullWidth: w, fullHeight: h, offsetX: 0, offsetY: 0, width: w, height: h}
    camera.setViewOffset(o.fullWidth, o.fullHeight, o.offsetX + px * o.width / w, o.offsetY + py * o.height / h, o.width / w, o.height / h)
    const target = r.getRenderTarget(), viewport = r.getViewport(new THREE.Vector4()), scissor = r.getScissor(new THREE.Vector4())
    const scissored = r.getScissorTest(), color = r.getClearColor(new THREE.Color()).clone(), alpha = r.getClearAlpha()
    const shadow = r.shadowMap.enabled
    try {
      r.resetState()
      r.shadowMap.enabled = false
      r.setRenderTarget(this.target)
      r.setScissorTest(false)
      r.setClearColor(0, 0)
      r.clear(true, true, true)
      r.render(scene, camera)
      r.readRenderTargetPixels(this.target, 0, 0, 1, 1, this.pixel)
      const id = this.pixel[0] | this.pixel[1] << 8 | this.pixel[2] << 16
      const entry = entries[id]
      if (!entry) return null
      for (const m of used) { m.uniforms.depthPass.value = true; m.uniformsNeedUpdate = true }
      r.clear(true, true, true)
      r.render(scene, camera)
      r.readRenderTargetPixels(this.target, 0, 0, 1, 1, this.pixel)
      const depth = this.pixel.reduce((n, v, i) => n + v / 255 * (i < 3 ? 255 / 256 / 256 ** i : 1 / 256 ** 3), 0)
      const point = new THREE.Vector3((px + 0.5) / w * 2 - 1, 1 - (py + 0.5) / h * 2, depth * 2 - 1).unproject(view.camera)
      if (!wantNormal) return {entry, point, normal: new THREE.Vector3(0, 0, 1), feed: view.feed.id}
      for (const m of used) { m.uniforms.depthPass.value = false; m.uniforms.normalPass.value = true; m.uniformsNeedUpdate = true }
      r.clear(true, true, true)
      r.render(scene, camera)
      r.readRenderTargetPixels(this.target, 0, 0, 1, 1, this.pixel)
      const normal = new THREE.Vector3(...this.pixel.slice(0, 3)).multiplyScalar(2 / 255).subScalar(1).normalize()
      return {entry, point, normal, feed: view.feed.id}
    } finally {
      r.resetState()
      r.shadowMap.enabled = shadow
      r.setRenderTarget(target)
      r.setViewport(viewport)
      r.setScissor(scissor)
      r.setScissorTest(scissored)
      r.setClearColor(color, alpha)
    }
  }

  dispose() {
    for (const material of this.materials.values()) material.dispose()
    this.materials.clear()
    this.target.dispose()
  }
}
