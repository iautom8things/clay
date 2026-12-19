// Resolve System once for CSS, the viewer and browser chrome. A preference remains
// separate from its resolved theme so an open panel follows live system changes.
const themeQuery = window.matchMedia("(prefers-color-scheme: dark)")
function storedTheme() {
  try { return localStorage.getItem("phx:theme") } catch { return null }
}
function setTheme(preference, persist = true) {
  preference = ["light", "dark"].includes(preference) ? preference : "system"
  if (persist) {
    try {
      if (preference === "system") localStorage.removeItem("phx:theme")
      else localStorage.setItem("phx:theme", preference)
    } catch { /* Appearance still works when browser storage is unavailable. */ }
  }
  const root = document.documentElement
  root.dataset.themePreference = preference
  root.dataset.theme = preference === "system" ? (themeQuery.matches ? "dark" : "light") : preference
  const canvas = getComputedStyle(root).getPropertyValue("--k-canvas").trim()
  document.querySelectorAll("meta[name=theme-color]").forEach(meta => { meta.content = canvas })
  window.dispatchEvent(new CustomEvent("clay:theme", {detail: {preference, theme: root.dataset.theme}}))
}
setTheme(storedTheme(), false)
themeQuery.addEventListener("change", () => {
  if (document.documentElement.dataset.themePreference === "system") setTheme("system", false)
})
window.addEventListener("storage", e => {
  if (e.key === "phx:theme" || e.key === null) setTheme(storedTheme(), false)
})
window.addEventListener("phx:set-theme", e => setTheme(e.target.dataset.phxTheme))

// Start the manifest and mesh transfers from the dead render, before socket join.
// A manifest is reused only for its exact URL; navigation aborts owned transfers.
function clayPrefetchScene(el, {fetcher = fetch, signal} = {}) {
  const url = el.dataset.sceneUrl
  if (!url || el.dataset.area) return null
  const meshes = new Map()
  const getMesh = meshUrl => {
    if (!/\.stl(?:[?#]|$)/i.test(meshUrl)) return null
    if (!meshes.has(meshUrl)) meshes.set(meshUrl,
      fetcher(meshUrl, {cache: "force-cache", signal}).then(response => {
        if (!response.ok) throw new Error(`HTTP ${response.status}`)
        return response.arrayBuffer()
      }).catch(() => null),
    )
    return meshes.get(meshUrl)
  }
  const promise = fetcher(url, {cache: "no-store", signal}).then(async response => {
    if (!response.ok) throw new Error(`HTTP ${response.status}`)
    const manifest = await response.json()
    for (const object of manifest.objects || []) {
      if (object.url) getMesh(object.url)
    }
    return manifest
  }).catch(() => null)
  return {url, promise, meshes, getMesh}
}

// A prior print-in, another revision or a different frame size can't stand
// in for the fitted Main camera. Keep the same key for lookups and captures.
function clayPosterSlot(el) {
  return `clay:poster:${el.dataset.project}:${document.documentElement.dataset.theme}`
}

function clayPosterKey(el) {
  const {project, sceneUrl, modelUrl, refUrl, area} = el.dataset
  if (area || el.dataset.agentRunning || !project || !(sceneUrl || modelUrl || refUrl)) return null
  return JSON.stringify([clayPosterSlot(el), innerWidth, innerHeight, sceneUrl, modelUrl, refUrl])
}

function clayPrepareStudio(el) {
  const controller = new AbortController()
  const scene = clayPrefetchScene(el, {signal: controller.signal})
  const owner = {el, controller, scene, posterKey: () => clayPosterKey(el), slot: () => clayPosterSlot(el)}
  const key = owner.posterKey()
  const img = el.querySelector("[data-studio-poster]")
  if (!key || !img) return owner
  try {
    const cached = JSON.parse(localStorage.getItem(owner.slot()))
    if (cached?.key !== key || !/^data:image\/(webp|png);base64,/.test(cached.image)) return owner
    const discard = () => {
      img.hidden = true
      owner.poster = null
      if (window.__clayPerf) window.__clayPerf.poster = "absent"
      owner.stopPoster()
    }
    const check = () => { if (key !== owner.posterKey()) discard() }
    const observer = new MutationObserver(check)
    observer.observe(document.documentElement, {attributes: true, attributeFilter: ["data-theme"]})
    observer.observe(el, {attributes: true, attributeFilter: ["data-scene-url", "data-model-url", "data-ref-url", "data-area", "data-agent-running"]})
    window.addEventListener("resize", check)
    owner.stopPoster = () => {
      observer.disconnect()
      window.removeEventListener("resize", check)
      img.onload = img.onerror = null
      img.hidden = true
      img.removeAttribute("src")
      owner.stopPoster = null
    }
    img.onerror = discard
    img.onload = () => {
      if (!img.isConnected || key !== owner.posterKey()) return discard()
      owner.poster = key
      if (window.__clayPerf) window.__clayPerf.poster = "present"
    }
    img.hidden = false
    img.src = cached.image
  } catch { /* The backdrop still works without storage. */ }
  return owner
}

// Start transfers before importing the Phoenix shell. No 3D code loads here.
const el = document.querySelector('[phx-hook="ModelViewer"]')
const initial = el ? clayPrepareStudio(el) : null

// Keep the client setup here so service-mode transport changes share the same entry.
import("./studio_loader.js").then(shell => {
const {LiveSocket, Socket, colocatedHooks, ModelViewer, AreaSwitcher, Turnstile, uploaders, areaHold, StudioShell, StudioCommands} = shell
const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket("/live", Socket, {
  timeout: 30000,
  longPollFallbackMs: document.querySelector("[data-longpoll-fallback]") ? 2500 : undefined,
  // Minutes east of UTC, so hosted Clay shows times on the viewer's clock (ClayWeb.LocalTime).
  params: () => ({_csrf_token: csrfToken, tz_offset: -new Date().getTimezoneOffset(), area_hold: areaHold()}),
  hooks: {...colocatedHooks, ModelViewer, AreaSwitcher, Turnstile, StudioShell, StudioCommands},
  uploaders,
})
shell.boot(liveSocket, initial, clayPrepareStudio)
}, error => {
  const status = el?.querySelector("[data-studio-progress]")
  if (!status) throw error
  initial.controller.abort()
  initial.stopPoster?.()
  status.textContent = "Couldn't connect to Clay. Reload to try again."
  console.error("Clay couldn't load the project controls", error)
})
