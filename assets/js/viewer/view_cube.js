// Interactive 3D View Cube & Camera Presets.
// Pure math helpers are exported so node --test can verify exact Z-up -> CSS 3D transforms.

export const CUBE_FACES = [
  {id: "top", label: "Top", short: "TOP", key: "1", normal: [0, 0, 1]},
  {id: "bottom", label: "Bottom", short: "BOT", key: "2", normal: [0, 0, -1]},
  {id: "front", label: "Front", short: "FRONT", key: "3", normal: [0, -1, 0]},
  {id: "back", label: "Back", short: "BACK", key: "4", normal: [0, 1, 0]},
  {id: "left", label: "Left", short: "LEFT", key: "5", normal: [-1, 0, 0]},
  {id: "right", label: "Right", short: "RIGHT", key: "6", normal: [1, 0, 0]},
]

export const PRESET_VIEWS = [
  {id: "iso", label: "Iso", key: "0"},
  ...CUBE_FACES.map(({id, label, key}) => ({id, label, key})),
]

// Maps the camera's world basis (right, up, forward in Clay's Z-up world) into
// a right-handed CSS matrix3d for a cube whose local faces sit at:
//   +Z = Front (world -Y), -Z = Back (+Y),
//   +X = Right (world +X), -X = Left (-X),
//   -Y = Top   (world +Z), +Y = Bottom (-Z).
export function cubeMatrix(right, up, forward) {
  const f = n => (Math.abs(n) < 1e-6 ? 0 : +n.toFixed(6))
  // CSS matrix3d is column-major: col0 (CSS +X = world +X), col1 (CSS +Y = world -Z),
  // col2 (CSS +Z = world -Y), col3 (translation 0,0,0,1).
  const m = [
    f(right.x), f(-up.x), f(-forward.x), 0,
    f(-right.z), f(up.z), f(forward.z), 0,
    f(-right.y), f(up.y), f(forward.y), 0,
    0, 0, 0, 1,
  ]
  return `matrix3d(${m.join(",")})`
}

// Returns the straight-on face id when the camera looks nearly straight along a
// cardinal axis (within ~4°), or null for oblique / isometric views.
export function activeFace(forward) {
  // Camera sits at -forward from target, so the face facing the camera has normal ≈ -forward.
  const camDir = [-forward.x, -forward.y, -forward.z]
  let best = null
  let bestDot = 0.9975 // cos(4°)
  for (const face of CUBE_FACES) {
    const d = camDir[0] * face.normal[0] + camDir[1] * face.normal[1] + camDir[2] * face.normal[2]
    if (d > bestDot) {
      bestDot = d
      best = face.id
    }
  }
  return best
}

