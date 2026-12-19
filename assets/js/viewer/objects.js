import * as THREE from "three"
import {meshStore} from "./mesh_store.js"
import {Arrivals} from "../studio/arrivals.js"
import {GLTFLoader} from "three/examples/jsm/loaders/GLTFLoader.js"
import {buildCap, buildStencilGroup, creaseEdges, decomposeFrames, disposeObject, fromRowMajor, hullGeometry, markOutlined, outlineMaterial, primitiveGeometry, sampleFrames, volumeEdgeColor, volumeEdges} from "./helpers.js"
import {bvhFor, raycast as bvhRaycast} from "./parts.js"

// Kiln's scene roles (DESIGN.md 3.1), for rows without a colour of their own. The
// viewer swaps in the theme's values from --k-role-* (setTheme); these are the light ones.
export const ROLES = {
  part: {color: "#61a6a6", label: "Part"},
  fixture: {color: "#384b56", label: "Fixture"},
  context: {color: "#86909b", label: "Context"},
  reference: {color: "#86909b", label: "Reference"},
  hardware: {color: "#384b56", label: "Hardware"},
  volume: {color: "#5f5a55", label: "Volume"},
  collision: {color: "#d33a3c", label: "Collision"},
}

// The role colours Clay used to write into scene rows (Clay.Scene.Object). A row still
// carrying its role's old default gets the Kiln look; any other colour is someone's choice.
const LEGACY = {part: "#f59e0b", fixture: "#60a5fa", context: "#a8a29e", reference: "#a78bfa", hardware: "#cbd5e1", volume: "#a1a1aa"}

export const MOVABLE = new Set(["part", "fixture", "context", "volume"])

// Bambu-style volume tint colours by kind (updated from CSS tokens in setTheme).
const VOLUME_KIND_DEFAULTS = {
  carve: "#d33a3c",
  add: "#0c69ce",
  settings: "#d97706",
  supports: "#16a34a",
  no_supports: "#ea580c",
}

// Person selection and agent changes use distinct stage tokens.
export const SELECT_COLOR = "#0c69ce"

// Legacy modes pass only the row. Its private palette keeps those calls feed-local.
const ROW_ROLES = Symbol("role palette")

// What a row is drawn in: its own colour, else its role's.
export function rowColor(row, roles = row[ROW_ROLES] || ROLES) {
  const own = row.color && row.color.toLowerCase() !== LEGACY[row.role] ? row.color : null
  return own || roles[row.role]?.color || roles.part.color
}

// Materials within one feed share a render sweep. While the server renders,
// the model desaturates and a band of light sweeps across it (DESIGN.md 3.7).
export const createSweep = () => ({
  uRender: {value: 0},
  uPhase: {value: 0},
  uFrom: {value: new THREE.Vector3()},
  uDir: {value: new THREE.Vector3(1, 0, 0)},
})

function withSweep(material, sweep) {
  material.onBeforeCompile = shader => {
    Object.assign(shader.uniforms, sweep)
    shader.vertexShader = shader.vertexShader
      .replace("#include <common>", "#include <common>\nvarying vec3 vSweepPos;")
      .replace("#include <project_vertex>", "#include <project_vertex>\nvSweepPos = (modelMatrix * vec4(transformed, 1.0)).xyz;")
    shader.fragmentShader = shader.fragmentShader
      .replace(
        "#include <common>",
        "#include <common>\nvarying vec3 vSweepPos;\nuniform float uRender;\nuniform float uPhase;\nuniform vec3 uFrom;\nuniform vec3 uDir;",
      )
      .replace(
        "#include <dithering_fragment>",
        `#include <dithering_fragment>
        if (uRender > 0.0) {
          float lum = dot(gl_FragColor.rgb, vec3(0.2126, 0.7152, 0.0722));
          gl_FragColor.rgb = mix(gl_FragColor.rgb, vec3(lum), 0.4 * uRender);
          float s = dot(vSweepPos - uFrom, uDir);
          float band = 1.0 - smoothstep(0.0, 0.16, abs(s - uPhase));
          gl_FragColor.rgb += band * 0.3 * uRender;
        }`,
      )
  }
  return material
}

// Render order: each object's stencil passes and section cap get their own slot so
// counts never mix between solids; translucent roles come after opaque ones.
const ORDER = {reference: 10000, xray: 50000, selection: 60000}

// The objects of one scene, keyed by kind and id. A manifest is applied by loading
// every new URL first and then swapping everything in one synchronous commit, so a
// re-render never shows a half-updated or empty scene.
export class SceneObjects {
  constructor(scene, plane, {store = meshStore} = {}) {
    this.store = store
    this.pending = new Set()
    this.plane = plane
    this.roles = Object.fromEntries(Object.entries(ROLES).map(([role, value]) => [role, {...value}]))
    this.volumeKinds = Object.fromEntries(Object.entries(VOLUME_KIND_DEFAULTS).map(([k, hex]) => [k, new THREE.Color(hex)]))
    this.volumeInk = {light: new THREE.Color("#f2efea"), dark: new THREE.Color("#1a1816")}
    this.selectColor = new THREE.Color(SELECT_COLOR)
    this.agentColor = new THREE.Color("#611ba7")
    this.sweep = createSweep()
    this.root = new THREE.Group()
    this.caps = new THREE.Group()
    scene.add(this.root, this.caps)
    this.entries = new Map()
    this.arrivals = new Arrivals(this)
    // Modes' looks on top of each entry's own (Guide, Print): run after every refresh().
    this.restylers = new Set()
    this.cache = new Map()
    this.token = 0
    this.slots = 0
    this.style = {wireframe: false, section: false, photo: false, refVisible: true, selected: null, selectedIds: [], selectedSet: new Set(), isolated: null}
    // Ids whose files changed in the last apply (a new ?v= hash), for the pulse.
    this.changed = []
    this.outlines = new Map()
    this.resolution = new THREE.Vector2(1, 1)
    // Volumes (role volume) by id: {of, name, kind}. Their part's STL already has them
    // baked in, so they don't load, and selecting one stands for its part (owner()).
    this.volumeOf = new Map()
  }

  rowColor(row) {
    return rowColor(row, this.roles)
  }

