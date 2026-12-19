import * as THREE from "three"

// The floor: a 10 mm grid with 50 mm major lines, drawn per pixel so lines stay one
// pixel wide at any zoom, fading out around the model. `color` is a THREE.Color and
// `alpha` the --k-grid opacity.
export function buildGrid(box, color, alpha) {
  const center = box.getCenter(new THREE.Vector3())
  const size = box.getSize(new THREE.Vector3())
  const radius = Math.max(60, Math.hypot(size.x, size.y) * 1.25)
  const material = new THREE.ShaderMaterial({
    uniforms: {
      uColor: {value: color.clone()},
      uAlpha: {value: alpha},
      uCenter: {value: new THREE.Vector2(center.x, center.y)},
      uRadius: {value: radius},
    },
    vertexShader: `
      varying vec2 vPos;
      void main() {
        vec4 world = modelMatrix * vec4(position, 1.0);
        vPos = world.xy;
        gl_Position = projectionMatrix * viewMatrix * world;
      }`,
    fragmentShader: `
      uniform vec3 uColor;
      uniform float uAlpha;
      uniform vec2 uCenter;
      uniform float uRadius;
      varying vec2 vPos;
      float line(vec2 p, float step) {
        vec2 q = p / step;
        vec2 w = fwidth(q);
        vec2 g = abs(fract(q - 0.5) - 0.5) / max(w, vec2(1e-5));
        float l = 1.0 - min(min(g.x, g.y), 1.0);
        return l * (1.0 - smoothstep(0.07, 0.14, max(w.x, w.y)));
      }
      void main() {
        float d = length(vPos - uCenter) / uRadius;
        float fade = 1.0 - smoothstep(0.25, 1.0, d);
        float a = max(line(vPos, 10.0) * 0.8 * (1.0 - smoothstep(0.2, 0.6, d)), line(vPos, 50.0) * 1.6) * uAlpha * fade;
        if (a < 0.002) discard;
        gl_FragColor = vec4(uColor, a);
        #include <colorspace_fragment>
      }`,
    transparent: true,
    depthWrite: false,
    side: THREE.DoubleSide,
  })
  const plane = new THREE.Mesh(new THREE.PlaneGeometry(radius * 2, radius * 2), material)
  plane.position.set(center.x, center.y, box.min.z - 0.02)
  plane.renderOrder = -1
  plane.raycast = () => {}
  return plane
}

// A soft contact shadow under the model: a ground that only shows shadow, lit by a
// light straight above, fitted to `box`.
export function buildShadow(box, theme) {
  const center = box.getCenter(new THREE.Vector3())
  const size = box.getSize(new THREE.Vector3())
  const r = Math.max(20, size.length() / 2)
  const group = new THREE.Group()
  const ground = new THREE.Mesh(new THREE.PlaneGeometry(r * 3.2, r * 3.2), new THREE.ShadowMaterial({opacity: theme.shadow, depthWrite: false}))
  ground.position.set(center.x, center.y, box.min.z - 0.01)
  ground.receiveShadow = true
  ground.raycast = () => {}
  const light = new THREE.DirectionalLight(theme.lights.key, 0.35)
  light.position.set(center.x - r * 0.6, center.y - r * 0.8, box.max.z + r * 4)
  light.target.position.copy(center)
  light.castShadow = true
  light.shadow.mapSize.set(1024, 1024)
  light.shadow.radius = 6
  light.shadow.bias = -0.0005
  const cam = light.shadow.camera
  Object.assign(cam, {left: -r * 1.6, right: r * 1.6, top: r * 1.6, bottom: -r * 1.6, near: 0.1, far: r * 12})
  cam.updateProjectionMatrix()
  group.add(ground, light, light.target)
  return group
}

// Non-STL meshes need a separate outline when their vertices are indexed.
const hulls = new WeakMap()

export function hullGeometry(geometry) {
  // Prepared STLs can draw the outline with the part's own vertex buffers.
  if (geometry.attributes.smoothNormal) return geometry
  let hull = hulls.get(geometry)
  if (hull) return hull
  const soup = geometry.index ? geometry.toNonIndexed() : geometry
  hull = new THREE.BufferGeometry()
  hull.setAttribute("position", soup.attributes.position)
  hull.setAttribute("smoothNormal", outlineNormals(facets(soup)))
  hull.boundingSphere = geometry.boundingSphere
  hulls.set(geometry, hull)
  return hull
}

