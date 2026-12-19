import {POPULAR_FILAMENTS} from "./bed_volume.js"

// The viewer's chrome (DESIGN.md 5.6, 7.8): the tool rail on a phone and the toolbar on
// a desktop, their popovers, the mode bars, the selection bar, the ambient chips, the axis
// gizmo, name tags and the measure pill. It reuses the component library's classes
// (k-glass-bar, k-tool, k-seg, k-btn) so canvas chrome and HEEx chrome look the same;
// the cv-* rules in assets/css/viewer.css place and finish it.

import {buildViewCube} from "./view_cube.js"

// Kiln and Heroicons paths live in a cached SVG sprite, outside the JavaScript parser.
export function icon(name) {
  const solid = name === "play" || name === "pause"
  const size = solid ? 20 : 24
  const paint = solid ? 'fill="currentColor"' : 'fill="none" stroke="currentColor" stroke-width="1.5"'
  return `<svg class="cv-glyph" viewBox="0 0 ${size} ${size}" ${paint} aria-hidden="true"><use href="/images/viewer-glyphs-c73b2759baa9.svg#${name}"/></svg>`
}

// Every tool, by id. `toggle` tools carry aria-pressed; `display` ones press gray, not tint.
const TOOLS = {
  point: {icon: "paper-airplane", label: "Point", key: "P", toggle: true},
  fit: {icon: "k-fit", label: "Fit", key: "F"},
  view: {icon: "cube", label: "Views", toggle: true},
  send: {icon: "paper-airplane", label: "Send view to Talk"},
  move: {icon: "k-move", label: "Move", key: "G", toggle: true},
  rotate: {icon: "k-rotate", label: "Rotate", key: "R", toggle: true},
  scale: {icon: "k-scale", label: "Scale / Morph", key: "S", toggle: true},
  arrange: {icon: "k-arrange", label: "Auto-arrange on bed", key: "A"},
  hide: {icon: "eye-slash", label: "Hide"},
  isolate: {icon: "k-isolate", label: "Isolate", toggle: true},
  surface: {icon: "paint-brush", label: "Select surface", toggle: true},
  colors: {icon: "k-bucket", label: "Colors", key: "C", toggle: true},
  split: {icon: "scissors", label: "Curve split", key: "K", toggle: true},
  section: {icon: "k-section", label: "Section", key: "S", toggle: true},
  explode: {icon: "k-explode", label: "Explode", key: "X", toggle: true},
  measure: {icon: "k-measure", label: "Measure", key: "M", toggle: true},
  motion: {icon: "k-motion", label: "Motion", toggle: true},
  bed: {icon: "k-bed", label: "Printer bed volume", key: "B", toggle: true, display: true},
  labels: {icon: "bookmark", label: "Labels", key: "L", toggle: true, display: true},
  dims: {icon: "k-dims", label: "3D dimensions", key: "D", toggle: true, display: true},
  wire: {icon: "cube-transparent", label: "Wireframe", toggle: true, display: true},
  ref: {icon: "photo", label: "Reference", toggle: true, display: true},
  photo: {icon: "swatch", label: "Photo", toggle: true, display: true},
  full: {icon: "arrows-pointing-out", label: "Full screen", toggle: true},
  commands: {icon: null, label: "Commands", key: "⌘K"},
  more: {icon: "ellipsis-horizontal", label: "More", toggle: true},
}

// Priority order when nothing is selected: the rail takes the head, More the rest.
const PRIORITY = ["point", "fit", "view", "bed", "arrange", "section", "explode", "measure", "motion", "labels", "dims", "wire", "ref", "photo", "full", "send"]
const SELECTED = ["move", "rotate", "scale", "hide", "isolate"]
// The desktop toolbar's groups, in order, separated by hairlines.
const GROUPS = [["point", "fit", "view"], ["move", "rotate", "scale", "arrange", "hide", "isolate", "surface", "colors", "split"], ["section", "explode", "measure", "motion"], ["bed", "labels", "dims", "wire", "ref", "photo"], ["full"]]
// The CAD toolbar inside the studio shell on desktop: grouped, discoverable, with ⌘K.
const SHELL_CAD_GROUPS = [["point", "fit", "view"], ["move", "rotate", "scale", "arrange"], ["measure", "section", "explode", "motion"], ["colors", "split", "bed", "labels", "dims", "wire"], ["commands"]]
const SHELL_NEED_SELECTION = new Set(["move", "rotate", "scale", "colors", "split"])
// What Colors turns off while a part is being painted (coloring.js BLOCKED), and Curve split
// while one is being cut (curve_split.js BLOCKED).
const COLOR_BLOCKED = ["move", "rotate", "scale", "arrange", "measure", "surface", "hide"]
const SPLIT_BLOCKED = ["move", "rotate", "scale", "arrange", "measure", "surface", "hide", "colors"]

// The Views menu, in the order of their keys (bare digits, as in PrusaSlicer; Z fits the
// selection). Bottom, back and left are keys only, so the menu stays short on a phone.
const VIEWS = [
  ["iso", "Iso", "0"],
  ["top", "Top", "1"],
  ["front", "Front", "3"],
  ["right", "Right", "6"],
  ["focus", "Selected", "Z"],
]

const BTN = 44
// Range thumb diameter, as .k-range draws it: pointer positions map to values through it.
const THUMB = 28
// How close (px) a touch lands to a detent (a motion keyframe) to snap to it; a finger
// already sliding snaps from nearer, or corners would hold it up half the track.
const DETENT_PRESS = 10
const DETENT_SLIDE = 5

export function h(tag, attrs = {}, children = []) {
  const el = document.createElement(tag)
  for (const [k, v] of Object.entries(attrs)) {
    if (v == null || v === false) continue
    if (k === "class") el.className = v
    else if (k === "text") el.textContent = v
    else if (k === "html") el.innerHTML = v
    else el.setAttribute(k, v)
  }
  for (const child of children) if (child != null) el.append(child)
  return el
}

// A text button from the library's set: variant is one of filled, gray, plain, glass.
export function textButton(label, {variant = "plain", glyph = null, cls = ""} = {}) {
  const b = h("button", {type: "button", class: `k-btn k-btn-sm k-btn-${variant} ${cls}`})
  if (glyph) b.insertAdjacentHTML("beforeend", icon(glyph))
  b.append(label)
  return b
}

export function iconButton(name, label, cls = "k-icon-btn-plain") {
  return h("button", {type: "button", class: `cv-icon k-icon-btn ${cls}`, "aria-label": label, html: icon(name)})
}

// A rail or toolbar button: the icon, and on a desktop pointer a tooltip with the shortcut.
function toolButton(id) {
  const t = TOOLS[id]
  const b = h("button", {type: "button", class: "cv-btn k-tool", "data-tool": id, "aria-label": t.label, "aria-keyshortcuts": t.key})
  if (["send", "hide", "move", "rotate", "scale", "arrange", "move-done", "surface", "colors", "split"].includes(id)) b.dataset.serverAction = ""
  if (t.display) b.dataset.display = ""
  if (id === "commands") {
    b.classList.add("cv-cmd-chip")
    b.append(h("kbd", {class: "k-kbd", text: "⌘K"}))
  } else {
    b.innerHTML = icon(t.icon)
  }
  const tip = h("span", {class: "k-tip", "aria-hidden": "true"}, [t.label])
  if (t.key) tip.append(h("kbd", {class: "k-kbd", text: t.key}))
  b.append(tip)
  return b
}