  // Theme colours (helpers.readTheme): role defaults and the tint. Objects drawn in a
  // role colour are rebuilt in the new one.
  setTheme(theme) {
    for (const [role, color] of Object.entries(theme.roles)) {
      if (this.roles[role]) this.roles[role].color = `#${color.getHexString()}`
    }
    if (theme.volumeKinds) {
      for (const [kind, color] of Object.entries(theme.volumeKinds)) this.volumeKinds[kind] = color.clone()
    }
    if (theme.volumeInk) {
      this.volumeInk = {light: theme.volumeInk.light.clone(), dark: theme.volumeInk.dark.clone()}
    }
    this.roles.collision.color = `#${theme.fail.getHexString()}`
    this.selectColor.copy(theme.tint)
    this.agentColor.copy(theme.agent)
    for (const e of this.entries.values()) {
      if (e.resource && (e.row.role === "volume" || this.rowColor(e.row) !== e.colorKey)) this.build(e, e.resource)
    }
    this.refresh()
  }

  volumeKindColor(kind) {
    return (this.volumeKinds[kind] || this.volumeKinds.carve).clone()
  }

  // Synthesize an instant Three.js preview entry for a freshly added primitive before OpenSCAD finishes.
  addPreviewPrimitive(row) {
    const key = `${row.kind}:${row.id}`
    if (this.entries.has(key)) return this.entries.get(key)
    const resource = primitiveGeometry(row.source)
    resource.synthetic = true
    const e = this.create(key, withHardwareLabel({...row, [ROW_ROLES]: this.roles}))
    e.base = row.matrix?.length === 16 ? fromRowMajor(row.matrix) : new THREE.Matrix4()
    this.build(e, resource)
    this.refresh()
    return e
  }

  // Colors draws its own film over a part while it paints it: the stored one hides meanwhile.
  hidePaint(e, hidden) {
    if (!e) return
    e.paintHidden = hidden
    if (e.film) e.film.visible = !hidden
  }

  // Resolves to the list of load errors, or null when a newer apply superseded this one.
  async apply(rows) {
    const token = ++this.token
    const volumes = new Map(rows.filter(r => r.role === "volume").map(r => [r.id, {of: r.volume?.of ?? r.parent, name: r.name || r.id, kind: r.volume?.kind}]))
    // A laser part's burn film (row.marks) and a part's AMS paint (row.paint) load beside its mesh.
    // Frozen phone entries have no CPU cache. Leave unchanged entries in place
    // even when a sibling needs fresh buffers, including parts with paint.
    const resident = new Set()
    if (this.gpuOnly) {
      for (const row of rows) {
        const existing = this.entries.get(`${row.kind}:${row.id}`)
        if (existing && JSON.stringify(existing.row) === JSON.stringify(withHardwareLabel(row))) resident.add(row)
      }
    }
    const urls = [...new Set(rows.flatMap(r => resident.has(r) ? [] : [r.url, r.marks?.url, r.paint?.url]).filter(Boolean))]
    this.pending = new Set(urls)
    this.gc(true)
    const settled = await Promise.allSettled(urls.map(async url => {
      const resource = await this.resource(url)
      if (token === this.token) await this.prepareResources?.([resource], () => token === this.token)
      return resource
    }))
    if (token !== this.token) return null
    this.changed = []

    const resources = new Map()
    const errors = []
    settled.forEach((result, i) => {
      if (result.status === "fulfilled") return resources.set(urls[i], result.value)
      this.cache.get(urls[i])?.release?.()
      this.cache.delete(urls[i])
      const row = rows.find(r => [r.url, r.marks?.url, r.paint?.url].includes(urls[i]))
      errors.push({id: row.id, name: row.name || row.id, error: result.reason})
    })
    await this.prepareResources?.([...resources.values()], () => token === this.token)
    if (token !== this.token) return null
    this.volumeOf = volumes
    const rebuilt = this.commit(rows, resources, resident)
    this.pending.clear()
    this.gc()
    if (rebuilt) await this.compileMaterials?.()
    return token === this.token ? errors : null
  }

  resource(url, options) {
    if (!this.cache.has(url)) {
      const u = new URL(url, globalThis.location?.href || "http://localhost/")
      const ext = (u.protocol === "blob:" ? u.hash : u.pathname).split(".").pop().toLowerCase()
      if (ext === "stl") {
        const lease = this.store.acquire(u.href, options)
        const resource = Object.assign(lease.promise.then(res => res), {release: lease.release})
        // A prefetched URL may be released before any visible row awaits it.
        resource.catch(() => {})
        this.cache.set(url, resource)
      } else this.cache.set(url, loadResource(url))
    }
    return this.cache.get(url)
  }

  commit(rows, resources, resident) {
    const keep = new Set()
    let rebuilt = false
    for (const raw of rows) {
      const row = withHardwareLabel({...raw, [ROW_ROLES]: this.roles})
      const key = `${row.kind}:${row.id}`
      keep.add(key)
      if (resident?.has(raw)) continue
      let resource = row.url ? resources.get(row.url) : null
      // A freshly added primitive or volume without a rendered STL yet renders immediately on the client.
      if (!resource && !row.url && row.source?.type === "primitive") {
        resource = primitiveGeometry(row.source)
        resource.synthetic = true
      }
      // A failed replacement keeps the old mesh together with its own pose and films.
      if (!resource) continue
      const e = this.entries.get(key) || this.create(key, row)
      const arrival = this.arrivals.capture(e, row, resource)

      const colorChanged = this.rowColor(e.row) !== this.rowColor(row)
      const restyle = e.row.role !== row.role ||
        e.row.marks?.color !== row.marks?.color || copiesKey(e.row) !== copiesKey(row) ||
        e.row.volume?.kind !== row.volume?.kind || JSON.stringify(e.row.source) !== JSON.stringify(row.source)
      const marks = resources.get(row.marks?.url) || null
      const paint = resources.get(row.paint?.url) || null
      const paintColors = paint ? row.paint.colors : null
      const rebuild = !e.content || restyle || e.resource !== resource || e.marks !== marks ||
        e.paint !== paint || paintKey(e.paintColors) !== paintKey(paintColors)
      e.row = row
      e.url = row.url
      e.marksUrl = marks ? row.marks.url : null
      e.paintUrl = paint ? row.paint.url : null
      e.stale = false
      if (rebuild) {
        e.marks = marks
        e.paint = paint
        e.paintColors = paintColors
        this.build(e, resource)
        rebuilt = true
      } else if (colorChanged) {
        this.recolor(e, this.rowColor(row))
      }
      e.base = row.matrix?.length === 16 ? fromRowMajor(row.matrix) : new THREE.Matrix4()
      e.frames = row.frames?.length > 1 ? decomposeFrames(row.frames) : null
      e.times = e.frames && row.times?.length === row.frames.length ? row.times : null
      this.arrivals.publish(e, arrival)
    }
    for (const [key, e] of this.entries) if (!keep.has(key)) this.remove(e)
    this.refresh()
    return rebuilt
  }

