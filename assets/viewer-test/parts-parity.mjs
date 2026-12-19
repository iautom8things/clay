// The part engine's JS half against py/src/clay_py/parts.py (py/tests/test_parts_parity.py
// runs both and compares). Prints one JSON line: sha256 hashes of the tree's arrays, of
// refine() on a spread of nodes, and of a stroke session's owners, plus timings.
//
//   node assets/viewer-test/parts-parity.mjs mesh.stl [session.json]
//
// A session is a list of actions run in order, each taking the face's centroid as its point:
//   {"face": f, "key": "red"}               a click at the natural level
//   {"face": f, "key": "red", "stop": i}    a click resized to the i-th stop (-1 the last)
//   {"mirror": true}                        each stroke so far gets its twin, once
//   {"resolve": [rule, ...]}                each rule, made on another render, found on this
//                                           one: its node and face (place), as `resolved`
// Rules are made on the render "parity" (its sha), as the viewer makes them.

import {createHash} from "node:crypto"
import {readFileSync} from "node:fs"
import * as parts from "../js/viewer/parts.js"
import {prepareSTL} from "../js/viewer/mesh_prepare.js"

const SHA = "parity"

const [file, sessionFile] = process.argv.slice(2)
// @tag spec: "clay.stage.worker_facet_order"
const bytes = readFileSync(file)
const prepared = prepareSTL(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength), SHA)
const position = prepared.attributes.position.array
const tree = prepared.tree
const prepareMs = prepared.ms
tree.sha256 = SHA

const out = {
  F: tree.F,
  n: tree.n,
  N: tree.N,
  root: tree.root,
  passes: tree.passes,
  total: tree.total,
  leaf: hash(tree.leaf),
  parent: hash(tree.parent),
  height: hash(tree.height),
  area: hash(tree.area),
  faceOrder: hash(tree.faceOrder),
  band: tree.band,
  hrank: hash(tree.hrank),
  rh: hash(tree.rh),
  rimOrder: hash(tree.rimOrder),
  refined: hash(refinedSpread(tree)),
  prepare_ms: Math.round(prepareMs),
}

if (sessionFile) {
  const actions = JSON.parse(readFileSync(sessionFile, "utf8"))
  const bvh = parts.buildBVH(position)
  const strokes = []
  const items = []
  let plane = null
  for (const a of actions) {
    if (a.resolve) {
      out.resolved = a.resolve.map(rule => parts.place(tree, rule))
      continue
    }
    if (a.mirror) {
      plane = parts.mirror(tree)
      if (!plane) continue
      for (const item of items.slice()) {
        const rule = parts.twin(tree, bvh, position, item.rule, plane)
        if (!rule) continue
        strokes.push({node: parts.resolve(tree, rule), face: rule.face, key: item.key})
        items.push({rule, key: item.key})
      }
      continue
    }
    let cap = parts.NATURAL
    if (a.stop !== undefined) {
      const ladder = parts.stops(tree, a.face, strokes, a.key)
      cap = tree.height[ladder.at(Math.max(-ladder.length, Math.min(ladder.length - 1, a.stop)))]
    }
    const node = parts.region(tree, strokes, a.face, a.key, cap)
    const point = [0, 1, 2].map(k => tree.cen[3 * a.face + k])
    strokes.push({node, face: a.face, key: a.key})
    items.push({rule: parts.describe(tree, node, a.face, point, SHA), key: a.key})
  }
  const owner = parts.replay(tree, items)
  const refined = parts.replay(tree, items, {refine: true})
  const [mn, mx] = tree.bbox
  const ray = parts.raycast(bvh, position, [(mn[0] + mx[0]) / 2, (mn[1] + mx[1]) / 2, mx[2] + 10], [0, 0, -1])
  out.session = {
    owner: hash(owner),
    painted: owner.reduce((n, o) => n + (o >= 0), 0),
    nodes: strokes.map(s => s.node),
    faces: strokes.map(s => s.face),
    refined: hash(refined),
    refined_painted: refined.reduce((n, o) => n + (o >= 0), 0),
    plane: plane && {axis: plane.axis, offset: plane.offset},
    // the rules found again by their points alone, as on another render
    slow: items.map(({rule}) => parts.resolve(tree, {...rule, stl_sha256: undefined})),
  }
  out.probe = {ray, outlines: parts.outlines(tree, position, owner).length / 6}
}

console.log(JSON.stringify(out))

// refine() on 24 nodes spread over the tree and the root, each keeping its first face and
// the face just past its range in faceOrder, alone and then with its sibling and its parent
// painted alike: each result's length, then its faces.
function refinedSpread(tree) {
  const out = []
  for (const v of [...Array.from({length: 24}, (_, i) => Math.floor((i * tree.N) / 24)), tree.root]) {
    const [a, b] = parts.range(tree, v)
    const keep = [tree.faceOrder[a], ...(b < tree.F ? [tree.faceOrder[b]] : [])]
    const p = tree.parent[v]
    const same = p < 0 ? [] : [tree.parent.findIndex((q, j) => q === p && j !== v), p]
    for (const faces of [parts.refine(tree, v, {keep}), parts.refine(tree, v, {keep, same})]) {
      out.push(faces.length)
      for (const f of faces) out.push(f)
    }
  }
  return Int32Array.from(out)
}

function hash(array) {
  return createHash("sha256").update(Buffer.from(array.buffer, array.byteOffset, array.byteLength)).digest("hex")
}
