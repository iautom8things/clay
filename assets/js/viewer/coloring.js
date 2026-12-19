import {trackModeCache} from "./mesh_prepare.js"
import * as THREE from "three"
import {LineMaterial} from "three/examples/jsm/lines/LineMaterial.js"
import {LineSegments2} from "three/examples/jsm/lines/LineSegments2.js"
import {LineSegmentsGeometry} from "three/examples/jsm/lines/LineSegmentsGeometry.js"
import {rowColor} from "./objects.js"
import * as parts from "./parts.js"
import {h, icon, iconButton, segmented} from "./ui.js"
import {LazyMode} from "./lazy_mode.js"

export class ColorsMode extends LazyMode {
  constructor(viewer, callbacks = {}) {
    super(viewer, "colors", callbacks, () => import("../studio/coloring.js").then(module => module.createColorsMode({
      THREE: {
        BufferAttribute: THREE.BufferAttribute,
        BufferGeometry: THREE.BufferGeometry,
        Color: THREE.Color,
        DynamicDrawUsage: THREE.DynamicDrawUsage,
        Group: THREE.Group,
        LineBasicMaterial: THREE.LineBasicMaterial,
        LineSegments: THREE.LineSegments,
        Mesh: THREE.Mesh,
        MeshStandardMaterial: THREE.MeshStandardMaterial,
        Points: THREE.Points,
        ShaderMaterial: THREE.ShaderMaterial,
        Vector2: THREE.Vector2,
        Vector3: THREE.Vector3,
      },
      trackModeCache,
      LineMaterial,
      LineSegments2,
      LineSegmentsGeometry,
      parts: {
        NATURAL: parts.NATURAL,
        bvhFor: parts.bvhFor,
        describe: parts.describe,
        faces: parts.faces,
        layers: parts.layers,
        mirror: parts.mirror,
        outlines: parts.outlines,
        place: parts.place,
        prepare: parts.prepare,
        range: parts.range,
        raycast: parts.raycast,
        refine: parts.refine,
        region: parts.region,
        stops: parts.stops,
        twin: parts.twin,
      },
      h,
      icon,
      iconButton,
      segmented,
      rowColor,
    })))
  }
  mountPill() {
    const pill = h("button", {type: "button", class: "cv-tex-pill cv-colors-pill", id: "viewer-colors-pill", title: "Paint this part in filament colours", hidden: ""})
    pill.innerHTML = `${icon("k-bucket")}Colors`
    pill.addEventListener("click", () => this.toggle())
    this.viewer.root.querySelector(".cv-top")?.append(pill)
    return pill
  }
  sync(state) {
    super.sync(state)
    this.pill.hidden = this.on || !state.canColor || state.move || state.measure || state.surface || state.texture
  }
  colorable(entry) { return this.editable(entry) }
}
