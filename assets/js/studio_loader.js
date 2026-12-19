// Keep this module free of 3D imports. LiveView can push before Studio finishes loading.
export const viewerEvents = [
  "scene", "select", "camera", "t", "model", "ref", "guide", "texture",
  "plates", "color", "curve_split", "show", "notice",
].map(name => `viewer:${name}`).concat(["studio:state", "studio:cues"])

export function lazyHook(importHook, events, prepare = () => ({})) {
  return {
    mounted() {
      this.pendingStudio = []
      this.studioHandlers = new Map()
      this.studioGone = false
      const prepared = prepare(this)
      for (const event of events) this.handleEvent(event, payload => {
        if (this.studioGone) return
        if (this.studio) this.studioHandlers.get(event)?.(payload)
        else this.pendingStudio.push([event, payload])
      })
      this.studioReady = Promise.resolve().then(importHook).then(hook => {
        if (this.studioGone) return
        this.studioHook = hook
        const context = Object.assign(Object.create(this), hook, prepared, {
          handleEvent: (event, callback) => this.studioHandlers.set(event, callback),
        })
        this.studio = context
        hook.mounted.call(context)
        // The perf harness and existing callers inspect the LiveView hook's viewer.
        this.viewer = context.viewer
        for (const [event, payload] of this.pendingStudio) {
          if (this.studioGone) break
          if (event === "updated" || event === "disconnected" || event === "reconnected") hook[event]?.call(context)
          else this.studioHandlers.get(event)?.(payload)
        }
        this.pendingStudio = []
      }).catch(error => {
        if (this.studioGone) return
        this.studioHook?.destroyed?.call(this.studio)
        this.studio = null
        this.viewer = null
        this.pendingStudio = []
        prepared.failed?.(error)
      })
    },
    updated() {
      if (this.studio) this.studioHook.updated?.call(this.studio)
      else this.pendingStudio.push(["updated"])
    },
    disconnected() {
      if (this.studio) this.studioHook.disconnected?.call(this.studio)
      else this.pendingStudio.push(["disconnected"])
    },
    reconnected() {
      if (this.studio) this.studioHook.reconnected?.call(this.studio)
      else this.pendingStudio.push(["reconnected"])
    },
    destroyed() {
      this.studioGone = true
      this.pendingStudio = []
      this.cancelStudio?.()
      this.studioHook?.destroyed?.call(this.studio)
      this.studio = null
      this.viewer = null
    },
  }
}

let startStudio, early = null

export function prepareStudio() {
  const el = document.querySelector('[phx-hook="ModelViewer"]')
  if (!el || el.dataset.studioClaimed) return
  if (early?.el !== el) {
    early?.controller.abort()
    early?.stopPoster?.()
    early = startStudio(el)
  }
}

