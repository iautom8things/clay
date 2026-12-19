// A raw recorder for the camera navigation traces (spec §4.4): every wheel, Safari gesture,
// pointer and key event over a canvas-sized area, as the browser delivered it, downloaded
// as JSON for wheel-traces/ (mice, trackpads) or touch-traces/ (phones). It shows no
// verdict; nav-check's trace-replay scenarios replay the traces in a browser and judge them.
//
//   assets/viewer-test/build.sh && python3 assets/viewer-test/serve.py 8765
//   open http://<this Mac>:8765/nav-trace.html, on the Mac or on the iPhone
//
// A trace is {version, kind, label, expect, browserZoom, devicePixelRatio, userAgent,
// platform, pointer, area: {width, height}, recordedAt, events}. Each event has t (ms
// since the recording started, from event.timeStamp), its type, and clientX and clientY
// relative to the area's corner; replay scales them to the canvas. `expect` names the
// gesture a touch trace records, as nav-check's trace-replay/touch reads it.

const area = document.getElementById("trace-area")
const label = document.getElementById("trace-label")
const expect = document.getElementById("trace-expect")
const zoom = document.getElementById("trace-zoom")
const count = document.getElementById("trace-count")

let events = []
let t0 = null
let dpr = devicePixelRatio

const mods = e => ({ctrlKey: e.ctrlKey, shiftKey: e.shiftKey, metaKey: e.metaKey, altKey: e.altKey})
const at = e => {
  const r = area.getBoundingClientRect()
  return {clientX: e.clientX - r.left, clientY: e.clientY - r.top}
}
const record = (e, fields) => {
  if (t0 === null) [t0, dpr] = [e.timeStamp, devicePixelRatio]
  events.push({t: Math.round((e.timeStamp - t0) * 1000) / 1000, type: e.type, ...fields})
  count.textContent = `${events.length} events, ${(events[events.length - 1].t / 1000).toFixed(1)} s`
}

// Wheel: deltaMode first, since some browsers change the unit by which property is read first.
area.addEventListener(
  "wheel",
  e => {
    const deltaMode = e.deltaMode
    const out = {deltaMode, deltaX: e.deltaX, deltaY: e.deltaY, deltaZ: e.deltaZ, ...at(e), ...mods(e)}
    for (const k of ["wheelDeltaX", "wheelDeltaY", "wheelDelta", "webkitDirectionInvertedFromDevice"]) if (e[k] !== undefined) out[k] = e[k]
    e.preventDefault()
    record(e, out)
  },
  {passive: false},
)

// Desktop Safari's trackpad pinch and rotate, and iOS's copy of two-finger touches.
for (const type of ["gesturestart", "gesturechange", "gestureend"]) {
  area.addEventListener(type, e => {
    e.preventDefault()
    record(e, {scale: e.scale, rotation: e.rotation, ...at(e), ...mods(e)})
  })
}

for (const type of ["pointerdown", "pointermove", "pointerup", "pointercancel"]) {
  area.addEventListener(type, e => {
    if (type === "pointerdown") area.setPointerCapture?.(e.pointerId)
    const out = {pointerId: e.pointerId, pointerType: e.pointerType, isPrimary: e.isPrimary, button: e.button, buttons: e.buttons, ...at(e), width: e.width, height: e.height, pressure: e.pressure, ...mods(e)}
    // How many raw moves the browser folded into this one.
    if (type === "pointermove" && e.getCoalescedEvents) out.coalesced = e.getCoalescedEvents().length
    record(e, out)
  })
}

// The Mac's Ctrl+click arrives as a context menu; back and forward buttons as auxclick.
for (const type of ["contextmenu", "auxclick"]) {
  area.addEventListener(type, e => {
    e.preventDefault()
    record(e, {button: e.button, ...at(e), ...mods(e)})
  })
}

// Modifiers held for Shift-scroll, Mod-scroll or a pinch, anywhere but the bar's fields.
// Other keys stay out: a trace goes into the public repo.
const MODIFIERS = new Set(["Shift", "Control", "Meta", "Alt"])
for (const type of ["keydown", "keyup"]) {
  window.addEventListener(type, e => {
    if (e.target.closest?.("#bar") || !MODIFIERS.has(e.key)) return
    record(e, {key: e.key, code: e.code, repeat: e.repeat, ...mods(e)})
  })
}

document.getElementById("trace-clear").addEventListener("click", () => {
  ;[events, t0] = [[], null]
  count.textContent = "0 events"
})

document.getElementById("trace-download").addEventListener("click", () => {
  const r = area.getBoundingClientRect()
  const kind = events.some(e => e.pointerType === "touch") ? "touch" : "wheel"
  const trace = {
    version: 1,
    kind,
    label: label.value.trim(),
    expect: expect.value || null,
    browserZoom: Number(zoom.value),
    devicePixelRatio: dpr,
    ...(devicePixelRatio !== dpr ? {devicePixelRatioAtEnd: devicePixelRatio} : {}),
    userAgent: navigator.userAgent,
    platform: navigator.platform,
    pointer: {coarse: matchMedia("(pointer: coarse)").matches, fine: matchMedia("(pointer: fine)").matches},
    area: {width: Math.round(r.width), height: Math.round(r.height)},
    recordedAt: new Date().toISOString(),
    events,
  }
  const slug = (trace.label || trace.expect || "trace").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "")
  const a = document.createElement("a")
  a.href = URL.createObjectURL(new Blob([JSON.stringify(trace)], {type: "application/json"}))
  a.download = `${kind}-${slug}-${trace.recordedAt.slice(0, 19).replace("T", "-").replace(/:/g, "")}.json`
  a.click()
  setTimeout(() => URL.revokeObjectURL(a.href), 1000)
})