  // Drops cached resources no entry uses, including loads a newer manifest made stale.
  gc(pendingOnly = false) {
    const used = new Set([...this.entries.values()].flatMap(e => [e.url, e.marksUrl, e.paintUrl]))
    for (const [url, promise] of this.cache) {
      if (used.has(url) || this.pending.has(url) || (pendingOnly && !promise.release)) continue
      this.cache.delete(url)
      if (promise.release) promise.release()
      else promise.then(disposeResource, () => {})
    }
  }

  create(key, row) {
    const group = new THREE.Group()
    group.matrixAutoUpdate = false
    this.root.add(group)
    const e = {key, id: row.id, kind: row.kind, row, url: null, group, slot: this.slots++, meshes: [], owned: []}
    this.entries.set(key, e)
    return e
  }

  build(e, res) {
    this.clear(e)
    e.resource = res
    e.box = res.box
    const role = e.row.role
    e.colorKey = this.rowColor(e.row)
    const color = new THREE.Color(e.colorKey)
    const content = new THREE.Group()
    const own = x => (e.owned.push(x), x)
    const tag = mesh => ((mesh.userData.entry = e.key), e.meshes.push(mesh), mesh)

    if (role === "reference" && res.object) {
      // Photo scans keep their own vertex-coloured materials for the Photo toggle.
      res.object.traverse(o => {
        if (!o.isMesh) return
        o.userData.ghost = own(roleMaterial(role, color, this.plane, this.sweep))
        o.userData.photo?.setValues({clippingPlanes: [this.plane]})
        o.material = o.userData.ghost
        o.renderOrder = ORDER.reference
        tag(o)
      })
      content.add(res.object)
    } else if (role === "hardware") {
      // One mesh per copy (docs/ASSEMBLY.md 2.6), sharing geometry and material.
      const geometry = (res.geometry ||= mergeGeometry(res.object))
      const material = own(roleMaterial(role, color, this.plane, this.sweep))
      const copies = e.row.instances?.length > 1 ? e.row.instances.map(fromRowMajor) : [new THREE.Matrix4()]
      e.box = new THREE.Box3()
      for (const m of copies) {
        const mesh = tag(new THREE.Mesh(geometry, material))
        mesh.castShadow = true
        mesh.matrixAutoUpdate = false
        mesh.matrix.copy(m)
        content.add(mesh)
        e.box.union(res.box.clone().applyMatrix4(m))
      }
    } else if (role === "volume") {
      const geometry = (res.geometry ||= mergeGeometry(res.object))
      if (res.synthetic) own(geometry)
      const kind = e.row.volume?.kind || "carve"
      const kindColor = this.volumeKindColor(kind)
      const fillMat = own(volumeFillMaterial(kind, kindColor, this.plane))
      const mesh = tag(new THREE.Mesh(geometry, fillMat))
      mesh.castShadow = false
      mesh.renderOrder = ORDER.reference + 100
      content.add(mesh)
      e.volFill = mesh
      e.volKind = kind

      // Form-accurate 1 px edges: solid in front, dashed behind (hidden-line convention).
      // Edge colour uses the kind tint when it reaches >= 3:1 contrast on the part, else light/dark ink.
      const parentEntry = this.get(e.row.volume?.of ?? e.row.parent)
      const partColor = parentEntry ? new THREE.Color(this.rowColor(parentEntry.row)) : null
      const edgeCol = volumeEdgeColor(partColor, kindColor, this.volumeInk.light, this.volumeInk.dark)
      const edgeGeo = own(volumeEdges(e.row.source, geometry))
      const frontMat = own(new THREE.LineBasicMaterial({
        color: edgeCol,
        depthTest: true,
        depthFunc: THREE.LessEqualDepth,
        clippingPlanes: [this.plane],
      }))
      const front = new THREE.LineSegments(edgeGeo, frontMat)
      front.renderOrder = ORDER.reference + 200
      front.raycast = () => {}
      content.add(front)

      const behindMat = own(new THREE.LineDashedMaterial({
        color: edgeCol,
        dashSize: 2.5,
        gapSize: 2.0,
        depthTest: true,
        depthFunc: THREE.GreaterDepth,
        depthWrite: false,
        clippingPlanes: [this.plane],
      }))
      const behind = new THREE.LineSegments(edgeGeo, behindMat)
      behind.renderOrder = ORDER.reference + 201
      behind.raycast = () => {}
      content.add(behind)

      e.edges = front
      e.volEdgesBehind = behind
    } else {
      const geometry = (res.geometry ||= mergeGeometry(res.object))
      if (res.synthetic) own(geometry)
      const mesh = tag(new THREE.Mesh(geometry, own(roleMaterial(role, color, this.plane, this.sweep))))
      // Solid things cast the contact shadow; ghosts and see-through roles don't.
      mesh.castShadow = role === "part"
      if (role === "reference") mesh.renderOrder = ORDER.reference
      content.add(mesh)

      const edge = EDGES[role]
      if (edge) {
        res.edges ||= creaseEdges(geometry, 30)
        const material = own(new THREE.LineBasicMaterial({color: edgeColor(color, edge.shade), transparent: true, opacity: edge.opacity, clippingPlanes: [this.plane]}))
        e.edges = new THREE.LineSegments(res.edges, material)
        e.edges.raycast = () => {}
        content.add(e.edges)
      }

      const cap = CAPS[role]
      if (cap) {
        const order = 1 + e.slot
        e.stencil = buildStencilGroup(geometry, this.plane, order, cap.opacity < 1)
        e.stencil.traverse(o => o.material && own(o.material))
        content.add(e.stencil)
        e.cap = buildCap(capColor(color), order + 0.5, cap.opacity)
        own(e.cap.material)
        own(e.cap.geometry)
        this.caps.add(e.cap)
      }

      if (e.marks) {
        // Engraving and scores burned dark: a film on the floor of each, part of the part,
        // so it moves, hides and explodes with it but never takes a tap.
        const burn = new THREE.Mesh(
          (e.marks.geometry ||= mergeGeometry(e.marks.object)),
          own(new THREE.MeshStandardMaterial({color: new THREE.Color(e.row.marks.color), roughness: 0.95, metalness: 0, clippingPlanes: [this.plane], polygonOffset: true, polygonOffsetFactor: -1, polygonOffsetUnits: -1})),
        )
        burn.raycast = () => {}
        content.add(burn)
      }

      e.film = null
      if (e.paint) {
        const film = paintFilm(geometry, e.paint.labels, e.paintColors, this.plane)
        if (film) {
          own(film.geometry)
          own(film.material)
          film.visible = !e.paintHidden
          content.add(film)
          e.film = film
        }
      }

      if (role === "collision") {
        // Collisions sit inside the part by definition; an x-ray pass shows them through it.
        const xray = new THREE.Mesh(
          geometry,
          own(new THREE.MeshBasicMaterial({color, transparent: true, opacity: 0.55, depthWrite: false, depthFunc: THREE.GreaterDepth, clippingPlanes: [this.plane]})),
        )
        xray.renderOrder = ORDER.xray
        xray.raycast = () => {}
        content.add(xray)
        e.xray = xray
      }
    }

    const material = e.meshes[0]?.material
    e.look = {
      emissive: material?.emissive?.clone() || new THREE.Color(0),
      intensity: material?.emissiveIntensity ?? 1,
      opacity: material?.opacity ?? 1,
      edgeColor: e.edges?.material.color.clone(),
      edgeOpacity: e.edges?.material.opacity,
    }

    e.content = content
    e.group.add(content)
    // A big mesh's pick tree costs about a second per million faces: build it with the
    // rest of the load, not on the first press.
    for (const m of e.meshes) if (!m.geometry.attributes.position?.isGLBufferAttribute) faceTree(m.geometry)
  }

