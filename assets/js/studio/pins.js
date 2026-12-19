import * as THREE from "three"
import {h, icon, textButton} from "../viewer/ui.js"
import {localAnchor} from "../viewer/view.js"

const status = {waiting: "The agent reads this at its next step", next: "Goes with your next message",
  received: "The agent has it", carried: "Sent with your message", dropped: "Not sent: you started a new conversation"}
const typing = target => target?.closest?.("input, textarea, select, [contenteditable]")

export class Pins {
  constructor({viewer, identity, send, upload, blocked = () => false, hold = () => {}}) {
    Object.assign(this, {viewer, identity, send, upload, blocked, hold})
    this.anchors = []; this.comments = new Map(); this.markers = []
    this.abort = new AbortController()
    const options = {signal: this.abort.signal}
    const dock = viewer.root.querySelector(".cv-dock")
    this.root = h("section", {id: "studio-pins", "aria-label": "Point to comment",
      style: dock ? "align-self:flex-start;max-width:100%" : "position:absolute;left:var(--k-gutter);bottom:calc(var(--cv-inset-b, 0px) + var(--k-tap) * 2 + var(--k-gutter));z-index:var(--k-z-canvas-chrome);max-width:calc(100% - var(--cv-inset-r, 0px) - var(--k-gutter) * 2)"})
    this.point = textButton("Point", {variant: "glass"})
    this.point.id = "studio-point"; this.point.setAttribute("aria-keyshortcuts", "P"); this.point.setAttribute("aria-pressed", "false")
    this.point.title = "Point at a part (P, Option-click or long press)"
    this.panel = h("div", {class: "k-glass-bar", hidden: true,
      style: "width:calc(var(--k-tap) * 7);max-width:100%;display:none;grid-auto-rows:max-content;align-items:stretch;touch-action:pan-y;max-height:min(calc(var(--k-tap) * 7), max(0px, calc(100dvh - var(--cv-inset-b, 0px) - var(--cv-inset-t, 0px) - var(--k-tap) * 2 - var(--k-gutter) * 2 - var(--pin-point-room, 0px))));overflow:auto;padding:var(--k-gap);border-radius:var(--k-r-panel);margin-top:var(--k-gap)"})
    if (dock) Object.assign(this.panel.style, {maxHeight: "100%", minHeight: "0", marginTop: "0", padding: "var(--studio-pin-padding, var(--k-gap))"})
    this.list = h("ol", {id: "pin-anchors", "aria-label": "Pinned parts"})
    this.input = h("input", {id: "pin-text", type: "text", maxlength: "1000", placeholder: "What should change?", "aria-label": "Pin comment"})
    this.inputWrap = h("div", {class: "k-input"}, [this.input])
    this.form = h("form", {id: "pin-crop-form", "phx-change": "pad_comment", "phx-auto-recover": "ignore", hidden: true})
    this.cropButton = textButton("Add crop", {variant: "plain"}); this.cropButton.id = "pin-add-crop"
    this.submit = textButton("Attach comment", {variant: "tinted"}); this.submit.id = "pin-submit"
    this.retry = textButton("Retry", {variant: "tinted"}); this.retry.id = "pin-retry"
    this.clear = textButton("Clear", {variant: "plain"}); this.clear.id = "pin-clear"
    this.message = h("p", {id: "pin-status", role: "status", "aria-live": "polite"})
    this.receipts = h("div", {id: "pin-receipts", "aria-live": "polite"})
    this.actions = h("div", {style: "display:flex;justify-content:space-between;gap:var(--k-gap)"}, [this.cropButton, this.clear])
    this.panel.append(this.list, this.inputWrap, this.form, this.actions, this.submit, this.retry, this.message, this.receipts)
    for (const button of [this.point, this.submit, this.retry, this.clear, this.cropButton]) button.classList.remove("k-btn-sm")
    this.root.append(this.point, this.panel)
    if (dock) dock.prepend(this.root)
    else viewer.root.append(this.root)
    this.point.addEventListener("click", () => this.toggle(), options)
    window.addEventListener("clay:point-toggle", () => this.toggle(), options)
    const bar = viewer.root.querySelector(".cv-bar")
    if (bar && viewer.root.closest(".shell")) {
      this.toolbarObserver = new MutationObserver(() => this.syncPoint())
      this.toolbarObserver.observe(bar, {childList: true})
      this.syncPoint()
    }
    this.input.addEventListener("input", () => {
      if (this.retryable && !this.uncertain) { this.clientID = null; this.retryable = false }
      this.save(); this.paint()
    }, options)
    this.input.addEventListener("keydown", e => {
      if (e.key === "Enter") { e.preventDefault(); if (this.retryable) this.retry.click(); else this.submitComment() }
    }, options)
    this.submit.addEventListener("click", () => this.submitComment(), options)
    this.retry.addEventListener("click", () => this.mount(() => this.submitComment()), options)
    this.clear.addEventListener("click", () => this.accepted(), options)
    this.cropButton.addEventListener("click", () => this.captureCrop(), options)
    const canvas = viewer.renderer.domElement
    window.addEventListener("keydown", e => {
      if (typing(e.target) || e.metaKey || e.ctrlKey || e.altKey || this.blocked()) return
      if (e.key.toLowerCase() === "p") { e.preventDefault(); e.stopImmediatePropagation(); this.toggle() }
      if (e.key === "Escape" && this.mode) { e.preventDefault(); this.toggle(false) }
    }, {...options, capture: true})
    canvas.addEventListener("pointerdown", e => {
      if (this.blocked() || e.button !== 0) return
      this.cancelPress()
      if (this.mode || e.altKey) {
        if (this.mode) { e.preventDefault(); e.stopImmediatePropagation() }
        this.hold()
        this.press = {id: e.pointerId, x: e.clientX, y: e.clientY, point: true}
      } else if (e.pointerType === "touch" && e.isPrimary) {
        this.press = {id: e.pointerId, x: e.clientX, y: e.clientY}
        this.longPress = setTimeout(() => {
          if (!this.press) return
          viewer.controls.stop(); this.hold()
          this.press.point = true; this.press.done = true
          this.add(e.clientX, e.clientY)
        }, 550)
      }
    }, {...options, capture: true})
    canvas.addEventListener("pointermove", e => {
      if (this.press?.id === e.pointerId && Math.hypot(e.clientX - this.press.x, e.clientY - this.press.y) > 8) this.cancelPress()
    }, {...options, capture: true})
    canvas.addEventListener("pointerup", e => {
      const press = this.press
      this.cancelPress()
      if (press?.id !== e.pointerId || !press.point) return
      e.preventDefault(); e.stopImmediatePropagation()
      viewer.controls.stop()
      if (!press.done) this.add(e.clientX, e.clientY)
      // A long press began as a navigation contact. Cancel that contact too.
      canvas.dispatchEvent(new PointerEvent("pointercancel", {pointerId: e.pointerId, pointerType: e.pointerType, bubbles: true}))
    }, {...options, capture: true})
    canvas.addEventListener("pointercancel", () => this.cancelPress(), options)
    canvas.addEventListener("click", e => { if (this.mode || e.altKey) { e.preventDefault(); e.stopImmediatePropagation() } }, {...options, capture: true})
    canvas.addEventListener("contextmenu", e => { if (this.anchors.length || this.mode) e.preventDefault() }, options)
    this.beforeFrame = viewer.stage.beforeFrame
    viewer.stage.beforeFrame = () => {
      this.beforeFrame?.()
      const feeds = viewer.stage.multicam?.round ? viewer.stage.visible : this.identity().feed_id
      if (feeds !== this.receiptFeeds) this.paint()
      else this.renderMarkers()
    }
  }