// The STL worker needs both. Reuse the face normals, corner IDs and hash table.
// Creases weld at 1e-4 mm and the wider outline weld keeps rims closed at corners.
export function prepareLines(geometry) {
  const data = facets(geometry)
  const edges = edgePositions(data, 30)
  return {edges, smoothNormal: outlineNormals(data)}
}

function facets(soup) {
  const pos = soup.attributes.position.array
  const faces = Math.floor(pos.length / 9)
  const verts = faces * 3
  const normals = new Float32Array(faces * 3)
  for (let f = 0; f < faces; f++) {
    const o = f * 9
    const ax = pos[o] - pos[o + 3], ay = pos[o + 1] - pos[o + 4], az = pos[o + 2] - pos[o + 5]
    const cx = pos[o + 6] - pos[o + 3], cy = pos[o + 7] - pos[o + 4], cz = pos[o + 8] - pos[o + 5]
    const nx = cy * az - cz * ay, ny = cz * ax - cx * az, nz = cx * ay - cy * ax
    const len = Math.hypot(nx, ny, nz) || 1
    normals[3 * f] = nx / len
    normals[3 * f + 1] = ny / len
    normals[3 * f + 2] = nz / len
  }

  return {pos, normals, ids: new Int32Array(verts), table: new Int32Array(2 ** Math.ceil(Math.log2(verts + 1)))}
}

function weld({pos, ids, table}, scale) {
  table.fill(-1)
  const mask = table.length - 1
  let unique = 0
  for (let i = 0; i < ids.length; i++) {
    const x = Math.round(pos[3 * i] * scale)
    const y = Math.round(pos[3 * i + 1] * scale)
    const z = Math.round(pos[3 * i + 2] * scale)
    for (let h = (Math.imul(x, 73856093) ^ Math.imul(y, 19349663) ^ Math.imul(z, 83492791)) & mask; ; h = (h + 1) & mask) {
      const j = table[h]
      if (j === -1) {
        table[h] = i
        ids[i] = unique++
        break
      }
      if (Math.round(pos[3 * j] * scale) === x && Math.round(pos[3 * j + 1] * scale) === y &&
          Math.round(pos[3 * j + 2] * scale) === z) {
        ids[i] = ids[j]
        break
      }
    }
  }
  return unique
}

function outlineNormals(data) {
  const {ids, normals} = data
  const sum = new Float32Array(weld(data, 1e3) * 3)
  for (let f = 0; f < ids.length; f += 3) {
    for (let k = 0; k < 3; k++) {
      const u = 3 * ids[f + k]
      sum[u] += normals[f]
      sum[u + 1] += normals[f + 1]
      sum[u + 2] += normals[f + 2]
    }
  }
  // The rim is 2.5 CSS pixels wide. Round once per point, then expand in STL order.
  for (let i = 0; i < sum.length; i += 3) {
    const scale = 127 / (Math.hypot(sum[i], sum[i + 1], sum[i + 2]) || 1)
    sum[i] = Math.round(sum[i] * scale)
    sum[i + 1] = Math.round(sum[i + 1] * scale)
    sum[i + 2] = Math.round(sum[i + 2] * scale)
  }
  const packed = new Int8Array(ids.length * 3)
  for (let i = 0; i < ids.length; i++) {
    const u = 3 * ids[i]
    packed[3 * i] = sum[u]
    packed[3 * i + 1] = sum[u + 1]
    packed[3 * i + 2] = sum[u + 2]
  }
  return new THREE.BufferAttribute(packed, 3, true)
}