  recolor(e, colorHex) {
    if (!e.content) return
    e.colorKey = colorHex
    const color = new THREE.Color(colorHex)
    const role = e.row.role
    const seen = new Set()
    for (const mesh of e.meshes) {
      for (const m of [mesh.material, mesh.userData.ghost]) {
        if (!m || seen.has(m) || !m.color) continue
        seen.add(m)
        m.color.copy(color)
      }
    }
    const edge = EDGES[role]
    if (edge && e.edges?.material) {
      e.edges.material.color.copy(edgeColor(color, edge.shade))
      if (e.look?.edgeColor) e.look.edgeColor.copy(e.edges.material.color)
    }
    if (e.cap?.material) e.cap.material.color.copy(capColor(color))
    if (e.xray?.material) e.xray.material.color.copy(color)
  }

  patchStyle(id, patch) {
    const e = this.get(id)
    if (!e || !e.content) return false
    let changed = false
    if (patch.color !== undefined && patch.color !== e.row.color) {
      e.row = {...e.row, color: patch.color}
      this.recolor(e, this.rowColor(e.row))
      changed = true
    }
    if (patch.visible !== undefined && patch.visible !== e.row.visible) {
      e.row = {...e.row, visible: patch.visible}
      changed = true
    }
    if (patch.name !== undefined && patch.name !== e.row.name) {
      e.row = {...e.row, name: patch.name}
      changed = true
    }
    if (changed) this.refresh()
    return changed
  }

  clear(e) {
    if (!e.content) return
    if (e.resource?.object) e.content.remove(e.resource.object)
    e.group.remove(e.content)
    if (e.cap) this.caps.remove(e.cap)
    for (const x of e.owned) x.dispose()
    this.dropOutline(e)
    Object.assign(e, {content: null, meshes: [], owned: [], edges: null, stencil: null, cap: null, xray: null, volFill: null, volEdgesBehind: null})
  }

  remove(e) {
    this.arrivals.finish(e.id)
    this.clear(e)
    this.root.remove(e.group)
    this.entries.delete(e.key)
  }

  dispose() {
    this.arrivals.clear()
    this.token++
    this.pending.clear()
    for (const e of [...this.entries.values()]) this.remove(e)
    this.gc()
  }

  applyGPU(rows, resources) {
    this.gpuOnly = true
    this.token++
    this.volumeOf = new Map(rows.filter(r => r.role === "volume").map(r => [r.id, {of: r.volume?.of ?? r.parent, name: r.name || r.id, kind: r.volume?.kind}]))
    this.commit(rows, resources)
  }

  dropCPU(geometries) {
    this.gpuOnly = true
    for (const e of this.entries.values()) {
      const r = e.resource
      e.resource = {key: r.key, box: r.box, geometry: geometries.get(r.geometry) || r.geometry, edges: geometries.get(r.edges) || r.edges}
      e.paint = e.marks = null
      e.owned = e.owned.filter(item => !item.isBufferGeometry)
      // GLB photo materials used to belong to its CPU resource cache. The GPU
      // scene now owns their lifetime along with the feed-local ghost materials.
      e.content?.traverse(object => {
        for (const material of [object.material, object.userData.photo, object.userData.ghost].flat().filter(Boolean)) {
          if (!e.owned.includes(material)) e.owned.push(material)
          for (const value of Object.values(material)) if (value?.isTexture && !e.owned.includes(value)) e.owned.push(value)
        }
      })
    }
    for (const promise of this.cache.values()) {
      if (promise.release) promise.release()
    }
    this.cache.clear()
  }

  get(id) {
    return this.entries.get(`object:${id}`)
  }

  // The id of what stands for `id` in the view: a volume's part, else `id` itself.
  owner(id) {
    return this.volumeOf.get(id)?.of ?? id
  }

  list(kind = "object") {
    return [...this.entries.values()].filter(e => e.kind === kind)
  }