// The same tool in the More grid: icon over its name.
function gridButton(id) {
  const t = TOOLS[id]
  const b = h("button", {type: "button", class: "cv-btn k-tool k-tool-labeled", "data-tool": id})
  if (["send", "hide", "move", "rotate", "scale", "arrange", "move-done", "surface", "colors", "split"].includes(id)) b.dataset.serverAction = ""
  if (t.display) b.dataset.display = ""
  b.innerHTML = icon(t.icon)
  b.append(h("span", {text: t.label}))
  return b
}

// A Views menu row: its name, and on a desktop pointer its key in a kbd chip.
function menuItem(label, key, shortcut = key) {
  return h("button", {type: "button", class: "cv-menu-item", role: "menuitem", "aria-keyshortcuts": shortcut}, [h("span", {text: label}), h("kbd", {class: "k-kbd", text: key})])
}

function setGlyph(btn, name, label) {
  if (btn.dataset.glyph === name) return
  btn.dataset.glyph = name
  btn.querySelector(".cv-glyph")?.remove()
  btn.insertAdjacentHTML("afterbegin", icon(name))
  if (label) {
    btn.setAttribute("aria-label", label)
    const tip = btn.querySelector(".k-tip, span")
    if (tip?.firstChild?.nodeType === 3) tip.firstChild.textContent = label
  }
}

// The library's segmented control (ClayWeb.UI.Segmented), drawn here. An option is
// [value, text, title?, glyph?].
export function segmented(label, options, onPick) {
  const el = h("div", {class: "cv-seg k-seg", role: "group", "aria-label": label, style: `--n:${options.length}`}, [h("span", {class: "k-seg-thumb", "aria-hidden": "true"})])
  const buttons = options.map(([value, text, title, glyph], i) => {
    const b = h("button", {type: "button", class: "k-seg-opt", text, "aria-label": title || text})
    if (glyph) b.insertAdjacentHTML("afterbegin", icon(glyph))
    b.addEventListener("click", () => onPick(value))
    el.append(b)
    return [value, b, i]
  })
  return {
    el,
    set: value => {
      for (const [v, b, i] of buttons) {
        b.setAttribute("aria-pressed", v === value)
        if (v === value) el.style.setProperty("--i", i)
      }
    },
  }
}

// iOS Safari moves a native range only by its thumb: a tap on the track does nothing and
// a drag that starts beside the thumb goes nowhere. Here a pointer anywhere on the track
// sets the value and drags it, snapping to nearby detents. Keys stay native.
function range(label, step, onInput, detents = () => []) {
  const input = h("input", {type: "range", class: "k-range cv-range", min: "0", max: "1", step: String(step), "aria-label": label})
  input.addEventListener("input", () => {
    showValue(input, input.value)
    onInput(parseFloat(input.value))
  })

  let pointer = null
  let last = null
  let pressX = 0
  let sliding = false
  const drag = (e, snap) => {
    const r = input.getBoundingClientRect()
    const min = +input.min
    const max = +input.max
    const px = (r.width - THUMB) / (max - min || 1)
    let v = Math.min(max, Math.max(min, min + (e.clientX - r.left - THUMB / 2) / px))
    const near = detents().reduce((best, d) => (Math.abs(d - v) < Math.abs(best - v) ? d : best), Infinity)
    if (Math.abs(near - v) * px <= snap) v = near
    else if (+input.step > 0) v = Number(Math.min(max, min + Math.round((v - min) / +input.step) * +input.step).toFixed(6))
    if (v === last) return
    last = v
    showValue(input, v)
    onInput(v)
  }
  input.addEventListener("pointerdown", e => {
    if (pointer !== null || e.button !== 0) return
    e.preventDefault()
    pointer = e.pointerId
    last = null
    pressX = e.clientX
    sliding = false
    input.setPointerCapture(pointer)
    if (e.pointerType === "mouse") input.focus({preventScroll: true})
    drag(e, DETENT_PRESS)
  })
  // A tap jitters by a pixel or two; only a real slide moves off the value it pressed.
  input.addEventListener("pointermove", e => {
    if (e.pointerId !== pointer || (!sliding && Math.abs(e.clientX - pressX) < 4)) return
    sliding = true
    drag(e, DETENT_SLIDE)
  })
  for (const type of ["pointerup", "pointercancel", "lostpointercapture"]) {
    input.addEventListener(type, e => e.pointerId === pointer && (pointer = null))
  }
  // iOS drags the native thumb from touch events, which cancelling pointerdown doesn't stop.
  input.addEventListener("touchstart", e => e.preventDefault(), {passive: false})
  return input
}

// A range's value and the fill up to it.
function showValue(input, value) {
  input.value = value
  const span = input.max - input.min
  input.style.setProperty("--k", span > 0 ? (input.value - input.min) / span : 0)
}

// Marks values on a range's track, the detents a drag snaps to.
function showTicks(input, ticks) {
  const key = ticks.join()
  if (input.dataset.ticks === key) return
  input.dataset.ticks = key
  const span = input.max - input.min || 1
  const marks = ticks.map(v => {
    const at = `calc(${THUMB / 2}px + ${(v - input.min) / span} * (100% - ${THUMB}px))`
    return `linear-gradient(90deg,transparent calc(${at} - 1px),var(--k-label-3) 0,var(--k-label-3) calc(${at} + 1px),transparent 0)`
  })
  input.style.setProperty("--k-range-ticks", marks.join(",") || "linear-gradient(transparent,transparent)")
}

// A mode bar (7.8): glass, on the sheet edge, Done on the trailing end.
function modeRow(mode, label, children, onDone) {
  const done = textButton("Done", {cls: "cv-done"})
  done.addEventListener("click", onDone)
  return h("div", {class: `cv-row cv-mode cv-${mode}`, role: "group", "aria-label": label, hidden: ""}, [...children, done])
}

