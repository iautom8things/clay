import {trackModeCache} from "./mesh_prepare.js"
import * as THREE from "three"
import {LineMaterial} from "three/examples/jsm/lines/LineMaterial.js"
import {LineSegments2} from "three/examples/jsm/lines/LineSegments2.js"
import {LineSegmentsGeometry} from "three/examples/jsm/lines/LineSegmentsGeometry.js"
import * as mesh from "./mesh.js"
import * as parts from "./parts.js"
import {h, icon, iconButton, textButton} from "./ui.js"
import {LazyMode} from "./lazy_mode.js"

export class CurveSplitMode extends LazyMode {
  constructor(viewer, callbacks = {}) {
    super(viewer, "split", callbacks, () => import("../studio/curve_split.js").then(module => module.createCurveSplitMode({
      THREE: {
        Box3: THREE.Box3,
        BufferAttribute: THREE.BufferAttribute,
        BufferGeometry: THREE.BufferGeometry,
        Color: THREE.Color,
        ConeGeometry: THREE.ConeGeometry,
        CylinderGeometry: THREE.CylinderGeometry,
        DoubleSide: THREE.DoubleSide,
        Float32BufferAttribute: THREE.Float32BufferAttribute,
        Group: THREE.Group,
        MathUtils: THREE.MathUtils,
        Mesh: THREE.Mesh,
        MeshBasicMaterial: THREE.MeshBasicMaterial,
        MeshStandardMaterial: THREE.MeshStandardMaterial,
        SphereGeometry: THREE.SphereGeometry,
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
        closest: parts.closest,
        describe: parts.describe,
        outlines: parts.outlines,
        prepare: parts.prepare,
        raycast: parts.raycast,
        region: parts.region,
        replay: parts.replay,
        resolve: parts.resolve,
        stops: parts.stops,
      },
      h,
      icon,
      iconButton,
      mesh: {
        BACKTRACK: mesh.BACKTRACK,
        attachedWalk: mesh.attachedWalk,
        contour: mesh.contour,
        contourAt: mesh.contourAt,
        despur: mesh.despur,
        digest: mesh.digest,
        graph: mesh.graph,
        nearestCorner: mesh.nearestCorner,
        pathLength: mesh.pathLength,
        repeated: mesh.repeated,
        route: mesh.route,
        sides: mesh.sides,
        valley: mesh.valley,
        vertex: mesh.vertex,
      },
      textButton,
    })))
  }
  splittable(entry) { return this.editable(entry) }
}