// The outline drawn around a selected or just-changed object: the back faces of a hull
// pushed out by `uWidth` CSS px on screen, so it reads the same at any zoom.
export function outlineMaterial(plane, {depthTest = true} = {}) {
  return new THREE.ShaderMaterial({
    uniforms: {
      uColor: {value: new THREE.Color()},
      uOpacity: {value: 1},
      uWidth: {value: 2.5},
      uResolution: {value: new THREE.Vector2(1, 1)},
    },
    vertexShader: `
      #include <common>
      #include <clipping_planes_pars_vertex>
      attribute vec3 smoothNormal;
      uniform float uWidth;
      uniform vec2 uResolution;
      void main() {
        vec4 mvPosition = modelViewMatrix * vec4(position, 1.0);
        vec4 clip = projectionMatrix * mvPosition;
        vec2 dir = (projectionMatrix * vec4(normalize(normalMatrix * smoothNormal), 0.0)).xy;
        float len = length(dir);
        if (len > 1e-6) clip.xy += dir / len * uWidth * 2.0 / uResolution * clip.w;
        gl_Position = clip;
        #include <clipping_planes_vertex>
      }`,
    fragmentShader: `
      #include <clipping_planes_pars_fragment>
      uniform vec3 uColor;
      uniform float uOpacity;
      void main() {
        #include <clipping_planes_fragment>
        gl_FragColor = vec4(uColor, uOpacity);
        #include <colorspace_fragment>
      }`,
    side: THREE.BackSide,
    transparent: true,
    depthTest,
    depthWrite: false,
    clipping: true,
    clippingPlanes: [plane],
    // Only outside the silhouette: the outlined meshes mark their pixels with OUTLINE_BIT,
    // so a knurl's creases and a fan of top triangles never show the hull through.
    stencilWrite: true,
    stencilWriteMask: 0,
    stencilRef: OUTLINE_BIT,
    stencilFuncMask: OUTLINE_BIT,
    stencilFunc: THREE.NotEqualStencilFunc,
  })
}

// The stencil bit an outlined object's meshes write (see outlineMaterial). Section caps
// count in the low bits and ignore this one.
export const OUTLINE_BIT = 0x80

export function markOutlined(material, on, {zFail = false} = {}) {
  Object.assign(material, on
    ? {
        stencilWrite: true,
        stencilRef: OUTLINE_BIT,
        stencilWriteMask: OUTLINE_BIT,
        stencilFunc: THREE.AlwaysStencilFunc,
        stencilZPass: THREE.ReplaceStencilOp,
        stencilZFail: zFail ? THREE.ReplaceStencilOp : THREE.KeepStencilOp,
      }
    : {
        stencilWrite: false,
        stencilRef: 0,
        stencilWriteMask: 0xff,
        stencilZPass: THREE.KeepStencilOp,
        stencilZFail: THREE.KeepStencilOp,
      })
}

// Instant Three.js geometry matching Clay's OpenSCAD primitive convention:
// boxes and cylinders sit on z = 0, centred in XY; spheres sit centred at the origin.
export function primitiveGeometry(source) {
  let geometry
  if (source?.shape === "cylinder") {
    const d = Math.max(0.5, Number(source.d) || 10)
    const h = Math.max(0.5, Number(source.h) || 10)
    const segs = Math.max(24, Math.min(72, Math.round((Math.PI * d) / 1.5)))
    geometry = new THREE.CylinderGeometry(d / 2, d / 2, h, segs)
    geometry.rotateX(Math.PI / 2)
    geometry.translate(0, 0, h / 2)
  } else if (source?.shape === "sphere") {
    const d = Math.max(0.5, Number(source.d) || 10)
    const segs = Math.max(20, Math.min(48, Math.round((Math.PI * d) / 2)))
    geometry = new THREE.SphereGeometry(d / 2, segs, Math.max(12, Math.round(segs / 2)))
  } else {
    const [sx, sy, sz] = Array.isArray(source?.size) ? source.size.map(v => Math.max(0.5, Number(v) || 10)) : [10, 10, 10]
    geometry = new THREE.BoxGeometry(sx, sy, sz)
    geometry.translate(0, 0, sz / 2)
  }
  const nonIndexed = geometry.index ? geometry.toNonIndexed() : geometry
  if (nonIndexed !== geometry) geometry.dispose()
  nonIndexed.computeVertexNormals()
  nonIndexed.computeBoundingBox()
  return {geometry: nonIndexed, box: nonIndexed.boundingBox.clone()}
}