// Builds the overlay and returns element handles plus render(state).
export function buildUI(root, actions) {
  root.classList.add("cv-root")
  const commandEvents = new AbortController()
  window.addEventListener('clay:tool', event => click(event.detail.tool), {signal: commandEvents.signal})
  window.addEventListener('clay:request-tools', () => last && window.dispatchEvent(new CustomEvent('clay:tool-availability', {detail: available(last)})), {signal: commandEvents.signal})

  const barButtons = Object.fromEntries(Object.keys(TOOLS).map(id => [id, toolButton(id)]))
  const gridButtons = Object.fromEntries(Object.keys(TOOLS).map(id => [id, gridButton(id)]))
  const click = id => {
    if (id === "commands") {
      if (popover) setPopover(null)
      window.dispatchEvent(new CustomEvent("clay:commands"))
      return
    }
    if (id === "point") {
      if (last && !available(last).point) return
      if (popover) setPopover(null)
      window.dispatchEvent(new CustomEvent("clay:point-toggle"))
      return
    }
    if (last && !available(last)[id] && id !== "more") return
    if (id === "view" || id === "more") return setPopover(popover === id ? null : id)
    if (popover) setPopover(null)
    actions.tool(id)
  }
  for (const [id, b] of [...Object.entries(barButtons), ...Object.entries(gridButtons)]) b.addEventListener("click", () => click(id))
  if (root.closest('.shell')) {
    for (const [id, label] of [['point', 'Point'], ['fit', 'Fit'], ['section', 'Section'], ['motion', 'Motion']]) {
      const b = barButtons[id]
      b.classList.add('shell-stage-tool')
      b.append(h('span', {class: 'shell-stage-tool-label', text: label}))
      if (id === 'point') b.setAttribute('aria-label', 'Point at a part')
    }
  }
  const moreBtn = barButtons.more

  const viewButtons = VIEWS.map(([v, label, key]) => {
    const b = menuItem(label, key)
    b.dataset.view = v
    b.addEventListener("click", () => {
      setPopover(null)
      actions.view(v)
    })
    return [v, b]
  })
  // Navigation: zoom with one pointer and no path (WCAG 2.5.1), in every mode. The menu
  // stays open, so a few clicks zoom a few steps.
  const zoomIn = menuItem("Zoom in", "=")
  const zoomOut = menuItem("Zoom out", "−", "-")
  zoomIn.id = "cv-zoom-in"
  zoomOut.id = "cv-zoom-out"
  zoomIn.addEventListener("click", () => actions.zoom(1))
  zoomOut.addEventListener("click", () => actions.zoom(-1))
  // Kept per browser (navigation.js settings); only offered where there is a wheel to reverse.
  const reverseWheel = h("input", {type: "checkbox", role: "switch", switch: "", "aria-label": "Reverse wheel zoom"})
  reverseWheel.addEventListener("change", () => actions.setting("reverseWheel", reverseWheel.checked))
  const reverseRow = h("label", {class: "cv-menu-item cv-menu-fine", id: "cv-reverse-wheel"}, [
    h("span", {text: "Reverse wheel zoom"}),
    h("span", {class: "k-switch"}, [reverseWheel, h("span", {class: "k-switch-track", "aria-hidden": "true"})]),
  ])
  const bedVolSwitch = h("input", {type: "checkbox", role: "switch", switch: "", "aria-label": "Printer bed volume"})
  bedVolSwitch.addEventListener("change", () => actions.tool("bed"))
  const bedVolSub = h("small", {class: "cv-menu-sub"})
  const bedVolRow = h("label", {class: "cv-menu-item", id: "cv-bed-volume-toggle"}, [
    h("span", {class: "cv-menu-stack"}, [h("span", {text: "Printer bed volume"}), bedVolSub]),
    h("span", {class: "k-switch"}, [bedVolSwitch, h("span", {class: "k-switch-track", "aria-hidden": "true"})]),
  ])
  const viewPop = h("div", {class: "cv-pop cv-menu", role: "menu", "aria-label": "Views", hidden: ""}, [
    ...viewButtons.map(([, b]) => b),
    h("div", {class: "k-menu-section", role: "presentation", text: "Printer"}),
    bedVolRow,
    h("div", {class: "k-menu-section", role: "presentation", text: "Navigation"}),
    zoomIn,
    zoomOut,
    reverseRow,
  ])
  const morePop = h("div", {class: "cv-pop cv-grid", role: "menu", "aria-label": "More tools", hidden: ""})
  const bar = h("div", {class: "cv-bar k-glass-bar", role: "toolbar", "aria-label": "View tools"})

  // Section: axis, position and flip on one line, the slider full width below it.
  const axisSeg = segmented(
    "Section axis",
    [
      ["x", "X"],
      ["y", "Y"],
      ["z", "Z"],
    ],
    a => actions.axis(a),
  )
  const sectionRange = range("Section position", 0.1, v => actions.sectionPos(v))
  const sectionOut = h("output", {class: "cv-out"})
  const flipBtn = iconButton("arrows-up-down", "Keep the other side")
  flipBtn.addEventListener("click", () => actions.flip())
  const sectionRow = modeRow("section", "Section", [axisSeg.el, sectionOut, flipBtn, sectionRange], () => actions.tool("section"))

  const explodeRange = range("Explode", 0.01, v => actions.explode(v))
  const explodeOut = h("output", {class: "cv-out"})
  const explodeRow = modeRow("explode", "Explode", [h("span", {class: "cv-mode-glyph", html: icon("k-explode")}), explodeRange, explodeOut], () => actions.tool("explode"))

  const playBtn = iconButton("play", "Play", "k-icon-btn-gray")
  playBtn.addEventListener("click", () => actions.play())
  // Detents at the path's corners, which a finger could hardly hit to the thousandth.
  const motionRange = range("Motion time", 0.001, v => actions.t(v), () => last?.corners || [])
  const motionOut = h("output", {class: "cv-out cv-step"})
  const motionRow = modeRow("motion", "Motion", [playBtn, motionOut, motionRange], () => actions.tool("motion"))

  const modeSeg = segmented(
    "Move, rotate or scale",
    [
      ["translate", "Move", "Move (G / W)"],
      ["rotate", "Rotate", "Rotate (R / E)"],
      ["scale", "Scale", "Scale / Morph (S)"],
    ],
    m => actions.moveMode(m),
  )
  const moveNote = h("span", {class: "cv-note"})
  const moveRow = modeRow("move", "Transform", [modeSeg.el, moveNote], () => actions.tool("move-done"))

  const measureNote = h("span", {class: "cv-note"})
  const measureClear = textButton("Clear", {variant: "gray", cls: "cv-clear"})
  measureClear.addEventListener("click", () => actions.clearMeasure())
  const measureRow = modeRow("measure", "Measure", [h("span", {class: "cv-mode-glyph", html: icon("k-measure")}), measureNote, measureClear], () => actions.tool("measure"))

  // Snap face-to-face mode bar: live 2-step face pick prompt + Cancel.
  const snapNote = h("span", {class: "cv-note"})
  const snapCancel = textButton("Cancel", {cls: "cv-done"})
  snapCancel.addEventListener("click", () => actions.snapFace?.())
  const snapRow = h("div", {class: "cv-row cv-mode cv-snap", role: "group", "aria-label": "Snap to face", hidden: ""}, [
    h("span", {class: "cv-mode-glyph", html: icon("k-move")}),
    snapNote,
    snapCancel,
  ])

  // The selection bar: "● Stand ×", transform buttons, Snap to face, and Ask about it.
  const selDot = h("i", {class: "cv-dot"})
  const selName = h("span", {class: "cv-sel-name"})
  const deselect = h("button", {type: "button", class: "cv-x", "aria-label": "Clear selection", html: icon("x-mark")})
  deselect.addEventListener("click", () => actions.select(null))
  const selChip = h("span", {class: "cv-chip"}, [selDot, selName, deselect])
  // On a phone with a plugin pill beside it, the label shortens to "Ask" so the name has room.
  const askBtn = textButton("Ask", {variant: "glass", glyph: "sparkles", cls: "k-btn-tint-text cv-ask"})
  askBtn.append(h("span", {class: "cv-ask-more"}, [" about it"]))
  askBtn.dataset.serverAction = ""
  askBtn.setAttribute("aria-label", "Ask about it")
  askBtn.addEventListener("click", () => actions.ask())
  // Quick Bambu-style Move / Rotate / Scale triggers right on the selection bar.
  const selMoveBtn = toolButton("move")
  const selRotateBtn = toolButton("rotate")
  const selScaleBtn = toolButton("scale")
  for (const [id, b] of [["move", selMoveBtn], ["rotate", selRotateBtn], ["scale", selScaleBtn]]) {
    b.addEventListener("click", () => click(id))
  }
  const gizmoBar = h("div", {class: "cv-gizmo-bar", role: "group", "aria-label": "Transform tools"}, [selMoveBtn, selRotateBtn, selScaleBtn])
  // Instant Bambu filament swatch bar (<16ms recolor directly on the selection bar).
  const swatchButtons = POPULAR_FILAMENTS.map(f => {
    const b = h("button", {
      type: "button",
      class: "cv-swatch",
      "data-swatch": f.color,
      "aria-label": `${f.line} ${f.name}`,
      title: `${f.line} ${f.name} (${f.color})`,
      style: `--swatch:${f.color}`,
    })
    b.dataset.serverAction = ""
    b.addEventListener("click", () => actions.quickColor?.(f.color))
    return b
  })
  const customHexInput = h("input", {
    type: "color",
    class: "cv-swatch-custom-input",
    "aria-label": "Custom filament hex color",
    title: "Custom hex color",
  })
  customHexInput.addEventListener("input", () => actions.quickColorPreview?.(customHexInput.value.toLowerCase()))
  customHexInput.addEventListener("change", () => actions.quickColor?.(customHexInput.value.toLowerCase()))
  const customSwatchWrap = h("label", {class: "cv-swatch cv-swatch-custom", title: "Custom hex color"}, [customHexInput])
  const swatchBar = h("div", {class: "cv-swatch-bar", role: "group", "aria-label": "Quick filament colors", hidden: ""}, [
    ...swatchButtons,
    customSwatchWrap,
  ])
  // Direct CAD quick-actions right in the selection bar: Drop to Bed, Center, Duplicate, Mirror, Flatten Bottom.
  const quickBtn = (action, glyph, label, key = null) => {
    const b = h("button", {
      type: "button",
      class: "cv-btn k-tool",
      "data-quick": action,
      "aria-label": label,
      "aria-keyshortcuts": key,
    })
    b.dataset.serverAction = ""
    b.innerHTML = icon(glyph)
    const tip = h("span", {class: "k-tip", "aria-hidden": "true"}, [label])
    if (key) tip.append(h("kbd", {class: "k-kbd", text: key}))
    b.append(tip)
    return b
  }
  const qDrop = quickBtn("drop-bed", "k-drop-bed", "Drop to bed (Z = 0)")
  const qCenter = quickBtn("center-bed", "k-center-bed", "Center on bed")
  const qDuplicate = quickBtn("duplicate", "document-duplicate", "Duplicate", "⌘D")
  const qMirror = quickBtn("mirror", "k-mirror", "Mirror X / Y / Z")
  const qFlatten = quickBtn("flatten-bottom", "k-flatten", "Flatten bottom")
  qDrop.addEventListener("click", () => { setPopover(null); actions.quickAction?.("drop-bed") })
  qCenter.addEventListener("click", () => { setPopover(null); actions.quickAction?.("center-bed") })
  qDuplicate.addEventListener("click", () => { setPopover(null); actions.quickAction?.("duplicate") })
  qMirror.addEventListener("click", e => { e.stopPropagation(); setPopover(popover === "mirror" ? null : "mirror") })
  qFlatten.addEventListener("click", () => { setPopover(null); actions.quickAction?.("flatten-bottom") })
  const quickBar = h("div", {class: "cv-gizmo-bar cv-quick-bar", role: "group", "aria-label": "Part quick actions"}, [
    qDrop, qCenter, qDuplicate, qMirror, qFlatten,
  ])
  const mirrorPop = h("div", {class: "cv-pop cv-mirror-pop", role: "menu", "aria-label": "Mirror axis", hidden: ""}, [
    ...["x", "y", "z"].map(axis => {
      const btn = h("button", {
        type: "button",
        class: "cv-mirror-opt",
        role: "menuitem",
        "data-axis": axis,
        "aria-label": `Mirror ${axis.toUpperCase()}`,
      }, [h("span", {class: "cv-mirror-axis", "data-axis": axis, text: axis.toUpperCase()}), h("span", {text: `Mirror ${axis.toUpperCase()}`})])
      btn.addEventListener("click", () => {
        setPopover(null)
        actions.quickAction?.("mirror", axis)
      })
      return btn
    }),
  ])
  const inspectBtn = textButton("Inspect", {variant: "glass", cls: "cv-inspect"})
  inspectBtn.setAttribute("aria-label", "Open part inspector")
  inspectBtn.addEventListener("click", () => window.dispatchEvent(new CustomEvent("clay:inspect")))
  const selSnapBtn = textButton("Snap to face", {variant: "glass", cls: "cv-snap-btn"})
  selSnapBtn.dataset.serverAction = ""
  selSnapBtn.addEventListener("click", () => actions.snapFace?.())
  // .cv-top: plugin modes (Texture) add their pill here, beside the selection.
  const selbar = h("div", {class: "cv-top cv-selbar", role: "group", "aria-label": "Selection"}, [selChip, swatchBar, gizmoBar, quickBar, selSnapBtn, inspectBtn, askBtn])

  // Compact multi-selection bar: "N parts selected" + Align/Distribute, Snap to face, Union/Subtract.
  const multiDots = h("span", {class: "cv-multi-dots", "aria-hidden": "true"})
  const multiCount = h("span", {class: "cv-sel-name"})
  const multiClear = h("button", {type: "button", class: "cv-x", "aria-label": "Clear selection", html: icon("x-mark")})
  multiClear.addEventListener("click", () => actions.select(null))
  const multiChip = h("span", {class: "cv-chip"}, [multiDots, multiCount, multiClear])

  const alignBtn = textButton("Align", {variant: "glass", cls: "cv-multi-btn"})
  alignBtn.dataset.serverAction = ""
  alignBtn.setAttribute("aria-haspopup", "menu")
  alignBtn.addEventListener("click", () => setPopover(popover === "align" ? null : "align"))

  const multiSnapBtn = textButton("Snap to face", {variant: "glass", cls: "cv-multi-btn"})
  multiSnapBtn.dataset.serverAction = ""
  multiSnapBtn.addEventListener("click", () => {
    setPopover(null)
    actions.snapFace?.()
  })

  const unionBtn = textButton("Merge", {variant: "glass", glyph: "k-add", cls: "cv-multi-btn"})
  unionBtn.dataset.serverAction = ""
  unionBtn.title = "Merge parts (Union)"
  unionBtn.setAttribute("aria-label", "Merge parts (Union)")
  unionBtn.addEventListener("click", () => {
    setPopover(null)
    actions.booleanOp?.("union")
  })

  const subtractBtn = textButton("Cut", {variant: "glass", glyph: "k-carve", cls: "cv-multi-btn"})
  subtractBtn.dataset.serverAction = ""
  subtractBtn.title = "Cut with second part (Subtract)"
  subtractBtn.setAttribute("aria-label", "Cut with second part (Subtract)")
  subtractBtn.addEventListener("click", () => {
    setPopover(null)
    actions.booleanOp?.("subtract")
  })

  const multiActions = h("div", {class: "cv-multi-actions", role: "group", "aria-label": "Multi-part actions"}, [
    alignBtn,
    multiSnapBtn,
    unionBtn,
    subtractBtn,
  ])
  const multibar = h("div", {class: "cv-top cv-selbar cv-multibar", role: "group", "aria-label": "Multi-part selection", hidden: ""}, [
    multiChip,
    multiActions,
  ])

  const makeAlignRow = (axis, label, opts) =>
    h("div", {class: "cv-align-row"}, [
      h("span", {class: "cv-align-axis", "data-axis": axis, text: label}),
      ...opts.map(([mode, text]) => {
        const b = h("button", {type: "button", class: "cv-align-opt", text, "data-align": `${axis}-${mode}`})
        b.addEventListener("click", () => {
          setPopover(null)
          actions.align?.(axis, mode)
        })
        return b
      }),
    ])

  const distXBtn = h("button", {type: "button", class: "cv-align-opt", text: "Distribute X", "data-distribute": "x"})
  distXBtn.addEventListener("click", () => {
    setPopover(null)
    actions.distribute?.("x")
  })
  const distYBtn = h("button", {type: "button", class: "cv-align-opt", text: "Distribute Y", "data-distribute": "y"})
  distYBtn.addEventListener("click", () => {
    setPopover(null)
    actions.distribute?.("y")
  })
  const distRow = h("div", {class: "cv-align-dist"}, [distXBtn, distYBtn])
  const alignPop = h("div", {class: "cv-pop cv-align-pop", role: "menu", "aria-label": "Align and distribute", hidden: ""}, [
    makeAlignRow("x", "X", [["min", "Left"], ["center", "Center"], ["max", "Right"]]),
    makeAlignRow("y", "Y", [["min", "Front"], ["center", "Center"], ["max", "Back"]]),
    makeAlignRow("z", "Z", [["min", "Bottom"], ["center", "Center"], ["max", "Top"]]),
    distRow,
  ])

  const status = h("div", {class: "cv-status", role: "status", hidden: ""})
  // A first-use hint goes when tapped; other notices let taps through to the model.
  status.addEventListener("click", () => status.dataset.kind === "hint" && actions.dismissNotice())
  // The Fit chip (camera-nav spec 5.4): on the dock, in reach of a thumb, while most of the
  // model is out of view.
  const fitChip = textButton("Fit", {variant: "glass", glyph: "k-fit", cls: "k-btn-tint-text cv-fit-chip"})
  fitChip.id = "cv-fit-chip"
  fitChip.hidden = true
  fitChip.setAttribute("aria-label", "Fit the model in view")
  fitChip.addEventListener("click", () => actions.tool("fit"))
  const dock = h("div", {class: "cv-dock"}, [status, fitChip, moveRow, snapRow, sectionRow, explodeRow, motionRow, measureRow, selbar, multibar])

  // One ambient chip for collisions, plus a compact unobtrusive bed-fit advisory pill.
  const alerts = h("button", {type: "button", class: "cv-alert", hidden: ""})
  alerts.dataset.serverAction = ""
  alerts.addEventListener("click", () => actions.alerts())

  const bedFitDot = h("span", {class: "cv-bed-fit-dot", "aria-hidden": "true"})
  const bedFitText = h("span", {class: "cv-bed-fit-text"})
  const bedFitSwitchBtn = h("button", {type: "button", class: "cv-bed-fit-btn", id: "cv-bed-switch-printer", hidden: ""})
  bedFitSwitchBtn.dataset.serverAction = ""
  bedFitSwitchBtn.addEventListener("click", () => {
    const id = bedFitSwitchBtn.dataset.printer
    if (id) actions.switchPrinter?.(id)
  })
  const bedFitArrangeBtn = h("button", {type: "button", class: "cv-bed-fit-btn", id: "cv-bed-arrange-action", text: "Auto-arrange", hidden: ""})
  bedFitArrangeBtn.dataset.serverAction = ""
  bedFitArrangeBtn.addEventListener("click", () => actions.tool?.("arrange"))
  const bedFitAutoBtn = h("button", {type: "button", class: "cv-bed-fit-btn", id: "cv-bed-fit-action", text: "Fit to bed"})
  bedFitAutoBtn.dataset.serverAction = ""
  bedFitAutoBtn.addEventListener("click", () => {
    actions.fitToBed?.(bedFitAutoBtn.dataset.part || null)
  })
  const bedFitPill = h("div", {class: "cv-bed-fit", id: "cv-bed-fit", role: "status", "aria-live": "polite", hidden: ""}, [
    bedFitDot,
    bedFitText,
    bedFitSwitchBtn,
    bedFitArrangeBtn,
    bedFitAutoBtn,
  ])
  const ambient = h("div", {class: "cv-ambient"}, [alerts, bedFitPill])

  const exitFull = iconButton("arrows-pointing-in", "Exit full screen", "k-icon-btn-glass cv-exit")
  exitFull.addEventListener("click", () => actions.tool("full"))

  // The axis gizmo: three axes drawn from the camera each frame; a tap snaps the view.
  const gizmo = h("button", {type: "button", class: "cv-gizmo", "aria-label": "Snap to the nearest view"})
  gizmo.innerHTML =
    '<svg viewBox="-22 -22 44 44" aria-hidden="true">' +
    ["x", "y", "z"].map(a => `<g data-axis="${a}"><line x1="0" y1="0" x2="0" y2="0"/><circle r="2.6"/></g>`).join("") +
    '<circle class="cv-gizmo-hub" r="1.8"/></svg>'
  gizmo.addEventListener("click", () => actions.snap())
  const axes = Object.fromEntries([...gizmo.querySelectorAll("g")].map(g => [g.dataset.axis, g]))

  const viewCube = buildViewCube(h, {
    onView: v => actions.view(v),
    onOrbit: (dx, dy) => actions.cubeOrbit?.(dx, dy),
  })

  const tags = h("div", {class: "cv-tags"})
  const emptyText = h("div", {class: "cv-empty-title"})
  const empty = h("div", {class: "cv-empty"}, [h("span", {class: "cv-empty-mark", html: icon("k-clay")}), emptyText])
  const label = h("div", {class: "cv-label", hidden: ""})
  const dragHud = h("div", {class: "cv-drag-hud", role: "status", hidden: ""})
  const flash = h("div", {class: "cv-flash"})
  root.append(tags, empty, label, dragHud, flash, ambient, viewCube.el, gizmo, bar, viewPop, morePop, alignPop, mirrorPop, dock, exitFull)

  let popover = null
  let last = null
  let layoutKey = ""
  let wide = false
  const setPopover = name => {
    popover = name
    if (last) render(last)
  }

  const fmt = n => n.toFixed(1)

  // Desktop and phone landscape get the toolbar (DESIGN.md 3.3); a phone the rail.
  const isWide = () => window.innerWidth >= 1024 || (window.innerWidth >= 640 && window.innerWidth > window.innerHeight)

  // What can be used now, less what a mode turns off (`blocked`).
  function available(s) {
    const ok = {
      point: s.canSend && s.hasContent,
      fit: s.hasContent,
      view: s.hasContent,
      send: s.canSend && s.hasContent,
      move: !!s.selection && s.canMove && s.selectionMovable !== false,
      rotate: !!s.selection && s.canMove && s.selectionMovable !== false,
      scale: !!s.selection && s.canMove && s.selectionMovable !== false,
      arrange: s.scene && s.hasContent && s.canArrange && s.count > 0,
      // A volume always acts on its part (refreshSelection), so it is never hidden.
      hide: !!s.selection && s.canHide && s.selectionHideable !== false,
      isolate: !!s.selection,
      surface: s.canSurface,
      colors: s.canColor || s.colors,
      split: s.canSplit || s.split,
      section: s.hasContent,
      explode: s.scene && s.count > 1,
      measure: s.hasContent,
      motion: s.hasMotion,
      bed: s.hasContent,
      labels: s.scene && s.count > 1,
      dims: s.hasContent,
      wire: s.hasContent,
      ref: s.hasRef,
      photo: s.hasRef && s.refVisible && s.hasPhoto,
      full: s.hasContent,
      commands: true,
    }
    for (const id of s.blocked || []) ok[id] = false
    if (s.colors) for (const id of COLOR_BLOCKED) ok[id] = false
    if (s.split) for (const id of SPLIT_BLOCKED) ok[id] = false
    return ok
  }

  // Which tools sit in the bar (with "|" for a separator) and which under More.
  function plan(s) {
    const ok = available(s)
    if (root.closest('.shell')) {
      if (wide) {
        // Desktop CAD toolbar: keep core CAD tools visible and grouped, with ⌘K chip.
        const showOnDesktop = id => {
          if (id === "commands") return true
          if (ok[id]) return true
          // Keep Move, Rotate, Colors, Split visible on screen when edits are allowed,
          // dimmed until a part is selected so users always know where CAD tools live.
          return s.canMove && s.hasContent && SHELL_NEED_SELECTION.has(id)
        }
        const groups = SHELL_CAD_GROUPS.map(g => g.filter(showOnDesktop)).filter(g => g.length)
        const availW = root.clientWidth - insets().l - insets().r - 36
        const room = Math.max(5, Math.floor(availW / 42))
        const inMore = []
        while (groups.flat().length + groups.length - 1 + (inMore.length ? 1 : 0) > room && groups.length > 2) {
          const g = groups.at(-2)
          inMore.unshift(g.pop())
          if (!g.length) groups.splice(-2, 1)
        }
        if (inMore.length) groups.at(-1).unshift("more")
        return {bar: groups.flatMap((g, i) => (i ? ["|", ...g] : g)), more: inMore}
      }
      // Phone: keep the compact stage bar plus More for the rest of the CAD tools.
      const compactBar = ['point', 'fit', 'section', 'motion'].filter(id => ok[id])
      const compactMore = ['move', 'rotate', 'scale', 'arrange', 'bed', 'measure', 'explode', 'colors', 'split', 'labels', 'wire', 'view'].filter(id => ok[id])
      if (compactMore.length) return {bar: [...compactBar, 'more'], more: compactMore}
      return {bar: compactBar, more: []}
    }
    if (wide) {
      const groups = GROUPS.map(g => g.filter(id => ok[id])).filter(g => g.length)
      const room = Math.max(4, Math.floor((root.clientWidth - insets().l - insets().r - 32) / BTN))
      const inMore = []
      // Narrow canvases push the display group, then the modes, under More.
      while (groups.flat().length + groups.length - 1 + (inMore.length ? 1 : 0) > room && groups.length > 2) {
        const g = groups.at(-2)
        inMore.unshift(g.pop())
        if (!g.length) groups.splice(-2, 1)
      }
      if (inMore.length) groups.at(-1).unshift("more")
      return {bar: groups.flatMap((g, i) => (i ? ["|", ...g] : g)), more: inMore}
    }
    const slots = Math.max(3, Math.min(5, Math.floor((root.clientHeight - insets().t - insets().b - 40) / BTN)))
    const head = s.selection ? SELECTED.filter(id => ok[id]) : []
    const rest = (s.selection ? ["surface", "colors", "split", ...PRIORITY] : PRIORITY).filter(id => ok[id])
    const list = [...head, ...rest]
    if (list.length <= slots) return {bar: list, more: []}
    const inBar = list.slice(0, Math.min(slots - 1, s.selection ? head.length : slots - 1))
    return {bar: [...inBar, "|", "more"], more: list.slice(inBar.length)}
  }

  function layout(s) {
    wide = isWide()
    const horizontal = wide || !!root.closest('.shell')
    // A class, not data-size: LiveView patches data-* on the hook element from the server.
    root.classList.toggle("cv-wide", wide)
    root.classList.toggle("cv-compact", !wide)
    bar.dataset.axis = horizontal ? "horizontal" : "vertical"
    bar.classList.toggle("cv-cad-bar", wide && !!root.closest('.shell'))
    bar.setAttribute("aria-orientation", bar.dataset.axis)
    const {bar: inBar, more: inMore} = plan(s)
    const key = `${wide}|${inBar}|${inMore}`
    if (key !== layoutKey) {
      layoutKey = key
      bar.replaceChildren(...inBar.map(id => (id === "|" ? h("span", {class: "k-tool-sep", role: "separator"}) : barButtons[id])))
      morePop.replaceChildren(...inMore.map(id => gridButtons[id]))
      // The shell keeps its tools along the bottom on every viewport. Outside the
      // shell, a phone still uses the trailing rail.
      if (horizontal && bar.parentNode !== dock) dock.append(bar)
      if (!horizontal && bar.parentNode !== root) root.insertBefore(bar, viewPop)
    }
    return inMore
  }

  let lastAvailKey = null
  let lastStatusKey = null
  let lastPlaceKey = null
  let lastGizmoOrder = null
  const lastGizmoCoords = {x: ["", ""], y: ["", ""], z: ["", ""]}

  function updateMotion(s) {
    last = s
    motionRow.hidden = !s.motion
    showValue(motionRange, s.t)
    showTicks(motionRange, s.corners.filter(t => t > 0 && t < 1))
    motionOut.textContent = s.stepLabel || ""
    const playLabel = s.playing ? "Pause" : "Play"
    if (playBtn.dataset.glyph !== (s.playing ? "pause" : "play")) {
      playBtn.dataset.glyph = s.playing ? "pause" : "play"
      playBtn.innerHTML = icon(playBtn.dataset.glyph)
      playBtn.setAttribute("aria-label", playLabel)
    }
  }

  function render(s) {
    last = s
    const inMore = layout(s)
    const avail = available(s)
    const availKey = JSON.stringify(avail)
    if (availKey !== lastAvailKey) {
      lastAvailKey = availKey
      window.dispatchEvent(new CustomEvent("clay:tool-availability", {detail: avail}))
    }
    if (popover === "more" && !inMore.length) popover = null
    if (popover === "align" && (!s.multiMovable || (s.multiSelection?.length || 0) < 2)) popover = null
    if (popover && !s.hasContent) popover = null

    const pressed = {
      view: popover === "view",
      more: popover === "more",
      move: s.move && s.moveMode === "translate",
      rotate: s.move && s.moveMode === "rotate",
      scale: s.move && s.moveMode === "scale",
      isolate: !!s.isolated,
      surface: !!s.surface,
      colors: !!s.colors,
      split: !!s.split,
      section: s.section,
      explode: s.explode,
      measure: s.measure,
      motion: s.motion,
      bed: s.bedVolume,
      labels: s.labels,
      dims: s.dims,
      wire: s.wireframe,
      ref: s.refVisible,
      photo: s.photo,
      full: s.full,
    }
    const okNow = available(s)
    for (const id of Object.keys(TOOLS)) {
      for (const b of [barButtons[id], gridButtons[id]]) {
        if (TOOLS[id].toggle && id !== "point") b.setAttribute("aria-pressed", !!pressed[id])
        if (SHELL_NEED_SELECTION.has(id)) {
          const inactive = !okNow[id]
          b.setAttribute("aria-disabled", String(inactive))
          b.classList.toggle("cv-tool-dim", inactive)
          const tip = b.querySelector(".k-tip")
          if (tip) {
            let note = tip.querySelector(".cv-tip-hint")
            if (inactive && !s.selection) {
              if (!note) {
                note = h("span", {class: "cv-tip-hint", text: " · select a part"})
                tip.append(note)
              }
            } else if (note) {
              note.remove()
            }
          }
        }
      }
    }
    for (const id of ["move", "rotate", "scale"]) {
      if (!root.closest(".shell") || !wide) barButtons[id].disabled = gridButtons[id].disabled = !s.selectionMovable
      else {
        barButtons[id].disabled = false
        gridButtons[id].disabled = !s.selectionMovable
      }
    }
    gizmoBar.hidden = !s.selectionMovable || !s.canMove
    selMoveBtn.disabled = selRotateBtn.disabled = selScaleBtn.disabled = !s.selectionMovable
    const canQuick = !!(s.selection && s.canEdit && s.scene)
    quickBar.hidden = !canQuick
    qDrop.hidden = qCenter.hidden = qMirror.hidden = !!s.selectionIsVolume
    qFlatten.hidden = !s.selectionCanFlatten
    qMirror.setAttribute("aria-pressed", String(popover === "mirror"))
    if ((!canQuick || s.selectionIsVolume) && popover === "mirror") popover = null
    mirrorPop.hidden = popover !== "mirror"
    viewCube.setVisible(!!(s.hasContent && !s.multicam && !s.guide))
    barButtons.send.disabled = gridButtons.send.disabled = s.sending
    for (const b of [barButtons.full, gridButtons.full]) setGlyph(b, s.full ? "arrows-pointing-in" : "arrows-pointing-out", s.full ? "Exit full screen" : "Full screen")
    // A mode or display toggle that is on but tucked under More marks More with a dot.
    moreBtn.classList.toggle("cv-dot-on", inMore.some(id => pressed[id] && id !== "ref"))
    // A motion a turn added or changed marks Motion until it is opened.
    for (const b of [barButtons.motion, gridButtons.motion]) b.classList.toggle("cv-dot-on", !!s.motionNews)
    bar.hidden = !s.hasContent || !!s.multicam

    viewPop.hidden = popover !== "view"
    morePop.hidden = popover !== "more"
    alignPop.hidden = popover !== "align"
    alignBtn.setAttribute("aria-expanded", String(popover === "align"))
    for (const [v, b] of viewButtons) if (v === "focus") b.hidden = !s.selection
    reverseWheel.checked = !!s.reverseWheel
    bedVolSwitch.checked = !!s.bedVolume
    if (s.printer?.bed) {
      const [bw, bd, bh] = s.printer.bed
      bedVolSub.textContent = `${s.printer.short_name || s.printer.title} · ${bw}×${bd}×${bh} mm`
    } else {
      bedVolSub.textContent = ""
    }
    fitChip.hidden = !s.fitChip || !s.hasContent

    sectionRow.hidden = !s.section
    axisSeg.set(s.sectionAxis)
    if (s.sectionRange) {
      sectionRange.min = s.sectionRange[0]
      sectionRange.max = s.sectionRange[1]
      sectionRange.step = Math.max(0.05, (s.sectionRange[1] - s.sectionRange[0]) / 400).toFixed(2)
      showValue(sectionRange, s.sectionPos)
    }
    sectionOut.textContent = `${fmt(s.sectionPos)} mm`

    explodeRow.hidden = !s.explode
    showValue(explodeRange, s.explodeF)
    explodeOut.textContent = `${Math.round(s.explodeF * 100)}%`

    motionRow.hidden = !s.motion
    showValue(motionRange, s.t)
    showTicks(motionRange, s.corners.filter(t => t > 0 && t < 1))
    motionOut.textContent = s.stepLabel || ""
    const playLabel = s.playing ? "Pause" : "Play"
    if (playBtn.dataset.glyph !== (s.playing ? "pause" : "play")) {
      playBtn.dataset.glyph = s.playing ? "pause" : "play"
      playBtn.innerHTML = icon(playBtn.dataset.glyph)
      playBtn.setAttribute("aria-label", playLabel)
    }

    moveRow.hidden = !s.move
    modeSeg.set(s.moveMode)
    moveNote.textContent = s.moveNote

    measureRow.hidden = !s.measure
    measureNote.textContent = s.hint || ""
    measureNote.classList.toggle("cv-result", !!s.measured)
    measureClear.hidden = !s.measured

    snapRow.hidden = !s.snapFace
    snapNote.textContent = s.snapFaceNote || "Tap a face on the moving part"

    const sel = s.selection
    const multi = s.multiSelection || []
    const modeOn = s.move || s.snapFace || s.section || s.explode || s.motion || s.measure || s.surface || s.texture || s.colors || s.split
    const hideSelectionChrome = !!modeOn || s.guide || !!s.multicam || !!s.directed
    if (hideSelectionChrome && (popover === "mirror" || popover === "align")) {
      popover = null
      mirrorPop.hidden = true
      alignPop.hidden = true
    }
    selbar.hidden = !sel || multi.length >= 2 || hideSelectionChrome
    const showSwatches = !!(sel && !sel.isVolume && s.canQuickColor)
    swatchBar.hidden = !showSwatches
    if (sel) {
      selDot.style.background = sel.color
      selName.textContent = sel.name
      selChip.title = `${sel.name} · ${sel.role}`
      if (showSwatches) {
        const currentHex = (sel.color || "").toLowerCase()
        for (const b of swatchButtons) {
          b.setAttribute("aria-pressed", String(b.dataset.swatch === currentHex))
        }
        if (/^#[0-9a-f]{6}$/.test(currentHex) && customHexInput.value !== currentHex) {
          customHexInput.value = currentHex
        }
      }
      selSnapBtn.hidden = !s.canMove || !s.selectionMovable || s.count < 2
      // Hosted, a view can't be sent (ClayWeb.ChatOnly), so the chip isn't offered.
      askBtn.hidden = !s.canSend
      askBtn.disabled = s.sending
    }

    const bf = s.bedFit
    const showBedFit = !!(bf?.exceeds && s.hasContent && !s.guide && !s.multicam && !root.classList.contains("cv-plates"))
    const bfKey = showBedFit
      ? `${bf.label}|${bf.suggestedPrinter?.id || ""}|${bf.primary?.id || ""}|${!!s.canMove}|${!!s.canArrange}|${s.count || 0}`
      : ""
    if (bfKey !== bedFitPill.dataset.key) {
      bedFitPill.dataset.key = bfKey
      bedFitPill.hidden = !showBedFit
      if (showBedFit) {
        bedFitText.textContent = bf.label
        const sug = bf.suggestedPrinter
        if (sug && s.canMove) {
          bedFitSwitchBtn.hidden = false
          bedFitSwitchBtn.dataset.printer = sug.id
          bedFitSwitchBtn.textContent = `Switch to ${sug.short_name}`
          bedFitArrangeBtn.hidden = true
        } else {
          bedFitSwitchBtn.hidden = true
          bedFitSwitchBtn.dataset.printer = ""
          bedFitArrangeBtn.hidden = !(s.canMove && s.canArrange && (s.count || 0) > 0)
        }
        bedFitAutoBtn.hidden = !s.canMove
        bedFitAutoBtn.dataset.part = bf.primary?.id || ""
      }
    }

    multibar.hidden = multi.length < 2 || hideSelectionChrome
    if (multi.length >= 2) {
      multiCount.textContent = `${multi.length} parts selected`
      multiChip.title = multi.map(item => item.name).join(", ")
      multiDots.replaceChildren(
        ...multi.slice(0, 4).map(item => h("i", {class: "cv-dot", style: `background:${item.color}`})),
      )
      multiActions.hidden = !s.canMove
      alignBtn.hidden = !s.multiMovable
      multiSnapBtn.hidden = !s.multiMovable
      unionBtn.hidden = !s.multiBooleanable
      subtractBtn.hidden = !s.multiBooleanable
      if (s.multiBooleanable) {
        subtractBtn.title = `Cut ${multi[1].name} out of ${multi[0].name}`
      }
      distRow.hidden = multi.length < 3
    }

    const n = s.collisions.length
    const alertKey = s.collisions.join("\n")
    if (alertKey !== alerts.dataset.key) {
      alerts.dataset.key = alertKey
      alerts.hidden = !n
      alerts.innerHTML = icon("exclamation-triangle")
      // "Stand hits Plaque: 3363 mm³ at t = 0.0": the chip says who hits what; the numbers
      // are in Objects.
      alerts.append(h("span", {text: n === 1 ? s.collisions[0].split(":")[0] : `${n} collisions`}))
      alerts.title = `${s.collisions.join("\n")}\nTap for the details in Objects`
      alerts.setAttribute("aria-label", `${n} collision${n === 1 ? "" : "s"}: open Objects`)
    }

    exitFull.hidden = !s.full

    const loading = s.awaitingScene || s.loading > 0
    empty.hidden = s.hasContent || loading
    empty.dataset.rendering = s.rendering ? "true" : "false"
    emptyText.textContent = s.rendering ? "Rendering the model" : s.undrawn ? "This version isn't drawn" : "No model yet"
    const message = s.error || s.notice || (loading && !s.hasContent ? "Loading the scene" : null)
    const statusKind = s.error ? "error" : s.notice ? s.noticeKind || "info" : "info"
    const statusKey = `${statusKind}|${message || ""}`
    if (statusKey !== lastStatusKey) {
      lastStatusKey = statusKey
      status.hidden = !message
      status.dataset.kind = statusKind
      status.replaceChildren()
      if (message) {
        const glyph = s.error || s.noticeKind === "error" ? "exclamation-triangle" : s.noticeKind === "ok" ? "check" : null
        if (glyph) status.insertAdjacentHTML("beforeend", icon(glyph))
        status.append(h("span", {text: message}))
      }
    }
    const placeKey = [
      layoutKey, popover || "", bar.hidden, fitChip.hidden, sectionRow.hidden,
      explodeRow.hidden, motionRow.hidden, moveRow.hidden, measureRow.hidden,
      selbar.hidden, alerts.hidden, bedFitPill.hidden, statusKey, exitFull.hidden, !!s.full,
    ].join("|")
    if (placeKey !== lastPlaceKey) {
      lastPlaceKey = placeKey
      place()
    }
  }

  // The shell's insets as CSS px from each edge of the viewer (custom properties on root).
  function insets() {
    const css = getComputedStyle(root)
    const px = name => parseFloat(css.getPropertyValue(name)) || 0
    return {t: px("--cv-inset-t"), r: px("--cv-inset-r"), b: px("--cv-inset-b"), l: px("--cv-inset-l")}
  }

  // Positions that depend on other chrome: popovers next to their trigger, the gizmo
  // above a full-width bar on a phone.
  function place() {
    const view = root.getBoundingClientRect()
    const pop =
      popover === "view"
        ? viewPop
        : popover === "more"
          ? morePop
          : popover === "align"
            ? alignPop
            : popover === "mirror"
              ? mirrorPop
              : null
    const trigger =
      popover === "view"
        ? (barButtons.view.isConnected ? barButtons.view : document.getElementById("project-menu-trigger"))
        : popover === "align"
          ? alignBtn
          : popover === "mirror"
            ? qMirror
            : moreBtn
    if (pop && trigger?.isConnected) {
      const r = trigger.getBoundingClientRect()
      // Its layout size: the opening scale would make the rect short and the menu overlap the bar.
      const p = {width: pop.offsetWidth, height: pop.offsetHeight}
      const pad = 8
      let x, y, origin
      if (popover === "align") {
        x = r.left + r.width / 2 - p.width / 2 - view.left
        y = r.top - view.top - p.height - 10
        origin = "50% 100%"
      } else if (popover === "mirror") {
        x = r.left + r.width / 2 - p.width / 2 - view.left
        y = r.top - view.top - p.height - 10
        origin = `${r.left + r.width / 2 - view.left - x}px 100%`
      } else if (popover === "view" && !barButtons.view.isConnected && root.closest('.shell')) {
        x = Math.min(r.right - view.left - p.width, view.width - insets().r - p.width - pad)
        y = r.bottom - view.top + 10
        origin = '100% 0'
      } else if (wide) {
        x = r.left + r.width / 2 - p.width / 2 - view.left
        y = r.top - view.top - p.height - 10
        origin = `${r.left + r.width / 2 - view.left - x}px 100%`
      } else {
        x = r.left - view.left - p.width - 10
        y = r.bottom - view.top - p.height
        origin = `100% ${r.top + r.height / 2 - view.top - y}px`
      }
      x = Math.max(pad, Math.min(view.width - p.width - pad, x))
      y = Math.max(pad, Math.min(view.height - p.height - pad, y))
      pop.style.translate = `${Math.round(x)}px ${Math.round(y)}px`
      pop.style.transformOrigin = origin
    }
    // The gizmo and the dock share a baseline; a bar wide enough to reach it lifts it.
    const base = insets().b + 12
    const g = gizmo.getBoundingClientRect()
    let lift = 0
    for (const el of dock.children) {
      if (el.hidden) continue
      const r = el.getBoundingClientRect()
      if (r.width && r.left < g.right + 8 && r.right > g.left - 8) lift = Math.max(lift, view.bottom - r.top + 8 - base)
    }
    gizmo.style.setProperty("--cv-lift", `${Math.max(0, Math.round(lift))}px`)
  }

  // Projects the world axes the camera sees into the gizmo without DOM churn.
  function updateGizmo(right, up, forward) {
    const len = 14
    const order = []
    for (const [a, i] of [
      ["x", 0],
      ["y", 1],
      ["z", 2],
    ]) {
      const xs = (right.getComponent(i) * len).toFixed(2)
      const ys = (-up.getComponent(i) * len).toFixed(2)
      const prev = lastGizmoCoords[a]
      const g = axes[a]
      if (prev[0] !== xs || prev[1] !== ys) {
        prev[0] = xs
        prev[1] = ys
        g.firstChild.setAttribute("x2", xs)
        g.firstChild.setAttribute("y2", ys)
        g.lastChild.setAttribute("cx", xs)
        g.lastChild.setAttribute("cy", ys)
      }
      order.push([forward.getComponent(i), a, g])
    }
    // Axes pointing away from the camera are drawn first, under the others.
    // Only reorder SVG children when depth order actually flips.
    order.sort((a, b) => b[0] - a[0])
    const orderKey = `${order[0][1]}${order[1][1]}${order[2][1]}`
    if (orderKey !== lastGizmoOrder) {
      lastGizmoOrder = orderKey
      const svg = gizmo.firstChild
      for (const [, , g] of order) svg.insertBefore(g, svg.lastChild)
    }
    viewCube.update(right, up, forward)
  }

  const tagEls = new Map()
  function syncTags(list, selected, selectedIds = []) {
    const selectedSet = new Set(Array.isArray(selectedIds) && selectedIds.length ? selectedIds : (selected ? [selected] : []))
    for (const [id, el] of tagEls) {
      if (list.some(t => t.id === id)) continue
      el.remove()
      tagEls.delete(id)
    }
    for (const t of list) {
      let el = tagEls.get(t.id)
      if (!el) {
        el = h("div", {class: "cv-tag"}, [h("i"), h("span")])
        tags.append(el)
        tagEls.set(t.id, el)
      }
      el.firstChild.style.background = t.color
      el.lastChild.textContent = t.name
      el.title = t.name
      el.setAttribute("aria-selected", selectedSet.has(t.id))
    }
    return tagEls
  }

  function doFlash() {
    flash.classList.remove("cv-on")
    void flash.offsetWidth
    flash.classList.add("cv-on")
  }

  // What stays on screen and covers the view, for framing: the chips at the top, the
  // bars at the bottom, the rail on a phone.
  const shown = els => els.filter(el => !el.hidden && el.isConnected && el.getClientRects().length)
  // The notices and the Fit chip come and go, so they don't move the framing.
  const dockRows = () => shown([...dock.children].filter(el => el !== status && el !== fitChip))

  return {
    destroy: () => commandEvents.abort(),
    render,
    updateMotion,
    label,
    dragHud,
    moveNote,
    tags,
    bar,
    gizmo,
    syncTags,
    updateGizmo,
    insets,
    isWide: () => wide,
    fixedTop: () => shown([alerts, bedFitPill, ...root.querySelectorAll('.cv-plates-chip')]),
    fixedBottom: () => dockRows(),
    fixedSide: () => (bar.parentNode === dock ? [] : shown([bar])),
    obstacles: () => shown([alerts, bedFitPill, exitFull, gizmo, viewCube.el, fitChip, ...(bar.parentNode === dock ? [] : [bar]), ...dockRows()]),
    flash: doFlash,
    closePopover: () => {
      if (popover) setPopover(null)
      viewCube.closeMenu()
    },
    hasPopover: () => !!popover || viewCube.isOpen(),
    relayout: () => { lastPlaceKey = null; if (last) render(last) },
  }
}