  isSelected(id) {
    if (!id) return false
    return this.style.selectedSet?.has(id) || id === this.style.selected
  }

  setStyle(patch) {
    if ("selectedIds" in patch) {
      const ids = Array.isArray(patch.selectedIds) ? patch.selectedIds.filter(Boolean) : []
      patch = {
        ...patch,
        selectedIds: ids,
        selectedSet: new Set(ids),
        ...("selected" in patch ? {} : {selected: ids[0] ?? null}),
      }
    } else if ("selected" in patch) {
      const ids = patch.selected ? [patch.selected] : []
      patch = {...patch, selectedIds: ids, selectedSet: new Set(ids)}
    }
    Object.assign(this.style, patch)
    this.refresh()
  }

  refresh() {
    const s = this.style
    const isolated = s.isolated && this.get(s.isolated) ? new Set(this.family(s.isolated).map(e => e.key)) : null
    const selectedOwners = new Set()
    for (const id of s.selectedIds || []) {
      selectedOwners.add(id)
      const vol = this.volumeOf.get(id)
      if (vol?.of) selectedOwners.add(vol.of)
    }
    if (s.selected) {
      selectedOwners.add(s.selected)
      const vol = this.volumeOf.get(s.selected)
      if (vol?.of) selectedOwners.add(vol.of)
    }
    const highContrast = typeof window !== "undefined" && window.matchMedia?.("(prefers-contrast: more)")?.matches
    for (const e of this.entries.values()) {
      const role = e.row.role
      if (role === "volume") {
        const of = e.row.volume?.of ?? e.row.parent
        const inFamily = selectedOwners.has(of) || s.isolated === of
        e.group.visible = !e.stale && e.row.visible !== false && inFamily && (!s.changes || s.changes.has(of) || s.changes.has(e.id))
        const isSelected = e.kind === "object" && this.isSelected(e.id)
        // Parent selected: edges only. Volume selected: edges + translucent tinted fill + outline.
        if (e.volFill) e.volFill.visible = isSelected && !highContrast
        if (e.edges) e.edges.visible = e.group.visible
        if (e.volEdgesBehind) e.volEdgesBehind.visible = e.group.visible
        this.tint(e, isSelected)
        continue
      }
      e.group.visible =
        !e.stale && e.row.visible !== false && (!s.changes || s.changes.has(e.id)) && (role !== "reference" || s.refVisible) && (!isolated || isolated.has(e.key))
      const sectioned = e.group.visible && s.section && !s.wireframe
      if (e.stencil) e.stencil.visible = sectioned
      if (e.cap) e.cap.visible = sectioned
      if (e.edges) e.edges.visible = !s.wireframe
      for (const m of e.meshes) {
        if (m.userData.ghost) m.material = s.photo && m.userData.photo ? m.userData.photo : m.userData.ghost
        m.material.wireframe = s.wireframe
      }
      this.tint(e, e.kind === "object" && this.isSelected(e.id))
    }
    for (const restyle of this.restylers) restyle()
  }

  // Selection (DESIGN.md 3.1): a tint outline and a faint warm glow; ghosts firm up a little.
  // Volume fills stay at their calibrated translucent opacity and never get the +0.18 boost.
  tint(e, on) {
    if (!e.look) return
    const isVolume = e.row.role === "volume"
    for (const m of e.meshes) {
      const material = m.material
      if (!isVolume && material.emissive && material === (m.userData.ghost || material)) {
        material.emissive.copy(on ? this.selectColor : e.look.emissive)
        material.emissiveIntensity = on ? 0.08 : e.look.intensity
      }
      if (!isVolume && material.transparent) material.opacity = on ? Math.min(0.75, e.look.opacity + 0.18) : e.look.opacity
    }
    this.setOutline(e, on ? 1 : this.outlines.get(e.key)?.pulse || 0)
  }

  // The outline hull around an entry's meshes at `opacity` (0 removes it).
  // Selected volumes draw their outline without depth test + zFail stencil marking so a
  // buried hole stays crisply outlined through its parent part.
  setOutline(e, opacity) {
    if (this.gpuOnly) return
    let o = this.outlines.get(e.key)
    if (!opacity) {
      if (o && !o.pulse) this.dropOutline(e)
      else if (o) o.material.uniforms.uOpacity.value = 0
      return
    }
    if (!o && e.kind === "object" && e.meshes.length) {
      const isVolume = e.row.role === "volume"
      const material = outlineMaterial(this.plane, {depthTest: !isVolume})
      const hulls = e.meshes
        .filter(m => m.geometry?.attributes.position)
        .map(m => {
          const hull = new THREE.Mesh(hullGeometry(m.geometry), material)
          hull.raycast = () => {}
          hull.renderOrder = ORDER.selection
          hull.frustumCulled = false
          m.add(hull)
          return hull
        })
      o = {material, hulls, pulse: 0}
      this.outlines.set(e.key, o)
      for (const m of e.meshes) markOutlined(m.material, true, {zFail: isVolume})
    }
    if (!o) return
    o.material.uniforms.uColor.value.copy(this.isSelected(e.id) ? this.selectColor : this.agentColor)
    o.material.uniforms.uResolution.value.copy(this.resolution)
    o.material.uniforms.uOpacity.value = opacity
  }

  dropOutline(e) {
    const o = this.outlines.get(e.key)
    if (!o) return
    for (const hull of o.hulls) hull.removeFromParent()
    for (const m of e.meshes) markOutlined(m.material, false)
    o.material.dispose()
    this.outlines.delete(e.key)
  }

  // The changed-object pulse: `k` 0..1 for each id in `ids`, on top of the selection.
  pulseOutline(ids, k) {
    for (const id of ids) {
      const e = this.get(id)
      if (!e) continue
      const selected = this.isSelected(e.id)
      const o = this.outlines.get(e.key)
      if (o) o.pulse = k
      if (!selected) this.setOutline(e, k)
      if (!k && !selected) this.dropOutline(e)
    }
  }

  setResolution(w, h) {
    this.resolution.set(w, h)
    for (const o of this.outlines.values()) o.material.uniforms.uResolution.value.set(w, h)
  }