// Form-accurate 1 px edges for volumes (solid in front, dashed behind):
// box gets its 12 edges, cylinder gets both rims + 4 quarter-turn verticals,
// sphere gets 3 great circles in its axis planes. Includes line distances for dashing.
export function volumeEdges(source, geometry) {
  const pts = []
  const circle = (r, segs, pointAt) => {
    for (let i = 0; i < segs; i++) {
      const a0 = (i / segs) * Math.PI * 2
      const a1 = ((i + 1) / segs) * Math.PI * 2
      pts.push(...pointAt(a0, r), ...pointAt(a1, r))
    }
  }
  if (source?.shape === "cylinder") {
    const r = Math.max(0.25, (Number(source.d) || 10) / 2)
    const h = Math.max(0.5, Number(source.h) || 10)
    circle(r, 48, (a, rad) => [Math.cos(a) * rad, Math.sin(a) * rad, 0])
    circle(r, 48, (a, rad) => [Math.cos(a) * rad, Math.sin(a) * rad, h])
    for (const [x, y] of [[r, 0], [-r, 0], [0, r], [0, -r]]) pts.push(x, y, 0, x, y, h)
  } else if (source?.shape === "sphere") {
    const r = Math.max(0.25, (Number(source.d) || 10) / 2)
    circle(r, 48, (a, rad) => [Math.cos(a) * rad, Math.sin(a) * rad, 0])
    circle(r, 48, (a, rad) => [Math.cos(a) * rad, 0, Math.sin(a) * rad])
    circle(r, 48, (a, rad) => [0, Math.cos(a) * rad, Math.sin(a) * rad])
  } else {
    const edges = new THREE.EdgesGeometry(geometry, 30)
    return withLineDistances(edges)
  }
  const geo = new THREE.BufferGeometry()
  geo.setAttribute("position", new THREE.Float32BufferAttribute(pts, 3))
  return withLineDistances(geo)
}

function withLineDistances(geo) {
  const pos = geo.attributes.position
  const dist = new Float32Array(pos.count)
  const a = new THREE.Vector3(), b = new THREE.Vector3()
  for (let i = 0; i + 1 < pos.count; i += 2) {
    a.fromBufferAttribute(pos, i)
    b.fromBufferAttribute(pos, i + 1)
    dist[i] = 0
    dist[i + 1] = a.distanceTo(b)
  }
  geo.setAttribute("lineDistance", new THREE.BufferAttribute(dist, 1))
  return geo
}

// WCAG relative luminance contrast between two THREE.Colors; ensures >= 3:1 edge legibility.
export function volumeEdgeColor(partColor, preferred, inkLight, inkDark) {
  const lum = c => {
    const s = c.clone().convertLinearToSRGB()
    const ch = v => (v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4)
    return 0.2126 * ch(s.r) + 0.7152 * ch(s.g) + 0.0722 * ch(s.b)
  }
  const ratio = (a, b) => {
    const la = lum(a), lb = lum(b)
    return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05)
  }
  if (!partColor) return preferred.clone()
  if (ratio(preferred, partColor) >= 3.0) return preferred.clone()
  return ratio(inkLight, partColor) >= ratio(inkDark, partColor) ? inkLight.clone() : inkDark.clone()
}

// Stencil-based section cap for one closed mesh: back faces increment, front faces
// decrement, and the cap plane draws wherever the count is non-zero (inside the solid).
// A translucent cap is drawn in three's transparent pass, so its stencil passes must be
// too, or an opaque cap drawn in between would clear their counts.
export function buildStencilGroup(geometry, plane, renderOrder, transparent = false) {
  const group = new THREE.Group()
  const base = {
    depthWrite: false,
    depthTest: false,
    colorWrite: false,
    stencilWrite: true,
    stencilWriteMask: 0x7f,
    stencilFunc: THREE.AlwaysStencilFunc,
    clippingPlanes: [plane],
    transparent,
  }

  const back = new THREE.MeshBasicMaterial({
    ...base,
    side: THREE.BackSide,
    stencilFail: THREE.IncrementWrapStencilOp,
    stencilZFail: THREE.IncrementWrapStencilOp,
    stencilZPass: THREE.IncrementWrapStencilOp,
  })
  const front = new THREE.MeshBasicMaterial({
    ...base,
    side: THREE.FrontSide,
    stencilFail: THREE.DecrementWrapStencilOp,
    stencilZFail: THREE.DecrementWrapStencilOp,
    stencilZPass: THREE.DecrementWrapStencilOp,
  })

  for (const material of [back, front]) {
    const mesh = new THREE.Mesh(geometry, material)
    mesh.renderOrder = renderOrder
    mesh.raycast = () => {}
    group.add(mesh)
  }
  return group
}

