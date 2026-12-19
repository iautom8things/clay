import {Pins} from "../studio/pins.js"
import {Replay} from "../studio/replay.js"
import {Sheets} from "../studio/sheets.js"
import {Checks} from "../studio/checks.js"
import {Director} from "../studio/director.js"
import {StageOverlays} from "../studio/stage_overlays.js"
import {readFeedState, saveFeedState, recoveredPose} from "../studio/feed_state.js"
import {Viewer} from "./viewer.js"

const TYPING_WINDOW_MS = 3000
const MODIFIER_KEYS = new Set(["Shift", "Control", "Alt", "Meta", "CapsLock", "Tab", "Escape"])

// show_user tabs that open a sheet rather than switch the tab.
const SHEETS = {print: "export_open", laser: "laser_open"}

// LiveView hook for the scene viewer. Render with phx-update="ignore". The contract
// (events both ways, manifest shape) is in docs/SCENES.md under "Viewer events".
export const ModelViewer = {
  pushServerEvent(event, payload, callback) {
    if (!this.liveSocket.isConnected() || this.liveSocket.main?.isConnected() !== true || this.serverConnected === false) return false
    return callback ? this.pushEvent(event, payload, callback) : this.pushEvent(event, payload)
  },

  mounted() {
    this.serverConnected = this.liveSocket.isConnected()
    const edits = {
      onMove: (id, matrix) => this.pushServerEvent("viewer:moved", {id, matrix}),
      onResize: (id, payload) => this.pushServerEvent("viewer:resized", {id, ...payload}),
      onQuickColor: (id, color) => this.pushServerEvent("quick_color", {id, color}),
      onArrange: () => this.pushServerEvent("auto_arrange", {}),
      onSwitchPrinter: printer => this.pushServerEvent("stage_printer", {printer}),
      onFitToBed: id => this.pushServerEvent("fit_to_bed", id ? {id} : {}),
      onAlign: payload => this.pushServerEvent("align_parts", payload),
      onDistribute: payload => this.pushServerEvent("distribute_parts", payload),
      onSnapFace: payload => this.pushServerEvent("viewer:snap_face", payload),
      onBoolean: payload => this.pushServerEvent("boolean_parts", payload),
      onUndo: () => this.pushServerEvent("undo", {}),
      onRedo: () => this.pushServerEvent("redo", {}),
      onDuplicate: id => this.pushServerEvent("duplicate", {id}),
      onDropToBed: id => this.pushServerEvent("drop_to_bed", {id}),
      onCenterOnBed: id => this.pushServerEvent("center_on_bed", {id}),
      onMirror: (id, axis) => this.pushServerEvent("mirror_object", {id, axis}),
      onFlattenBottom: id => this.pushServerEvent("flatten_bottom", {id}),
      onVolumeAdd: payload => this.pushServerEvent("volume_add", payload),
      onSnapshot: payload => this.pushServerEvent("viewer:snapshot", payload),
      onAlerts: () => this.pushServerEvent("viewer:alerts", {}),
      onHide: id => this.pushServerEvent("toggle_visible", {id}),
      onSurface: payload => this.pushServerEvent("viewer:selection", payload),
      onTexture: id => this.pushServerEvent("texture_open", {id}),
      onTexturePaint: payload => this.pushServerEvent("viewer:texture_paint", payload),
      onPlatePlace: payload => this.pushServerEvent("plates_place", payload),
      // Colors (DESIGN.md 7.7): the strokes go up as they change; the reply is {ok} or {error}.
      onColorOpen: object => this.pushServerEvent("color_open", {object}),
      onColorClose: () => this.pushServerEvent("color_close", {}),
      onColorApply: () => this.pushServerEvent("color_apply", {}),
      onColorStrokes: payload => this.pushServerEvent("viewer:color_strokes", payload),
      // Curve split: the marking goes up as it changes; the reply is {ok} or {error}.
      onSplitOpen: object => this.pushServerEvent("curve_split_open", {object}),
      onSplitClose: () => this.pushServerEvent("curve_split_close", {}),
      onSplitMark: payload => this.pushServerEvent("viewer:curve_split_mark", payload),
      onSplitFlip: payload => this.pushServerEvent("viewer:curve_split_flip", payload),
      onSplitContinue: () => this.pushServerEvent("curve_split_continue", {}),
    }
    // Hosted, edits go through the chat (ClayWeb.ChatOnly): the view only looks, so the
    // tools that would move, hide, paint or send a picture aren't offered.
    this.viewer = new Viewer(this.el, {
      onSelect: (id, ids) => this.pushServerEvent("viewer:selected", {id, ...(Array.isArray(ids) ? {ids} : {})}),
      onGuideTap: dir => !this.viewer.readOnly && this.pushServerEvent("viewer:guide_tap", {dir}),
      // The canvas already shows the plate, so the server sends nothing back.
      onPlatePick: n => !this.viewer.readOnly && this.pushServerEvent("plates_pick", {n, viewer: true}),
      ...(this.el.dataset.chatOnly === "true" ? {} : Object.fromEntries(
        Object.entries(edits).map(([name, callback]) => [name, (...args) => this.viewer && !this.viewer.readOnly && callback(...args)]),
      )),
    })
    this.sheets = new Sheets(this.viewer)
    this.overlays = new StageOverlays(this.viewer)
    this.lastTypedAt = -Infinity
    this.director = new Director({viewer: this.viewer,
      overlays: this.overlays,
      send: (event, payload, callback) => this.pushServerEvent(event, payload, callback),
      blocked: () => this.replay?.active || this.activelyTyping() || this.overColumn || this.viewer.editMode() || !this.serverConnected,
      changed: () => this.renderDirector(),
    })
    this.viewer.onCameraInput = () => {
      this.viewer.stage.multicam?.hold()
      this.director.hold()
    }
    this.mountDirector()
    if (this.el.dataset.chatOnly !== "true" && this.viewer.stage) {
      this.pins = new Pins({viewer: this.viewer, identity: () => this.director.state,
        send: (event, payload, callback) => this.pushServerEvent(event, payload, callback),
        upload: (name, files) => this.upload(name, files),
        blocked: () => !!this.replay?.active || this.viewer.editMode() || !this.serverConnected,
        hold: () => this.director.hold(),
      })
    }
    this.onInspect = () => this.pushServerEvent("tab", {tab: "objects"})
    window.addEventListener("clay:inspect", this.onInspect)
    this.checks = new Checks(this.viewer, () => this.director.state, () => this.director.hold())
    this.checks.mount(document)
    this.handleEvent("studio:state", state => {
      if (state.pins) {
        if (state.pins.upload) this.pins?.configureUpload(state.pins.upload)
        if (state.pins.crop) this.pins?.cropResult(state.pins.crop)
        if (state.pins.receipt) this.pins?.receive(state.pins.receipt)
        return
      }
      const saved = readFeedState()
      this.director.update(state)
      this.pins?.update()
      this.sheets.update(state)
      if (this.replay?.active) { this.director.stop(); this.replay.hideSheets() }
      const viewKey = JSON.stringify(state.view)
      if (state.view && viewKey !== this.lastServerView) this.director.target(state.view.payload, state.view.feed)
      this.lastServerView = viewKey
      const pose = recoveredPose(saved, state)
      if (pose && !this.recovered) {
        this.viewer.restoredCamera = true
        this.viewer.controls.setPose({position: this.viewer.camera.position.clone().fromArray(pose.position),
          target: this.viewer.controls.target.clone().fromArray(pose.target), zoom: pose.zoom})
        this.viewer.requestRender()
      }
      this.recovered = true
    })
    this.handleEvent("studio:cues", async page => {
      this.replay?.page(page)
      await this.sheets.cues(page).catch(error => this.viewer?.notify(error.message, "info", 6000))
      if (!this.viewer) return
      if (this.replay?.active) {
        this.pushServerEvent("studio_ack", {turn_id: page.turn_id, through_seq: page.through_seq})
        return
      }
      this.director.cuePage(page)
      this.pushServerEvent("studio_ack", {turn_id: page.turn_id, through_seq: page.through_seq})
    })
    if (this.firstFrame) {
      const viewer = this.viewer
      const render = viewer.renderFrame.bind(viewer)
      let shown = false, saved = false
      viewer.renderFrame = () => {
        const {hasContent, loading, error} = viewer.state
        const ready = hasContent && !loading && !error
        if (!shown && ready && this.hasPoster?.()) viewer.objects.arrivals.clear()
        const drawn = render()
        if (!ready || drawn === false || saved) return drawn
        if (!shown) {
          shown = true
          this.firstFrame(viewer)
        }
        if (!viewer.objects?.arrivals.active.size && !this.replay?.active && !viewer.directed) {
          saved = this.savePoster?.(viewer) !== false
        }
        return drawn
      }
    }
    this.area = this.el.dataset.area || null
    this.syncPrinterFromDataset()
    this.viewer.setReadOnly(!!this.area || this.el.dataset.readOnly === "true")
    if (!this.area) this.load()
    this.viewer.setRendering(this.el.dataset.rendering === "true")
    this.viewer.setUndrawn(this.el.dataset.undrawn === "true")
    if (!this.area) this.settled()

    this.handleEvent("viewer:scene", manifest => {
      this.loadGeneration = (this.loadGeneration || 0) + 1
      primePrefetchedMeshes(this.viewer, this.meshPrefetch, manifest)
      this.sceneLoad = this.displayScene(manifest)
      this.settled()
      this.directorScene()
      return this.sceneLoad
    })
    this.handleEvent("viewer:select", ({id, ids}) =>
      this.viewer.select(id, {silent: true, ...(Array.isArray(ids) ? {ids} : {})}),
    )
    this.handleEvent("viewer:printer", ({printer, printers}) => this.viewer.setPrinter(printer, printers))
    this.mountOptimisticStyle()
    this.handleEvent("viewer:camera", ({view, director}) => {
      if (director) return this.directorScene()
      return view === "fit" ? this.viewer.fit() : this.viewer.setView(view)
    })
    this.handleEvent("viewer:t", ({t}) => this.viewer.setT(t))
    this.handleEvent("viewer:model", ({url}) => this.replay.liveURL("modelUrl", url))
    this.handleEvent("viewer:ref", ({url}) => this.replay.liveURL("refUrl", url))
    this.handleEvent("viewer:guide", payload => this.viewer.setGuide(payload))
    this.handleEvent("viewer:texture", payload => this.viewer.setTexture(payload))
    this.handleEvent("viewer:plates", payload => this.viewer.setPlates(payload))
    this.handleEvent("viewer:color", payload => this.viewer.setColor(payload))
    this.handleEvent("viewer:curve_split", payload => this.viewer.setCurveSplit(payload))
    // The Texture and Curve split panels' sliders move the preview as they're dragged, ahead of the server.
    this.onTextureLive = e => this.viewer.texture.live(e.detail)
    window.addEventListener("clay:texture-live", this.onTextureLive)
    this.onSplitLive = e => this.viewer.split.setLive(e.detail || {})
    window.addEventListener("clay:curve-split-live", this.onSplitLive)
    this.onSeatVolume = e => {
      if (!this.viewer || this.viewer.readOnly || this.el.dataset.chatOnly === "true") return
      const {parent, kind, shape} = e.detail || {}
      if (parent && kind) this.viewer.seatVolume(parent, kind, shape || null)
    }
    this.el.addEventListener?.("clay:seat", this.onSeatVolume)
    this.onQuickAdd = e => {
      if (!this.viewer || this.viewer.readOnly || this.el.dataset.chatOnly === "true") return
      const {shape} = e.detail || {}
      if (shape) this.viewer.previewQuickAdd(shape)
    }
    this.el.addEventListener?.("clay:quick-add", this.onQuickAdd)
    this.onSnapFaceStart = () => {
      if (!this.viewer || this.viewer.readOnly || this.el.dataset.chatOnly === "true") return
      this.viewer.startSnapFace()
    }
    this.el.addEventListener?.("clay:snap-face", this.onSnapFaceStart)
    // The agent's show_user: the view changes at once, the tab only while the user isn't typing.
    this.handleEvent("viewer:show", async ({tab, ...view}) => {
      const loading = this.sceneLoad
      const epoch = this.director.epoch
      await loading
      if (!this.viewer || loading !== this.sceneLoad) return
      if (epoch !== this.director.epoch || this.director.held() || this.activelyTyping() || this.overColumn || this.viewer.editMode()) return
      if (this.director.state.running) this.director.target(view)
      else this.viewer.show(view)
      if (tab && !this.activelyTyping()) this.pushServerEvent(SHEETS[tab] || "tab", {tab})
    })
    this.handleEvent("viewer:notice", ({text, kind}) => this.viewer.notify(text, kind || "info", 3600))
  },

  directorScene() {
    if (this.replay?.active) return Promise.resolve()
    const loading = this.sceneLoad, epoch = this.director.epoch
    const was = this.directorBox?.clone()
    this.director.ready = false
    return Promise.resolve(loading).then(() => {
      if (!this.viewer || loading !== this.sceneLoad) return
      this.director.ready = true
      this.sheets.refresh()
      this.pins?.paint()
      const box = this.viewer.contentBox()
      this.directorBox = box.clone()
      if (epoch === this.director.epoch && !box.isEmpty() && (!was || !was.equals(box))) this.director.target({camera: {}})
      this.director.flush()
    })
  },

  activelyTyping() {
    return inTextInput() && (performance.now() - this.lastTypedAt) < TYPING_WINDOW_MS
  },

  mountDirector() {
    this.replay = new Replay(this)
    const button = document.createElement("button")
    button.id = "studio-follow"
    button.className = "k-btn k-btn-plain studio-follow"
    button.title = "Resume following (Shift-L)"
    button.hidden = true
    const followDot = document.createElement("span")
    followDot.className = "studio-follow-dot"
    followDot.setAttribute("aria-hidden", "true")
    const followLabel = document.createElement("span")
    followLabel.className = "studio-follow-label"
    button.append(followDot, followLabel)
    button.addEventListener("click", () => this.director.release())
    const caption = document.createElement("div")
    caption.id = "studio-caption"
    caption.className = "studio-caption"
    caption.hidden = true
    caption.setAttribute("role", "status")
    const copy = document.createElement("div")
    copy.className = "studio-caption-copy"
    const text = document.createElement("span")
    text.className = "studio-caption-l1"
    const detailRow = document.createElement("small")
    detailRow.className = "studio-caption-l2"
    const partChip = document.createElement("span")
    partChip.className = "studio-part-chip"
    partChip.hidden = true
    const detail = document.createElement("span")
    detail.className = "studio-caption-detail"
    detailRow.append(partChip, detail)
    copy.append(text, detailRow)
    const stop = document.createElement("button")
    stop.id = "studio-stop"
    stop.type = "button"
    stop.className = "studio-stop"
    const stopSq = document.createElement("span")
    stopSq.className = "studio-stop-sq"
    stopSq.setAttribute("aria-hidden", "true")
    const stopLabel = document.createElement("span")
    stopLabel.textContent = "Stop"
    stop.append(stopSq, stopLabel)
    stop.addEventListener("click", () => this.pushServerEvent("stop", {}))
    caption.append(copy, stop)
    this.el.append(button)
    const dock = this.el.querySelector(".cv-dock")
    if (dock) dock.prepend(caption)
    else this.el.append(caption)
    Object.assign(this, {
      followButton: button, followLabel, caption,
      captionText: text, captionDetailRow: detailRow, captionPart: partChip, captionDetail: detail, captionStop: stop,
    })
    const attention = () => {
      const typingNow = this.activelyTyping()
      const editMode = this.viewer.editMode()
      // Hovering the chat column pauses camera movement locally only, never server-side draft following.
      this.director.setAttention(typingNow || this.overColumn || editMode, {server: typingNow || editMode})
    }
    this.directorAbort = new AbortController()
    const options = {capture: true, signal: this.directorAbort.signal}
    document.addEventListener("keydown", event => {
      if (isTextInput(event.target) && !MODIFIER_KEYS.has(event.key) && !event.metaKey && !event.ctrlKey) {
        const bareComposerEnter = event.target.id === "composer" && event.key === "Enter" && !event.shiftKey
        if (bareComposerEnter) {
          this.lastTypedAt = -Infinity
        } else {
          this.lastTypedAt = performance.now()
        }
        attention()
      }
      if (event.shiftKey && event.key.toLowerCase() === "l" && !inTextInput() && !event.ctrlKey && !event.metaKey && !event.altKey) {
        event.preventDefault(); event.stopImmediatePropagation(); this.director.release()
      }
    }, options)
    document.addEventListener("input", event => {
      if (isTextInput(event.target)) {
        this.lastTypedAt = performance.now()
        attention()
      }
    }, options)
    document.addEventListener("submit", event => {
      if (event.target?.id === "composer-form") {
        this.lastTypedAt = -Infinity
        attention()
      }
    }, options)
    window.addEventListener("clay:composer-sent", () => {
      this.lastTypedAt = -Infinity
      attention()
    }, {signal: this.directorAbort.signal})
    // Pointer-down cancels before navigation/mode listeners and before the next frame.
    this.el.addEventListener("pointerdown", event => {
      if (event.target === this.viewer.renderer.domElement) this.director.hold()
    }, options)
    this.el.addEventListener("wheel", () => this.director.hold(), options)
    document.addEventListener("pointermove", event => {
      this.overColumn = !!event.target.closest?.("#project-sheet")
      attention()
    }, options)
    for (const name of ["focusin", "focusout", "clay:mode"]) document.addEventListener(name, () => queueMicrotask(attention), options)
    this.viewer.controls.addEventListener("end", () => this.persistDirector())
    window.addEventListener("pagehide", () => this.persistDirector(), options)
    window.addEventListener("resize", () => this.positionFollowPill(), {signal: this.directorAbort.signal})
    this.captionTimer = setInterval(() => {
      if (!this.director?.state.running) return
      attention()
      this.renderDirector()
    }, 250)
  },

  persistDirector() {
    if (!this.director) return
    // Don't replace a saved camera with the empty stage during a slow reload.
    if (this.director.state.running && !this.viewer.state.hasContent) return
    const p = this.viewer.controls.pose()
    const state = {...this.director.state, held: this.director.held()}
    const cam = {position: p.position.toArray(), target: p.target.toArray(), zoom: p.zoom}
    const key = JSON.stringify([state, cam])
    if (key === this.lastPersistKey) return
    this.lastPersistKey = key
    saveFeedState(state, cam)
  },

  positionFollowPill() {
    const btn = this.followButton
    if (!btn || btn.hidden) return
    const place = document.querySelector(".shell-place")
    const actions = document.querySelector(".shell-actions")
    const root = this.el.getBoundingClientRect()
    if (place && root.width >= 760) {
      const pr = place.getBoundingClientRect()
      const ar = actions ? actions.getBoundingClientRect() : null
      const rightBound = ar && ar.width > 0 ? ar.left - 12 : root.right - 16
      const avail = rightBound - (pr.right + 10)
      if (pr.width > 0 && pr.height > 0 && avail >= 190) {
        btn.dataset.inline = "true"
        btn.style.left = `${Math.round(pr.right - root.left + 10)}px`
        btn.style.top = `${Math.round(pr.top - root.top + Math.max(0, (pr.height - 38) / 2))}px`
        return
      }
    }
    delete btn.dataset.inline
    btn.style.left = ""
    btn.style.top = ""
  },

  renderDirector() {
    if (!this.followButton) return
    const d = this.director, running = d.state.running
    // An open question is the person's move: nothing to follow or stop on the stage.
    const asking = running && !!d.state.asking
    const followHidden = !running || asking || !!this.replay?.active
    const paused = d.held()
    const label = paused ? "Following paused · Resume" : "Following the agent"
    const captionHidden = !running || !!this.replay?.active
    const caption = asking ? {text: "Your answer is needed", part: null, detail: "", tone: null} : d.captions.value()
    const part = caption.part || ""
    const detail = caption.detail || ""
    const tone = caption.tone || ""
    const renderKey = `${followHidden}|${paused}|${label}|${captionHidden}|${caption.text}|${part}|${detail}|${tone}|${asking}`
    if (renderKey !== this.lastDirectorRenderKey) {
      this.lastDirectorRenderKey = renderKey
      this.followButton.hidden = followHidden
      this.followButton.dataset.paused = paused ? "true" : "false"
      this.followLabel.textContent = label
      this.followButton.setAttribute("aria-label", label)
      this.positionFollowPill()
      this.caption.hidden = captionHidden
      this.caption.dataset.tone = tone
      this.captionText.textContent = caption.text
      this.captionPart.textContent = part
      this.captionPart.hidden = !part
      this.captionDetail.textContent = detail
      this.captionDetail.hidden = !detail
      this.captionDetailRow.hidden = !part && !detail
      this.captionStop.hidden = asking
    }
    this.persistDirector()
  },

  settled() {
    const loading = this.sceneLoad
    Promise.resolve(loading).then(() => {
      if (!this.viewer || loading !== this.sceneLoad || this.viewer.state.loading !== 0) return
      if ((this.viewer.state.error || !this.viewer.state.hasContent) && this.startupStatus) {
        this.startupStatus.textContent = this.viewer.state.error ? "Couldn't load the model" : "No model yet"
        if (!this.viewer.state.error) {
          const poster = this.el.querySelector("[data-studio-poster]")
          if (poster) poster.hidden = true
        }
      }
    })
  },

  // phx-update="ignore" still patches data-* attributes, so a new manifest URL
  // (or the first one, after the first scene render) and the server's render
  // state arrive here.
  updated() {
    const area = this.el.dataset.area || null
    const readOnly = !!area || this.el.dataset.readOnly === "true"
    if (this.replay?.active) this.replay.liveReadOnly = readOnly
    if (!this.replay?.active && this.viewer.readOnly !== readOnly) this.viewer.setReadOnly(readOnly)
    if (area !== this.area) {
      this.area = area
      if (area) this.viewer.sceneUrl = null
      else if (this.el.dataset.sceneUrl) this.load()
      else this.sceneLoad = this.displayScene({objects: []})
    } else if (!area && (this.el.dataset.sceneUrl || null) !== this.sceneUrl) this.load()
    this.directorScene()
    this.pins?.paint()
    this.syncPrinterFromDataset()
    this.viewer.setRendering(this.el.dataset.rendering === "true")
    this.viewer.setUndrawn(this.el.dataset.undrawn === "true")
  },

  // A reconnect mounts the page afresh, with the Texture, Colors and Curve split panels closed.
  // Strokes painted and not applied go back with Colors, which opens again with them.
  disconnected() {
    this.serverConnected = false
    this.pins?.disconnected()
    this.director?.stop()
    this.viewer?.setServerConnected(false)
  },

  reconnected() {
    this.serverConnected = true
    this.pins?.mount()
    this.viewer?.setServerConnected(true)
    const colors = this.viewer?.colors.edited() ? this.viewer.colors.payload() : null
    this.viewer?.setTexture({on: false})
    this.viewer?.setColor({on: false})
    this.viewer?.setCurveSplit({on: false})
    if (colors) this.pushServerEvent("color_open", {object: colors.object, strokes: colors.strokes})
  },

  displayScene(manifest) {
    return this.replay ? this.replay.live(manifest) : this.viewer.setScene(manifest)
  },

  displayLegacy(fallback) {
    return this.replay ? this.replay.legacy(fallback) : this.viewer.setLegacy(fallback)
  },

  async loadManifest(url, fallback) {
    const generation = this.loadGeneration
    try {
      const response = await fetch(url, {credentials: "same-origin"})
      if (!response.ok) throw new Error("Scene unavailable")
      const manifest = await response.json()
      if (this.viewer && generation === this.loadGeneration) return this.displayScene(manifest)
    } catch (error) {
      if (this.viewer && generation === this.loadGeneration) return this.displayLegacy(fallback)
    }
  },

  load() {
    const {sceneUrl, modelUrl, refUrl} = this.el.dataset
    this.sceneUrl = sceneUrl || null
    if (sceneUrl && this.prefetchedScene?.url === sceneUrl) {
      const generation = this.loadGeneration = (this.loadGeneration || 0) + 1
      this.sceneLoad = this.prefetchedScene.promise.then(manifest => {
        if (!this.viewer || generation !== this.loadGeneration) return
        if (!manifest) return this.loadManifest(sceneUrl, {modelUrl, refUrl})
        primePrefetchedMeshes(this.viewer, this.meshPrefetch, manifest)
        return this.displayScene(manifest)
      })
      this.prefetchedScene = null
      return this.sceneLoad
    }
    const generation = this.loadGeneration = (this.loadGeneration || 0) + 1
    if (sceneUrl) {
      // LiveView patches the URL before dispatching viewer:scene in the same turn.
      // Fetch only if the patch didn't carry the scene.
      this.sceneLoad = Promise.resolve().then(() => {
        if (this.viewer && !this.area && generation === this.loadGeneration) return this.loadManifest(sceneUrl, {modelUrl, refUrl})
      })
      return this.sceneLoad
    }
    this.sceneLoad = this.displayLegacy({modelUrl, refUrl})
    return this.sceneLoad
  },

  syncPrinterFromDataset() {
    const rawPrinter = this.el.dataset.printer
    const rawPrinters = this.el.dataset.printers
    const key = `${rawPrinter || ""}|${rawPrinters || ""}`
    if (!rawPrinter || key === this.printerDatasetKey) return
    this.printerDatasetKey = key
    try {
      const printer = JSON.parse(rawPrinter)
      const printers = rawPrinters ? JSON.parse(rawPrinters) : null
      this.viewer?.setPrinter(printer, printers)
    } catch {}
  },

  mountOptimisticStyle() {
    this.styleAbort = new AbortController()
    const options = {capture: true, signal: this.styleAbort.signal}
    const editable = () =>
      this.viewer && !this.area && !this.replay?.active && this.el.dataset.readOnly !== "true"
    document.addEventListener("click", event => {
      if (!editable()) return
      const swatch = event.target.closest?.('[phx-click="quick_color"][phx-value-id][phx-value-color]')
      if (swatch && !swatch.disabled) {
        const id = swatch.getAttribute("phx-value-id")
        const color = swatch.getAttribute("phx-value-color")
        if (id && /^#[0-9a-f]{6}$/i.test(color || "")) {
          this.viewer.patchStyle(id, {color: color.toLowerCase()})
        }
        return
      }
      const btn = event.target.closest?.('[phx-click="toggle_visible"][phx-value-id]')
      if (!btn || btn.disabled) return
      const id = btn.getAttribute("phx-value-id")
      const entry = this.viewer.objects.get(id)
      if (entry) this.viewer.patchStyle(id, {visible: !entry.row.visible})
    }, options)
    document.addEventListener("input", event => {
      if (!editable()) return
      const input = event.target
      const form = input.closest?.('form[phx-change="object_change"]')
      if (!form) return
      const id = form.querySelector('input[name="object_id"]')?.value
      if (!id) return
      if (input.name === "color" && /^#[0-9a-f]{6}$/i.test(input.value)) {
        this.viewer.patchStyle(id, {color: input.value.toLowerCase()})
      } else if (input.name === "name" && input.value.trim()) {
        this.viewer.patchStyle(id, {name: input.value.trim()})
      }
    }, options)
  },

  destroyed() {
    window.removeEventListener("clay:inspect", this.onInspect)
    window.removeEventListener("clay:texture-live", this.onTextureLive)
    window.removeEventListener("clay:curve-split-live", this.onSplitLive)
    this.el.removeEventListener?.("clay:seat", this.onSeatVolume)
    this.el.removeEventListener?.("clay:quick-add", this.onQuickAdd)
    this.el.removeEventListener?.("clay:snap-face", this.onSnapFaceStart)
    clearInterval(this.captionTimer)
    this.directorAbort?.abort()
    this.styleAbort?.abort()
    this.pins?.destroy()
    this.replay?.destroy()
    this.checks?.destroy()
    this.sheets?.destroy()
    this.director?.destroy()
    this.viewer?.destroy()
    this.viewer = null
  },
}

// Seed the existing resource cache with the early transfer. Keep original URLs
// as cache keys so later scene updates retain the normal invalidation behavior.
export function primePrefetchedMeshes(viewer, prefetch, manifest) {
  if (!prefetch) return
  for (const {url} of manifest.objects || []) {
    if (!url || viewer.objects.cache.has(url)) continue
    const bytes = prefetch.getMesh(url)
    if (!bytes) continue
    const source = bytes.finally(() => prefetch.meshes.delete(url))
    viewer.objects.resource(url, {source})
  }
}

// A field that takes text (used to guard keyboard shortcuts and detect active typing).
function isTextInput(el) {
  return !!el?.matches?.("textarea, select, [contenteditable], input:not([type=range]):not([type=checkbox]):not([type=radio]):not([type=button]):not([type=submit])")
}

function inTextInput() {
  return isTextInput(document.activeElement)
}

export const studioUrl = import.meta.url
export {Viewer}