  // Collision glow, 0..1.
  pulse(k) {
    for (const e of this.list("collision")) {
      const material = e.meshes[0]?.material
      if (material) material.emissiveIntensity = 0.15 + 0.6 * k
    }
  }

  // World pose at motion time t, pushed apart by the explode factor.
  pose(t, explode) {
    for (const e of this.entries.values()) {
      if (e.frames && t > 0) sampleFrames(e.frames, t, e.group.matrix, e.times)
      else e.group.matrix.copy(e.base)
    }
    if (explode > 0) this.explode(explode)
    for (const e of this.entries.values()) e.group.matrixWorldNeedsUpdate = true
  }

  // Roots move away from the scene centre, children away from their parent's centre
  // (on top of the parent's own offset). An object with a removal path moves along
  // it instead, so a fixture lifts out of its pocket. The fixed push term separates
  // objects whose centres nearly coincide. Hardware backs out of its holes along its
  // own +Z, by its length plus 10 mm at the default 50 %, on top of its parent's offset.
  explode(f) {
    const centres = new Map()
    const box = new THREE.Box3()
    for (const e of this.list()) {
      if (!e.group.visible || e.row.role === "volume" || !e.box || e.box.isEmpty()) continue
      const b = e.box.clone().applyMatrix4(e.group.matrix)
      centres.set(e.id, b.getCenter(new THREE.Vector3()))
      box.union(b)
    }
    if (box.isEmpty()) return
    const centre = box.getCenter(new THREE.Vector3())
    const push = box.getSize(new THREE.Vector3()).length() * 0.2
    const offsets = new Map()

    const offsetOf = id => {
      if (offsets.has(id)) return offsets.get(id)
      offsets.set(id, null)
      const c = centres.get(id)
      if (!c) return null
      const e = this.get(id)
      const parent = e?.row.parent
      if (e?.row.role === "hardware") {
        const axis = new THREE.Vector3().setFromMatrixColumn(e.group.matrix, 2).normalize()
        const offset = axis.multiplyScalar(2 * f * ((e.row.hardware?.length || 0) + 10))
        if (parent) offset.add(offsetOf(parent) || new THREE.Vector3())
        offsets.set(id, offset)
        return offset
      }
      const from = parent && centres.get(parent)
      // Children of a moving parent carry its frames too; only the mover uses its path.
      const moves = e?.frames && !this.get(parent)?.frames
      const path = moves ? e.frames.at(-1).p.clone().sub(e.frames[0].p) : null
      const d = path?.lengthSq() > 1e-6 ? path : c.clone().sub(from || centre)
      if (d.lengthSq() < 1e-8) {
        if (!from) return null
        d.set(0, 0, 1e-4)
      }
      const offset = d.clone().multiplyScalar(f).addScaledVector(d.normalize(), f * push)
      if (from) offset.add(offsetOf(parent) || new THREE.Vector3())
      offsets.set(id, offset)
      return offset
    }

    const shift = new THREE.Matrix4()
    for (const e of this.entries.values()) {
      // A collision "<other>__<part>" and a volume both travel with their part.
      const targetId = e.kind === "collision"
        ? e.id.split("__").pop()
        : e.row.role === "volume"
          ? (e.row.volume?.of ?? e.row.parent)
          : e.id
      const offset = offsetOf(targetId)
      if (offset) e.group.matrix.premultiply(shift.makeTranslation(offset))
    }
  }

  // Visible surface hits, nearest first, ignoring whatever the section plane cut away.
  // `ghosts: false` leaves out references, whose scans can cost a phone tens of ms a ray.
  // `volumes: false` (default) skips volumes so Measure, Select surface, Texture and seat
  // rays always hit the part. `only` restricts hits to a specific Set/Array of entry ids.
  pick(raycaster, clip, {ghosts = true, volumes = false, only = null} = {}) {
    if (this.gpuOnly) return []
    const onlySet = only ? (only instanceof Set ? only : new Set(only)) : null
    const targets = []
    for (const e of this.entries.values()) {
      if (!e.group.visible) continue
      if (onlySet && !onlySet.has(e.id)) continue
      if (!ghosts && e.row.role === "reference") continue
      if (!volumes && e.row.role === "volume") continue
      targets.push(...e.meshes)
    }
    this.root.updateMatrixWorld()
    const kept = p => !clip || clip.distanceToPoint(p) >= -1e-3
    const [hits, small] = [[], []]
    for (const m of targets) {
      if (!faceTree(m.geometry)) small.push(m)
      else {
        const h = treeHit(m, raycaster.ray, kept)
        if (h) hits.push(h)
      }
    }
    hits.push(...raycaster.intersectObjects(small, false).filter(h => kept(h.point)))
    const normalMatrix = new THREE.Matrix3()
    return hits
      .sort((a, b) => a.distance - b.distance)
      .map(h => {
        const entry = this.entries.get(h.object.userData.entry)
        let normal = null
        if (h.face?.normal) {
          normalMatrix.getNormalMatrix(h.object.matrixWorld)
          normal = h.face.normal.clone().applyMatrix3(normalMatrix).normalize()
        }
        return {point: h.point, normal, entry}
      })
      .filter(h => h.entry)
  }

  // The object and everything pinned to it, directly or through other children.
  family(id) {
    return this.list().filter(e => {
      for (let x = e, depth = 0; x && depth < 64; x = this.get(x.row.parent), depth++) if (x.id === id) return true
      return false
    })
  }

  // A collision "<other>__<part>" is in the world frame, so once either object moves
  // it marks the wrong spot; hide it until the next manifest re-checks the fit.
  staleCollisions(ids) {
    for (const e of this.list("collision")) if (e.id.split("__").some(id => ids.has(id))) e.stale = true
    this.refresh()
  }

  transformFrames(e, delta) {
    if (!e.frames) return
    const m = new THREE.Matrix4()
    for (const f of e.frames) m.compose(f.p, f.q, f.s).premultiply(delta).decompose(f.p, f.q, f.s)
  }

  worldBox(e) {
    return e.box ? e.box.clone().applyMatrix4(e.group.matrix) : new THREE.Box3()
  }