  update() {
    const project = this.identity().project_id
    if (project && project !== this.project) {
      this.project = project; this.key = `clay:pins:${project}`
      try {
        const saved = JSON.parse(sessionStorage.getItem(this.key))
        if (saved?.project === project && Array.isArray(saved.anchors)) {
          this.anchors = saved.anchors.slice(0, 8); this.input.value = saved.text || ""; this.crop = saved.crop
          this.clientID = saved.clientID; this.uncertain = saved.uncertain
        }
      } catch { /* Drafting works when storage is unavailable. */ }
      this.mount()
    }
    this.submit.textContent = this.identity().running ? "Send comment" : "Attach to next Send"
    this.paint()
  }

  mount(after = () => {}) {
    const clientID = this.clientID
    this.reconciling = true; this.paint()
    if (this.send("pad_comment", {_target: ["pin_mount"], pin_action: "mount", pin_client_id: clientID}, reply => {
      this.reconciling = false
      if (!Array.isArray(reply?.comments) || reply.error) {
        this.error(reply?.error || "Couldn't check this comment. Reconnect and Retry.")
        return this.paint()
      }
      this.configureUpload(reply.upload)
      for (const c of reply.comments || []) this.receive(c)
      if (clientID && this.clientID === clientID) {
        this.busy = false; this.uncertain = false; this.retryable = true
        this.error("No acceptance found. Retry to send this comment.")
        this.save()
        this.paint()
        after()
      }
      this.paint()
    }) === false) {
      this.reconciling = false; this.error("Reconnect before retrying this comment."); this.paint()
    }
  }

