// Renders OpenSCAD sources with the WebAssembly build. The module is compiled once;
// every render gets a fresh instance, so no state or memory carries over.
// openscad_worker.js runs it off the main thread; the Sketch page's
// ?thread=main runs it on the page, where DevTools CPU throttling reaches it.
//
// In:  {type: "init", js, wasm}
//      {type: "render", id, files: {path: text}, main, defines: [[name, literal]]}
// Out: {type: "ready", compileMs} | {type: "failed", error}
//      {type: "done", id, stl, ms, instantiateMs, memory, log}
//      {type: "error", id, ms, memory, log}
// Each handler calls post(reply, transfer).

let factory = null
let module = null

export function handle(data, post) {
  if (data.type === "init") return init(data, post)
  if (data.type === "render") return render(data, post)
}

async function init({js, wasm}, post) {
  try {
    const started = performance.now()
    const [imported, compiled] = await Promise.all([import(js), WebAssembly.compileStreaming(fetch(wasm))])
    factory = imported.default
    module = compiled
    post({type: "ready", compileMs: performance.now() - started})
  } catch (e) {
    post({type: "failed", error: String(e?.message || e)})
  }
}

async function render({id, files, main, defines}, post) {
  const log = []
  let memory = null
  let ms = 0
  const started = performance.now()
  try {
    // A rejected instantiate (out of memory on a phone, say) must fail the render,
    // or Emscripten's factory promise never settles.
    let rejectInstantiate
    const instantiateFailed = new Promise((_, reject) => (rejectInstantiate = reject))
    const instance = await Promise.race([
      factory({
        noInitialRun: true,
        print: line => log.push(line),
        printErr: line => log.push(line),
        instantiateWasm(imports, done) {
          WebAssembly.instantiate(module, imports).then(inst => {
            memory = Object.values(inst.exports).find(e => e instanceof WebAssembly.Memory)
            done(inst, module)
          }, rejectInstantiate)
          return {}
        },
      }),
      instantiateFailed,
    ])
    const instantiateMs = performance.now() - started

    const fs = instance.FS
    fs.mkdir("/work")
    for (const [path, text] of Object.entries(files)) {
      const dir = path.split("/").slice(0, -1).join("/")
      if (dir) mkdirs(fs, `/work/${dir}`)
      fs.writeFile(`/work/${path}`, text)
    }
    fs.chdir("/work")

    const args = [main, "--backend=manifold", "--export-format=binstl", "-o", "out.stl"]
    for (const [name, literal] of defines) args.push("-D", `${name}=${literal}`)

    const renderStarted = performance.now()
    const code = instance.callMain(args)
    ms = performance.now() - renderStarted
    const bytes = memory?.buffer.byteLength || 0

    if (code !== 0) return post({type: "error", id, ms, memory: bytes, log})
    const stl = fs.readFile("out.stl").buffer
    post({type: "done", id, stl, ms, instantiateMs, memory: bytes, log}, [stl])
  } catch (e) {
    log.push(String(e?.message || e))
    post({type: "error", id, ms, memory: memory?.buffer.byteLength || 0, log})
  }
}

function mkdirs(fs, dir) {
  let path = ""
  for (const part of dir.split("/").filter(Boolean)) {
    path += `/${part}`
    try {
      fs.mkdir(path)
    } catch {
      // already there
    }
  }
}