  // Motion times where a moving object's path turns or changes speed (its keyframes),
  // plus 0 and 1: detents for the scrubber, so a finger can stop exactly on a corner.
  // Only objects moving on their own count: a child riding a turning parent follows an
  // arc, which bends at every sample.
  corners() {
    const times = new Set([0, 1])
    for (const e of this.list()) {
      if (!e.frames || this.get(e.row.parent)?.frames) continue
      const at = i => (e.times ? e.times[i] : i / (e.frames.length - 1))
      let before = null
      for (let i = 1; i < e.frames.length; i++) {
        const dt = at(i) - at(i - 1)
        if (dt <= 0) continue
        const speed = e.frames[i].p.clone().sub(e.frames[i - 1].p).divideScalar(dt)
        if (before && before.distanceTo(speed) > 1e-3 * (before.length() + speed.length()) + 1e-3) times.add(at(i - 1))
        before = speed
      }
    }
    return [...times].sort((a, b) => a - b)
  }

  // Everywhere the object goes along its motion (empty when it doesn't move).
  sweptBox(e) {
    const box = new THREE.Box3()
    if (!e.frames || !e.box) return box
    const m = new THREE.Matrix4()
    for (const f of e.frames) box.union(e.box.clone().applyMatrix4(m.compose(f.p, f.q, f.s)))
    return box
  }
}

// A hardware object is named once with what it is: "Roof screws, left · 4 × M3 x 12 SHCS".
const withHardwareLabel = row =>
  row.role === "hardware" && row.hardware?.label && !row.name?.includes(row.hardware.label)
    ? {...row, name: row.name ? `${row.name} · ${row.hardware.label}` : row.hardware.label}
    : row

const copiesKey = row => (row.instances?.length > 1 ? JSON.stringify(row.instances) : "")

const EDGES = {
  part: {shade: 0.07, opacity: 0.45},
  fixture: {shade: 0.35, opacity: 0.35},
  context: {shade: 0.3, opacity: 0.22},
}

const CAPS = {
  part: {opacity: 1},
  fixture: {opacity: 0.6},
  context: {opacity: 0.5},
  collision: {opacity: 1},
}

function roleMaterial(role, color, plane, sweep) {
  return withSweep(baseMaterial(role, color, plane), sweep)
}

function baseMaterial(role, color, plane) {
  const base = {color, clippingPlanes: [plane]}
  switch (role) {
    case "part":
      return new THREE.MeshStandardMaterial({...base, roughness: 0.62, metalness: 0, polygonOffset: true, polygonOffsetFactor: 1, polygonOffsetUnits: 1})
    case "fixture":
      return new THREE.MeshStandardMaterial({...base, roughness: 0.4, metalness: 0.05, transparent: true, opacity: 0.55, depthWrite: false, side: THREE.DoubleSide})
    case "context":
      return new THREE.MeshStandardMaterial({...base, roughness: 0.9, transparent: true, opacity: 0.28, depthWrite: false, side: THREE.DoubleSide})
    case "hardware":
      // Bought steel and brass: a metal look, so it never reads as a printed part.
      return new THREE.MeshStandardMaterial({...base, roughness: 0.35, metalness: 0.65, emissive: color, emissiveIntensity: 0.12})
    case "collision":
      // Pulled toward the camera: its faces coincide with the part's and the fixture's.
      return new THREE.MeshStandardMaterial({
        ...base,
        roughness: 0.5,
        emissive: color,
        emissiveIntensity: 0.45,
        polygonOffset: true,
        polygonOffsetFactor: -2,
        polygonOffsetUnits: -2,
      })
    case "volume":
      return new THREE.MeshBasicMaterial({
        ...base,
        transparent: true,
        opacity: 0.14,
        depthWrite: false,
        side: THREE.DoubleSide,
      })
    default:
      return new THREE.MeshStandardMaterial({...base, roughness: 0.6, transparent: true, opacity: 0.24, depthWrite: false})
  }
}

// Selected volume fill: solid 14% tint for carves, and subtle screen-space patterns
// (45° hatch for settings, vertical stripes for supports, cross-hatch for no_supports)
// so zone kinds stay distinct even without colour.
const VOLUME_PATTERNS = {settings: 1, supports: 2, no_supports: 3}

function volumeFillMaterial(kind, color, plane) {
  const pattern = VOLUME_PATTERNS[kind] || 0
  if (!pattern) return baseMaterial("volume", color, plane)
  return new THREE.ShaderMaterial({
    uniforms: {
      uColor: {value: color.clone()},
      uOpacity: {value: 0.14},
      uPattern: {value: pattern},
    },
    vertexShader: `
      #include <common>
      #include <clipping_planes_pars_vertex>
      void main() {
        vec4 mvPosition = modelViewMatrix * vec4(position, 1.0);
        gl_Position = projectionMatrix * mvPosition;
        #include <clipping_planes_vertex>
      }`,
    fragmentShader: `
      #include <common>
      #include <clipping_planes_pars_fragment>
      uniform vec3 uColor;
      uniform float uOpacity;
      uniform int uPattern;
      void main() {
        #include <clipping_planes_fragment>
        vec2 p = gl_FragCoord.xy;
        float line = 0.0;
        if (uPattern == 1) {
          line = step(0.72, fract((p.x + p.y) / 10.0));
        } else if (uPattern == 2) {
          line = step(0.72, fract(p.x / 9.0));
        } else if (uPattern == 3) {
          float a = step(0.78, fract((p.x + p.y) / 11.0));
          float b = step(0.78, fract((p.x - p.y) / 11.0));
          line = max(a, b);
        }
        float alpha = uOpacity + line * 0.24;
        gl_FragColor = vec4(uColor, alpha);
        #include <colorspace_fragment>
      }`,
    transparent: true,
    depthWrite: false,
    side: THREE.DoubleSide,
    clipping: true,
    clippingPlanes: [plane],
  })
}

const edgeColor = (color, shade) => color.clone().multiplyScalar(shade)

function capColor(color) {
  const hsl = {}
  color.getHSL(hsl)
  return new THREE.Color().setHSL(hsl.h, hsl.s, hsl.l * 0.62)
}

