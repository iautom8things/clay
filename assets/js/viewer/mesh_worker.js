import {graph} from "./mesh.js"
import {prepareSTL, buffers, MESH_VERSION} from "./mesh_prepare.js"

// Static imports keep all 3D code in Studio's viewer-only entry. A worker loads
// that cached entry too; only the worker installs this message handler.
export const createMeshWorker = () => new Worker(new URL(import.meta.url), {type: "module", name: "clay-mesh"})

export function serveMeshes(port) {
  port.onmessage = async ({data}) => {
    try {
      if (data.type === "graph") {
        const prepared = graph(data.position)
        port.postMessage({type: "graph", prepared}, [...buffers(prepared)])
      } else if (data.type === "fetch" || data.type === "source") {
        let source = data.source
        if (data.type === "fetch") {
          const response = await fetch(data.url, {credentials: "same-origin"})
          if (!response.ok) throw new Error(`${response.status} ${data.url}`)
          source = await response.arrayBuffer()
        }
        port.postMessage({type: "source", bytes: source.byteLength})
        const digest = await crypto.subtle.digest("SHA-256", source)
        const hash = Array.from(new Uint8Array(digest), x => x.toString(16).padStart(2, "0")).join("")
        // Transfer ownership with the hash so duplicate bytes never outlive the lookup.
        port.postMessage({type: "hash", key: `${MESH_VERSION}:${hash}`, source}, [source])
      } else if (data.type === "prepare") {
        const prepared = prepareSTL(data.source, data.key.split(":").at(-1))
        port.postMessage({type: "mesh", prepared}, [...buffers(prepared)])
      }
    } catch (error) {
      port.postMessage({type: "error", message: error.message})
    }
  }
}

if (typeof WorkerGlobalScope !== "undefined" && globalThis instanceof WorkerGlobalScope) serveMeshes(globalThis)
