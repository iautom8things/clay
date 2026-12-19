// @tag spec: "clay.studio_sheets.registration"
// @tag spec: "clay.studio_sheets.fallback"
import test from "node:test"
import assert from "node:assert/strict"
import * as THREE from "three"
import {registration, choose, shown} from "../js/studio/sheets.js"

// The phone stand's first layout sheet and the parts its turn published, in mm.
const plan = {origin: [0, 0, 0], plane: {u: [1, 0, 0], v: [0, 1, 0]}, body_bounds: [-35, -34, 35, 54]}
const side = {origin: [0, 0, 0], plane: {u: [0, 1, 0], v: [0, 0, 1]}, body_bounds: [-34, 0, 54, 123.27]}
const entry = (id, role, min, max, at = [0, 0, 0]) => ({
  row: {id, role}, box: new THREE.Box3(new THREE.Vector3(...min), new THREE.Vector3(...max)),
  group: {matrix: new THREE.Matrix4().makeTranslation(...at)},
})
const stand = entry("stand", "part", [-35, -33.607155, 0], [35, 54, 123.004372])
const phone = entry("phone", "fixture", [-39, -6, 0], [39, 6, 160], [0, -5.94, 47.8])
const probe = entry("probe", "part", [0, 2.2, -13.012436], [44, 29.799999, 2])
const clip = entry("cable_clip", "part", [-12.5, -4, -13.012436], [12.5, 4, 10.030225], [0, 44, 15.5])

test("a side view through the middle of a centred part registers and stands behind it", () => {
  const match = registration(side, stand.box, stand.group.matrix)
  assert.equal(match.ok, true)
  assert.ok(match.error < 0.5, `error ${match.error}`)
  // The pane moves along the view normal (+x) to the part's far face at x = -35.
  assert.ok(Math.abs(match.offset.x + 35) < 1e-9)
  assert.equal(registration(plan, stand.box, stand.group.matrix).ok, true)
})

test("a view plane outside the part still fails on depth", () => {
  const off = {...side, origin: [50, 0, 0]}
  const match = registration(off, stand.box, stand.group.matrix)
  assert.equal(match.ok, false)
  assert.ok(Math.abs(match.error - 15) < 1e-9)
})

test("a fixture, a probe or a small part arriving first neither settles nor demotes the sheet", () => {
  assert.equal(choose([plan, side], [phone]), null)
  assert.equal(choose([plan, side], [phone, probe, clip]), null)
  const choice = choose([plan, side], [phone, probe, clip, stand])
  assert.equal(choice.entry.row.id, "stand")
  assert.equal(choice.ok, true)
})

test("a part of the drawn size that disagrees is the mismatch", () => {
  const shifted = entry("stand", "part", [-35, -33.607155, 0], [35, 54, 123.004372], [6, 0, 0])
  const choice = choose([plan, side], [shifted])
  assert.equal(choice.ok, false)
  assert.ok(choice.error > 3)
  // A later agreeing part wins over the mismatch, which is how a side pane returns to the stage.
  assert.equal(choose([plan, side], [shifted, stand]).ok, true)
})

test("a sheet drawn on Main shows while the stage follows the turn's draft", () => {
  const main = {seq: 88, data: {}}, records = new Map([["main", main]])
  assert.equal(shown(records, "draft:phone-stand-and-cable-clip"), main)
  const draft = {seq: 120, data: {}}
  records.set("draft:phone-stand-and-cable-clip", draft)
  assert.equal(shown(records, "draft:phone-stand-and-cable-clip"), draft)
  assert.equal(shown(records, "main"), main)
  assert.equal(shown(new Map([["main", {seq: 1}]]), "main"), null)
})