  configureUpload(config) {
    if (!config?.html) return
    const template = document.createElement("template"); template.innerHTML = config.html
    const incoming = template.content.querySelector("input")
    if (!incoming) return
    let input = this.form.querySelector("input")
    if (!input || input.id !== incoming.id) { this.form.replaceChildren(incoming); input = incoming }
    else for (const attr of incoming.attributes) input.setAttribute(attr.name, attr.value)
    input.dispatchEvent(new CustomEvent("phx:live-file:updated"))
    if (config.errors?.length) { this.uploading = false; this.error("Couldn't upload this crop. Try a smaller crop.") }
  }

  save() {
    try { sessionStorage.setItem(this.key, JSON.stringify({project: this.project, anchors: this.anchors,
      text: this.input.value, crop: this.crop, clientID: this.clientID, uncertain: this.uncertain})) } catch {}
  }

  syncPoint() {
    const point = this.viewer.root.querySelector("[data-tool=point]")
    const bar = this.viewer.root.closest(".shell") && this.viewer.root.querySelector(".cv-bar")
    const parent = !point && bar ? bar : this.root
    if (this.point.parentElement !== parent) parent.prepend(this.point)
    // In the shell's tool bar it wears the same look as Fit and Section.
    this.point.className = parent === bar ? "cv-btn k-tool shell-stage-tool" : "k-btn k-btn-glass"
    if (parent === bar && !this.point.querySelector("svg")) this.point.insertAdjacentHTML("afterbegin", icon("paper-airplane"))
    this.point.style.display = point ? "none" : ""
    this.root.hidden = (!!point || !!bar) && this.panel.hidden
    this.root.style.setProperty("--pin-point-room", point || bar ? "0px" : "var(--k-tap)")
    if (point) {
      point.setAttribute("aria-label", "Point at a part")
      point.setAttribute("aria-pressed", String(!!this.mode))
      point.setAttribute("aria-keyshortcuts", "P")
      point.title = this.point.title
    }
  }

  toggle(on = !this.mode) {
    if (this.blocked()) return
    this.mode = on; this.point.setAttribute("aria-pressed", String(on)); this.syncPoint()
    this.viewer.renderer.domElement.style.cursor = on ? "crosshair" : ""
    if (on) { this.hold(); this.viewer.renderer.domElement.focus({preventScroll: true}) }
    this.paint()
  }

  add(x, y) {
    if (this.blocked() || !this.project || this.anchors.length >= 8 || this.uncertain) return
    const hit = this.viewer.stage.pick(x, y, {ghosts: false})
    if (!hit?.normal || !hit.entry.row.h || !hit.entry.row.bbox) return this.error("Point at a rendered part first.")
    const feed = this.viewer.stage.multicam?.round ? hit.feed : this.identity().feed_id
    const anchor = {feed_id: feed, object_id: hit.entry.id, h: hit.entry.row.h,
      name: hit.entry.row.name || hit.entry.id, ...localAnchor(hit.entry, hit.point, hit.normal)}
    this.anchors.push(anchor); this.cropAt = {x, y}; this.clientID = null; this.crop = null; this.retryable = false
    this.save(); this.paint(); this.hold(); this.input.focus({preventScroll: true})
  }

  entry(anchor) {
    const stage = this.viewer.stage
    let feed
    if (stage.multicam?.round) feed = stage.tileView(anchor.feed_id)?.feed
    else if (anchor.feed_id === this.identity().feed_id) feed = this.viewer.view?.feed || stage.view.feed
    return feed?.objects.get(anchor.object_id)
  }