// Builds the Kiln glass View Cube corner widget: interactive 3D cube faces,
// drag-to-orbit on the cube, Iso home button, and a compact preset popover.
export function buildViewCube(h, {onView, onOrbit}) {
  const cube = h("div", {class: "cv-cube-box"})
  const faceButtons = new Map()

  for (const face of CUBE_FACES) {
    const btn = h("button", {
      type: "button",
      class: `cv-cube-face cv-cube-${face.id}`,
      "data-view": face.id,
      "aria-label": `${face.label} view (${face.key})`,
      "aria-keyshortcuts": face.key,
      title: `${face.label} (${face.key})`,
    }, [h("span", {text: face.short})])
    cube.append(btn)
    faceButtons.set(face.id, btn)
  }

  const stage = h("div", {
    class: "cv-cube-stage",
    role: "group",
    "aria-label": "View cube",
  }, [cube])

  // Drag on the View Cube orbits the camera; a crisp click snaps to that face.
  let drag = null
  stage.addEventListener("pointerdown", e => {
    if (e.button !== 0) return
    const faceBtn = e.target.closest?.(".cv-cube-face")
    drag = {
      id: e.pointerId,
      x: e.clientX,
      y: e.clientY,
      lastX: e.clientX,
      lastY: e.clientY,
      moved: false,
      view: faceBtn?.dataset.view || null,
    }
    stage.setPointerCapture?.(e.pointerId)
    e.stopPropagation()
  })
  stage.addEventListener("pointermove", e => {
    if (!drag || e.pointerId !== drag.id) return
    const dx = e.clientX - drag.lastX
    const dy = e.clientY - drag.lastY
    if (!drag.moved && Math.hypot(e.clientX - drag.x, e.clientY - drag.y) > 4) {
      drag.moved = true
      stage.classList.add("cv-cube-dragging")
    }
    if (drag.moved && onOrbit) {
      onOrbit(dx, dy)
    }
    drag.lastX = e.clientX
    drag.lastY = e.clientY
  })
  const finishDrag = e => {
    if (!drag || e.pointerId !== drag.id) return
    const wasMoved = drag.moved
    const view = drag.view
    drag = null
    stage.classList.remove("cv-cube-dragging")
    if (!wasMoved && view && e.type === "pointerup") {
      onView(view)
    }
  }
  stage.addEventListener("pointerup", finishDrag)
  stage.addEventListener("pointercancel", finishDrag)
  // Keyboard activation (Enter / Space) on focused face buttons.
  stage.addEventListener("click", e => {
    if (e.detail !== 0) return
    const faceBtn = e.target.closest?.(".cv-cube-face")
    if (faceBtn?.dataset.view) onView(faceBtn.dataset.view)
  })

  const isoBtn = h("button", {
    type: "button",
    class: "cv-cube-iso",
    "data-view": "iso",
    "aria-label": "Isometric view (0)",
    "aria-keyshortcuts": "0",
    title: "Isometric view (0)",
    text: "Iso",
  })
  isoBtn.addEventListener("click", () => {
    setOpen(false)
    onView("iso")
  })

  const presetsToggle = h("button", {
    type: "button",
    class: "cv-cube-more",
    "aria-label": "Camera presets",
    "aria-expanded": "false",
    title: "All camera presets (0–6)",
    text: "▾",
  })

  const presetMenu = h("div", {
    class: "cv-cube-presets",
    role: "menu",
    "aria-label": "Camera view presets",
    hidden: "",
  })
  const presetButtons = new Map()
  for (const preset of PRESET_VIEWS) {
    const item = h("button", {
      type: "button",
      class: "cv-cube-preset",
      role: "menuitem",
      "data-view": preset.id,
      "aria-keyshortcuts": preset.key,
    }, [
      h("span", {text: preset.label}),
      h("kbd", {class: "k-kbd", text: preset.key}),
    ])
    item.addEventListener("click", () => {
      setOpen(false)
      onView(preset.id)
    })
    presetMenu.append(item)
    presetButtons.set(preset.id, item)
  }

  let open = false
  const setOpen = next => {
    open = !!next
    presetMenu.hidden = !open
    presetsToggle.setAttribute("aria-expanded", String(open))
  }
  presetsToggle.addEventListener("click", e => {
    e.stopPropagation()
    setOpen(!open)
  })

  const controls = h("div", {class: "cv-cube-actions"}, [isoBtn, presetsToggle])
  const pod = h("div", {
    class: "cv-cube-pod",
    "aria-label": "Camera view cube",
    hidden: "",
  }, [stage, controls, presetMenu])

  function update(right, up, forward) {
    cube.style.transform = cubeMatrix(right, up, forward)
    const active = activeFace(forward)
    for (const [id, btn] of faceButtons) {
      btn.classList.toggle("cv-cube-active", id === active)
    }
    for (const [id, btn] of presetButtons) {
      btn.setAttribute("aria-current", id === active ? "true" : "false")
    }
    isoBtn.classList.toggle("cv-cube-active", active === null)
  }

  return {
    el: pod,
    update,
    setVisible: visible => {
      pod.hidden = !visible
      if (!visible && open) setOpen(false)
    },
    closeMenu: () => open && setOpen(false),
    isOpen: () => open,
  }
}