async function loadResource(url) {
  // A blob: URL has no path to read; the page names its type in the fragment ("#.stl").
  const u = new URL(url, window.location.href)
  const ext = (u.protocol === "blob:" ? u.hash : u.pathname).split(".").pop().toLowerCase()
  if (ext === "glb" || ext === "gltf") {
    // clay-py writes reference.glb in the same Z-up mm frame as reference.stl.
    const object = (await new GLTFLoader().loadAsync(url)).scene
    object.updateMatrixWorld(true)
    let hasPhoto = false
    object.traverse(o => {
      if (!o.isMesh) return
      const original = o.material
      if (original && (o.geometry.attributes.color || original.map)) {
        original.side = THREE.DoubleSide
        // A glTF primitive without a material gets metalness 1, which renders a scan
        // as dark metal. Captured colours are diffuse.
        original.metalness = 0
        o.userData.photo = original
        hasPhoto = true
      } else {
        original?.dispose()
      }
    })
    return {object, hasPhoto, box: new THREE.Box3().setFromObject(object)}
  }
  if (ext === "bin") {
    const response = await fetch(url)
    if (!response.ok) throw new Error(`${response.status} ${url}`)
    return {labels: new Uint8Array(await response.arrayBuffer())}
  }
  throw new Error(`Unsupported format: .${ext}`)
}

const paintKey = colors => (colors || []).join()

// A part's AMS paint (print_extras, docs/ASSEMBLY.md 4.3): a film over its painted faces in
// their filament colours, one byte per STL face (0 no paint, k the k-th paint entry).
// Like the burn film it is part of the part, so it moves, hides and explodes with it but never
// takes a tap. Paint made on an older render is left out by the manifest.
function paintFilm(geometry, labels, colors, plane) {
  const pos = geometry.attributes.position.array
  const faces = pos.length / 9
  if (labels.length !== faces || !colors?.length) return null
  // Entry k's colour is colors[k - 1]; an eraser's is null and owns no face.
  const palette = colors.map(c => (c ? new THREE.Color(c) : null))
  let painted = 0
  for (let f = 0; f < faces; f++) if (palette[labels[f] - 1]) painted++
  if (!painted) return null
  const position = new Float32Array(painted * 9)
  const color = new Float32Array(painted * 9)
  for (let f = 0, k = 0; f < faces; f++) {
    const c = palette[labels[f] - 1]
    if (!c) continue
    position.set(pos.subarray(f * 9, f * 9 + 9), k * 9)
    for (let i = k * 9; i < k * 9 + 9; i += 3) (color[i] = c.r), (color[i + 1] = c.g), (color[i + 2] = c.b)
    k++
  }
  const film = new THREE.BufferGeometry()
  film.setAttribute("position", new THREE.BufferAttribute(position, 3))
  film.setAttribute("color", new THREE.BufferAttribute(color, 3))
  film.computeVertexNormals()
  const mesh = new THREE.Mesh(film, new THREE.MeshStandardMaterial({vertexColors: true, roughness: 0.55, metalness: 0, clippingPlanes: [plane], polygonOffset: true, polygonOffsetFactor: -1, polygonOffsetUnits: -1}))
  mesh.raycast = () => {}
  return mesh
}

function disposeResource(res) {
  res.geometry?.dispose()
  res.edges?.dispose()
  if (res.object) disposeObject(res.object)
}

// Meshes past this many faces are picked through a BVH, one per geometry. Below it,
// Raycaster costs under a millisecond a ray.
const TREE_FACES = 20000
const trees = new WeakMap()

// The BVH over a big, unindexed geometry's faces (parts.js), or null: a small mesh, or
// one whose positions aren't laid out three to a face.
function faceTree(geometry) {
  if (trees.has(geometry)) return trees.get(geometry)
  const pos = geometry.attributes.position
  let tree = null
  if (!geometry.index && pos && !pos.isInterleavedBufferAttribute && pos.itemSize === 3 && pos.count / 3 > TREE_FACES) tree = bvhFor(pos.array)
  trees.set(geometry, tree)
  return tree
}

// The nearest hit of a world ray on a tree-searched mesh, as Raycaster reports one, that
// faces the way the material draws and that `kept` keeps.
function treeHit(mesh, ray, kept) {
  const local = ray.clone().applyMatrix4(mesh.matrixWorld.clone().invert())
  const pos = mesh.geometry.attributes.position.array
  const side = Array.isArray(mesh.material) ? THREE.DoubleSide : mesh.material.side
  const {origin: o, direction: d} = local
  const point = new THREE.Vector3()
  const faces = f => {
    if (side === THREE.DoubleSide) return true
    const i = 9 * f
    const [ax, ay, az] = [pos[i + 3] - pos[i], pos[i + 4] - pos[i + 1], pos[i + 5] - pos[i + 2]]
    const [bx, by, bz] = [pos[i + 6] - pos[i], pos[i + 7] - pos[i + 1], pos[i + 8] - pos[i + 2]]
    const facing = d.x * (ay * bz - az * by) + d.y * (az * bx - ax * bz) + d.z * (ax * by - ay * bx)
    return side === THREE.BackSide ? facing > 0 : facing < 0
  }
  const at = t => point.copy(d).multiplyScalar(t).add(o).applyMatrix4(mesh.matrixWorld)
  const hit = bvhRaycast(faceTree(mesh.geometry), pos, o, d, (f, t) => faces(f) && kept(at(t)))
  if (!hit) return null
  at(hit.t)
  return {point: point.clone(), distance: point.distanceTo(ray.origin), object: mesh}
}

// One world-space BufferGeometry for whatever a GLB held, so stencil caps and edges
// work on it like on an STL.
function mergeGeometry(object) {
  const parts = []
  object.updateMatrixWorld(true)
  object.traverse(obj => {
    if (!obj.isMesh) return
    const g = obj.geometry.index ? obj.geometry.toNonIndexed() : obj.geometry.clone()
    g.applyMatrix4(obj.matrixWorld)
    parts.push(g.attributes.position.array)
    g.dispose()
  })
  const positions = new Float32Array(parts.reduce((n, p) => n + p.length, 0))
  let offset = 0
  for (const p of parts) {
    positions.set(p, offset)
    offset += p.length
  }
  const geometry = new THREE.BufferGeometry()
  geometry.setAttribute("position", new THREE.BufferAttribute(positions, 3))
  geometry.computeVertexNormals()
  geometry.computeBoundingBox()
  return geometry
}