  stale(anchor) {
    if (!this.viewer.stage.multicam?.round && anchor.feed_id !== this.identity().feed_id) return false
    const row = this.entry(anchor)?.row
    return !row || row.h !== anchor.h || row.ghost || JSON.stringify(row.bbox?.min) !== JSON.stringify(anchor.box?.min) || JSON.stringify(row.bbox?.max) !== JSON.stringify(anchor.box?.max)
  }

  paint() {
    this.receiptFeeds = this.viewer.stage.multicam?.round ? this.viewer.stage.visible : this.identity().feed_id
    const feeds = Array.isArray(this.receiptFeeds) ? this.receiptFeeds : [this.receiptFeeds]
    const comments = [...this.comments.values()].filter(c => c.pin.anchors.some(a => feeds.includes(a.feed_id)))
    const open = this.mode || this.anchors.length || comments.length || this.input.value
    this.panel.hidden = !open
    this.panel.style.display = open ? "grid" : "none"
    this.root.hidden = !open && (this.point.parentElement !== this.root || this.point.style.display === "none")
    const composing = !!(this.mode || this.anchors.length || this.input.value || this.uncertain)
    for (const el of [this.inputWrap, this.actions, this.submit]) el.hidden = !composing
    this.list.hidden = !this.anchors.length
    this.message.hidden = !this.message.textContent
    this.list.replaceChildren(...this.anchors.map((a, i) => {
      const row = h("li", {text: `${a.name}${this.stale(a) ? " · Mesh changed, point again" : ""}`})
      const remove = textButton("Remove", {variant: "plain"}); remove.setAttribute("aria-label", `Remove point ${i + 1}`)
      remove.disabled = !!this.uncertain
      remove.onclick = () => { this.anchors.splice(i, 1); this.crop = null; this.clientID = null; this.retryable = false; this.save(); this.paint() }
      row.append(remove); return row
    }))
    this.input.disabled = !!this.uncertain
    this.submit.hidden = !composing || !!this.retryable || !!this.uncertain
    this.submit.disabled = this.busy || this.reconciling || this.uploading || this.uncertain || !this.anchors.length || this.anchors.some(a => this.stale(a))
    this.retry.hidden = !this.retryable && !this.uncertain
    this.retry.disabled = this.busy || this.reconciling || this.uploading || !this.anchors.length || this.anchors.some(a => this.stale(a))
    this.cropButton.disabled = this.uploading || this.uncertain || !this.cropAt || !this.form.querySelector("input")
    this.cropButton.textContent = this.uploading ? "Uploading crop…" : this.crop ? "Crop attached" : "Add crop"
    this.receipts.replaceChildren(...comments.filter((c, i, rows) => c.state !== "carried" && (["waiting", "next"].includes(c.state) || i >= rows.length - 8)).map(c => {
      const stale = c.pin.anchors.some(a => this.stale(a))
      return h("p", {"data-pin-receipt": c.id, text: `${c.pin.anchors.map(a => a.name).join(", ")}: ${c.text} · ${status[c.state] || "Waiting"}${stale ? " · Mesh changed" : ""}`})
    }))
    this.receipts.hidden = !this.receipts.childElementCount
    for (const el of this.panel.querySelectorAll("*")) el.style.touchAction = "pan-y"
    this.input.style.userSelect = "text"
    this.renderMarkers()
    this.viewer.requestRender()
  }

  async captureCrop() {
    if (!this.cropAt || this.blocked() || this.uploading) return
    const src = this.viewer.renderer.domElement, rect = src.getBoundingClientRect()
    const x = (this.cropAt.x - rect.left) * src.width / rect.width
    const y = (this.cropAt.y - rect.top) * src.height / rect.height
    this.viewer.renderFrame()
    const size = Math.min(512, src.width, src.height), canvas = document.createElement("canvas")
    canvas.width = canvas.height = size
    canvas.getContext("2d").drawImage(src, Math.max(0, Math.min(src.width - size, x - size / 2)), Math.max(0, Math.min(src.height - size, y - size / 2)), size, size, 0, 0, size, size)
    const blob = await new Promise(resolve => canvas.toBlob(resolve, "image/png"))
    if (!blob || blob.size > 1_048_576) return this.error("Couldn't make this crop. Try again.")
    this.uploading = true; this.paint()
    this.upload("pin_crop", [new File([blob], "pin.png", {type: "image/png"})])
  }