export function buildCap(color, renderOrder, opacity = 1) {
  const material = new THREE.MeshStandardMaterial({
    color,
    roughness: 0.9,
    metalness: 0,
    side: THREE.DoubleSide,
    transparent: opacity < 1,
    opacity,
    depthWrite: opacity === 1,
    stencilWrite: true,
    stencilRef: 0,
    stencilFuncMask: 0x7f,
    stencilFunc: THREE.NotEqualStencilFunc,
    stencilFail: THREE.ReplaceStencilOp,
    stencilZFail: THREE.ReplaceStencilOp,
    stencilZPass: THREE.ReplaceStencilOp,
  })
  const cap = new THREE.Mesh(new THREE.PlaneGeometry(1, 1), material)
  cap.renderOrder = renderOrder
  cap.onAfterRender = renderer => renderer.clearStencil()
  cap.raycast = () => {}
  return cap
}

// As THREE.EdgesGeometry: open edges and creases sharper than the angle.
export function creaseEdges(geometry, angle = 30) {
  const soup = geometry.index ? geometry.toNonIndexed() : geometry
  const edges = new THREE.BufferGeometry()
  edges.setAttribute("position", new THREE.BufferAttribute(edgePositions(facets(soup), angle), 3))
  return edges
}

function edgePositions(data, angle) {
  const {pos, ids, table, normals} = data
  const verts = ids.length, faces = verts / 3
  const size = table.length, mask = size - 1
  weld(data, 1e4)

  // The first face to reach an edge parks its half-edge there; the second one draws the
  // edge when the crease is sharp enough. Edges nobody else reached are open, and drawn.
  const cos = Math.cos((angle * Math.PI) / 180)
  const lo = table.fill(-1)
  const hi = new Int32Array(size)
  const half = new Int32Array(size)
  const out = new Int32Array(verts * 2)
  let n = 0
  for (let f = 0; f < faces; f++) {
    const v = 3 * f
    if (ids[v] === ids[v + 1] || ids[v + 1] === ids[v + 2] || ids[v + 2] === ids[v]) continue
    for (let k = 0; k < 3; k++) {
      const a = ids[v + k]
      const b = ids[v + ((k + 1) % 3)]
      const l = a < b ? a : b
      const u = a < b ? b : a
      for (let h = (Math.imul(l, 73856093) ^ Math.imul(u, 19349663)) & mask; ; h = (h + 1) & mask) {
        if (lo[h] === -1) {
          lo[h] = l
          hi[h] = u
          half[h] = v + k
          break
        }
        if (lo[h] !== l || hi[h] !== u) continue
        if (half[h] >= 0) {
          const g = (half[h] / 3) | 0
          if (normals[3 * f] * normals[3 * g] + normals[3 * f + 1] * normals[3 * g + 1] + normals[3 * f + 2] * normals[3 * g + 2] <= cos) {
            out[n++] = v + k
            out[n++] = v + ((k + 1) % 3)
          }
          half[h] = -1
        }
        break
      }
    }
  }
  for (let h = 0; h < size; h++) {
    if (lo[h] === -1 || half[h] < 0) continue
    const e = half[h]
    const v = e - (e % 3)
    out[n++] = e
    out[n++] = v + ((e - v + 1) % 3)
  }

  const lines = new Float32Array(n * 3)
  for (let i = 0; i < n; i++) {
    const s = 3 * out[i]
    lines[3 * i] = pos[s]
    lines[3 * i + 1] = pos[s + 1]
    lines[3 * i + 2] = pos[s + 2]
  }
  return lines
}

export function disposeObject(root) {
  root?.traverse(obj => {
    obj.geometry?.dispose()
    const materials = new Set([obj.material, obj.userData.ghost, obj.userData.photo].flat().filter(Boolean))
    for (const m of materials) {
      for (const value of Object.values(m)) if (value?.isTexture) value.dispose()
      m.dispose()
    }
  })
}

// Scene matrices travel row-major (docs/SCENES.md). Matrix4.set takes row-major
// arguments; .elements is column-major, so going back out needs a transpose.
export const fromRowMajor = m => new THREE.Matrix4().set(...m)

export function toRowMajor(matrix) {
  return matrix
    .clone()
    .transpose()
    .toArray()
    .map(v => Math.round(v * 1e6) / 1e6 || 0)
}

