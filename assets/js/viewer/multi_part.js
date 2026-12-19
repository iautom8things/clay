import * as THREE from "three"

const BOOLEAN_ROLES = new Set(["part", "fixture"])
const MULTI_SELECT_SKIP = new Set(["volume", "source", "collision"])

/**
 * Toggles `id` in an ordered multi-selection list, returning a new array.
 */
export function toggleSelection(current, id) {
  if (!id) return []
  const list = Array.isArray(current) ? current.filter(Boolean) : []
  const idx = list.indexOf(id)
  if (idx >= 0) return [...list.slice(0, idx), ...list.slice(idx + 1)]
  return [...list, id]
}

/**
 * Whether an entry can participate in Shift+click multi-part selection.
 */
export function canMultiSelect(entry) {
  return !!(entry && entry.kind === "object" && !MULTI_SELECT_SKIP.has(entry.row?.role))
}

/**
 * Whether an entry can be an input to direct Union / Subtract booleans.
 */
export function canBoolean(entry) {
  return !!(entry && entry.kind === "object" && BOOLEAN_ROLES.has(entry.row?.role) && !entry.row?.laser)
}

/**
 * Computes the rigid world-space Matrix4 delta that aligns `n1` to `-n2`
 * (opposing face normals) and seats `p1` flush onto `p2`.
 * Mirrors `Clay.MultiPart.snap_delta_matrix/4`.
 */
export function snapDeltaMatrix(p1, n1, p2, n2) {
  const from = toVec3(n1).normalize()
  const target = toVec3(n2).normalize().negate()
  const pt1 = toVec3(p1)
  const pt2 = toVec3(p2)

  const q = new THREE.Quaternion()
  const dot = from.dot(target)
  if (dot > 1 - 1e-6) {
    q.identity()
  } else if (dot < -1 + 1e-6) {
    // 180-degree rotation around the most orthogonal cardinal axis.
    const cardinals = [
      new THREE.Vector3(1, 0, 0),
      new THREE.Vector3(0, 1, 0),
      new THREE.Vector3(0, 0, 1),
    ]
    let ref = cardinals[0]
    let best = Math.abs(from.dot(ref))
    for (let i = 1; i < cardinals.length; i++) {
      const d = Math.abs(from.dot(cardinals[i]))
      if (d < best) {
        best = d
        ref = cardinals[i]
      }
    }
    const axis = new THREE.Vector3().crossVectors(from, ref).normalize()
    q.setFromAxisAngle(axis, Math.PI)
  } else {
    q.setFromUnitVectors(from, target)
  }

  const rot = new THREE.Matrix4().makeRotationFromQuaternion(q)
  const rotatedP1 = pt1.clone().applyMatrix4(rot)
  const offset = pt2.clone().sub(rotatedP1)
  rot.setPosition(offset)
  return rot
}

function toVec3(v) {
  if (v instanceof THREE.Vector3) return v.clone()
  return new THREE.Vector3(v[0], v[1], v[2])
}