function prepare(hook) {
  const el = hook.el
  if (early?.el !== el) prepareStudio()
  const owned = early
  early = null
  el.dataset.studioClaimed = "true"
  hook.cancelStudio = () => {
    owned?.controller.abort()
    owned?.stopPoster?.()
    hook.olderButton?.remove()
    document.removeEventListener("phx:update", hook.placeOlderButton)
  }
  window.__clayPerf.controls_ms = performance.now()
  const status = el.querySelector("[data-studio-progress]")
  if (status) status.textContent = "Loading model…"
  hook.placeOlderButton = () => {
    if (hook.olderButton && !hook.olderButton.isConnected && !hook.studioGone) {
      document.getElementById("chat")?.prepend(hook.olderButton)
    }
  }
  document.addEventListener("phx:update", hook.placeOlderButton)
  hook.handleEvent("chat:page", ({older}) => {
    const chat = document.getElementById("chat")
    if (!hook.olderButton && chat) {
      hook.olderButton = document.getElementById("studio-older-template")?.content.firstElementChild.cloneNode(true)
      if (hook.olderButton) {
        hook.placeOlderButton()
        hook.olderButton.addEventListener("click", () => {
          const button = hook.olderButton
          if (button.disabled || !window.liveSocket?.main?.isConnected()) return
          button.disabled = true
          button.setAttribute("aria-busy", "true")
          const height = chat.scrollHeight, top = chat.scrollTop
          hook.pushEvent("chat_older", {}, () => requestAnimationFrame(() => {
            if (!hook.studioGone) chat.scrollTop = top + chat.scrollHeight - height
          }))
        })
      }
    }
    if (hook.olderButton) {
      hook.olderButton.hidden = !older
      hook.olderButton.disabled = false
      hook.olderButton.removeAttribute("aria-busy")
    }
  })
  return {
    prefetchedScene: owned?.scene,
    meshPrefetch: owned?.scene,
    startupStatus: status,
    hasPoster: () => !!owned?.poster && owned.poster === owned.posterKey(),
    firstFrame() {
      if (hook.studioGone) return
      window.__clayPerf.first_content_ms ??= performance.now()
      owned?.stopPoster?.()
      el.querySelector("[data-studio-startup]")?.remove()
    },
    savePoster(viewer) {
      // Capture only this project's Main view and the current theme. Storage is bounded.
      if (hook.studioGone || !owned) return
      if (viewer.state.rendering || viewer.manifest?.rendering || viewer.tween || !viewer.fitted ||
          viewer.stage.visible?.some(id => id !== "main")) return false
      const key = owned.posterKey()
      if (!key || key === owned.poster || (el.dataset.sceneUrl && !viewer.manifest)) return
      if (el.closest(".shell[data-collapsed]") ||
          document.querySelector("#project-sheet-panel:not([data-detent=medium])")) return false
      try {
        const source = viewer.renderer.domElement
        const canvas = document.createElement("canvas")
        const scale = Math.min(1, 1280 / Math.max(source.width, source.height))
        canvas.width = Math.round(source.width * scale)
        canvas.height = Math.round(source.height * scale)
        canvas.getContext("2d").drawImage(source, 0, 0, canvas.width, canvas.height)
        // Encode off the draw path. Safari can fall back to a much larger PNG.
        canvas.toBlob(blob => {
          if (!blob || blob.size > 300_000 || hook.studioGone) return
          const reader = new FileReader()
          reader.onload = () => {
            if (hook.studioGone || key !== owned.posterKey()) return
            try {
              const slot = owned.slot()
              const keys = Object.keys(localStorage).filter(k => k.startsWith("clay:poster:") && k !== slot)
              for (const stale of keys.slice(0, Math.max(0, keys.length - 9))) localStorage.removeItem(stale)
              localStorage.setItem(slot, JSON.stringify({key, image: reader.result}))
            } catch { /* Storage is optional. */ }
          }
          reader.readAsDataURL(blob)
        }, "image/webp", 0.8)
      } catch { /* Snapshot/storage failure keeps the backdrop on the next visit. */ }
    },
    failed() {
      if (status) status.textContent = "Couldn't load the model. Reload to try again."
    },
  }
}

export const ModelViewer = lazyHook(
  () => import("./viewer/index.js").then(module => {
    window.__clayPerf.required_js_urls = [...new Set([
      module.studioUrl,
      ...performance.getEntriesByType("resource").map(r => r.name).filter(url => /\/assets\/js\/studio\/(?!studio_loader-).*\.js$/.test(url)),
    ])]
    return module.ModelViewer
  }), viewerEvents, prepare,
)

// This dev entry remains a classic script. Its own dynamic imports stay off normal routes.
export const Sketch = lazyHook(async () => {
  await import(/* @vite-ignore */ "/assets/js/sketch_page.js")
  return window.claySketchHook()
}, ["sketch:template"])