export function decomposeFrames(frames) {
  return frames.map(m => {
    const frame = {p: new THREE.Vector3(), q: new THREE.Quaternion(), s: new THREE.Vector3()}
    fromRowMajor(m).decompose(frame.p, frame.q, frame.s)
    return frame
  })
}

const _p = new THREE.Vector3()
const _q = new THREE.Quaternion()
const _s = new THREE.Vector3()

// Blends the two frames around t (lerp + slerp). `times` gives each frame's t, which
// includes every keyframe time, so a path's corners aren't cut; without it the frames
// are evenly spaced over [0, 1].
export function sampleFrames(frames, t, out, times = null) {
  t = Math.min(1, Math.max(0, t))
  let i, f
  if (times) {
    i = 0
    while (i < frames.length - 2 && times[i + 1] <= t) i++
    const span = times[i + 1] - times[i]
    f = span > 0 ? Math.min(1, Math.max(0, (t - times[i]) / span)) : 0
  } else {
    const x = t * (frames.length - 1)
    i = Math.min(Math.floor(x), frames.length - 2)
    f = x - i
  }
  const a = frames[i]
  const b = frames[i + 1]
  _p.lerpVectors(a.p, b.p, f)
  _q.slerpQuaternions(a.q, b.q, f)
  _s.lerpVectors(a.s, b.s, f)
  return out.compose(_p, _q, _s)
}

// Moves tags up until none overlaps another or one of `obstacles` (panels over the view),
// lowest on screen first. A tag that climbs off the top (a chip was in the way) goes below
// its anchor instead when there's room there, above `bottom`. Tags and obstacles are
// {x, y, w, h} in px: centred on x, with the bottom edge at y.
export function stackTags(tags, gap = 4, obstacles = [], bottom = Infinity, width = Infinity) {
  const placed = [...obstacles]
  // EPS: a tag moved flush against another must not hit it again by a rounding error.
  const EPS = 1e-6
  const hit = (t, y) => placed.find(o => Math.abs(t.x - o.x) < (t.w + o.w) / 2 + gap && y > o.y - o.h - gap + EPS && y - t.h < o.y + gap - EPS)
  for (const t of [...tags].sort((a, b) => b.y - a.y)) {
    const x = Math.max(t.w / 2, Math.min(t.x, width - t.w / 2))
    const y = Math.max(t.h, Math.min(t.y, bottom))
    // On a narrow screen a whole column can be full. Try the adjacent column
    // before leaving a clipped label with its tap target off the canvas.
    for (const at of [x, x + t.w + gap, x - t.w - gap]) {
      if (at < t.w / 2 || at + t.w / 2 > width) continue
      t.x = at
      let up = y, down = y
      for (let o; up >= t.h && (o = hit(t, up));) up = o.y - o.h - gap
      if (up < t.h) for (let o; down <= bottom && (o = hit(t, down));) down = o.y + gap + t.h
      t.y = up >= t.h ? up : down
      if (t.y <= bottom) { placed.push(t); break }
    }
  }
  return tags
}

export function isDark() {
  const theme = document.documentElement.dataset.theme
  if (theme === "dark") return true
  if (theme === "light") return false
  return window.matchMedia("(prefers-color-scheme: dark)").matches
}

