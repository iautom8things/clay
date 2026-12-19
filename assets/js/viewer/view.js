import * as THREE from "three"
import {Navigation} from "./navigation.js"
import {buildUI} from "./ui.js"

// A view owns projection, navigation and DOM chrome. Its feed owns the scene.
export class View {
  constructor(root, feed) {
    this.root = root
    this.feed = feed
    this.rect = {x: 0, y: 0, w: 1, h: 1}
    this.camera = new THREE.PerspectiveCamera(35, 1, 0.1, 10000)
    this.camera.up.set(0, 0, 1)
    this.camera.position.set(150, -150, 120)
    feed.scene.add(this.camera)
  }

  buildChrome(callbacks) {
    this.ui = buildUI(this.root, callbacks)
  }

  navigate(options) {
    this.controls = new Navigation(options)
  }

  follow(camera) {
    this.camera.position.copy(camera.position)
    this.camera.quaternion.copy(camera.quaternion)
    this.camera.up.copy(camera.up)
    this.camera.zoom = camera.zoom
    this.camera.near = camera.near
    this.camera.far = camera.far
    this.camera.updateProjectionMatrix()
    this.camera.updateMatrixWorld()
  }

  resize(w, h, x = 0, y = 0) {
    this.rect = {x, y, w, h}
    this.feed.objects.setResolution(w, h)
    this.frame(null)
  }

  // Projects what the camera frames into `room`, a part of the view in px from
  // its top left, and draws the rest of the view around it at the same scale. A
  // multicam tile frames its model clear of its words this way. Null frames the
  // whole view.
  frame(room) {
    const {w, h} = this.rect
    // Shell insets can briefly leave a tile with no pixels during rotation.
    if (!(w > 0 && h > 0)) return
    if (room) return this.camera.setViewOffset(room.w, room.h, -room.x, -room.y, w, h)
    if (this.camera.view) this.camera.view.enabled = false
    this.camera.aspect = w / h
    this.camera.updateProjectionMatrix()
  }
}

// Points use the inverse object transform; normals use its transpose. This also
// handles nonuniform scale, unlike transforming a normal as a direction.
export function localAnchor(entry, point, normal) {
  entry.group.updateWorldMatrix(true, false)
  const matrix = entry.group.matrixWorld
  return {
    point: point.clone().applyMatrix4(matrix.clone().invert()).toArray(),
    normal: normal.clone().applyMatrix3(new THREE.Matrix3().setFromMatrix4(matrix).transpose()).normalize().toArray(),
    box: {min: [...entry.row.bbox.min], max: [...entry.row.bbox.max]},
  }
}