// Shell bootstrap. The classic entry dynamically imports this ESM shell.
import "phoenix_html"
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as generatedHooks} from "phoenix-colocated/clay"
import topbar from "../vendor/topbar"
import {initReplays} from "./replay"
import {Turnstile} from "./turnstile"
import {AreaSwitcher, areaHold} from "./area_switcher"
import {uploaders} from "./uploads"
import {guardSubmits} from "./composer_delivery"
import {selectBeforePush} from "./press_feedback"
export {StudioShell} from "./studio/shell.js"
export {StudioCommands} from "./studio/commands.js"

export {Socket, LiveSocket, AreaSwitcher, Turnstile, uploaders, areaHold}
export const colocatedHooks = {...generatedHooks, Sketch}

export function boot(liveSocket, initial, prepareInitial) {
  early = initial
  startStudio = prepareInitial

  window.addEventListener("k:select", selectBeforePush)

  initReplays()

  // Static imports have loaded before this shell executes, while Studio has not.
  const bootstrap = document.querySelector('script[src*="/assets/js/app"]')?.src
  window.__clayPerf = {
    poster: initial?.poster ? "present" : "absent", index_viewer_bytes: 0,
    shell_js_urls: [...new Set([
      bootstrap, import.meta.url,
      ...performance.getEntriesByType("resource").map(r => r.name)
        .filter(url => /\/assets\/js\/.*\.js(?:\?|$)/.test(url)),
    ].filter(Boolean))],
  }
  prepareStudio()
  window.addEventListener("phx:page-loading-stop", prepareStudio)
  window.addEventListener("phx:page-loading-start", ({detail}) => {
    if (detail.kind === "redirect" && early) {
      early.controller.abort()
      early.stopPoster?.()
      early = null
    }
  })


  guardSubmits(liveSocket)

  // iOS only fires :active on elements when the document has a touch listener; Kiln's press
  // states (scale and fill on :active) depend on it.
  document.addEventListener("touchstart", () => {}, {passive: true})

  // A suggestion chip replaces the make field's text. Setting the value attribute (JS.set_attribute)
  // stops changing an input once someone has typed in it, so this sets the property.
  window.addEventListener("clay:fill", ({target, detail}) => {
    target.value = detail.value
    target.focus()
    target.setSelectionRange(target.value.length, target.value.length)
  })

  // Show progress bar on live navigation and form submits
  // The bar is the tint (tokens.css); no shadow, as Kiln has no glow on chrome.
  const tint = getComputedStyle(document.documentElement).getPropertyValue("--k-tint").trim() || "#BF5425"
  topbar.config({barColors: {0: tint}, shadowBlur: 0, barThickness: 2})
  window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
  window.addEventListener("phx:page-loading-stop", _info => {
    topbar.hide()
    if (liveSocket.main?.isConnected()) window.__clayPerf.controls_ms ??= performance.now()
  })

  // connect if there are any LiveViews on the page
  liveSocket.connect()

  // expose liveSocket on window for web console debug logs and latency simulation:
  // >> liveSocket.enableDebug()
  // >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
  // >> liveSocket.disableLatencySim()
  window.liveSocket = liveSocket

  // The lines below enable quality of life phoenix_live_reload
  // development features:
  //
  //     1. stream server logs to the browser console
  //     2. click on elements to jump to their definitions in your code editor
  //
  if (process.env.NODE_ENV === "development") {
    window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
      // Enable server log streaming to client.
      // Disable with reloader.disableServerLogs()
      reloader.enableServerLogs()

      // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
      //
      //   * click with "c" key pressed to open at caller location
      //   * click with "d" key pressed to open at function component definition location
      let keyDown
      window.addEventListener("keydown", e => keyDown = e.key)
      window.addEventListener("keyup", _e => keyDown = null)
      window.addEventListener("click", e => {
        if(keyDown === "c"){
          e.preventDefault()
          e.stopImmediatePropagation()
          reloader.openEditorAtCaller(e.target)
        } else if(keyDown === "d"){
          e.preventDefault()
          e.stopImmediatePropagation()
          reloader.openEditorAtDef(e.target)
        }
      }, true)

      window.liveReloader = reloader
    })
  }
}