// Kiln's tokens as three.js wants them, read off <html> (DESIGN.md 4.4): the floor grid,
// the tint and the scene role colours, which change with the theme.
export function readTheme() {
  const css = getComputedStyle(document.documentElement)
  const read = name => parseColor(css.getPropertyValue(name).trim())
  const grid = read("--k-grid") || {color: new THREE.Color(0x3c342d), alpha: 0.09}
  const role = (name, fallback) => (read(`--k-role-${name}`) || {color: new THREE.Color(fallback)}).color
  const label3 = read("--k-label-3") || {color: new THREE.Color(0x201c19), alpha: 0.3}
  return {
    dark: isDark(),
    shadow: Number.parseFloat(css.getPropertyValue("--k-s-shadow")) || 0.17,
    agent: (read("--k-s-agent") || {color: new THREE.Color(0x611ba7)}).color,
    lights: Object.fromEntries(["sky", "ground", "key", "fill"].map(name =>
      [name, (read(`--k-light-${name}`) || {color: new THREE.Color(0xffffff)}).color])),
    grid: grid.color,
    gridAlpha: grid.alpha,
    tint: (read("--k-scene-selection") || {color: new THREE.Color(0x0a41ad)}).color,
    tintStyle: css.getPropertyValue("--k-scene-selection").trim() || "#0a41ad",
    fail: (read("--k-fail") || {color: new THREE.Color(0xd0242d)}).color,
    canvas: css.getPropertyValue("--k-canvas-bottom").trim() || "#ECE8E3",
    // Print mode's plates: CSS colours for their canvas textures, and their edge.
    plate: css.getPropertyValue("--k-plate").trim() || "#2C2825",
    plateInk: css.getPropertyValue("--k-plate-ink").trim() || "#EBDEC8",
    plateSpeck: css.getPropertyValue("--k-plate-speck").trim() || "#D6C4A8",
    plateShade: css.getPropertyValue("--k-plate-shade").trim() || "#281C10",
    plateEdge: (read("--k-plate-edge") || {color: new THREE.Color(0x8d7b62)}).color,
    label: css.getPropertyValue("--k-label").trim() || "#201C19",
    // Colors: marker ink and rings, and the outlines between colours.
    labelColor: (read("--k-label") || {color: new THREE.Color(0x201c19)}).color,
    label3: label3.color,
    label3Alpha: label3.alpha,
    surface: (read("--k-surface") || {color: new THREE.Color(0xffffff)}).color,
    roles: {
      part: role("part", 0x61a6a6),
      fixture: role("fixture", 0x384b56),
      context: role("context", 0x86909b),
      hardware: role("hardware", 0x384b56),
      reference: role("reference", 0x86909b),
      volume: role("volume", 0x5f5a55),
    },
    volumeInk: {
      light: role("volume-ink-light", 0xf2efea),
      dark: role("volume-ink-dark", 0x1a1816),
    },
    volumeKinds: {
      carve: role("volume-carve", 0xd33a3c),
      add: role("volume-add", 0x0c69ce),
      settings: role("volume-settings", 0xd97706),
      supports: role("volume-supports", 0x16a34a),
      no_supports: role("volume-no-supports", 0xea580c),
    },
  }
}

let probe
function parseColor(value) {
  if (!value) return null
  probe ||= document.createElement("canvas").getContext("2d")
  probe.fillStyle = "#000"
  probe.fillStyle = value
  const out = probe.fillStyle
  const m = out.match(/rgba?\(([\d.]+),\s*([\d.]+),\s*([\d.]+)(?:,\s*([\d.]+))?\)/)
  if (m) return {color: new THREE.Color(m[1] / 255, m[2] / 255, m[3] / 255).convertSRGBToLinear(), alpha: m[4] == null ? 1 : +m[4]}
  return {color: new THREE.Color(out), alpha: 1}
}

// Three rebuilds its context caches. Retained CPU data repopulates the new buffers,
// textures and programs without replacing the mesh objects held by editing modes.
export function restoreGPUResources(scene) {
  const geometries = new Set(), materials = new Set(), textures = new Set()
  const texture = value => {
    if (value?.isTexture) textures.add(value)
    else if (Array.isArray(value)) value.forEach(texture)
  }
  scene.traverse(object => {
    if (object.geometry) geometries.add(object.geometry)
    for (const material of [object.material, object.userData.ghost, object.userData.photo, object.customDepthMaterial, object.customDistanceMaterial].flat()) {
      if (!material) continue
      materials.add(material)
      Object.values(material).forEach(texture)
      for (const uniform of Object.values(material.uniforms || {})) texture(uniform.value)
    }
    if (object.shadow) object.shadow.needsUpdate = true
  })
  texture(scene.background)
  texture(scene.environment)
  for (const geometry of geometries) {
    if (geometry.index) geometry.index.needsUpdate = true
    for (const attribute of Object.values(geometry.attributes)) attribute.needsUpdate = true
    for (const attributes of Object.values(geometry.morphAttributes)) for (const attribute of attributes) attribute.needsUpdate = true
  }
  for (const material of materials) material.needsUpdate = true
  for (const value of textures) value.needsUpdate = true
}

// Release targets while the old context is lost, before Three installs new caches.
// Disposing old handles after restoration would delete them through the new context.
export function releaseShadowTargets(scene) {
  scene.traverse(object => {
    if (!object.shadow) return
    object.shadow.dispose()
    object.shadow.map = object.shadow.mapPass = null
    object.shadow.needsUpdate = true
  })
}
