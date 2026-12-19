import * as THREE from "three"
import {TransformControls} from "three/examples/jsm/controls/TransformControls.js"
import {buildGrid, buildShadow, disposeObject, isDark, readTheme, stackTags, toRowMajor} from "./helpers.js"
import {TAP} from "./nav_input.js"
import {Stage} from "./stage.js"
import {Feed, placeSectionCaps, withPart} from "./feed.js"
import {View} from "./view.js"
import {MOVABLE, ROLES, SceneObjects} from "./objects.js"
import {canBoolean, canMultiSelect, snapDeltaMatrix, toggleSelection} from "./multi_part.js"
import {ColorsMode} from "./coloring.js"
import {CurveSplitMode} from "./curve_split.js"
import {GuideMode} from "./guide.js"
import {PlatesMode} from "./plates.js"
import {SurfaceSelection} from "./selection.js"
import {TextureMode} from "./texture.js"
import {BedVolumeOverlay, DEFAULT_PRINTER} from "./bed_volume.js"
import {DimensionOverlay} from "./dimensions.js"
import {h} from "./ui.js"

const OFF = 1e9
const PLAY_MS = 2600
const PULSE_MS = 6000
// Camera moves (fit, view snaps, refits) and the changed-object pulse, DESIGN.md 3.7.
const CAMERA_MS = 400
const CHANGED_MS = 600
// One pass of the rendering light sweep, and the rest before the next.
const SWEEP_MS = 2200
const SWEEP_REST_MS = 600
// The canvas modes: one at a time from the tools, and each drops the sheet to peek.
const MODES = ["section", "explode", "motion", "move", "measure"]
const EDIT_TOOLS = new Set(["move", "rotate", "scale", "arrange", "move-done", "hide", "surface", "colors", "split", "send"])
const MAX_SNAPSHOT = 1_500_000
// A finger turns 360° per view height dragged, twitchy in a short phone view; a view
// shorter than this turns as slowly as one this tall.
const ORBIT_SPAN = 600
// Rings (px) searched around a touch that missed every gizmo handle.
const SLOP = [7, 14]
// A finger that misses every part looks again this far N, E, S and W of itself.
const RING_PX = 12
// Arrow keys turn the camera this far (Shift: a quarter turn); = and - zoom by KEY_ZOOM.
const KEY_TURN = THREE.MathUtils.degToRad(15)
const KEY_ZOOM = 1.25

const VIEWS = {
  iso: new THREE.Vector3(1, -1, 0.8),
  front: new THREE.Vector3(0, -1, 0),
  back: new THREE.Vector3(0, 1, 0),
  right: new THREE.Vector3(1, 0, 0),
  left: new THREE.Vector3(-1, 0, 0),
  top: new THREE.Vector3(0, -1e-4, 1),
  bottom: new THREE.Vector3(0, -1e-4, -1),
}
// Bare digits pick views, as in PrusaSlicer; e.code, so they work on AZERTY too.
const DIGITS = {Digit0: "iso", Digit1: "top", Digit2: "bottom", Digit3: "front", Digit4: "back", Digit5: "left", Digit6: "right", Digit7: "iso"}
// What the axis gizmo snaps to: the nearest of the six straight-on views.
const SNAPS = [
  new THREE.Vector3(0, -1, 0),
  new THREE.Vector3(0, 1, 0),
  new THREE.Vector3(1, 0, 0),
  new THREE.Vector3(-1, 0, 0),
  new THREE.Vector3(0, -1e-4, 1),
  new THREE.Vector3(0, -1e-4, -1),
]

const HINTS = ["Tap two points on the model", "Tap a second point", "Tap to start again"]
// How to get around, shown once per browser for each kind of pointer (camera-nav spec 5.4).
// The toast breaks the line between the sentences about moving and those about zooming.
const NAV_HINTS = {
  mouse: "Drag to turn. Right-drag or Shift-drag to move.\nScroll or pinch to zoom. Double-click empty space to fit.",
  touch: "Drag to turn. Two fingers move, pinch and twist.\nDouble-tap to zoom in, double-tap empty space to fit.",
}
const NAV_HINT_MS = 6000
const HINTED = "clay:navigation-hints"

// What a selected volume does, as its chip's role.
const VERBS = {carve: "Carves", add: "Adds", settings: "Print zone", supports: "Supports", no_supports: "No supports"}

const AXIS = {x: 0, y: 1, z: 2}
// The half that faces the default iso camera (+X, -Y, +Z) is cut away, so a section
// always opens toward you; flip keeps the other half.
const KEEP = {x: -1, y: 1, z: -1}

// How much of the free area a fit fills (the model is the hero, with room to breathe).
const FILL = 0.82
// A focused control's own keys: they press or edit it, whatever mode the canvas is in.
const CONTROL = "button, a[href], summary, [role=button], [role=tab], [tabindex]:not([tabindex='-1'])"
const CONTROL_KEYS = new Set(["Enter", " ", "Backspace", "Delete"])

// Each moving object's path as poses relative to its rest pose: a slider that only moves
// where a fixture sits keeps the key, and a new or reshaped path changes it.
function motionPaths(objects) {
  const rest = new THREE.Matrix4(), pose = new THREE.Matrix4()
  return objects
    .filter(e => e.frames)
    .map(e => {
      const [r] = e.frames
      rest.compose(r.p, r.q, r.s).invert()
      return `${e.id}:${e.frames.map(f => pose.compose(f.p, f.q, f.s).premultiply(rest).elements.map(x => x.toFixed(2)).join()).join(";")}`
    })
    .join("|")
}

export class Viewer {
  constructor(root, callbacks = {}) {
    this.callbacks = callbacks
    this.feed = new Feed(callbacks)
    this.stage = new Stage(root)
    this.view = new View(root, this.feed)
    // Existing modes keep their Viewer API while these objects own its state.
    delegate(this, this.feed, ["state", "scene", "plane", "objects", "theme", "legacy", "manifest", "points", "playDir", "sweepStart"])
    delegate(this, this.view, ["root", "camera", "controls", "ui", "size", "tween"])
    delegate(this, this.stage, ["renderer", "frame"])
    this.stage.bind(this.view, () => this.renderFrame(), () => {
      this.feed.restore()
      this.shadowDirty = true
    }, () => this.feed.loseContext())

    this.view.buildChrome({
      tool: id => {
        if (id === "fit") this.onCameraInput?.()
        this.tool(id)
        if (id === "fit") this.refocus()
      },
      view: v => {
        this.onCameraInput?.()
        if (v === "focus") this.focusSelection()
        else this.setView(v)
        this.refocus()
      },
      axis: a => this.setAxis(a),
      sectionPos: v => this.set({sectionPos: v}),
      flip: () => this.set({sectionFlip: !this.state.sectionFlip}),
      explode: v => this.set({explodeF: v}),
      t: v => this.set({t: v, playing: false}),
      play: () => this.togglePlay(),
      moveMode: m => this.set({moveMode: m}),
      select: id => this.select(id),
      align: (axis, mode) => this.alignParts(axis, mode),
      distribute: axis => this.distributeParts(axis),
      snapFace: () => (this.state.snapFace ? this.stopSnapFace() : this.startSnapFace()),
      booleanOp: op => this.booleanParts(op),
      alerts: () => this.callbacks.onAlerts?.(),
      ask: () => this.sendSnapshot(),
      snap: () => {
        this.onCameraInput?.()
        this.snapView()
        this.refocus()
      },
      cubeOrbit: (dx, dy) => this.orbitFromCube(dx, dy),
      quickAction: (action, extra) => this.runQuickAction(action, extra),
      clearMeasure: () => this.clearMeasure(),
      zoom: dir => this.zoomBy(dir > 0 ? KEY_ZOOM : 1 / KEY_ZOOM),
      setting: (key, value) => {
        this.controls.setting(key, value)
        this.state[key] = value
      },
      dismissNotice: () => this.chrome({notice: null, noticeKind: null}),
      quickColorPreview: hex => this.quickColor(hex, {commit: false}),
      quickColor: hex => this.quickColor(hex, {commit: true}),
      switchPrinter: id => this.callbacks.onSwitchPrinter?.(id),
      fitToBed: partId => this.callbacks.onFitToBed?.(partId),
    })

    // Hemisphere for ambient, plus key and fill lights that ride with the camera so
    // every face stays readable whichever way the model is turned.
    this.ambient = new THREE.HemisphereLight(0xffffff, 0xffffff, 1.7)
    this.scene.add(this.ambient)
    const key = this.keyLight = new THREE.DirectionalLight(0xffffff, 1.6)
    key.position.set(1, 1.5, 2)
    const fill = this.fillLight = new THREE.DirectionalLight(0xffffff, 0.7)
    fill.position.set(-1.5, 0.2, 1)
    for (const light of [key, fill]) {
      light.target.position.set(0, 0, -1)
      this.camera.add(light, light.target)
    }

    // The gizmo listens before navigation, so grabbing a handle disables orbiting before
    // navigation sees the pointer.
    const coarse = window.matchMedia("(pointer: coarse)").matches
    this.transform = new TransformControls(this.camera, this.renderer.domElement)
    this.transform.setSize(coarse ? 1.25 : 0.9)
    this.transform.setRotationSnap(THREE.MathUtils.degToRad(15))
    // Touch rotates by the axis rings alone. The trackball sphere sits right where a
    // finger aims for the object and turns it about whatever axis the drag suggests, and
    // the screen ring would claim a finger-wide band around everything.
    if (coarse) Object.assign(this.transform, {showE: false, showXYZE: false})
    this.transform.addEventListener("change", () => this.requestRender())
    this.transform.addEventListener("dragging-changed", e => {
      this.controls.enabled = !e.value
      if (e.value) this.beginDrag()
      else this.endDrag()
    })
    this.transform.addEventListener("objectChange", () => this.onDrag())
    // A fingertip is wider than the handles, so a touch that misses them all looks again
    // in rings around itself. TransformControls asks pointerHover on every pointerdown.
    const hover = this.transform.pointerHover.bind(this.transform)
    this.transform.pointerHover = pointer => {
      hover(pointer)
      if (this.transform.axis !== null || !pointer || this.pointerType !== "touch") return
      const {clientWidth: w, clientHeight: h} = this.renderer.domElement
      for (const r of SLOP) {
        for (let i = 0; i < 8; i++) {
          const a = (i * Math.PI) / 4
          hover({...pointer, x: pointer.x + (2 * r * Math.cos(a)) / w, y: pointer.y + (2 * r * Math.sin(a)) / h})
          if (this.transform.axis !== null) return
        }
      }
    }
    this.proxy = new THREE.Object3D()
    this.scene.add(this.proxy, this.transform.getHelper())

    // Navigation listens after the gizmo and before every mode, which claim presses through it.
    this.reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)")
    this.view.navigate({
      camera: this.camera,
      canvas: this.renderer.domElement,
      root,
      transform: this.transform,
      pick: (x, y, options) => this.pressPick(x, y, options),
      boxes: () => this.navBoxes(),
      freeRect: () => this.freeRect(),
      reduceMotion: this.reduceMotion,
      requestRender: () => this.requestRender(),
      animateTo: (position, target, zoom, ms) => this.animateTo(position, target, true, ms, zoom),
      paging: () => !!(this.plates?.on || this.guide?.on),
    })
    this.controls.addEventListener("change", () => this.requestRender())
    // Once the user turns or zooms, insets slide the view instead of reframing it.
    this.controls.addEventListener("start", () => {
      this.fitted = false
      this.tween = null
      this.onCameraInput?.()
    })
    // Automatic fits wait for every gesture to end, and then the Fit chip is offered if
    // the model has mostly left the view.
    this.controls.addEventListener("end", () => {
      if (this.controls.gesturing) return
      const fit = this.afterGesture
      this.afterGesture = null
      if (fit) fit()
      this.offerFit()
    })
    // A double-tap that drags to zoom is no tap: the first one's selection is undone.
    this.controls.addEventListener("tapdrag", () => this.dropHeld())
    this.state.reverseWheel = !!this.controls.settings.reverseWheel
    this.hinted = new Set(readHinted())

    this.ambient.color.copy(this.theme.lights.sky)
    this.ambient.groundColor.copy(this.theme.lights.ground)
    this.keyLight.color.copy(this.theme.lights.key)
    this.fillLight.color.copy(this.theme.lights.fill)
    this.raycaster = new THREE.Raycaster()
    this.buildMeasureObjects()
    this.bedVolume = new BedVolumeOverlay(this.scene, this.theme)
    this.state.printer = this.bedVolume.printer
    this.buildSnapMarker()
    this.dimensions = new DimensionOverlay(this.scene, this.root, h)
    this.guide = new GuideMode(this, {onTap: dir => this.callbacks.onGuideTap?.(dir)})
    this.plates = new PlatesMode(this, {onPick: n => this.callbacks.onPlatePick?.(n), onPlace: p => this.callbacks.onPlatePlace?.(p)})

    this.onResize()
    this.resizeObserver = new ResizeObserver(() => this.onResize())
    this.resizeObserver.observe(root)

    this.unbind = new AbortController()
    this.bindPointer()
    window.addEventListener("phx:studio:state", event => this.feedScope = event.detail, {signal: this.unbind.signal})
    window.addEventListener("phx:studio:cues", event => {
      this.applyFeedCues(event.detail).catch(error => {
        if (error.name !== "AbortError" && !this.destroyed) this.notify(error.message, "info", 6000)
      })
    }, {signal: this.unbind.signal})
    this.surface = new SurfaceSelection(this, {onSend: callbacks.onSurface})
    this.texture = new TextureMode(this, {onOpen: callbacks.onTexture, onPaint: callbacks.onTexturePaint})
    this.colors = new ColorsMode(this, {onOpen: callbacks.onColorOpen, onClose: callbacks.onColorClose, onApply: callbacks.onColorApply, onStrokes: callbacks.onColorStrokes})
    this.split = new CurveSplitMode(this, {
      onOpen: callbacks.onSplitOpen,
      onClose: callbacks.onSplitClose,
      onMark: callbacks.onSplitMark,
      onFlip: callbacks.onSplitFlip,
      onContinue: callbacks.onSplitContinue,
    })
    this.onKey = e => this.handleKey(e)
    window.addEventListener("keydown", this.onKey)
    // A key that presses a control off the canvas (Apply, Continue) follows the strokes or
    // marks still waiting to be sent, as a press does (each mode's pointerdown).
    document.addEventListener(
      "keydown",
      e => {
        if ((e.key !== "Enter" && e.key !== " ") || this.root.contains(e.target)) return
        if (this.colors.dirty) this.colors.flush()
        if (this.split.dirty) this.split.flush()
      },
      {capture: true, signal: this.unbind.signal},
    )

    // A theme switch re-reads the tokens (DESIGN.md 4.4): grid, tint, role colours.
    this.darkQuery = window.matchMedia("(prefers-color-scheme: dark)")
    this.onTheme = () => {
      if (isDark() === this.theme.dark) return
      this.theme = readTheme()
      this.objects.setTheme(this.theme)
      this.view?.feed?.ghosts?.setTheme(this.theme)
      this.ambient.color.copy(this.theme.lights.sky)
      this.ambient.groundColor.copy(this.theme.lights.ground)
      this.keyLight.color.copy(this.theme.lights.key)
      this.fillLight.color.copy(this.theme.lights.fill)
      this.markers?.forEach(m => m.material.color.copy(this.theme.tint))
      this.measureLine?.material.color.copy(this.theme.tint)
      this.snapMarker?.traverse(o => o.material?.color?.copy(this.theme.tint))
      this.dimensions?.syncTheme()
      this.texture.onTheme()
      this.colors.onTheme()
      this.split.onTheme()
      this.bedVolume?.setTheme(this.theme)
      this.rebuildGrid()
      if (this.plates.on) this.plates.buildPlates(true)
      this.syncTags()
    }
    this.darkQuery.addEventListener("change", this.onTheme)
    this.themeObserver = new MutationObserver(this.onTheme)
    this.themeObserver.observe(document.documentElement, {attributes: true, attributeFilter: ["data-theme"]})

    // The shell says where the header, the sheet and the panel cover the canvas.
    this.onInsets = e => this.setInsets(e.detail || {})
    window.addEventListener("clay:insets", this.onInsets)
    // The shell only sends a change, so a viewer that mounts later starts from the
    // --k-inset-* properties it also keeps on <html>.
    const css = getComputedStyle(document.documentElement)
    const inset = side => parseFloat(css.getPropertyValue(`--k-inset-${side}`))
    if (!Number.isNaN(inset("top"))) this.setInsets({top: inset("top"), right: inset("right") || 0, bottom: inset("bottom") || 0, left: inset("left") || 0})

