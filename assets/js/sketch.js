import {handle} from "./openscad_runner.js"

// The Sketch spike page (/dev/sketch): renders the chosen template in the browser
// with the OpenSCAD WebAssembly build, shows it in the viewer and exports the STL.
// The server sends the template ("sketch:template"); the sliders stay in the
// browser, and every render reports its numbers back ("sketch_rendered").
export const sketch = Viewer => ({
  mounted() {
    this.viewer = new Viewer(this.el.querySelector("[data-sketch-viewer]"), {})
    this.form = () => document.getElementById(this.el.dataset.form)
    this.template = null
    this.seq = 0
    this.busy = false
    this.pending = false
    this.stl = null

    const reply = data => this.message(data)
    this.worker = this.el.dataset.thread === "main" ? onPage(reply) : inWorker(this.el.dataset.worker, reply)
    this.started = performance.now()
    this.worker.postMessage({type: "init", js: this.el.dataset.openscadJs, wasm: this.el.dataset.openscadWasm})

    this.handleEvent("sketch:template", template => {
      this.template = template
      this.queue()
    })
    // Sliders, switches and pickers: re-render with the latest values, one render at a time.
    this.onInput = e => {
      if (e.target.closest(`#${this.el.dataset.form}`)) this.queue()
    }
    document.addEventListener("input", this.onInput)
    document.addEventListener("change", this.onInput)
    this.el.addEventListener("sketch:download", () => this.download())
  },

  destroyed() {
    document.removeEventListener("input", this.onInput)
    document.removeEventListener("change", this.onInput)
    this.worker.terminate()
    this.viewer.destroy?.()
    if (this.url) URL.revokeObjectURL(this.url)
  },

  message(data) {
    switch (data.type) {
      case "ready":
        this.ready = true
        this.loadMs = performance.now() - this.started
        this.pushEvent("sketch_rendered", {state: "ready", load_ms: Math.round(this.loadMs)})
        return this.queue()
      case "failed":
        return this.pushEvent("sketch_rendered", {state: "failed", log: data.error})
      case "done":
      case "error":
        return this.finished(data)
    }
  },

  queue() {
    if (!this.ready || !this.template) return
    if (this.busy) return (this.pending = true)
    this.busy = true
    this.pending = false
    const {source, library, name, types} = this.template
    this.rendering = name
    this.sent = performance.now()
    this.worker.postMessage({
      type: "render",
      id: ++this.seq,
      main: `${name}.scad`,
      files: {[`${name}.scad`]: source, ".clay/clay.scad": library},
      defines: this.defines(types),
    })
    this.pushEvent("sketch_rendered", {state: "rendering"})
  },

  // The forms' values as -D overrides; strings are quoted, numbers pass as typed.
  defines(types) {
    const form = this.form()
    if (!form) return []
    const values = new Map()
    for (const f of form.querySelectorAll("form")) {
      for (const [name, value] of new FormData(f)) if (name in types) values.set(name, value)
    }
    return [...values].map(([name, value]) => [name, types[name] === "string" ? JSON.stringify(value) : value])
  },

  // busy stays set until the mesh is on screen, so two setModel calls never overlap.
  async finished(data) {
    const report = {
      state: data.type === "done" ? "done" : "error",
      template: this.rendering,
      render_ms: Math.round(data.ms),
      memory: data.memory,
      log: data.log.filter(l => /ERROR|WARNING/.test(l)).slice(-6).join("\n"),
    }
    if (data.type === "done") {
      this.stl = {name: this.rendering, bytes: data.stl}
      report.bytes = data.stl.byteLength
      report.triangles = Math.max(0, (data.stl.byteLength - 84) / 50)
      const previous = this.url
      // The viewer picks a loader by extension; a blob URL carries it in the fragment.
      this.url = `${URL.createObjectURL(new Blob([data.stl], {type: "model/stl"}))}#.stl`
      try {
        await this.viewer.setModel(this.url)
      } finally {
        if (previous) URL.revokeObjectURL(previous.split("#")[0])
      }
    }
    report.total_ms = Math.round(performance.now() - this.sent)
    this.busy = false
    this.pushEvent("sketch_rendered", report)
    if (this.pending) this.queue()
  },

  // Only the current template's mesh: a switch mid-render leaves the old one in this.stl.
  download() {
    if (!this.stl || this.stl.name !== this.template?.name) return
    const a = document.createElement("a")
    a.href = URL.createObjectURL(new Blob([this.stl.bytes], {type: "model/stl"}))
    a.download = `${this.stl.name}.stl`
    a.click()
    setTimeout(() => URL.revokeObjectURL(a.href), 1000)
  },
})

function inWorker(url, reply) {
  const worker = new Worker(url, {type: "module"})
  worker.onmessage = ({data}) => reply(data)
  // A bundle that 404s or throws at top level never answers "init".
  worker.onerror = e => reply({type: "failed", error: e.message || "The OpenSCAD worker didn't start"})
  return worker
}

// The renderer on the page instead (?thread=main), for measuring under DevTools CPU
// throttling, which slows pages but not workers. It blocks the page while it renders.
function onPage(reply) {
  return {postMessage: data => setTimeout(() => handle(data, reply)), terminate: () => {}}
}
