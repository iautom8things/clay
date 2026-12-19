import assert from 'node:assert/strict'
import fs from 'node:fs'
import vm from 'node:vm'

const values = new Map([['phx:fallback:LongPoll', 'true']])
const storage = {
  getItem: key => values.get(key) ?? null,
  setItem: (key, value) => values.set(key, value),
  removeItem: key => values.delete(key),
}
class PreviewWebSocket {}
global.window = {
  WebSocket: PreviewWebSocket,
  location: {href: 'http://localhost:4758/'},
  sessionStorage: storage,
  localStorage: storage,
  addEventListener() {},
}
const {Socket, LongPoll} = await import('../../deps/phoenix/priv/static/phoenix.mjs')
const {LiveSocket} = await import('../../deps/phoenix_live_view/priv/static/phoenix_live_view.esm.js')
const source = fs.readFileSync('assets/js/app.js', 'utf8')
const initialization = source.match(/const liveSocket = new LiveSocket\([\s\S]*?\n\}\)/)
assert.ok(initialization, 'the app must construct its LiveSocket')

for (const hosted of [false, true]) {
  const liveSocket = vm.runInNewContext(`${initialization[0]}; liveSocket`, {
    LiveSocket, Socket, window,
    document: {querySelector: selector => hosted && selector === '[data-longpoll-fallback]' ? {} : null},
    csrfToken: 'test', areaHold() {}, colocatedHooks: {}, ModelViewer: {},
    AreaSwitcher: {}, Turnstile: {}, StudioShell: {}, StudioCommands: {}, Viewer: {}, uploaders: {},
  })
  const socket = liveSocket.socket
  const attempted = []
  // Observe the real client's transport choice without opening a network connection.
  socket.transportConnect = () => attempted.push(socket.transport)
  socket.connect()
  assert.equal(socket.longPollFallbackMs, hosted ? 2500 : undefined)
  assert.deepEqual(attempted, [hosted ? LongPoll : PreviewWebSocket])
}
console.log('2 saved-preference cases passed')
