import {Worker} from "node:worker_threads"

// Execute the production module-worker protocol with Node's message-port boundary.
export async function worker() {
  const entry = new URL("../js/viewer/mesh_worker.js", import.meta.url).href
  const thread = new Worker(`
    const {parentPort} = require('node:worker_threads');
    import(${JSON.stringify(entry)}).then(({serveMeshes}) => {
      const port = {postMessage: (data, transfer) => parentPort.postMessage(data, transfer)};
      serveMeshes(port);
      parentPort.on('message', data => port.onmessage({data}));
    });`, {eval: true})
  const adapter = {postMessage: (data, transfer) => thread.postMessage(data, transfer), terminate: () => thread.terminate()}
  thread.on("message", data => adapter.onmessage?.({data}))
  thread.on("error", error => adapter.onerror?.(error))
  return adapter
}