    this.state.awaitingScene = !!root.dataset.sceneUrl && !root.dataset.area
    this.ui.render(this.state)
    if (globalThis.__studioPerf) this.measureStage()
  }

  // Public API

  measureStage() {
    const viewer = this, stage = this.stage, batches = []
    let batch = 0
    stage.onBatch = views => batches.push({id: ++batch, at: performance.now(), views})
    const adapter = {
      frame_batches: batches,
      get renderer_frames() { return stage.frames },
      get scheduler_callbacks() { return stage.callbacks },
      snapshot: () => {
        const r = stage.resources
        return {cpu_peak_bytes: r.cpuPeakBytes, gpu_peak_bytes: r.gpuPeakBytes,
          retained_bytes: r.cpuBytes + r.gpuBytes, scheduler_callbacks: stage.callbacks, renderer_frames: stage.frames}
      },
      enterFeeds: async plan => {
        stage.memoryPeak = null
        for (const entry of plan.resident) {
          const response = await fetch(entry.scene_url, {credentials: "same-origin"})
          if (!response.ok) throw new Error(`Couldn't load feed ${entry.id}`)
          const manifest = await response.json()
          if (entry.id === "main") await viewer.setScene(manifest)
          else viewer.registerFeed(entry.id, manifest)
        }
        await viewer.showFeeds(plan.visible.map(entry => entry.id))
        viewer.renderFrame()
      },
      leaveFeeds: async () => {
        await viewer.showFeeds(["main"])
        for (const record of stage.cache.records.values()) if (record.id !== "main") stage.cache.evict(record)
        viewer.renderFrame()
      },
    }
    globalThis.__clayPerf = adapter
    this.perfAdapter = adapter
  }

  // Callers supply only manifests already authorized by the server. Main's
  // compatible Viewer state stays Main's while hidden resident feeds update.
  registerFeed(id, manifest) { return this.stage.registerFeed(id, manifest) }
  updateFeed(id, manifest) { return this.stage.updateFeed(id, manifest) }
  setFeedDiff(id, options) { return this.stage.setDiff(id, options) }

  async showFeeds(ids) {
    if (this.editMode() || this.guide.on || this.plates.on) throw new Error("Finish the current tool before opening Multicam")
    try { return await this.stage.showFeeds(ids) }
    catch (error) {
      if (error.name !== "AbortError") this.notify(error.message, "info", 6000)
      throw error
    }
  }

  applyFeedCues(page) {
    const pending = (this.feedCueQueue || Promise.resolve()).then(() => this.ingestFeedCues(page))
    this.feedCueQueue = pending.catch(() => {})
    return pending
  }

  async ingestFeedCues(page) {
    const scope = this.feedScope
    if (!scope?.running || page?.project_id !== scope.project_id || page.turn_id !== scope.turn_id) return
    const changed = new Map()
    for (const cue of page.cues || []) {
      if (cue.project_id !== scope.project_id || cue.turn_id !== scope.turn_id || !["part_completed", "part_failed"].includes(cue.kind)) continue
      const record = this.stage.cache.records.get(cue.feed_id)
      const row = cue.result
      if (!record || record.id === "main" || !row?.id || !Number.isSafeInteger(cue.generation) || !Number.isSafeInteger(cue.seq)) continue
      const accepted = changed.get(record.id) || record
      const previous = accepted.cueTurn === cue.turn_id ? accepted.cueGeneration ?? -1 : -1
      if (cue.generation < previous || accepted.cueTurn === cue.turn_id && cue.seq <= (accepted.cueSeq ?? -1)) continue
      changed.set(record.id, {manifest: withPart(accepted.manifest, row),
        cueTurn: cue.turn_id, cueGeneration: cue.generation, cueSeq: cue.seq})
    }
    const errors = []
    for (const [id, {manifest, ...cursor}] of changed) {
      try { await this.updateFeed(id, manifest) }
      catch (error) { errors.push(error) }
      finally {
        // A load can fail after publication. Consume only the manifest this record accepted.
        const record = this.stage.cache.records.get(id)
        if (record?.manifest === manifest) Object.assign(record, cursor)
      }
    }
    if (errors.length === 1) throw errors[0]
    if (errors.length) throw new AggregateError(errors, errors.map(error => error.message).join("\n"))
  }

  mainForMode() {
    if (this.stage.visible?.length === 1 && this.stage.visible[0] === "main") return
    this.stage.layoutGeneration = (this.stage.layoutGeneration || 0) + 1
    this.stage.feedLeases?.forEach(lease => lease.release())
    this.stage.feedLeases = []
    this.stage.visible = ["main"]
    this.stage.layout()
    this.stage.requestRender()
  }

  setServerConnected(connected) {
    this.serverConnected = connected
    if (!connected) {
      const readOnly = this.readOnly
      // Cancel in-flight canvas edits without changing feed permissions or camera tools.
      this.setReadOnly(true)
      this.setReadOnly(readOnly)
    }
  }

  setReadOnly(on) {
    this.readOnly = !!on
    if (this.readOnly) {
      // A flip can arrive before the pointer lifts. Restore the uncommitted pose.
      if (this.drag) {
        for (const [e, base] of this.drag.bases) e.base.copy(base)
        this.drag = null
        this.dragNote = null
        this.transform.reset()
        this.transform.dragging = false
        this.controls.enabled = true
        this.updatePose()
      }
      this.surface.stop()
      this.surface.clearPress()
      this.texture.stop()
      this.colors.stop()
      this.split.stop()
      this.guide.set({on: false})
      this.plates.set({on: false})
      this.plates.finish()
      this.stopSnapFace()
      this.set({move: false})
    }
    this.set({
      canMove: !this.readOnly && !!this.callbacks.onMove,
      canHide: !this.readOnly && !!this.callbacks.onHide,
      canSend: !this.readOnly && !!this.callbacks.onSnapshot,
      canArrange: !this.readOnly && !!this.callbacks.onArrange,
      canQuickColor: !this.readOnly && !!this.callbacks.onQuickColor,
      canEdit: !this.readOnly && !!(this.callbacks.onDuplicate || this.callbacks.onDropToBed || this.callbacks.onMirror),
    })
  }

  // Fetches a scene manifest; without one (older projects) it falls back to the
  // single model and reference URLs.
  async loadScene(url, fallback = {}) {
    this.sceneUrl = url
    this.set({loading: this.state.loading + 1})
    let manifest = null
    try {
      const res = await fetch(url, {cache: "no-store"})
      if (!res.ok) throw new Error(`HTTP ${res.status}`)
      manifest = await res.json()
    } catch (err) {
      console.info("[viewer] no scene manifest, using model URLs", url, err.message)
    } finally {
      this.set({loading: this.state.loading - 1})
    }
    if (this.destroyed || url !== this.sceneUrl) return
    if (manifest) return this.setScene(manifest)
    return this.setLegacy(fallback)
  }

  setLegacy(fallback = {}) {
    this.sceneUrl = null
    this.manifest = null
    this.state.scene = false
    this.legacy = {model: fallback.modelUrl || null, ref: fallback.refUrl || null}
    return this.applyLegacy()
  }

  setScene(manifest) {
    if (!Array.isArray(manifest?.objects)) return console.warn("[viewer] ignoring scene without objects", manifest)
    this.sceneUrl = null
    this.manifest = manifest
    this.state.scene = true
    this.applyMainGhosts(manifest.main_ghosts)
    return this.applyRows(sceneRows(manifest))
  }

  // Translucent Main ghosts drawn beneath a draft's changed parts (same overlay as Stage.applyDiff).
  applyMainGhosts(rows) {
    const feed = this.view?.feed
    if (!feed) return
    const list = Array.isArray(rows) ? rows : []
    if (!list.length) {
      if (feed.ghosts) {
        feed.ghosts.apply([])
        this.requestRender()
      }
      return
    }
    if (!feed.ghosts) {
      feed.ghosts = new SceneObjects(feed.scene, feed.plane)
      feed.ghosts.setTheme(this.theme)
    }
    const ghostColor = this.objects.roles.reference.color
    const ghostRows = list.map(o => ({...o, kind: "ghost", role: "context", ghost: true, color: ghostColor}))
    feed.ghosts.apply(ghostRows).then(() => {
      if (!feed.ghosts || this.manifest?.main_ghosts !== rows) return
      feed.ghosts.pose(0, 0)
      feed.ghosts.setStyle({section: this.state.section})
      if (this.state.section) placeSectionCaps(feed.ghosts, this.contentBox(), this.state.sectionAxis, this.state.sectionPos)
      this.requestRender()
    }).catch(() => {})
  }

  // Legacy single-model event. Once a scene manifest drives the viewer it already
  // carries the model, so this is ignored.
  setModel(url) {
    if (this.manifest) return
    this.legacy.model = url || null
    return this.applyLegacy()
  }

  setRef(url) {
    if (!this.manifest) {
      this.legacy.ref = url || null
      return this.applyLegacy()
    }
    const objects = this.manifest.objects.filter(o => o.id !== "reference")
    if (url) objects.push({id: "reference", name: "Reference", role: "reference", url, visible: true})
    this.manifest = {...this.manifest, objects}
    return this.applyRows(sceneRows(this.manifest))
  }

  select(id, {silent = false, toggle = false, ids = null} = {}) {
    id = id ?? null
    if (!this.readOnly && this.objects.volumeOf.has(id)) this.mainForMode()
    // Any newer selection, the server's included, drops a click's held push (holdSelect).
    if (this.held) {
      clearTimeout(this.held.timer)
      this.held = null
    }
    let nextIds
    if (Array.isArray(ids)) {
      nextIds = [...new Set(ids.filter(Boolean))]
    } else if (toggle && id) {
      const base = this.state.selectedIds?.length ? this.state.selectedIds : (this.state.selected ? [this.state.selected] : [])
      nextIds = toggleSelection(base, id)
    } else {
      nextIds = id ? [id] : []
    }
    const nextPrimary = nextIds[0] ?? null
    const prevIds = this.state.selectedIds || []
    if (nextPrimary === this.state.selected && nextIds.length === prevIds.length && nextIds.every((v, i) => v === prevIds[i])) return
    this.state.selected = nextPrimary
    this.state.selectedIds = nextIds
    this.refreshSelection()
    if (!silent) this.callbacks.onSelect?.(nextPrimary, [...nextIds])
    // Isolate belongs to the object it isolated; selecting anything else ends it.
    this.set(this.state.isolated && this.state.isolated !== this.objects.owner(nextPrimary) ? {isolated: null} : {})
  }

  // A render on the server, so an empty view says it's coming instead of "No model yet".
  // While on, the model desaturates and a light sweeps across it (renderFrame).
  setRendering(on) {
    if (on === this.state.rendering) return
    this.sweepStart = performance.now()
    this.set({rendering: on})
  }

  // Applies a style-only edit (color, visible, name) on the next frame without
  // waiting for a server round trip or triggering a render sweep.
  patchStyle(id, patch) {
    if (!id || !this.objects.patchStyle(id, patch)) return false
    if (patch.name !== undefined || patch.color !== undefined) this.syncTags()
    if (this.state.selected === id) {
      this.refreshSelection()
      this.ui.render(this.state)
    }
    if (patch.visible !== undefined) {
      this.rebuildGrid()
      this.refreshBedFit()
    }
    this.requestRender()
    return true
  }

  // Instant (<16ms) Bambu filament swatch repaint: updates the WebGL mesh and
  // selection chrome immediately, then persists to the server when `commit` is true.
  quickColor(hex, {commit = true} = {}) {
    const id = this.state.selected
    if (!id || this.readOnly || typeof hex !== "string" || !/^#[0-9a-f]{6}$/i.test(hex)) return false
    const clean = hex.toLowerCase()
    this.patchStyle(id, {color: clean})
    if (commit) this.callbacks.onQuickColor?.(id, clean)
    return true
  }

  setPrinter(printer, printers = null) {
    if (!this.bedVolume) return
    this.bedVolume.setPrinter(printer || DEFAULT_PRINTER, printers)
    this.state.printer = this.bedVolume.printer
    this.refreshBedFit()
    this.ui.render(this.state)
    this.requestRender()
  }

  refreshBedFit({focusId = this.drag?.id || this.state.selected || null} = {}) {
    if (!this.bedVolume) return null
    this.bedVolume.setVisible(this.state.hasContent && !this.plates?.on && !this.guide?.on)
    this.bedVolume.setExpanded(!!this.state.bedVolume)
    const fit = this.bedVolume.evaluate(this.objects, {focusId})
    const prev = this.state.bedFit
    const changed =
      !!fit.exceeds !== !!prev?.exceeds ||
      fit.label !== prev?.label ||
      fit.suggestedPrinter?.id !== prev?.suggestedPrinter?.id ||
      fit.primary?.id !== prev?.primary?.id
    this.state.bedFit = fit
    if (changed) this.ui.render(this.state)
    return fit
  }

  // Hosted, a version whose render the worker didn't finish: an empty view says so
  // instead of "No model yet".
  setUndrawn(on) {
    if (on !== this.state.undrawn) this.set({undrawn: on})
  }

  // The server may send t together with a manifest that is still loading.
  setT(t) {
    t = clamp(Number(t) || 0, 0, 1)
    if (!this.state.hasMotion) return (this.pendingT = t)
    this.pendingT = null
    this.set({motion: true, move: false, playing: false, t})
  }

  // docs/ASSEMBLY.md 5.2: {on: true, step, current, ...} plays a guide step, {on: false} ends it.
  setGuide(payload) {
    if (payload?.on && !this.readOnly && this.serverConnected !== false) this.mainForMode()
    if (this.readOnly && payload?.on) return
    if (payload?.on) {
      this.plates.finish()
      this.colors.close()
      this.split.close()
    }
    this.guide.set(payload)
  }

  // Print mode (DESIGN.md 7.13): {on, bed, spacing, plates, parts, plate, busy, read_only} lays the
  // printed parts out on the printer's plates; {on: false} puts them back.
  setPlates(payload) {
    if (payload?.on && !this.readOnly && this.serverConnected !== false) this.mainForMode()
    if (this.readOnly && payload?.on) return
    if (payload?.on) {
      this.colors.close()
      this.split.close()
    }
    this.plates.set(payload)
  }

  // The Texture panel (docs/PLUGINS.md 6.5): {on, object, base, params, tile, tool, ...}
  // previews the texture and paints where it goes; {on: false} ends it.
  setTexture(payload) {
    if (payload?.on && !this.readOnly && this.serverConnected !== false) this.mainForMode()
    if (this.readOnly && payload?.on) return
    if (payload?.on) {
      this.colors.close()
      this.split.close()
    }
    this.texture.set(payload)
  }

  // Colors (DESIGN.md 7.7): {on, object, base, current, strokes, locked, show, busy, command}
  // paints the part in filament colours; {on: false} ends it.
  setColor(payload) {
    if (payload?.on && !this.readOnly && this.serverConnected !== false) this.mainForMode()
    if (this.readOnly && payload?.on) return
    if (payload?.on && this.texture.on) this.texture.stop()
    if (payload?.on) this.split.close()
    this.colors.set(payload)
  }

  // Curve split: {on, object, step, method, sign, seeds, curve, preview,
  // params, busy, command} marks the piece and previews the cut; {on: false} ends it.
  setCurveSplit(payload) {
    if (payload?.on && !this.readOnly && this.serverConnected !== false) this.mainForMode()
    if (this.readOnly && payload?.on) return
    if (payload?.on) {
      if (this.texture.on) this.texture.stop()
      this.colors.close()
    }
    this.split.set(payload)
  }

  setView(name) {
    const dir = VIEWS[name]
    if (dir) this.fit(dir.clone().normalize())
  }

  focusSelection() {
    const e = this.objects.get(this.objects.owner(this.state.selected))
    if (e) this.fit(null, this.objects.worldBox(e))
  }

  // The axis gizmo: the nearest straight-on view, or back to iso from one.
  snapView() {
    const dir = this.camera.position.clone().sub(this.controls.target).normalize()
    const best = SNAPS.reduce((a, b) => (b.clone().normalize().dot(dir) > a.clone().normalize().dot(dir) ? b : a))
    const at = best.clone().normalize().dot(dir) > Math.cos(THREE.MathUtils.degToRad(3))
    this.fit((at ? VIEWS.iso : best).clone().normalize())
  }

  // Orbit directly when dragging the Interactive View Cube.
  orbitFromCube(dx, dy) {
    if (!this.state.hasContent) return
    const rad = THREE.MathUtils.degToRad(1.1)
    this.onCameraInput?.()
    this.tween = null
    this.controls.orbitBy(-dx * rad, dy * rad, {animate: false})
  }

  runQuickAction(action, extra) {
    if (this.readOnly || this.serverConnected === false || !this.state.selected) return
    this.mainForMode()
    const id = this.state.selected
    switch (action) {
      case "drop-bed":
        return this.callbacks.onDropToBed?.(id)
      case "center-bed":
        return this.callbacks.onCenterOnBed?.(id)
      case "duplicate":
        return this.callbacks.onDuplicate?.(id)
      case "mirror":
        if (extra && ["x", "y", "z"].includes(extra)) return this.callbacks.onMirror?.(id, extra)
        return
      case "flatten-bottom":
        return this.callbacks.onFlattenBottom?.(id)
    }
  }

  // clay:insets {top, right, bottom, left, animate}: CSS px of the window's edges that the
  // shell covers. The chrome moves clear of them and the model stays framed in the rest.
  setInsets({top = 0, right = 0, bottom = 0, left = 0, animate = false}) {
    const view = this.root.getBoundingClientRect()
    const edge = {
      t: Math.max(0, top - view.top),
      r: Math.max(0, right - (window.innerWidth - view.right)),
      b: Math.max(0, bottom - (window.innerHeight - view.bottom)),
      l: Math.max(0, left - view.left),
    }
    const key = Object.values(edge).map(Math.round).join()
    if (key === this.insetKey) return
    const before = this.freeRect()
    this.insetKey = key
    for (const [k, v] of Object.entries(edge)) this.root.style.setProperty(`--cv-shell-${k}`, `${Math.round(v)}px`)
    this.ui.relayout()
    if (this.state.full || !this.state.hasContent) return
    // A camera the user hasn't moved since it was framed is framed again; one they have
    // keeps its zoom and slides so what was in the middle stays there.
    if (this.directed) return
    if (this.fitted) return this.fit(this.fittedDir, undefined, {animate})
    const after = this.freeRect()
    const dist = this.camera.position.distanceTo(this.controls.target)
    const halfH = (dist * Math.tan(THREE.MathUtils.degToRad(this.camera.fov) / 2)) / this.camera.zoom
    const forward = this.controls.target.clone().sub(this.camera.position).normalize()
    const side = forward.clone().cross(this.camera.up).normalize()
    const up = side.clone().cross(forward)
    const shift = side
      .multiplyScalar((before.cx - after.cx) * halfH * this.camera.aspect)
      .addScaledVector(up, (before.cy - after.cy) * halfH)
    const target = this.controls.target.clone().add(shift)
    this.animateTo(this.camera.position.clone().add(shift), target, animate)
  }

  fit(dir, box = this.contentBox(), {animate = true, ms = CAMERA_MS} = {}) {
    const framed = this.framing(dir, box)
    if (!framed) return
    this.placeCamera(framed.position, framed.target, animate, ms)
    this.fitted = true
    if (this.state.fitChip) this.chrome({fitChip: false})
    this.fittedDir = framed.position.clone().sub(framed.target).normalize()
    this.controls.forgetPivot()
  }

  // Every pose the viewer asks for goes through placeCamera() and controls.placement():
  // closer than 1.1 D to what it frames, the camera backs off and magnifies to match, so
  // the framing holds.
  placeCamera(position, target, animate = true, ms = CAMERA_MS) {
    const to = this.controls.placement(position, target)
    this.animateTo(to.position, to.target, animate, ms, to.zoom)
  }

  // Where the camera goes to frame `box` looking along -dir at 1x: {position, target}, or null.
  framing(dir, box = this.contentBox()) {
    if (box.isEmpty()) return null
    dir = dir || this.camera.position.clone().sub(this.controls.target).normalize()
    const center = box.getCenter(new THREE.Vector3())
    const free = this.freeRect()
    const aspects = this.stage?.multicam?.round
      ? this.stage.visible.map(id => this.stage.tileView(id)).filter(view => view?.rect.w > 0 && view.rect.h > 0).map(view => view.camera.aspect)
      : []
    const aspect = aspects.length ? Math.min(...aspects) : this.camera.aspect

    // Smallest distance at which all 8 box corners land inside the part of the view
    // that no chip, tool row or toolbar covers.
    const forward = dir.clone().negate()
    const right = forward.clone().cross(this.camera.up).normalize()
    const up = right.clone().cross(forward)
    // The box fills FILL of the free area, so the model sits on the bench with room around it.
    const tanV = Math.tan(THREE.MathUtils.degToRad(this.camera.fov) / 2) * free.h * FILL
    const tanH = Math.tan(THREE.MathUtils.degToRad(this.camera.fov) / 2) * aspect * free.w * FILL
    const corners = [...Array(8)].map(
      (_, i) => new THREE.Vector3(i & 1 ? box.max.x : box.min.x, i & 2 ? box.max.y : box.min.y, i & 4 ? box.max.z : box.min.z),
    )
    let dist = 0
    for (const corner of corners) {
      const p = corner.clone().sub(center)
      const depth = p.dot(forward)
      dist = Math.max(dist, Math.abs(p.dot(right)) / tanH - depth, Math.abs(p.dot(up)) / tanV - depth)
    }

    // Perspective pushes the projected box off-center; pan so it sits in the middle
    // of the free area. The probe sees the whole frame, not a tile's window on it
    // (View.frame).
    const probe = this.camera.clone()
    if (probe.view) probe.view.enabled = false
    probe.aspect = aspect
    probe.zoom = 1
    probe.updateProjectionMatrix()
    probe.position.copy(center).addScaledVector(dir, dist)
    probe.lookAt(center)
    probe.updateMatrixWorld()
    const ndc = new THREE.Box2()
    for (const corner of corners) {
      const v = corner.clone().project(probe)
      ndc.expandByPoint(new THREE.Vector2(v.x, v.y))
    }
    const mid = ndc.getCenter(new THREE.Vector2())
    const halfH = dist * Math.tan(THREE.MathUtils.degToRad(this.camera.fov) / 2)
    const shift = right
      .clone()
      .multiplyScalar((mid.x - free.cx) * halfH * aspect)
      .addScaledVector(up, (mid.y - free.cy) * halfH)
    const target = center.clone().add(shift)
    return {position: target.clone().addScaledVector(dir, dist), target}
  }

  // The agent's show_user (docs/AGENT.md, "Showing the user"), in look's terms: the camera
  // by azimuth and elevation (degrees, from +X counterclockwise; above the XY plane) around
  // `center` at `distance` or `size` mm across, else framing `fit` or everything; a section
  // {axis, offset, keep} or false; explode 0..1; motion t. The guide's own poses win while
  // it plays.
  show({camera, section, explode, t, select} = {}, options = {}) {
    if (select !== undefined) this.select(select, {silent: true})
    const guide = this.guide.on
    const patch = {}
    if (section === false) patch.section = false
    else if (section && !guide) {
      const axis = AXIS[section.axis] == null ? this.state.sectionAxis : section.axis
      const range = this.rangeFor(axis)
      Object.assign(patch, {
        section: true,
        move: false,
        sectionAxis: axis,
        sectionRange: range,
        sectionPos: section.offset ?? (range ? round1((range[0] + range[1]) / 2) : 0),
        sectionFlip: section.keep ? KEEP[axis] > 0 !== (section.keep === "above") : this.state.sectionFlip,
      })
    }
    if (typeof explode === "number" && !guide) {
      Object.assign(patch, explode > 0 ? {explode: true, explodeF: clamp(explode, 0, 1), move: false} : {explode: false})
    }
    if (Object.keys(patch).length) this.set(patch)
    if (typeof t === "number" && !guide) this.setT(t)
    if (camera) this.aim(camera, options)
  }

  aim({azimuth, elevation, distance, center, size, fit} = {}, {ms = CAMERA_MS} = {}) {
    let dir = this.camera.position.clone().sub(this.controls.target).normalize()
    if (azimuth != null || elevation != null) {
      const az = THREE.MathUtils.degToRad(azimuth ?? THREE.MathUtils.radToDeg(Math.atan2(dir.y, dir.x)))
      // Straight down the Z axis has no "up"; the viewer's own top and bottom views tilt
      // the same hair. Orbit input stops at ±89.9° (navigation.js), a named view doesn't.
      const el = THREE.MathUtils.degToRad(clamp(elevation ?? THREE.MathUtils.radToDeg(Math.asin(dir.z)), -89.99, 89.99))
      dir = new THREE.Vector3(Math.cos(el) * Math.cos(az), Math.cos(el) * Math.sin(az), Math.sin(el))
    }
    let box = this.contentBox()
    if (fit?.length) {
      const picked = new THREE.Box3()
      // A volume isn't drawn: framing it frames its part.
      for (const id of fit) {
        const e = this.objects.get(this.objects.owner(id))
        if (e) picked.union(this.objects.worldBox(e))
      }
      if (!picked.isEmpty()) box = picked
    }
    const framed = this.framing(dir, box)
    const target = center ? new THREE.Vector3(...center) : framed ? framed.target : this.controls.target.clone()
    const half = Math.tan(THREE.MathUtils.degToRad(this.camera.fov) / 2) * Math.min(1, this.camera.aspect)
    // Distances are at 1x; placeCamera() turns one under 1.1 D into magnification.
    let dist =
      distance ??
      (size ? size / 2 / half : framed ? framed.position.distanceTo(framed.target) : this.camera.position.distanceTo(this.controls.target) / this.camera.zoom)
    // Enforce a safe minimum camera distance outside the target geometry so close-up
    // :look / :part / :sheet shots never clip inside a part wall.
    if (!box.isEmpty()) {
      let maxForward = 0
      for (let i = 0; i < 8; i++) {
        const corner = new THREE.Vector3(
          i & 1 ? box.max.x : box.min.x,
          i & 2 ? box.max.y : box.min.y,
          i & 4 ? box.max.z : box.min.z,
        )
        maxForward = Math.max(maxForward, corner.sub(target).dot(dir))
      }
      const span = box.getSize(new THREE.Vector3()).length()
      const minSafeDist = maxForward + Math.max(span * 0.35, 12)
      dist = Math.max(dist, minSafeDist)
    }
    this.placeCamera(target.clone().addScaledVector(dir, dist), target, true, ms)
  }

  // What's left of the view inside the shell's insets, between the chips at the top,
  // the bars at the bottom and the rail at the side: its size as a fraction of the view,
  // and its centre in NDC. Transient overlays (notices, popovers) don't count.
  freeRect() {
    // In a round each tile frames its model in the room its words and buttons
    // leave (Multicam.layoutHUD), so the camera's whole frame is free. Fit,
    // framedShare, Navigation.fits and the inset slide all read this rect.
    if (this.stage?.multicam?.round) return {w: 1, h: 1, cx: 0, cy: 0}
    const view = this.root.getBoundingClientRect()
    if (!view.width || !view.height) return {w: 1, h: 1, cx: 0, cy: 0}
    const margin = 8
    const inset = this.ui.insets()
    let top = view.top + inset.t + margin
    let bottom = view.bottom - inset.b - margin
    let left = view.left + inset.l + margin
    let right = view.right - inset.r - margin
    for (const el of this.ui.fixedTop()) top = Math.max(top, el.getBoundingClientRect().bottom + margin)
    for (const el of this.ui.fixedBottom()) bottom = Math.min(bottom, el.getBoundingClientRect().top - margin)
    for (const el of this.ui.fixedSide()) right = Math.min(right, el.getBoundingClientRect().left - margin)
    const follow = this.root.querySelector("#studio-follow:not([hidden])")
    if (follow?.getClientRects().length) top = Math.max(top, follow.getBoundingClientRect().bottom + margin)
    const captionElement = this.root.querySelector("#studio-caption:not([hidden])")
    const caption = captionElement?.getClientRects().length ? captionElement : null
    if (caption) bottom = Math.min(bottom, caption.getBoundingClientRect().top - margin)
    // A crowded short view still frames something.
    if (!caption && bottom - top < (view.height - inset.t - inset.b) * 0.3) [top, bottom] = [view.top + inset.t + margin, view.bottom - inset.b - margin]
    if (right - left < view.width * 0.4) [left, right] = [view.left + margin, view.right - margin]
    return {
      w: (right - left) / view.width,
      h: (bottom - top) / view.height,
      cx: ((left + right) / 2 - view.left) / view.width * 2 - 1,
      cy: 1 - ((top + bottom) / 2 - view.top) / view.height * 2,
    }
  }

  // A PNG of the current view with a legend, for the agent. Kept under MAX_SNAPSHOT
  // characters by downscaling.
  snapshot() {
    const helper = this.transform.getHelper()
    const gizmo = helper.visible
    helper.visible = false
    this.renderFrame()
    helper.visible = gizmo
    this.requestRender()

    const src = this.renderer.domElement
    let scale = Math.min(1, 1600 / Math.max(src.width, src.height))
    let png = ""
    for (let i = 0; i < 8; i++) {
      const canvas = document.createElement("canvas")
      canvas.width = Math.max(1, Math.round(src.width * scale))
      canvas.height = Math.max(1, Math.round(src.height * scale))
      const ctx = canvas.getContext("2d")
      ctx.fillStyle = this.theme.canvas
      ctx.fillRect(0, 0, canvas.width, canvas.height)
      ctx.drawImage(src, 0, 0, canvas.width, canvas.height)
      this.drawLegend(ctx, canvas.width / this.root.clientWidth)
      png = canvas.toDataURL("image/png")
      if (png.length <= MAX_SNAPSHOT) break
      scale *= 0.75
    }
    const s = this.state
    const measured = this.measurement()
    return {
      png,
      // zoom is the magnification: what the user sees is |position - target| / zoom away.
      camera: {position: round3(this.camera.position), target: round3(this.controls.target), zoom: Math.round(this.camera.zoom * 1000) / 1000},
      selected: s.selected,
      t: s.motion ? Math.round(s.t * 1000) / 1000 : 0,
      // In look's terms, so the agent can repeat the cut and see the same half.
      section: s.section ? {axis: s.sectionAxis, offset: round1(s.sectionPos), keep: this.sectionKeep()} : null,
      measure: measured && {a: round3(measured.a), b: round3(measured.b), mm: round1(measured.mm)},
    }
  }

  // Which side of the section plane stays: "above" keeps the larger coordinates.
  sectionKeep() {
    const s = this.state
    return KEEP[s.sectionAxis] * (s.sectionFlip ? -1 : 1) > 0 ? "above" : "below"
  }

  measurement() {
    const [a, b] = this.points
    return b ? {a, b, mm: a.distanceTo(b)} : null
  }

  sendSnapshot() {
    if (this.readOnly || this.serverConnected === false || !this.callbacks.onSnapshot || this.state.sending) return
    const payload = this.snapshot()
    this.ui.flash()
    this.set({sending: true, notice: "Attaching the view", noticeKind: "info"})
    Promise.resolve()
      .then(() => !this.readOnly && this.serverConnected !== false && this.callbacks.onSnapshot(payload))
      .then(
        result => result !== false && !this.readOnly && this.serverConnected !== false && this.notify("View attached. Add a note and send.", "ok", 3200),
        err => {
          console.error("[viewer] snapshot", err)
          this.notify("Couldn't attach the view", "error")
        },
      )
      .finally(() => this.set({sending: false}))
    return payload
  }

  // Loads can resolve after LiveView navigates away; they must not touch the disposed renderer.
  destroy() {
    this.destroyed = true
    if (globalThis.__clayPerf === this.perfAdapter) delete globalThis.__clayPerf
    this.ui.destroy?.()
    this.stage.cancel()
    clearTimeout(this.noticeTimer)
    clearTimeout(this.held?.timer)
    this.unbind.abort()
    this.surface.destroy()
    this.texture.stop()
    this.colors.destroy()
    this.split.destroy()
    this.plates.unbind?.abort()
    this.resizeObserver.disconnect()
    this.themeObserver.disconnect()
    this.darkQuery.removeEventListener("change", this.onTheme)
    window.removeEventListener("keydown", this.onKey)
    window.removeEventListener("clay:insets", this.onInsets)
    if (this.modeOn) dispatchMode(this.modeOn, false)
    this.transform.detach()
    this.transform.dispose()
    this.controls.dispose()
    this.bedVolume?.dispose()
    this.feed.dispose()
    this.dimensions?.dispose()
    for (const obj of [this.grid, this.shadow, this.measureGroup, this.snapMarker]) disposeObject(obj)
    this.stage.destroy()
    this.root.classList.remove("cv-full")
    this.root.replaceChildren()
  }

  // Loading

  applyLegacy() {
    const rows = []
    if (this.legacy.model) rows.push({kind: "object", id: "main", name: "Model", role: "part", url: this.legacy.model})
    if (this.legacy.ref) rows.push({kind: "object", id: "reference", name: "Reference", role: "reference", url: this.legacy.ref})
    return this.applyRows(rows)
  }

  async applyRows(rows) {
    const first = !this.state.hasContent
    this.set({awaitingScene: false, loading: this.state.loading + 1})
    let errors
    try {
      errors = await this.objects.apply(rows)
    } catch (err) {
      console.error("[viewer]", err)
      errors = [{name: "the scene", error: err}]
    } finally {
      this.set({loading: this.state.loading - 1})
    }
    if (errors === null || this.destroyed) return
    for (const e of errors) console.error("[viewer] couldn't load", e.name, e.error)
    // Objects whose file changed (a new ?v= hash) pulse once with a tint outline.
    if (!first && this.objects.changed.length) this.changedPulse = {ids: this.objects.changed, start: performance.now()}
    const failed = errors.map(e => `${e.name}${httpStatus(e.error)}`)
    this.afterContentChange(first, failed.length ? `Couldn't load ${failed.join(", ")}` : null)
    let main
    for (const record of this.stage?.cache?.records.values() || []) {
      if (!record.feed || !(record.diff?.onlyChanges || record.diff?.ghosts)) continue
      main ??= this.feed.comparisonKey()
      if (!record.error && !record.loading && record.feed.comparedWith === main) continue
      try { await this.stage.updateFeed(record.id, record.manifest, {refreshDiff: true}) }
      catch (error) { if (error.name !== "AbortError" && !this.destroyed) this.notify(error.message, "info", 6000) }
    }
  }

  afterContentChange(first, error) {
    const objects = this.objects.list()
    const refs = objects.filter(e => e.row.role === "reference")
    const collisions = this.collisionLabels()
    if (collisions.length && collisions.join() !== this.state.collisions.join()) this.pulseUntil = performance.now() + PULSE_MS
    const hasMotion = objects.some(e => e.frames)
    // A turn that adds or reshapes a path marks Motion; the page's first scene doesn't.
    const paths = motionPaths(objects)
    const motionNews = paths === this.seenPaths ? this.state.motionNews : this.seenPaths !== undefined && hasMotion && !this.state.motion
    this.seenPaths = paths

    Object.assign(this.state, {
      hasContent: objects.length > 0,
      // Plugin source objects and volumes don't count as standalone user parts (Explode/Labels gate).
      count: objects.filter(e => e.row.role !== "source" && e.row.role !== "volume").length,
      movable: objects.some(e => MOVABLE.has(e.row.role)),
      hasRef: refs.length > 0,
      hasPhoto: refs.some(e => e.resource?.hasPhoto),
      hasMotion,
      motionNews,
      corners: hasMotion ? this.objects.corners() : [],
      collisions,
      error,
    })
    const s = this.state
    if (!s.hasPhoto) s.photo = false
    if (!hasMotion) s.playing = false
    this.objects.setStyle({wireframe: s.wireframe, section: s.section, photo: s.photo, refVisible: s.refVisible})
    this.plates.rescene()
    this.updatePose()

    const layout = s.motion && !this.plates.on ? new THREE.Box3() : null
    const box = this.contentBox(layout)
    this.updateCameraRange(layout || box)
    if (s.isolated && !this.objects.get(s.isolated)) s.isolated = null
    this.objects.setStyle({isolated: s.isolated})
    this.rebuildGrid()
    this.refreshBedFit()
    this.refreshSelection()
    this.syncTags()
    this.set({sizes: this.printSizes(), sectionRange: this.rangeFor(s.sectionAxis, box), sectionPos: this.clampSection(s.sectionPos, box, first)})

    if (box.isEmpty()) return
    this.hintOnce(this.controls.coarse.matches ? "touch" : "mouse")
    // A fitted view stays fitted. One the user moved keeps its camera, close-ups included,
    // unless the scene's box changed by more than 10% (the agent replacing a placeholder
    // cube with the real object) or it left the free part of the view altogether.
    const was = this.lastBox
    this.lastBox = layout || box.clone()
    const refit = was && ((this.fitted && !was.equals(this.lastBox)) || boxChanged(was, this.lastBox, 0.1) || this.framedShare(box) === 0)
    if (first) this.frameFirstContent(box)
    else if (!this.directed && refit) this.afterGestures(() => this.fit(this.camera.position.clone().sub(this.controls.target).normalize()))
    if (this.pendingT != null && hasMotion) this.setT(this.pendingT)
  }

  frameFirstContent(box) {
    // A turn can be live before the agent sends any camera cue.
    if (this.directed && (this.restoredCamera || this.controls.inputAt || this.tween)) return
    if (this.plates.on) this.plates.frame(0)
    else this.fit(VIEWS.iso.clone().normalize(), box, {animate: false})
  }

  // Use the same depth precision when Motion opens and when a new scene lands.
  // A slider position between samples must not change the clipping planes.
  updateCameraRange(box) {
    if (box.isEmpty()) return
    const extent = box.getSize(new THREE.Vector3()).length()
    this.camera.near = Math.max(0.05, extent / 500)
    this.camera.far = extent * 50
    this.camera.updateProjectionMatrix()
    this.controls.maxDistance = extent * 10
  }

  // Runs an automatic camera move now, or once the gesture under way has ended.
  afterGestures(move) {
    if (this.controls.gesturing) this.afterGesture = move
    else move()
  }

  // How much of `box`'s screen rectangle lies in the free part of the view, 0 to 1; null
  // when a corner is behind the camera. The Fit chip shows under 0.5 (camera-nav spec 5.4).
  framedShare(box) {
    const free = this.freeRect()
    const [x0, x1, y0, y1] = [free.cx - free.w, free.cx + free.w, free.cy - free.h, free.cy + free.h]
    const r = {x0: Infinity, y0: Infinity, x1: -Infinity, y1: -Infinity}
    for (let i = 0; i < 8; i++) {
      const p = new THREE.Vector3(i & 1 ? box.max.x : box.min.x, i & 2 ? box.max.y : box.min.y, i & 4 ? box.max.z : box.min.z)
      if (this.controls.depth(p) <= this.camera.near) return null
      p.project(this.camera)
      Object.assign(r, {x0: Math.min(r.x0, p.x), y0: Math.min(r.y0, p.y), x1: Math.max(r.x1, p.x), y1: Math.max(r.y1, p.y)})
    }
    const w = Math.max(0, Math.min(r.x1, x1) - Math.max(r.x0, x0))
    const h = Math.max(0, Math.min(r.y1, y1) - Math.max(r.y0, y0))
    const area = (r.x1 - r.x0) * (r.y1 - r.y0)
    return area > 0 ? (w * h) / area : w > 0 || h > 0 ? 1 : 0
  }

  // Whether the Fit chip should offer the model back: under half of the content box's
  // screen rectangle lies in the free part of the view, or the camera has turned away
  // from part of it and its middle is out of the free part too. Checked when a gesture
  // ends (the controls' "end" event); the chip calls fit().
  needsFit() {
    const box = this.contentBox()
    if (box.isEmpty() || this.fitted) return false
    const share = this.framedShare(box)
    return share === null ? !this.controls.inFree(box.getCenter(new THREE.Vector3())) : share < 0.5
  }

  // Shows the Fit chip while needsFit(), hides it otherwise: when a gesture ends, after each
  // scroll and when an animated move lands.
  offerFit() {
    const show = this.needsFit()
    if (show !== this.state.fitChip) this.chrome({fitChip: show})
  }

  // Visible objects as currently posed; hidden ones only when nothing else is shown.
  // What the camera frames. A wall or a long cleat rail would shrink the part to a
  // speck, so context counts only when nothing else is shown (the agent's looks agree).
  contentBox(layout = null) {
    if (this.plates?.on) return this.plates.box()
    const box = new THREE.Box3()
    const objects = this.objects.list().filter(e => e.row.role !== "volume" && e.box && !e.box.isEmpty())
    const visible = objects.filter(e => e.group.visible)
    const focus = visible.filter(e => e.row.role !== "context")
    for (const e of focus.length ? focus : visible.length ? visible : objects) {
      const posed = this.objects.worldBox(e)
      box.union(posed)
      // A rotation between samples can extend past every keyframe. Frame that
      // pose, but compare the same path on both sides of a scene refresh.
      if (this.state.motion && e.frames) {
        const path = this.objects.sweptBox(e)
        box.union(path)
        layout?.union(path)
      } else layout?.union(posed)
    }
    // A drawing still waiting for its part is content too, so following it shows all of it.
    if (this.sheets) {
      const sheets = this.sheets.box(box.isEmpty())
      box.union(sheets)
      layout?.union(sheets)
    }
    return box
  }

  collisionLabels() {
    return this.objects
      .list("collision")
      .filter(e => !e.stale)
      .map(e => e.row.label || e.row.name || e.id)
  }

  // What comes off the printer: each part's own box, as its STL is, however it sits in
  // the scene. Without parts, the overall size of what's shown, at rest.
  printSizes() {
    const objects = this.objects.list().filter(e => e.group.visible && e.box && !e.box.isEmpty())
    const parts = objects.filter(e => e.row.role === "part")
    const size = box => box.getSize(new THREE.Vector3()).toArray()
    if (parts.length) return parts.map(e => ({name: e.row.name || e.id, size: size(e.box)}))
    const box = new THREE.Box3()
    for (const e of objects) box.union(e.box.clone().applyMatrix4(e.base))
    return box.isEmpty() ? null : [{name: null, size: size(box)}]
  }

  rangeFor(axis, box = this.contentBox()) {
    if (box.isEmpty()) return null
    const a = AXIS[axis]
    return [round1(box.min.getComponent(a)), round1(box.max.getComponent(a))]
  }

  clampSection(pos, box, reset) {
    const range = this.rangeFor(this.state.sectionAxis, box)
    if (!range) return 0
    if (reset || !this.state.sectionRange) return round1((range[0] + range[1]) / 2)
    return clamp(pos, ...range)
  }

  // The floor grid in --k-grid and the contact shadow, both under the model at rest.
  rebuildGrid() {
    const box = this.restBox()
    const key = box.isEmpty()
      ? "empty"
      : `${this.theme.grid}|${this.theme.gridAlpha}|${box.min.x.toFixed(2)},${box.min.y.toFixed(2)},${box.min.z.toFixed(2)}|${box.max.x.toFixed(2)},${box.max.y.toFixed(2)},${box.max.z.toFixed(2)}`
    if (key === this.gridKey && (box.isEmpty() ? !this.grid : !!this.grid)) {
      if (this.grid && this.shadow) this.grid.visible = this.shadow.visible = !this.plates?.on
      this.shadowDirty = true
      this.requestRender()
      return
    }
    this.gridKey = key
    for (const k of ["grid", "shadow"]) {
      if (!this[k]) continue
      this.scene.remove(this[k])
      disposeObject(this[k])
      this[k].traverse(o => o.shadow?.map?.dispose())
      this[k] = null
    }
    if (!box.isEmpty()) {
      this.grid = buildGrid(box, this.theme.grid, this.theme.gridAlpha)
      this.shadow = buildShadow(box, this.theme)
      // Print mode's plates are the floor, with their own shadows.
      this.grid.visible = this.shadow.visible = !this.plates?.on
      this.scene.add(this.grid, this.shadow)
    }
    this.bedVolume?.setVisible(!box.isEmpty() && !this.plates?.on && !this.guide?.on)
    this.shadowDirty = true
    this.requestRender()
  }

  // The visible objects' boxes as they rest, without explode or motion.
  restBox() {
    const box = new THREE.Box3()
    const objects = this.objects.list().filter(e => e.row.role !== "volume" && e.box && !e.box.isEmpty() && e.group.visible)
    const focus = objects.filter(e => e.row.role !== "context")
    for (const e of focus.length ? focus : objects) box.union(e.box.clone().applyMatrix4(e.base))
    return box
  }

  // State

  set(patch) {
    // Explode, motion and isolate change what there is to frame, full screen the frame itself.
    const reframe = ["explode", "motion", "full", "isolated"].some(k => k in patch && !!patch[k] !== !!this.state[k])
    const refit = "explodeF" in patch && this.state.explode && patch.explodeF !== this.state.explodeF
    Object.assign(this.state, patch)
    const s = this.state
    const has = (...keys) => keys.some(k => k in patch)

    if (has("measure") && !s.measure) this.clearMeasure(false)
    if (has("motion") && s.motion) s.motionNews = false
    if (has("wireframe", "section", "photo", "refVisible", "isolated")) {
      this.objects.setStyle({wireframe: s.wireframe, section: s.section, photo: s.photo, refVisible: s.refVisible, isolated: s.isolated})
      this.shadowDirty = true
    }
    if (has("t", "motion", "explode", "explodeF")) this.updatePose()
    if (has("playing") && s.playing) {
      this.lastTick = performance.now()
      if (s.t >= 1) this.playDir = -1
      if (s.t <= 0) this.playDir = 1
    }
    if (has("section", "sectionAxis", "sectionPos", "sectionFlip", "t", "motion", "explode", "explodeF")) this.updatePlane()
    if (has("move", "moveMode", "refVisible", "t", "motion", "explode")) this.attachGizmo()
    if (has("bedVolume")) this.refreshBedFit()
    if (has("labels", "refVisible")) this.syncTags()
    if (has("full")) {
      this.root.classList.toggle("cv-full", s.full)
      this.onResize()
    }

    const measured = this.measurement()
    s.measured = !!measured
    s.hint = s.measure ? (measured ? `${measured.mm.toFixed(1)} mm` : HINTS[this.points.length]) : null
    s.moveNote = this.moveNote()
    s.stepLabel = s.motion ? this.stepLabel() : ""
    s.surface = !!this.surface?.active
    s.texture = !!this.texture?.on
    s.guide = !!this.guide?.on
    s.colors = !!this.colors?.on
    s.split = !!this.split?.on
    s.canSurface = !this.readOnly && !!this.callbacks.onSurface && !!this.surface?.selectable(this.objects.get(s.selected)) && !s.texture && !s.colors && !s.split
    s.canColor = !this.readOnly && !!this.callbacks.onColorOpen && !!this.colors?.colorable(this.objects.get(s.selected)) && !s.texture && !s.guide && !this.plates?.on && !s.split
    s.canSplit = !this.readOnly && !!this.callbacks.onSplitOpen && !!this.split?.splittable(this.objects.get(s.selected)) && !s.texture && !s.guide && !this.plates?.on && !s.colors
    this.ui.render(s)
    this.surface?.sync(s)
    this.texture?.sync(s)
    this.colors?.sync(s)
    this.split?.sync(s)
    this.announceMode()
    // After render, so the free area reflects the bars that just opened or closed. The
    // explode slider refits as parts spread, without easing, so the camera keeps up.
    if ((reframe || refit) && s.hasContent) {
      // Compare future edits against the layout on screen, including the whole Motion path.
      const layout = s.motion && !this.plates.on ? new THREE.Box3() : null
      const box = this.contentBox(layout)
      this.lastBox = layout || box
      this.updateCameraRange(this.lastBox)
      this.fit(null, box, {animate: reframe})
    }
    this.requestRender()
  }

  // The window event "clay:mode" {mode, on} (DESIGN.md 4.4): entering a canvas mode drops
  // the sheet to peek, leaving it puts the sheet back.
  announceMode() {
    const s = this.state
    const mode = s.snapFace ? "snap_face" : s.surface ? "surface" : s.colors ? "colors" : this.split?.canvasMode() ? "split" : MODES.find(m => s[m]) || null
    if (mode === this.modeOn) return
    if (this.modeOn) dispatchMode(this.modeOn, false)
    if (mode) dispatchMode(mode, true)
    this.modeOn = mode
  }

  // The motion bar's words for t: in place, a step along the path, or out.
  stepLabel() {
    const s = this.state
    const mover = this.objects.list().find(e => e.frames && !this.objects.get(e.row.parent)?.frames)
    const name = mover ? mover.row.name || mover.id : "Motion"
    const steps = s.corners.length - 1
    if (s.t <= 0) return `${name} in place`
    if (s.t >= 1) return `${name} out`
    const i = s.corners.findIndex(c => Math.abs(c - s.t) < 1e-6)
    if (i > 0 && steps > 1) return `${name}, step ${i} of ${steps}`
    return `${name}, ${Math.round(s.t * 100)}% out`
  }

  tool(id) {
    if (!this.readOnly && this.serverConnected !== false && EDIT_TOOLS.has(id)) this.mainForMode()
    if ((this.readOnly || this.serverConnected === false) && EDIT_TOOLS.has(id)) return
    if (this.guide.blocks(id === "rotate" || id === "scale" || id === "move-done" ? "move" : id)) return
    if (this.plates.blocks(id)) return
    if (this.colors.blocks(id)) return
    if (this.split.blocks(id)) return
    const s = this.state
    // One mode at a time from the tools; the agent's show_user may still combine them.
    const only = mode => ({...Object.fromEntries(MODES.map(m => [m, m === mode])), playing: false})
    if (MODES.includes(id) || id === "rotate" || id === "scale") this.surface?.active && this.surface.stop()
    switch (id) {
      case "fit":
        return this.fit()
      case "move":
        return s.move && s.moveMode === "translate" ? this.setMove(false) : this.setMove(true, "translate")
      case "rotate":
        return s.move && s.moveMode === "rotate" ? this.setMove(false) : this.setMove(true, "rotate")
      case "scale":
        return s.move && s.moveMode === "scale" ? this.setMove(false) : this.setMove(true, "scale")
      case "arrange":
        return this.callbacks.onArrange?.()
      case "move-done":
        return this.setMove(false)
      case "section":
        return this.set(s.section ? {section: false} : only("section"))
      case "explode":
        return this.set(s.explode ? {explode: false} : only("explode"))
      case "motion":
        return this.set(s.motion ? {motion: false, playing: false} : only("motion"))
      case "send":
        return this.sendSnapshot()
      case "measure":
        return this.set(s.measure ? {measure: false} : only("measure"))
      case "hide":
        return this.hideSelection()
      case "isolate":
        return this.set({isolated: s.isolated ? null : this.objects.owner(s.selected)})
      case "surface":
        if (this.surface.active) return this.surface.stop()
        this.set(Object.fromEntries(MODES.map(m => [m, false])))
        return this.surface.start()
      case "colors":
        return this.colors.toggle()
      case "split":
        return this.split.toggle()
      case "bed":
        return this.set({bedVolume: !s.bedVolume})
      case "labels":
        return this.set({labels: !s.labels})
      case "dims":
        return this.set({dims: !s.dims})
      case "wire":
        return this.set({wireframe: !s.wireframe})
      case "ref":
        return this.set({refVisible: !s.refVisible})
      case "photo":
        return this.set({photo: !s.photo})
      case "full":
        return this.set({full: !s.full})
    }
  }

  setMove(on, mode = this.state.moveMode) {
    if (on && (this.readOnly || !(this.state.scene && this.state.movable && this.state.canMove))) return
    const patch = {move: on, moveMode: mode}
    if (on) Object.assign(patch, {measure: false, explode: false, motion: false, section: false, playing: false})
    this.set(patch)
  }

  // Hide on the rail: the same toggle_visible as the eye in Objects, so it persists and
  // shows again from there.
  hideSelection() {
    const s = this.state
    if (this.readOnly || !s.selected || !this.callbacks.onHide) return
    const name = s.selection?.name || "The object"
    this.callbacks.onHide(s.selected)
    this.select(null)
    this.notify(`${name} is hidden. Show it again from Objects.`, "info", 3200)
  }

  setAxis(axis) {
    const range = this.rangeFor(axis)
    this.set({sectionAxis: axis, sectionRange: range, sectionPos: range ? round1((range[0] + range[1]) / 2) : 0})
  }

  togglePlay() {
    this.set({playing: !this.state.playing})
  }

  // A toast on the dock for `ms`. A newer notice replaces it, and its timer never takes the
  // newer one away. A hint changes nothing in the scene, so it draws no frame.
  notify(text, kind = "info", ms = 2400) {
    clearTimeout(this.noticeTimer)
    const show = patch => (kind === "hint" ? this.chrome(patch) : this.set(patch))
    show({notice: text, noticeKind: kind})
    this.noticeTimer = setTimeout(() => this.state.notice === text && show({notice: null, noticeKind: null}), ms)
  }

  // The first-use hint for a kind of pointer, once per browser. The first gesture leaves
  // it up, so the later sentences get read; a tap on it dismisses it. A hidden tab or a
  // load error would hide it, so it waits for the first press then.
  hintOnce(kind) {
    if (this.hinted.has(kind) || document.hidden || this.state.error) return
    this.hinted.add(kind)
    try {
      localStorage.setItem(HINTED, JSON.stringify([...this.hinted]))
    } catch {}
    this.notify(NAV_HINTS[kind], "hint", NAV_HINT_MS)
  }

  // State only the overlay shows (a hint, the Fit chip): it re-renders without drawing the
  // canvas. Name tags keep clear of the chip, so with labels on they are placed again.
  chrome(patch) {
    Object.assign(this.state, patch)
    this.ui.render(this.state)
    if (this.state.labels && "fitChip" in patch) this.requestRender()
  }

  updatePose() {
    const s = this.state
    this.objects.pose(s.motion ? s.t : 0, s.explode ? s.explodeF : 0)
    this.guide?.apply()
    this.plates?.apply()
    this.shadowDirty = true
    this.requestRender()
  }

  updatePlane() {
    const s = this.state
    if (!s.section) {
      this.plane.set(new THREE.Vector3(0, 0, -1), OFF)
      return
    }
    const a = AXIS[s.sectionAxis]
    const sign = KEEP[s.sectionAxis] * (s.sectionFlip ? -1 : 1)
    const normal = new THREE.Vector3().setComponent(a, sign)
    this.plane.set(normal, -sign * s.sectionPos)

    placeSectionCaps(this.objects, this.contentBox(), s.sectionAxis, s.sectionPos)
    if (this.view?.feed?.ghosts) {
      this.view.feed.ghosts.setStyle({section: true})
      placeSectionCaps(this.view.feed.ghosts, this.contentBox(), s.sectionAxis, s.sectionPos)
    }
  }

  // Selection and the move gizmo

  refreshSelection() {
    const s = this.state
    const rawIds = Array.isArray(s.selectedIds) && s.selectedIds.length ? s.selectedIds : (s.selected ? [s.selected] : [])
    const entries = rawIds.map(id => this.objects.get(id)).filter(Boolean)
    const activeIds = entries.map(e => e.id)
    const e = entries[0] || this.objects.get(s.selected)
    const isVolume = e?.row.role === "volume"
    const volKind = e?.row.volume?.kind
    // While Colors paints a part, its preview has the tint border: no outline around it too.
    // Curve split draws its own seam.
    const hideOutline = this.colors?.on || this.split?.on
    this.objects.setStyle({
      selected: hideOutline ? null : (activeIds[0] ?? s.selected),
      selectedIds: hideOutline ? [] : activeIds,
    })
    s.multiSelection = entries.map(item => ({
      id: item.id,
      name: item.row.name || item.id,
      role: ROLES[item.row.role]?.label || item.row.role,
      roleKey: item.row.role,
      color: item.row.role === "volume"
        ? `#${this.objects.volumeKindColor(item.row.volume?.kind).getHexString()}`
        : this.objects.rowColor(item.row),
      movable: !!(s.scene && MOVABLE.has(item.row.role)),
      booleanable: canBoolean(item),
    }))
    s.multiMovable = s.multiSelection.length >= 2 && s.multiSelection.every(item => item.movable)
    s.multiBooleanable = s.multiSelection.length === 2 && s.multiSelection.every(item => item.booleanable)
    s.selection = e && s.multiSelection.length <= 1 && {
      id: e.id,
      name: e.row.name || e.id,
      role: isVolume ? (VERBS[volKind] || volKind || "Volume") : (ROLES[e.row.role]?.label || e.row.role),
      isVolume,
      color: isVolume ? `#${this.objects.volumeKindColor(volKind).getHexString()}` : this.objects.rowColor(e.row),
      size: e.row.bbox?.size || (e.box && e.box.getSize(new THREE.Vector3()).toArray()),
    }
    s.selectionMovable = !!(e && s.multiSelection.length <= 1 && s.scene && MOVABLE.has(e.row.role))
    s.selectionHideable = !isVolume && s.multiSelection.length <= 1
    s.selectionIsVolume = !!isVolume
    s.selectionCanFlatten = !!(e && s.multiSelection.length <= 1 && !isVolume && e.row.source?.type === "mesh" && !e.row.laser)
    this.attachGizmo()
    this.syncTags()
  }

  moveNote() {
    const s = this.state
    if (!s.move) return ""
    const e = this.objects.get(s.selected)
    if (this.dragNote) return this.dragNote
    if (!e) return "Tap an object to transform it"
    if (!MOVABLE.has(e.row.role)) return `${ROLES[e.row.role]?.label || "This object"} can't be moved`
    if (s.moveMode === "rotate") return "Drag a ring"
    if (s.moveMode === "scale") return "Drag an axis to morph or center to scale"
    return "Drag an arrow"
  }

  attachGizmo() {
    if (this.drag) return
    const s = this.state
    const e = s.move ? this.objects.get(s.selected) : null
    if (!e || !MOVABLE.has(e.row.role) || !e.group.visible || !e.box || e.box.isEmpty()) {
      if (this.transform.object) this.transform.detach()
      this.requestRender()
      return
    }
    // Pivot at the bbox centre so rotation happens in place; scale aligns to the object's local axes.
    this.proxy.position.copy(e.box.getCenter(new THREE.Vector3()).applyMatrix4(e.base))
    if (s.moveMode === "scale") {
      const q = new THREE.Quaternion()
      e.base.decompose(new THREE.Vector3(), q, new THREE.Vector3())
      this.proxy.quaternion.copy(q)
    } else {
      this.proxy.quaternion.identity()
    }
    this.proxy.scale.set(1, 1, 1)
    this.proxy.updateMatrixWorld()
    this.transform.setMode(s.moveMode)
    if (this.transform.object !== this.proxy) this.transform.attach(this.proxy)
    this.requestRender()
  }

  beginDrag() {
    const e = this.objects.get(this.state.selected)
    if (!e) return
    this.proxy.updateMatrix()
    const baseSize = e.box.getSize(new THREE.Vector3())
    this.drag = {
      id: e.id,
      mode: this.transform.mode,
      pointer: this.downId,
      start: this.proxy.position.clone(),
      startQ: this.proxy.quaternion.clone(),
      startInv: this.proxy.matrix.clone().invert(),
      startSize: baseSize,
      startSource: e.row.source ? structuredClone(e.row.source) : null,
      bases: this.objects.family(e.id).map(x => [x, x.base.clone()]),
      scale: new THREE.Vector3(1, 1, 1),
    }
  }

  // Translation snaps the offset, not the absolute position, so an object at 12.3 mm
  // moves to 13.3 mm rather than jumping to the grid.
  dragDelta() {
    if (this.transform.mode === "translate") this.proxy.position.sub(this.drag.start).round().add(this.drag.start)
    this.proxy.updateMatrix()
    return this.proxy.matrix.clone().multiply(this.drag.startInv)
  }

  dragScaleVector() {
    let sx = Math.max(0.05, this.proxy.scale.x)
    let sy = Math.max(0.05, this.proxy.scale.y)
    let sz = Math.max(0.05, this.proxy.scale.z)
    const shape = this.drag?.startSource?.shape
    if (shape === "cylinder") {
      const sd = Math.abs(sx - 1) >= Math.abs(sy - 1) ? sx : sy
      sx = sy = sd
    } else if (shape === "sphere") {
      const sd = [sx, sy, sz].reduce((best, v) => (Math.abs(v - 1) > Math.abs(best - 1) ? v : best), 1)
      sx = sy = sz = sd
    }
    return new THREE.Vector3(sx, sy, sz)
  }

  onDrag() {
    if (!this.drag) return
    const mode = this.drag.mode
    if (mode === "scale") {
      const sv = this.dragScaleVector()
      this.drag.scale.copy(sv)
      const [e, origBase] = this.drag.bases[0]
      const scaleMat = new THREE.Matrix4().makeScale(sv.x, sv.y, sv.z)
      e.base.copy(origBase).multiply(scaleMat)
      this.updatePose()
      const dims = this.scaledDims(this.drag.startSource, this.drag.startSize, sv)
      const w = dims.size[0].toFixed(1), d = dims.size[1].toFixed(1), h = dims.size[2].toFixed(1)
      const pct = Math.round(((sv.x + sv.y + sv.z) / 3) * 100)
      this.dragNote = `${w} × ${d} × ${h} mm (${pct}%)`
      this.updateDragHud(this.proxy.position, `${w} × ${d} × ${h} mm`, `${pct}% scale`)
      if (this.ui.moveNote) this.ui.moveNote.textContent = this.dragNote
      this.refreshBedFit({focusId: this.drag.id})
      this.requestRender()
      return
    }
    const delta = this.dragDelta()
    for (const [e, base] of this.drag.bases) e.base.copy(base).premultiply(delta)
    this.updatePose()
    this.refreshBedFit({focusId: this.drag.id})
    const sz = this.drag.startSize
    const dimText = `${sz.x.toFixed(1)} × ${sz.y.toFixed(1)} × ${sz.z.toFixed(1)} mm`
    if (mode === "translate") {
      const d = this.proxy.position.clone().sub(this.drag.start)
      const parts = [["X", d.x], ["Y", d.y], ["Z", d.z]].filter(([, v]) => Math.round(v)).map(([a, v]) => `${a} ${v > 0 ? "+" : "−"}${Math.abs(Math.round(v))}`)
      this.dragNote = parts.length ? `${parts.join("  ")} mm` : "0 mm"
      this.updateDragHud(this.proxy.position, this.dragNote, dimText)
    } else {
      const angle = THREE.MathUtils.radToDeg(this.drag.startQ.angleTo(this.proxy.quaternion))
      this.dragNote = `Turned ${Math.round(angle)}°`
      this.updateDragHud(this.proxy.position, this.dragNote, dimText)
    }
    if (this.ui.moveNote) this.ui.moveNote.textContent = this.dragNote
    this.requestRender()
  }

  scaledDims(source, startSize, sv) {
    const clampMm = v => Math.max(0.5, Math.round(v * 10) / 10)
    if (source?.shape === "box" && Array.isArray(source.size)) {
      const size = [clampMm(source.size[0] * sv.x), clampMm(source.size[1] * sv.y), clampMm(source.size[2] * sv.z)]
      return {size, payload: {size, scale: [sv.x, sv.y, sv.z]}}
    }
    if (source?.shape === "cylinder") {
      const d = clampMm((Number(source.d) || startSize.x) * sv.x)
      const h = clampMm((Number(source.h) || startSize.z) * sv.z)
      return {size: [d, d, h], payload: {d, h, scale: [sv.x, sv.y, sv.z]}}
    }
    if (source?.shape === "sphere") {
      const d = clampMm((Number(source.d) || startSize.x) * sv.x)
      return {size: [d, d, d], payload: {d, scale: [sv.x, sv.y, sv.z]}}
    }
    const size = [clampMm(startSize.x * sv.x), clampMm(startSize.y * sv.y), clampMm(startSize.z * sv.z)]
    return {size, payload: {size, scale: [sv.x, sv.y, sv.z]}}
  }

  updateDragHud(worldPos, primary, secondary) {
    const hud = this.ui.dragHud
    if (!hud) return
    const p = worldPos.clone().project(this.camera)
    const {w, h} = this.size
    const x = (p.x * 0.5 + 0.5) * w
    const y = (-p.y * 0.5 + 0.5) * h - 52
    hud.hidden = false
    hud.innerHTML = ""
    hud.append(document.createTextNode(primary))
    if (secondary) {
      const s = document.createElement("small")
      s.textContent = secondary
      hud.append(s)
    }
    const hw = hud.offsetWidth || 120
    const hh = hud.offsetHeight || 36
    const cx = Math.max(8, Math.min(w - hw - 8, x - hw / 2))
    const cy = Math.max(56, Math.min(h - hh - 64, y))
    hud.style.transform = `translate(${Math.round(cx)}px, ${Math.round(cy)}px)`
  }

  hideDragHud() {
    if (this.ui.dragHud) this.ui.dragHud.hidden = true
  }

  endDrag() {
    const drag = this.drag
    if (!drag) return
    this.hideDragHud()
    const mode = drag.mode
    if (mode === "scale") {
      const sv = drag.scale.clone()
      this.drag = null
      this.dragNote = null
      this.proxy.scale.set(1, 1, 1)
      this.set({})
      if (Math.abs(sv.x - 1) < 1e-3 && Math.abs(sv.y - 1) < 1e-3 && Math.abs(sv.z - 1) < 1e-3) {
        for (const [e, base] of drag.bases) e.base.copy(base)
        this.updatePose()
        return
      }
      const {payload} = this.scaledDims(drag.startSource, drag.startSize, sv)
      this.shadowDirty = true
      this.refreshBedFit({focusId: drag.id})
      this.callbacks.onResize?.(drag.id, payload)
      this.attachGizmo()
      return
    }
    const delta = this.dragDelta()
    this.drag = null
    this.dragNote = null
    this.set({})
    if (delta.elements.every((v, i) => Math.abs(v - (i % 5 === 0 ? 1 : 0)) < 1e-9)) return
    for (const [e] of drag.bases) this.objects.transformFrames(e, delta)
    this.objects.staleCollisions(new Set(drag.bases.map(([x]) => x.id)))
    const e = this.objects.get(drag.id)
    if (!e) return this.set({})
    this.shadowDirty = true
    this.refreshBedFit({focusId: drag.id})
    this.callbacks.onMove?.(drag.id, toRowMajor(e.base))
    this.attachGizmo()
    this.set({
      sizes: this.printSizes(),
      sectionRange: this.rangeFor(this.state.sectionAxis),
      collisions: this.collisionLabels(),
    })
  }

  syncTags() {
    const s = this.state
    const list = s.labels
      ? this.objects
          .list()
          .filter(e => e.group.visible && e.row.role !== "volume")
          .map(e => ({id: e.id, name: e.row.name || e.id, color: this.objects.rowColor(e.row)}))
      : []
    this.tagEls = this.ui.syncTags(list, s.selected, s.selectedIds)
    this.requestRender()
  }

  // Multi-part operations & Snap Face-to-Face

  buildSnapMarker() {
    const overlay = {color: this.theme.tint, depthTest: false, depthWrite: false, transparent: true}
    this.snapMarker = new THREE.Group()
    const ring = new THREE.Mesh(
      new THREE.RingGeometry(0.65, 1.0, 28),
      new THREE.MeshBasicMaterial({...overlay, side: THREE.DoubleSide}),
    )
    ring.renderOrder = 100001
    const shaft = new THREE.Line(
      new THREE.BufferGeometry().setFromPoints([new THREE.Vector3(0, 0, 0), new THREE.Vector3(0, 0, 2.2)]),
      new THREE.LineBasicMaterial(overlay),
    )
    shaft.renderOrder = 100001
    const tip = new THREE.Mesh(
      new THREE.ConeGeometry(0.32, 0.75, 16),
      new THREE.MeshBasicMaterial(overlay),
    )
    tip.rotation.x = Math.PI / 2
    tip.position.set(0, 0, 2.4)
    tip.renderOrder = 100001
    this.snapMarker.add(ring, shaft, tip)
    this.snapMarker.visible = false
    this.scene.add(this.snapMarker)
  }

  startSnapFace() {
    if (this.readOnly || this.serverConnected === false || !this.callbacks.onSnapFace) return
    this.mainForMode()
    this.surface?.active && this.surface.stop()
    this.snapSource = null
    if (this.snapMarker) this.snapMarker.visible = false
    const hint = this.state.selection?.name
      ? `Tap a face on ${this.state.selection.name} (or any moving part)`
      : "Tap a face on the moving part"
    this.set({
      ...Object.fromEntries(MODES.map(m => [m, false])),
      playing: false,
      snapFace: true,
      snapFaceNote: hint,
    })
  }

  stopSnapFace() {
    this.snapSource = null
    if (this.snapMarker) this.snapMarker.visible = false
    if (this.state.snapFace) this.set({snapFace: false, snapFaceNote: ""})
  }

  snapFaceTap(clientX, clientY) {
    const hit = this.pickAt(clientX, clientY, {ghosts: false, volumes: false})[0]
    if (!hit || !hit.normal || hit.entry.kind !== "object") return
    const entry = hit.entry
    if (!this.snapSource || this.snapSource.id === entry.id) {
      if (!MOVABLE.has(entry.row.role) || entry.row.role === "volume") {
        this.notify(`${entry.row.name || entry.id} can't be moved`, "info", 2200)
        return
      }
      this.snapSource = {
        id: entry.id,
        name: entry.row.name || entry.id,
        point: hit.point.clone(),
        normal: hit.normal.clone().normalize(),
      }
      if (this.snapMarker) {
        this.snapMarker.position.copy(this.snapSource.point)
        this.snapMarker.quaternion.setFromUnitVectors(new THREE.Vector3(0, 0, 1), this.snapSource.normal)
        this.snapMarker.visible = true
      }
      this.set({snapFaceNote: `${this.snapSource.name} face picked · tap destination face on another part`})
      return
    }
    const src = this.snapSource
    const dst = {
      id: entry.id,
      point: hit.point.clone(),
      normal: hit.normal.clone().normalize(),
    }
    const delta = snapDeltaMatrix(src.point, src.normal, dst.point, dst.normal)
    const family = this.objects.family(src.id)
    for (const x of family) {
      x.base.premultiply(delta)
      this.objects.transformFrames(x, delta)
    }
    this.objects.staleCollisions(new Set(family.map(x => x.id)))
    this.updatePose()
    this.shadowDirty = true
    this.stopSnapFace()
    this.callbacks.onSnapFace?.({
      source_id: src.id,
      target_id: dst.id,
      source_point: round3(src.point),
      source_normal: round3(src.normal),
      target_point: round3(dst.point),
      target_normal: round3(dst.normal),
    })
  }

  alignParts(axis, mode) {
    if (this.readOnly || this.serverConnected === false || !this.callbacks.onAlign) return
    const ids = [...(this.state.selectedIds || [])]
    if (ids.length < 2) return
    this.callbacks.onAlign({axis, mode, ids})
  }

  distributeParts(axis) {
    if (this.readOnly || this.serverConnected === false || !this.callbacks.onDistribute) return
    const ids = [...(this.state.selectedIds || [])]
    if (ids.length < 3) return
    this.callbacks.onDistribute({axis, ids})
  }

  booleanParts(op) {
    if (this.readOnly || this.serverConnected === false || !this.callbacks.onBoolean) return
    const ids = [...(this.state.selectedIds || [])]
    if (ids.length !== 2) return
    this.callbacks.onBoolean({op, ids})
  }

  // Measure

  buildMeasureObjects() {
    const overlay = {depthTest: false, depthWrite: false, transparent: true}
    this.measureGroup = new THREE.Group()
    this.markers = [0, 1].map(() => {
      const m = new THREE.Mesh(new THREE.SphereGeometry(1, 16, 12), new THREE.MeshBasicMaterial({color: this.theme.tint, ...overlay}))
      m.renderOrder = 100000
      m.visible = false
      this.measureGroup.add(m)
      return m
    })
    this.measureLine = new THREE.Line(
      new THREE.BufferGeometry().setFromPoints([new THREE.Vector3(), new THREE.Vector3()]),
      new THREE.LineBasicMaterial({color: this.theme.tint, ...overlay}),
    )
    this.measureLine.renderOrder = 100000
    this.measureLine.visible = false
    this.measureGroup.add(this.measureLine)
    this.scene.add(this.measureGroup)
  }

  pickAt(clientX, clientY, options) {
    if (this.stage.visible?.length > 1 || this.stage.visible?.[0] !== "main") {
      const hit = this.stage.pick(clientX, clientY, options)
      // Tile picks carry their feed identity. Main selection callbacks must never
      // receive a contender's same-ID part through the legacy pointer path.
      return hit?.feed === "main" ? [hit] : []
    }
    const rect = this.renderer.domElement.getBoundingClientRect()
    const ndc = new THREE.Vector2(((clientX - rect.left) / rect.width) * 2 - 1, -((clientY - rect.top) / rect.height) * 2 + 1)
    this.raycaster.setFromCamera(ndc, this.camera)
    return this.objects.pick(this.raycaster, this.state.section ? this.plane : null, options)
  }

  // What a press or tap is on, in the tap's order: anything solid, else a reference. A
  // finger that misses looks RING_PX around itself, and the hit nearest the camera wins.
  pressPick(x, y, {coarse = false} = {}) {
    const at = (x, y) => this.pickAt(x, y, {ghosts: false})[0] || this.pickAt(x, y)[0] || null
    const hit = at(x, y)
    if (hit || !coarse) return hit
    const near = h => h.point.distanceTo(this.camera.position)
    return [[0, -RING_PX], [RING_PX, 0], [0, RING_PX], [-RING_PX, 0]].map(([dx, dy]) => at(x + dx, y + dy)).reduce((best, h) => (h && (!best || near(h) < near(best)) ? h : best), null)
  }

  // The boxes navigation picks a pivot from (camera-nav spec 3.1). A selected volume
  // turns about its part.
  navBoxes() {
    const e = this.objects.get(this.objects.owner(this.state.selected))
    return {
      content: this.contentBox(),
      selection: e?.group.visible && e.box && !e.box.isEmpty() ? this.objects.worldBox(e) : null,
      partOf: hit => this.objects.worldBox(hit.entry),
    }
  }

  measureAt(clientX, clientY) {
    const hit = this.pickAt(clientX, clientY)[0]
    if (!hit) return
    if (this.points.length === 2) this.points = []
    this.points.push(hit.point.clone())
    this.updateMeasure()
  }

  updateMeasure() {
    const [a, b] = this.points
    this.markers.forEach((m, i) => {
      m.visible = !!this.points[i]
      if (this.points[i]) m.position.copy(this.points[i])
    })
    this.measureLine.visible = !!b
    this.ui.label.hidden = !b
    if (b) {
      this.measureLine.geometry.setFromPoints([a, b])
      const d = b.clone().sub(a)
      this.ui.label.textContent = `${d.length().toFixed(1)} mm`
      this.ui.label.title = `X ${d.x.toFixed(1)}  Y ${d.y.toFixed(1)}  Z ${d.z.toFixed(1)} mm`
    }
  }

  clearMeasure(render = true) {
    this.points = []
    if (!this.markers) return
    this.updateMeasure()
    if (render) this.set({})
  }

  // Taps select (or measure); drags orbit. A gesture that starts on the gizmo is neither,
  // and neither is a press that navigation moved the camera for, however little.
  //
  // The root listens first, in the capture phase. TransformControls follows every
  // pointer, so while one finger drags a handle no other finger may reach it: the object
  // would jump to that finger, and lifting it would end the drag. And a finger that joins
  // a gesture under way pinches or pans rather than grabbing a handle.
  bindPointer() {
    const canvas = this.renderer.domElement
    const active = new Set()
    let tap = null

    const otherFinger = e => this.drag && e.pointerId !== this.drag.pointer
    const early = {capture: true, signal: this.unbind.signal}
    this.root.addEventListener(
      "pointerdown",
      e => {
        if (otherFinger(e)) return e.stopPropagation()
        this.pointerType = e.pointerType
        this.downId = e.pointerId
        if (e.target === canvas && active.size) this.transform.enabled = false
      },
      early,
    )
    for (const type of ["pointermove", "pointerup", "pointercancel"]) {
      this.root.addEventListener(type, e => otherFinger(e) && e.stopPropagation(), early)
    }

    canvas.addEventListener("pointerdown", e => {
      if (this.state.hasContent) this.hintOnce(this.controls.touchLike(e) ? "touch" : "mouse")
      this.transform.enabled = true
      active.add(e.pointerId)
      const onGizmo = this.transform.dragging || this.transform.axis !== null
      // A press on a handle is the gizmo's, and never half of a double-tap.
      if (onGizmo) this.controls.taps.tap(e.clientX, e.clientY, performance.now(), {handle: true})
      const closed = this.ui.hasPopover() || !!document.querySelector(":popover-open")
      tap = active.size === 1 && !onGizmo ? {x: e.clientX, y: e.clientY, t: performance.now(), closed} : null
      this.ui.closePopover()
    })
    const end = e => {
      active.delete(e.pointerId)
      if (e.type !== "pointerup" || !tap) return
      const moved = Math.hypot(e.clientX - tap.x, e.clientY - tap.y)
      const quick = performance.now() - tap.t < 600
      const closed = tap.closed
      tap = null
      if (moved < 8 && quick && !this.controls.moved(e.pointerId)) this.onTap(e.clientX, e.clientY, closed, !!e.shiftKey)
    }
    canvas.addEventListener("pointerup", end)
    canvas.addEventListener("pointercancel", end)
    canvas.addEventListener("pointercancel", () => this.cancelDrag())
    // A scroll has no release to wait for: the Fit chip follows each wheel event that
    // navigation took (it listens first), unless a drag is under way. A scroll on the view
    // also hands it the keys, as a press does, unless a control or a field has them; a
    // pointer's focus shows no ring.
    canvas.addEventListener(
      "wheel",
      () => {
        if (document.activeElement === document.body) canvas.focus({preventScroll: true, focusVisible: false})
        if (!this.controls.gesture) this.offerFit()
      },
      {passive: true, signal: this.unbind.signal},
    )
    // A pinch is ctrl+wheel: over the hint, the Fit chip or the bars it would zoom the page.
    this.root.addEventListener("wheel", e => e.ctrlKey && e.preventDefault(), {passive: false, signal: this.unbind.signal})
  }

  // iOS cancels a touch when a system gesture or an alert takes over. TransformControls
  // only ends a drag on pointerup, so without this the gizmo stays grabbed and the next
  // swipe moves (and saves) the object. A cancelled drag puts everything back.
  cancelDrag() {
    if (!this.transform.dragging) return
    const drag = this.drag
    this.drag = null
    this.hideDragHud()
    this.proxy.scale.set(1, 1, 1)
    for (const [e, base] of drag?.bases || []) e.base.copy(base)
    this.renderer.domElement.removeEventListener("pointermove", this.transform._onPointerMove)
    // With no pointer, pointerUp skips its button check (a pointercancel carries -1).
    this.transform.pointerUp(null)
    this.updatePose()
    this.attachGizmo()
    this.dragNote = null
    this.set({})
  }

  // The parent part entry of `selectedId` if it has at least one volume; null otherwise.
  familyOf(selectedId) {
    if (!selectedId) return null
    const ownerId = this.objects.owner(selectedId)
    const part = this.objects.get(ownerId)
    if (!part) return null
    const hasVol = this.objects.list().some(e => e.row.role === "volume" && (e.row.volume?.of ?? e.row.parent) === part.id)
    return hasVol ? part : null
  }

  // Looks in 8-point rings at 7 px and 14 px around a tap for family volumes when the tap hit the part.
  ringRetry(clientX, clientY, fam) {
    const volIds = new Set(
      this.objects.list().filter(e => e.row.role === "volume" && (e.row.volume?.of ?? e.row.parent) === fam.id).map(e => e.id),
    )
    if (!volIds.size) return []
    const found = []
    for (const r of SLOP) {
      for (let i = 0; i < 8; i++) {
        const a = (i * Math.PI) / 4
        const hits = this.pickAt(clientX + r * Math.cos(a), clientY + r * Math.sin(a), {ghosts: false, volumes: true, only: volIds})
        for (const h of hits) if (!found.includes(h.entry.id)) found.push(h.entry.id)
      }
      if (found.length) break
    }
    return found
  }

  // Raycast the face of `parentId` currently facing the camera (plan 4.7), measure its wall
  // depth, and push `volume_add` with `{p, n, wall}` in the part's own frame.
  seatVolume(parentId, kind, shape = null) {
    if (this.state.section) this.set({section: false})
    const entry = this.objects.get(parentId)
    if (!entry || !entry.meshes.length || !entry.box || entry.box.isEmpty()) {
      this.callbacks.onVolumeAdd?.({parent: parentId, kind, ...(shape ? {shape} : {})})
      return
    }
    let hit = this.castSeatRay(entry)
    if (!hit) {
      this.fit(null, this.objects.worldBox(entry), {animate: false})
      hit = this.castSeatRay(entry)
    }
    this.callbacks.onVolumeAdd?.({parent: parentId, kind, ...(shape ? {shape} : {}), ...(hit ? {hit} : {})})
  }

  castSeatRay(entry) {
    this.objects.root.updateMatrixWorld(true)
    const box = this.objects.worldBox(entry)
    const free = this.freeRect()
    const r = {x0: Infinity, y0: Infinity, x1: -Infinity, y1: -Infinity}
    for (let i = 0; i < 8; i++) {
      const c = new THREE.Vector3(i & 1 ? box.max.x : box.min.x, i & 2 ? box.max.y : box.min.y, i & 4 ? box.max.z : box.min.z)
      if (this.controls.depth(c) <= this.camera.near) continue
      c.project(this.camera)
      r.x0 = Math.min(r.x0, c.x); r.x1 = Math.max(r.x1, c.x)
      r.y0 = Math.min(r.y0, c.y); r.y1 = Math.max(r.y1, c.y)
    }
    const x0 = Math.max(r.x0, free.cx - free.w), x1 = Math.min(r.x1, free.cx + free.w)
    const y0 = Math.max(r.y0, free.cy - free.h), y1 = Math.min(r.y1, free.cy + free.h)
    if (x0 >= x1 || y0 >= y1) return null
    const cx = (x0 + x1) / 2, cy = (y0 + y1) / 2
    const rx = (x1 - x0) * 0.45, ry = (y1 - y0) * 0.45

    const castNdc = (nx, ny) => {
      this.raycaster.setFromCamera(new THREE.Vector2(nx, ny), this.camera)
      const hits = this.raycaster.intersectObjects(entry.meshes, false)
      return hits[0] || null
    }
    let hit = castNdc(cx, cy)
    for (let i = 1; !hit && i <= 24; i++) {
      const t = i / 24
      const ang = i * 2.39996
      hit = castNdc(cx + Math.cos(ang) * rx * t, cy + Math.sin(ang) * ry * t)
    }
    if (!hit || !hit.face) return null

    const normalMat = new THREE.Matrix3().getNormalMatrix(hit.object.matrixWorld)
    const worldN = hit.face.normal.clone().applyMatrix3(normalMat).normalize()
    // Ensure normal faces toward camera.
    if (worldN.dot(this.camera.position.clone().sub(hit.point)) < 0) worldN.negate()

    // Second ray along -n from just inside the hit measures the wall thickness behind it.
    const backOrigin = hit.point.clone().addScaledVector(worldN, -0.05)
    const backRay = new THREE.Raycaster(backOrigin, worldN.clone().negate())
    const backHits = backRay.intersectObjects(entry.meshes, false).filter(h => h.distance > 0.1)
    const wall = backHits.length ? Math.round((backHits[0].distance + 0.05) * 10) / 10 : null

    // Transform hit point and normal into the part's own local frame.
    const inv = entry.base.clone().invert()
    const localP = hit.point.clone().applyMatrix4(inv)
    const invNormalMat = new THREE.Matrix3().getNormalMatrix(inv)
    const localN = worldN.clone().applyMatrix3(invNormalMat).normalize()
    const r1 = v => Math.round(v * 100) / 100
    return {p: [r1(localP.x), r1(localP.y), r1(localP.z)], n: [r1(localN.x), r1(localN.y), r1(localN.z)], wall}
  }

  // Instant frame-1 Three.js preview for a one-click Box / Cylinder / Sphere before OpenSCAD finishes.
  previewQuickAdd(shape) {
    const source = shape === "cylinder"
      ? {type: "primitive", shape: "cylinder", d: 30, h: 40}
      : shape === "sphere"
        ? {type: "primitive", shape: "sphere", d: 30}
        : {type: "primitive", shape: "box", size: [40, 40, 40]}
    const halfX = shape === "box" ? 20 : 15
    const zBase = shape === "sphere" ? 15 : 0
    let maxX = null
    for (const e of this.objects.list()) {
      if (e.row.role === "volume" || e.row.role === "source" || e.row.role === "reference") continue
      const wb = this.objects.worldBox(e)
      if (!wb.isEmpty()) maxX = maxX === null ? wb.max.x : Math.max(maxX, wb.max.x)
    }
    const x = maxX === null ? 0 : Math.round((maxX + halfX + 10) * 10) / 10
    const matrix = toRowMajor(new THREE.Matrix4().makeTranslation(x, 0, zBase))
    this.objects.addPreviewPrimitive({
      kind: "object",
      id: `__preview_${shape}_${Date.now()}`,
      name: shape.charAt(0).toUpperCase() + shape.slice(1),
      role: "part",
      source,
      visible: true,
      matrix,
    })
    this.updatePose()
    this.requestRender()
  }

  onTap(clientX, clientY, closed = false, shiftKey = false) {
    if (this.stage.visible?.length > 1 || this.stage.visible?.[0] !== "main") {
      const hit = this.stage.pick(clientX, clientY)
      if (!hit) return
      if (hit.feed !== "main") {
        const feed = this.stage.cache.records.get(hit.feed).feed
        feed.state.selected = hit.entry.id
        feed.objects.setStyle({selected: hit.entry.id})
        this.stage.requestRender()
        return
      }
    }
    // A paint tool takes the tap itself (TextureMode.bindPointer), and so do Colors and Curve split.
    if (this.texture.tool() || this.colors.on || this.split.on) return
    // Print mode takes taps on its parts itself; this one landed off them.
    if (this.plates.on) return this.plates.tap(clientX, clientY)
    if (this.state.snapFace) return this.snapFaceTap(clientX, clientY)
    if (this.surface.active) return this.surface.tap(clientX, clientY)
    if (this.state.measure) {
      this.measureAt(clientX, clientY)
      return this.set({})
    }
    const tag = this.tagAt(clientX, clientY)
    if (tag) {
      if (shiftKey && canMultiSelect(this.objects.get(tag))) return this.select(tag, {toggle: true})
      return this.select(tag)
    }
    if (shiftKey) {
      const hit = this.pressPick(clientX, clientY)
      if (hit && canMultiSelect(hit.entry)) return this.select(hit.entry.id, {toggle: true})
      return
    }
    // Tap cycle through a selected part's volumes (including buried carves) when tapping on it.
    const fam = !closed && this.familyOf(this.state.selected)
    if (fam) {
      const hits = this.pickAt(clientX, clientY, {ghosts: false, volumes: true})
      const cycle = []
      for (const {entry: e} of hits) {
        if (e.row.role === "volume" && (e.row.volume?.of ?? e.row.parent) === fam.id) {
          if (!cycle.includes(e.id)) cycle.push(e.id)
        } else if (e.id !== fam.id) {
          break
        }
      }
      if (!cycle.length && hits[0]?.entry.id === fam.id) cycle.push(...this.ringRetry(clientX, clientY, fam))
      if (cycle.length) {
        cycle.push(fam.id)
        const i = cycle.indexOf(this.state.selected)
        return this.select(cycle[i < 0 ? 0 : (i + 1) % cycle.length])
      }
    }
    // Where a click or tap selects, a double-click or double-tap zooms (camera-nav spec 5.2).
    const zooms = !this.guide.on
    if (zooms && this.controls.taps.tap(clientX, clientY, performance.now()) === "double") return this.doubleTap(clientX, clientY)
    // Ghost references wrap the parts modelled from them, so anything solid wins, and the
    // scan is only searched when nothing solid is under the finger.
    const hit = this.pressPick(clientX, clientY)
    if (hit?.entry.kind === "collision") {
      this.pulseUntil = performance.now() + 1800
      return this.notify(hit.entry.row.label || "Collision", "error", 3200)
    }
    const id = hit ? hit.entry.id : null
    if (zooms) this.holdSelect(id)
    else this.select(id)
  }

  // The second click or tap of a pair: the first one's selection, never sent, is undone;
  // then a part zooms in 2x about the point pressed and empty space fits everything. A
  // finger looks in the coarse ring, as every touch pick does.
  doubleTap(x, y) {
    this.dropHeld()
    this.tween = null
    const coarse = this.pointerType === "touch"
    if (this.pressPick(x, y, {coarse})) this.controls.zoomAt(x, y, 2, {animate: true, coarse})
    else this.fit()
  }

  // A click or tap selects at once but tells the server only once the double-tap window has
  // passed, so a double-tap never switches the phone sheet or opens the panel.
  holdSelect(id) {
    const before = this.held ? this.held.before : this.state.selected
    this.select(id, {silent: true})
    if (id === before) return
    this.held = {
      before,
      timer: setTimeout(() => {
        this.held = null
        this.callbacks.onSelect?.(id)
      }, TAP.doubleMs),
    }
  }

  dropHeld() {
    if (this.held) this.select(this.held.before, {silent: true})
  }

  handleKey(e) {
    // Esc closes the page's own open menu or dialog first.
    if (e.key === "Escape" && nativePopover()) return
    // Colors and Curve split take their keys first, Cmd/Ctrl+Z among them, but not the keys
    // that press or edit a focused control (a panel's chip, Apply, a link). The view takes
    // focus too (navKey), and it is no control.
    const control = e.target !== this.renderer.domElement && e.target.closest?.(CONTROL)
    if (!(CONTROL_KEYS.has(e.key) && control)) {
      if (this.colors.key(e)) return e.preventDefault()
      if (this.split.key(e)) return e.preventDefault()
    }
    // Global Cmd-Z / Ctrl-Z (Undo) and Shift-Cmd-Z / Ctrl-Shift-Z / Ctrl-Y (Redo),
    // outside text inputs and without colliding with bare `z` zoom.
    const inText = !!e.target.closest?.("input:not([type=range]):not([type=checkbox]):not([type=radio]):not([type=button]):not([type=submit]), textarea, select, [contenteditable]")
    if ((e.metaKey || e.ctrlKey) && !e.altKey) {
      const k = e.key.toLowerCase()
      if (!inText && !this.readOnly) {
        if (k === "z" && !e.shiftKey) {
          e.preventDefault()
          this.callbacks.onUndo?.()
          return
        }
        if ((k === "z" && e.shiftKey) || (e.ctrlKey && !e.metaKey && k === "y")) {
          e.preventDefault()
          this.callbacks.onRedo?.()
          return
        }
        if (k === "d" && !e.shiftKey && this.state.selected) {
          e.preventDefault()
          this.runQuickAction("duplicate")
          return
        }
      }
      return
    }
    if (e.altKey) return
    if (inText) return
    if (e.key === "?" && !e.metaKey && !e.ctrlKey) return
    if (["w", "e", "g", "r", "s", "c", "k"].includes(e.key) && this.stage.visible?.length === 1 && this.stage.visible[0] !== "main") return
    const inCompare = !!(this.stage?.multicam?.round || this.stage?.visible?.length > 1)
    if (([this.root, this.renderer.domElement].includes(document.activeElement) &&
         (/^Arrow/.test(e.key) || DIGITS[e.code] || ["Home", "z", "=", "+", "-"].includes(e.key))) || e.key === "f") {
      this.onCameraInput?.()
    }
    const s = this.state
    if (this.plates.on && this.plates.key(e)) return e.preventDefault()
    // Global CAD camera preset keys 0–6 (when not in Compare mode, not in a popover, and not typing).
    if (DIGITS[e.code] && !inCompare && s.hasContent && !e.shiftKey && !this.colors.on && !this.split.on && !nativePopover()) {
      e.preventDefault()
      this.onCameraInput?.()
      this.setView(DIGITS[e.code])
      return
    }
    if (this.navKey(e)) return e.preventDefault()
    switch (e.key) {
      case "Escape":
        if (e.defaultPrevented) return
        if (this.ui.hasPopover()) return this.ui.closePopover()
        if (s.snapFace) return this.stopSnapFace()
        if (s.measure && this.points.length) return this.clearMeasure()
        if (this.surface.active) return this.surface.stop()
        for (const mode of MODES) if (s[mode]) return this.set({[mode]: false, playing: false})
        if (s.isolated) return this.set({isolated: null})
        if (s.full) return this.set({full: false})
        if (!document.querySelector(".k-sheet-root[data-modal=true]:not([hidden])")) {
          const printDone = document.getElementById("print-done")
          if (printDone) {
            e.preventDefault()
            printDone.click()
            return
          }
        }
        if (s.selected) return this.select(null)
        return
      case "f":
        return this.fit()
      case "w":
      case "g":
        return this.tool("move")
      case "e":
      case "r":
        return this.tool("rotate")
      case "s":
        return s.selectionMovable && !s.section ? this.tool("scale") : this.tool("section")
      case "x":
        return this.tool("explode")
      case "m":
        return this.tool("measure")
      case "l":
        return this.tool("labels")
      case "b":
        return this.tool("bed")
      case "a":
        return this.state.canArrange && this.tool("arrange")
      case "d":
        return !inCompare && this.tool("dims")
      case "c":
        return this.state.canColor && this.tool("colors")
      case "k":
        return this.state.canSplit && this.tool("split")
    }
  }

  // The camera's keys (camera-nav spec 2.4), only while the view has focus: a press or a
  // scroll on it gives it focus, so after a click in the chat the arrows scroll the chat,
  // and a focused slider, tab list or radio group keeps its arrows. Whether the key was one.
  navKey(e) {
    if (e.defaultPrevented || !this.state.hasContent || ![this.root, this.renderer.domElement].includes(document.activeElement)) return false
    // The zoom keys go by the character, before the digits go by position: on AZERTY "-"
    // is the 6 key, and Shift+6 still picks Right.
    const zoom = {"=": KEY_ZOOM, "+": KEY_ZOOM, "-": 1 / KEY_ZOOM}[e.key]
    if (zoom) return this.zoomBy(zoom), true
    const view = DIGITS[e.code] || (e.key === "Home" && "iso")
    if (view) return this.setView(view), true
    if (e.key === "z") return this.state.selected ? this.focusSelection() : this.fit(), true
    const turn = {ArrowLeft: [1, 0], ArrowRight: [-1, 0], ArrowUp: [0, 1], ArrowDown: [0, -1]}[e.key]
    // Shift turns a quarter, at once.
    const step = e.shiftKey ? Math.PI / 2 : KEY_TURN
    if (turn) return this.stepCamera(from => this.controls.orbitBy(turn[0] * step, turn[1] * step, {animate: !e.shiftKey, from})), true
    return false
  }

  // A camera move from one of the viewer's own buttons hands the keys back to the view:
  // the button may hide (the Fit chip, a Views item) or keep focus (Fit, the gizmo).
  // Focus held outside the viewer stays there.
  refocus() {
    const a = document.activeElement
    if (!a || a === document.body || this.root.contains(a)) this.renderer.domElement.focus({preventScroll: true})
  }

  // Zooms by m (> 1 in) about what's at the free area's centre: = and -, and the Views
  // menu's Zoom in and Zoom out.
  zoomBy(m) {
    this.stepCamera(from => this.controls.zoomAt(...this.controls.freeCentre(), m, {animate: true, from}))
  }

  // A key step goes on from where a running step was heading, eased from where the camera is.
  stepCamera(step) {
    const from = this.controls.pose()
    if (this.tween) this.controls.setPose({position: this.tween.to[0], target: this.tween.to[1], zoom: this.tween.to[2]})
    step(from)
  }

  editMode() {
    return !!(this.transform.dragging || this.state.move || this.state.rotate || this.state.snapFace || this.colors.on || this.split.on || this.texture.on || this.guide.on || this.plates.on)
  }

  setDirected(on) {
    const next = !!on
    this.directed = next
    if (this.state && !!this.state.directed !== next) {
      this.state.directed = next
      this.ui?.render?.(this.state)
    }
  }

  cancelCamera() {
    this.tween = null
    this.afterGesture = null
    this.fitted = false
  }

  // Rendering

  // Eases the camera to a pose over CAMERA_MS, magnification included (it keeps the current
  // one unless told); instant when asked, or under reduced motion.
  animateTo(position, target, animate = true, ms = CAMERA_MS, zoom = this.camera.zoom) {
    // A camera move of the viewer's own ends a coast.
    this.controls.stopCoast()
    if (!animate || this.reduceMotion.matches) {
      this.tween = null
      this.controls.setPose({position, target, zoom})
      // It lands now, as a tween lands in renderFrame.
      if (!this.controls.gesturing) this.offerFit()
      return this.requestRender()
    }
    this.tween = {
      from: [this.camera.position.clone(), this.controls.target.clone(), this.camera.zoom],
      to: [position.clone(), target.clone(), zoom],
      start: performance.now(),
      ms,
    }
    this.requestRender()
  }

  onResize() {
    const {clientWidth: w, clientHeight: h} = this.root
    if (!w || !h) return
    const was = this.size
    this.size = {w, h}
    this.view.resize(w, h)
    this.stage.resize(w, h)
    this.controls.rotateSpeed = Math.min(1, h / ORBIT_SPAN)
    this.objects.setResolution(w, h)
    this.ui.relayout()
    // A framed model stays framed when the view changes size; one the user moved may have
    // lost the model off the new edge.
    if (was && this.fitted && this.state.hasContent && (was.w !== w || was.h !== h)) this.fit(this.fittedDir, undefined, {animate: false})
    else if (!this.controls.gesturing) this.offerFit()
    this.requestRender()
  }

  requestRender(delay = 0) {
    this.stage.requestRender(delay)
  }

  renderFrame() {
    if (this.destroyed || this.stage.contextLost) return false
    // The first commit can schedule a draw while compileAsync still has the
    // loading pass suspended. afterContentChange fits the camera and redraws.
    if (this.state.loading && !this.state.hasContent && this.objects.entries.size) return false
    const now = performance.now()
    const s = this.state
    let busy = false
    let landed = false
    // A user's turn, pan or zoom since the tween began takes the camera from it.
    if (this.tween && this.controls.inputAt > this.tween.start) this.tween = null
    if (this.tween) {
      const k = Math.min(1, (now - this.tween.start) / this.tween.ms)
      const e = 1 - Math.pow(1 - k, 3.4)
      this.camera.position.lerpVectors(this.tween.from[0], this.tween.to[0], e)
      this.controls.target.lerpVectors(this.tween.from[1], this.tween.to[1], e)
      // Magnification eases in log space, so 1x to 4x passes 2x halfway.
      this.camera.zoom = Math.exp(THREE.MathUtils.lerp(Math.log(this.tween.from[2]), Math.log(this.tween.to[2]), e))
      landed = k >= 1
      if (landed) this.tween = null
      busy = true
    }
    busy = this.controls.update() || busy
    // A key step or a double-click zoom can take the model out of view as well.
    if (landed && !this.controls.gesturing) this.offerFit()

    if (s.playing) {
      const dt = Math.min(100, now - (this.lastTick || now))
      this.lastTick = now
      let t = s.t + (this.playDir * dt) / PLAY_MS
      if (t >= 1 || t <= 0) {
        t = clamp(t, 0, 1)
        this.playDir = -this.playDir
      }
      s.t = t
      this.updatePose()
      this.updatePlane()
      this.ui.updateMotion(s)
      busy = true
    }

    if (this.guide.tick(now)) busy = true
    if (this.plates.tick(now)) busy = true
    if (this.split.tick(now)) busy = true

    if (this.pulseUntil) {
      if (now < this.pulseUntil) {
        this.objects.pulse(0.5 + 0.5 * Math.sin(now / 170))
        busy = true
      } else {
        this.pulseUntil = 0
        this.objects.pulse(0.5)
      }
    }

    // What a render changed: a tint outline in on a spring and out over CHANGED_MS, or
    // under reduced motion a still outline for 2 s.
    if (this.changedPulse) {
      const still = this.reduceMotion.matches
      const k = (now - this.changedPulse.start) / (still ? 2000 : CHANGED_MS)
      const o = k >= 1 ? 0 : still ? 1 : k < 0.2 ? k / 0.2 : 1 - (k - 0.2) / 0.8
      this.objects.pulseOutline(this.changedPulse.ids, o)
      if (k >= 1) this.changedPulse = null
      busy = true
    }

    // Rendering on the server, or laying out plates: the model desaturates and a band of
    // light sweeps it.
    const target = (this.state.rendering || this.plates.busy) && this.state.hasContent ? 1 : 0
    const sweep = this.objects.sweep.uRender
    let sweepFading = false
    if (sweep.value !== target) {
      sweep.value = this.reduceMotion.matches ? target : clamp(sweep.value + (target ? 0.08 : -0.12), 0, 1)
      sweepFading = true
    }
    const sweepMoving = sweep.value > 0 && !this.reduceMotion.matches && now - (this.sweepStart || 0) < 30_000
    if (sweep.value > 0) {
      const box = this.contentBox()
      if (!box.isEmpty()) {
        const right = new THREE.Vector3().setFromMatrixColumn(this.camera.matrixWorld, 0)
        const up = new THREE.Vector3().setFromMatrixColumn(this.camera.matrixWorld, 1)
        const dir = right.add(up.multiplyScalar(0.4)).normalize()
        const size = box.getSize(new THREE.Vector3()).length()
        this.objects.sweep.uDir.value.copy(dir).divideScalar(size)
        this.objects.sweep.uFrom.value.copy(box.getCenter(new THREE.Vector3())).addScaledVector(dir, -size / 2)
        const period = SWEEP_MS + SWEEP_REST_MS
        const k = sweepMoving ? ((now - (this.sweepStart || 0)) % period) / SWEEP_MS : -1
        this.objects.sweep.uPhase.value = k < 0 || k > 1 ? -1 : -0.2 + k * 1.4
      }
      // Presence alone gets at most thirty frames per second.
    }

    // Keep measure markers a constant size on screen.
    for (const m of this.markers) {
      if (m.visible) m.scale.setScalar((m.position.distanceTo(this.camera.position) * 0.006) / this.camera.zoom)
    }
    if (this.snapMarker?.visible) {
      this.snapMarker.scale.setScalar((this.snapMarker.position.distanceTo(this.camera.position) * 0.018) / this.camera.zoom)
    }

    const r = this.renderer
    const {width, height} = r.domElement
    const dpr = r.getPixelRatio()
    const inCompare = !!(this.stage?.multicam?.round || this.stage?.visible?.length > 1)
    const isDirected = !!this.directed
    if (!!s.multicam !== inCompare || !!s.directed !== isDirected) {
      s.multicam = inCompare
      s.directed = isDirected
      this.ui.render(s)
    }
    const selectedEntry = s.selected ? this.objects.get(s.selected) : null
    const showDims = !!(
      s.dims &&
      selectedEntry &&
      selectedEntry.group.visible &&
      !inCompare &&
      !s.measure &&
      !s.colors &&
      !s.split &&
      !s.guide &&
      !this.plates?.on
    )
    this.camera.updateMatrixWorld()
    this.dimensions?.update(
      showDims ? this.objects.worldBox(selectedEntry) : null,
      this.camera,
      width / dpr,
      height / dpr,
      showDims,
    )
    const drawn = this.stage.draw(this.view, {
      shadowDirty: !!this.shadowDirty || s.playing || this.guide.on,
      beforeRender: () => {
        this.colors.beforeRender()
        this.split.beforeRender()
      },
    })
    if (!drawn) return false
    if (this.stage.visible?.includes("main") !== false) this.shadowDirty = false
    this.updateGizmo()
    this.positionLabel(width / dpr, height / dpr)
    this.placeTags(width / dpr, height / dpr)
    this.colors.place(width / dpr, height / dpr)
    this.split.place(width / dpr, height / dpr)
    this.controls.placeMarker(width / dpr, height / dpr)

    if (busy || sweepMoving || sweepFading) this.requestRender(busy ? 0 : 1000 / 30)
    return true
  }

  updateGizmo() {
    const m = this.camera.matrixWorld
    const right = new THREE.Vector3().setFromMatrixColumn(m, 0)
    const up = new THREE.Vector3().setFromMatrixColumn(m, 1)
    const forward = new THREE.Vector3().setFromMatrixColumn(m, 2).negate()
    this.ui.updateGizmo(right, up, forward)
  }

  positionLabel(w, h) {
    if (this.points.length < 2) return
    const mid = this.points[0].clone().add(this.points[1]).multiplyScalar(0.5).project(this.camera)
    const x = ((mid.x + 1) / 2) * w
    const y = ((1 - mid.y) / 2) * h
    this.ui.label.style.transform = `translate(${x}px, ${y}px) translate(-50%, -150%)`
    this.ui.label.hidden = mid.z > 1
  }

  // Name tags sit above the top centre of each object's current world box. A fixture
  // inside its part has nearly the same top, so tags that would overlap stack upwards.
  // They keep clear of the panels drawn over the view (the chips, the full-screen button,
  // the toolbar and its open rows), which would hide them.
  placeTags(w, h) {
    if (!this.state.labels || !this.tagEls) return
    // Phase 1: write visibility before reading any dimensions to avoid N forced layouts.
    const visible = []
    for (const [id, el] of this.tagEls) {
      const at = this.tagAnchor(this.objects.get(id), w, h)
      const hide = !at
      if (el.hidden !== hide) el.hidden = hide
      if (at) visible.push({el, x: at.x, y: at.y - 6})
    }
    if (!visible.length) return
    // Phase 2: batch all layout reads together.
    const tags = visible.map(t => ({...t, w: t.el.offsetWidth, h: t.el.offsetHeight}))
    const view = this.root.getBoundingClientRect()
    const panels = this.ui.obstacles().map(el => {
      const r = el.getBoundingClientRect()
      return {x: (r.left + r.right) / 2 - view.left, y: r.bottom - view.top, w: r.width, h: r.height}
    })
    // The shell's header and sheet cover the view too.
    const inset = this.ui.insets()
    if (inset.t) panels.push({x: w / 2, y: inset.t, w: w * 2, h: inset.t})
    if (inset.b) panels.push({x: w / 2, y: h, w: w * 2, h: inset.b})
    // Phase 3: write transforms.
    for (const t of stackTags(tags, 4, panels, h - inset.b, w)) {
      const hide = t.y > h - inset.b
      if (t.el.hidden !== hide) t.el.hidden = hide
      t.el.style.transform = `translate(${t.x}px, ${t.y}px) translate(-50%, -100%)`
    }
  }

  // The object whose name tag is under (or within a finger's reach of) a tap, or null.
  tagAt(clientX, clientY) {
    if (!this.state.labels || !this.tagEls) return null
    let best = null
    for (const [id, el] of this.tagEls) {
      if (el.hidden) continue
      const r = el.getBoundingClientRect()
      const dx = Math.max(r.left - clientX, 0, clientX - r.right)
      const dy = Math.max(r.top - clientY, 0, clientY - r.bottom)
      if (dx > 4 || dy > 10) continue
      const d = Math.hypot(dx, dy)
      if (!best || d < best.d) best = {id, d}
    }
    return best && best.id
  }

  // The top centre of an object's box as posed now, in px of a w x h view, or null
  // when it's behind the camera or well off screen.
  tagAnchor(e, w, h) {
    const box = e && this.objects.worldBox(e)
    if (!box || box.isEmpty()) return null
    const p = box.getCenter(new THREE.Vector3()).setZ(box.max.z).project(this.camera)
    if (p.z > 1 || Math.abs(p.x) > 1.1 || Math.abs(p.y) > 1.1) return null
    return {x: ((p.x + 1) / 2) * w, y: ((1 - p.y) / 2) * h}
  }

  // Legend (and the name tags and measurement when they're on) drawn into the
  // snapshot, so the agent can tell the objects apart and see what was measured.
  drawLegend(ctx, k) {
    const s = this.state
    const {dark, label} = this.theme
    const tint = `#${this.theme.tint.getHexString()}`
    const {width: w, height: h} = ctx.canvas
    const objects = this.objects.list().filter(e => e.group.visible)
    const font = size => `600 ${Math.round(size * k)}px ui-sans-serif, system-ui, -apple-system, sans-serif`
    const pad = 7 * k
    const pillWidth = (text, color) => {
      ctx.font = font(11)
      return ctx.measureText(text).width + pad * 2 + (color ? 12 * k : 0)
    }
    const pill = (text, x, y, color, fill, fg) => {
      const pw = pillWidth(text, color)
      const ph = 20 * k
      ctx.fillStyle = fill
      ctx.beginPath()
      ctx.roundRect(x - pw / 2, y - ph, pw, ph, ph / 2)
      ctx.fill()
      if (color) {
        ctx.fillStyle = color
        ctx.beginPath()
        ctx.arc(x - pw / 2 + pad + 4 * k, y - ph / 2, 4 * k, 0, Math.PI * 2)
        ctx.fill()
      }
      ctx.fillStyle = fg
      ctx.textBaseline = "middle"
      ctx.fillText(text, x - pw / 2 + pad + (color ? 12 * k : 0), y - ph / 2 + 0.5 * k)
    }

    if (s.labels) {
      const tags = []
      for (const e of objects) {
        const at = this.tagAnchor(e, w, h)
        if (!at) continue
        const text = e.row.name || e.id
        const color = this.objects.rowColor(e.row)
        tags.push({e, text, color, x: at.x, y: at.y - 6 * k, w: pillWidth(text, color), h: 20 * k})
      }
      for (const t of stackTags(tags, 4 * k)) {
        const selected = t.e.id === s.selected
        const fill = selected ? tint : dark ? "rgba(38,34,31,.88)" : "rgba(252,250,247,.92)"
        pill(t.text, t.x, t.y, t.color, fill, selected ? "#fff" : label)
      }
    }

    const measured = s.measure && this.measurement()
    if (measured) {
      const mid = measured.a.clone().add(measured.b).multiplyScalar(0.5).project(this.camera)
      if (mid.z <= 1) pill(`${measured.mm.toFixed(1)} mm`, ((mid.x + 1) / 2) * w, ((1 - mid.y) / 2) * h - 8 * k, null, label, this.theme.canvas)
    }

    // Each line is a head that may be shortened and a tail that always shows.
    const lines = objects.map(e => ({
      color: this.objects.rowColor(e.row),
      head: e.row.name || e.id,
      tail: ` · ${ROLES[e.row.role]?.label || e.row.role}${e.id === s.selected ? " · selected" : ""}`,
    }))
    const at = v => v.toFixed(1)
    const facts = [
      s.motion && `t = ${s.t.toFixed(2)}`,
      s.section && `section ${s.sectionAxis.toUpperCase()} = ${at(s.sectionPos)} mm, keeping ${s.sectionAxis} ${this.sectionKeep() === "above" ? "≥" : "≤"} ${at(s.sectionPos)}`,
      s.explode && `exploded ${Math.round(s.explodeF * 100)}%`,
      measured && `measured ${at(measured.mm)} mm`,
    ].filter(Boolean)
    if (facts.length) lines.unshift({head: facts.join(" · "), tail: ""})
    if (s.collisions.length) lines.push(...s.collisions.map(text => ({color: this.objects.roles.collision.color, head: text, tail: ""})))

    ctx.font = font(12)
    ctx.textBaseline = "middle"
    const lh = 18 * k
    const x = 12 * k
    let y = h - 12 * k - lines.length * lh
    for (const line of lines) {
      const tx = x + (line.color ? 16 * k : 0)
      if (line.color) {
        ctx.fillStyle = line.color
        ctx.fillRect(x, y + lh / 2 - 5 * k, 10 * k, 10 * k)
      }
      ctx.fillStyle = label
      ctx.fillText(fitText(ctx, line.head, line.tail, w - tx - 12 * k), tx, y + lh / 2)
      y += lh
    }
  }
}

