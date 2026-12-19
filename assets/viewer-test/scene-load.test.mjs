import assert from "node:assert/strict"
import {afterEach, test} from "node:test"
globalThis.window = {matchMedia: () => ({matches: false})}
const {Viewer} = await import("../js/viewer/viewer.js")

const realFetch = globalThis.fetch
afterEach(() => { globalThis.fetch = realFetch })

function viewer() {
  return Object.assign(Object.create(Viewer.prototype), {
    state: {loading: 0, scene: true},
    manifest: {objects: [{id: "draft-lid", url: "draft.stl"}]},
    set(values) { Object.assign(this.state, values) },
    applyRows(rows) { this.rows = rows },
  })
}

test("a failed Main manifest fetch replaces the previous draft with Main's legacy model", async () => {
  globalThis.fetch = async () => ({ok: false, status: 404})
  const v = viewer()
  await v.loadScene("main.json", {modelUrl: "main.stl"})
  assert.equal(v.manifest, null)
  assert.deepEqual(v.rows.map(row => [row.id, row.url]), [["main", "main.stl"]])
})

test("a missing Main render clears draft meshes", async () => {
  globalThis.fetch = async () => { throw new Error("disconnected") }
  const v = viewer()
  await v.loadScene("main.json")
  assert.deepEqual(v.rows, [])
})

test("a Main with only a legacy model replaces a draft without fetching a manifest", () => {
  const v = viewer()
  v.setLegacy({modelUrl: "starter.stl"})
  assert.equal(v.manifest, null)
  assert.deepEqual(v.rows.map(row => row.url), ["starter.stl"])
})