  cropResult(reply) {
    this.uploading = false
    if (reply.error) this.error(reply.error)
    else { this.crop = reply.crop; this.save() }
    this.paint()
  }

  submitComment() {
    if (this.submit.disabled || !this.input.value.trim()) return
    if (!this.clientID) this.clientID = crypto.randomUUID()
    const clientID = this.clientID
    this.busy = true; this.uncertain = true; this.retryable = false; this.save(); this.paint()
    this.message.textContent = "Sending comment…"
    const payload = {pin: {project_id: this.project, anchors: this.anchors, crop: this.crop, client_id: this.clientID}, comment: {text: this.input.value}}
    if (this.send("pad_comment", payload, reply => {
      if (this.clientID !== clientID) return
      this.busy = false
      if (reply?.comment?.id && reply.comment.pin?.client_id === clientID) return this.receive(reply.comment)
      if (reply?.sent === true) return this.accepted()
      if (reply?.error) this.uncertain = false
      this.retryable = true
      this.error(reply?.error || "Couldn't confirm this comment. Retry to check before sending again.")
      this.save(); this.paint()
    }) === false) { this.busy = false; this.uncertain = false; this.retryable = true; this.error("Reconnect before sending this comment."); this.save(); this.paint() }
  }

  accepted() {
    this.anchors = []; this.crop = null; this.clientID = null; this.input.value = ""
    this.uncertain = false; this.busy = false; this.retryable = false
    this.mode = false; this.point.setAttribute("aria-pressed", "false"); this.syncPoint(); this.viewer.renderer.domElement.style.cursor = ""
    this.message.textContent = ""
    this.save(); this.paint()
  }

  receive(comment) {
    if (!comment?.id || !comment.pin) return
    this.comments.set(comment.id, comment)
    if (comment.pin.client_id && comment.pin.client_id === this.clientID) {
      this.accepted()
    }
    this.paint()
  }

  disconnected() {
    this.busy = false
    if (this.uncertain) this.error("Check the conversation after reconnect. This comment may have arrived.")
    this.save(); this.paint()
  }

  renderMarkers() {
    this.markers.forEach(m => m.remove()); this.markers = []
    const anchors = [...this.anchors, ...[...this.comments.values()].filter(c => ["waiting", "next"].includes(c.state)).flatMap(c => c.pin.anchors)]
    for (const [i, a] of anchors.entries()) {
      if (this.stale(a)) continue
      const stage = this.viewer.stage, entry = this.entry(a)
      if (!entry) continue
      const view = stage.multicam?.round ? stage.tileView(a.feed_id) : stage.view
      if (!view || !stage.visible.includes(stage.multicam?.round ? a.feed_id : "main")) continue
      const point = new THREE.Vector3(...a.point).applyMatrix4(entry.group.matrixWorld).project(view.camera)
      if (point.z < -1 || point.z > 1 || Math.abs(point.x) > 1 || Math.abs(point.y) > 1) continue
      const rect = stage.renderer.domElement.getBoundingClientRect(), root = this.viewer.root.getBoundingClientRect()
      const x = view.rect.x + (point.x + 1) / 2 * view.rect.w
      const y = stage.height - view.rect.y - (point.y + 1) / 2 * view.rect.h
      const marker = textButton(String(i + 1), {variant: "tinted"}); marker.tabIndex = -1
      marker.classList.add("studio-pin-marker")
      marker.setAttribute("aria-label", `Point on ${a.name}`)
      marker.style.cssText = `position:absolute;left:${rect.left - root.left + x * rect.width / stage.width}px;top:${rect.top - root.top + y * rect.height / stage.height}px;translate:-50% -50%;z-index:var(--k-z-canvas-chrome)`
      if (this.mode) marker.style.pointerEvents = "none"
      marker.onclick = () => this.input.focus({preventScroll: true})
      this.viewer.root.append(marker); this.markers.push(marker)
    }
  }

  error(text) { this.message.textContent = text; this.message.hidden = false }
  cancelPress() { clearTimeout(this.longPress); this.press = null }
  destroy() {
    this.save(); this.cancelPress(); this.abort.abort(); this.toolbarObserver?.disconnect(); this.point.remove(); this.root.remove(); this.markers.forEach(m => m.remove())
    this.viewer.stage.beforeFrame = this.beforeFrame
  }
}
