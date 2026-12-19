import {canQueueComposer} from "../composer_delivery.js"

const SERVER = '[phx-click], [phx-change], [phx-submit], [data-server-action], #viewer-split-row button, #viewer-colors-row button, #viewer-colors-pick button, #viewer-colors-pill, #viewer-texture-pill, .cv-plates-turn button'
const PENDING = '.phx-click-loading, .phx-submit-loading, [data-loading=true], [aria-busy=true], [data-status=running]'

// A reconnect reads the same operation's state. It never replays a mutation.
export function installFeedback(shell, liveSocket, {watchdogMs = 8000} = {}) {
  const timers = new Map()
  const disabled = new Map()
  let pressed, clearPress, observer, reconnecting = false, connectionDown = false
  const note = shell.querySelector('#shell-watchdog')
  const connection = shell.querySelector('#shell-reconnecting')
  const ordinaryComposer = target => {
    const composer = target.closest('#composer-form')?.querySelector('#composer')
    return composer && !target.closest('[phx-click], input[type=file]') && canQueueComposer(composer)
  }
  const block = event => {
    if (!reconnecting || !event.target.closest(SERVER) || ordinaryComposer(event.target)) return
    event.preventDefault()
    event.stopImmediatePropagation()
  }
  const press = event => {
    const target = event.target.closest('button, a, [role=button]')
    if (!target || target.disabled || !shell.contains(target)) return
    pressed?.removeAttribute('data-pressed')
    pressed = target
    target.setAttribute('data-pressed', '')
  }
  const release = () => {
    clearTimeout(clearPress)
    clearPress = setTimeout(() => pressed?.removeAttribute('data-pressed'), 120)
  }
  const scan = () => {
    reconnecting = connectionDown || liveSocket.main?.isConnected() !== true || !!shell.closest('.phx-client-error, .phx-server-error')
    shell.toggleAttribute('data-reconnecting', reconnecting)
    connection.hidden = !reconnecting
    if (!reconnecting) {
      for (const [el, was] of disabled) {
        if (el.isConnected) { el.disabled = was; el.removeAttribute('data-reconnect-disabled') }
      }
      disabled.clear()
    } else {
      for (const el of shell.querySelectorAll('button, input, select, textarea')) {
        if (!el.closest(SERVER) || ordinaryComposer(el) || el.closest('#shell-watchdog')) continue
        if (!disabled.has(el)) disabled.set(el, el.disabled)
        if (!el.disabled) el.disabled = true
        if (!el.hasAttribute('data-reconnect-disabled')) el.setAttribute('data-reconnect-disabled', '')
      }
    }
    const pending = new Set(shell.querySelectorAll(PENDING))
    for (const [el, record] of timers) {
      if (!pending.has(el)) { clearTimeout(record.timer); timers.delete(el) }
    }
    for (const el of pending) {
      const previous = timers.get(el)
      const progress = el.dataset.jobProgress
      if (previous && previous.progress === progress) continue
      if (previous) clearTimeout(previous.timer)
      const record = {slow: false, progress}
      record.timer = setTimeout(() => { record.slow = true; show() }, watchdogMs)
      timers.set(el, record)
    }
    show()
  }
  const show = () => { note.hidden = ![...timers.values()].some(record => record.slow) }
  const retry = () => {
    liveSocket.disconnect(() => liveSocket.connect())
  }
  shell.querySelector('#shell-retry').addEventListener('click', retry)
  for (const name of ['click', 'change', 'submit']) shell.addEventListener(name, block, true)
  shell.addEventListener('pointerdown', press, true)
  // A swipe on a scrolling strip ends in pointercancel, not pointerup.
  window.addEventListener('pointerup', release)
  window.addEventListener('pointercancel', release)
  const viewer = shell.querySelector('#viewer')
  const relevant = records => !viewer || records.some(r => {
    if (!viewer.contains(r.target)) return true
    if (r.type === 'attributes') return true
    for (const list of [r.addedNodes, r.removedNodes]) {
      for (const n of list) {
        if (n.nodeType === 1 && (n.matches?.(PENDING) || n.querySelector?.(PENDING))) return true
      }
    }
    return false
  })
  observer = new MutationObserver(records => { if (relevant(records)) scan() })
  observer.observe(shell.closest('[data-phx-main]') || shell.parentElement, {subtree: true, childList: true, attributes: true, attributeFilter: ['class', 'data-loading', 'aria-busy', 'data-status', 'data-job-progress', 'disabled']})
  scan()
  return {
    setConnected(connected) { connectionDown = !connected; scan() },
    destroy() {
      observer.disconnect()
      for (const record of timers.values()) clearTimeout(record.timer)
      clearTimeout(clearPress)
      pressed?.removeAttribute('data-pressed')
      for (const name of ['click', 'change', 'submit']) shell.removeEventListener(name, block, true)
      shell.removeEventListener('pointerdown', press, true)
      window.removeEventListener('pointerup', release)
      window.removeEventListener('pointercancel', release)
      shell.querySelector('#shell-retry').removeEventListener('click', retry)
    },
  }
}
