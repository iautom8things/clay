import * as THREE from "three"

// The routed harness observes the production hook. It keeps the real shell, controls,
// event handlers and hit testing, while nav-check supplies the same A1 mesh bytes.
const hook = window.liveSocket.main.getHook(document.getElementById("viewer"))
const pushes = []
const send = hook.studio.pushEvent.bind(hook.studio)
hook.studio.pushEvent = (event, payload, ...rest) => {
  pushes.push({event, payload})
  return send(event, payload, ...rest)
}
window.viewerTest = {
  THREE,
  pushes,
  viewer: () => hook.viewer,
  frame: () => new Promise(resolve => requestAnimationFrame(resolve)),
  push: (event, payload) => hook.studioHandlers.get(event)(payload),
}