// Shortens head (never tail) with an ellipsis until head + tail fits in maxWidth.
function fitText(ctx, head, tail, maxWidth) {
  if (ctx.measureText(head + tail).width <= maxWidth) return head + tail
  let n = head.length
  while (n > 1 && ctx.measureText(`${head.slice(0, n)}…${tail}`).width > maxWidth) n--
  return `${head.slice(0, n)}…${tail}`
}

function sceneRows(manifest) {
  return [
    ...manifest.objects.map(o => ({...o, kind: "object"})),
    ...(manifest.collisions || []).map(c => ({...c, kind: "collision", role: "collision", name: c.label || c.id})),
  ]
}

function httpStatus(err) {
  const status = String(err?.message || err).match(/(?:responded with|HTTP) (\d+)/)?.[1]
  return status ? ` (HTTP ${status})` : ""
}

// Whether any side of box b differs from a's by more than `ratio` of a's diagonal.
function boxChanged(a, b, ratio) {
  const span = a.getSize(new THREE.Vector3()).length() || 1
  return a.min.distanceTo(b.min) > ratio * span || a.max.distanceTo(b.max) > ratio * span
}

// A native popover (Kiln's menus) or dialog is open. A browser without popovers has none.
function nativePopover() {
  if (typeof document.querySelector !== "function") return false
  try {
    return !!document.querySelector(":popover-open, dialog[open]")
  } catch {
    return !!document.querySelector("dialog[open]")
  }
}

// The pointer kinds already shown their hint. Storage may be blocked (a private window).
function readHinted() {
  try {
    const kinds = JSON.parse(localStorage.getItem(HINTED))
    return Array.isArray(kinds) ? kinds : []
  } catch {
    return []
  }
}

function dispatchMode(mode, on) {
  window.dispatchEvent(new CustomEvent("clay:mode", {detail: {mode, on}}))
}

const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v))
const round1 = v => Math.round(v * 10) / 10
const round3 = v => [v.x, v.y, v.z].map(n => Math.round(n * 100) / 100)

// Compatibility properties forward reads and writes, including scene switches and tweens.
function delegate(viewer, owner, keys) {
  for (const key of keys) Object.defineProperty(viewer, key, {
    configurable: true,
    get: () => owner[key],
    set: value => { owner[key] = value },
  })
}
