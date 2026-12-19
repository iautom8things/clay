export function initReplays() {
  document.querySelectorAll("[data-replay]").forEach(root => {
    const frames = [...root.querySelectorAll("[data-frame]")]
    const steps = [...root.querySelectorAll("[data-step]")]
    const previous = root.querySelector("#replay-previous")
    const next = root.querySelector("#replay-next")
    const play = root.querySelector("#replay-play")
    const progress = root.querySelector("#replay-progress")
    const loading = root.querySelector("#replay-image-loading")
    const error = root.querySelector("#replay-image-error")
    let index = 0
    let timer = null

    const stop = () => {
      clearInterval(timer)
      timer = null
      play.textContent = index === frames.length - 1 ? "Replay walkthrough" : "Play walkthrough"
      play.setAttribute("aria-pressed", "false")
    }
    const show = target => {
      index = target
      frames.forEach((frame, i) => { frame.hidden = i !== index || !frame.complete || frame.naturalWidth === 0 })
      steps.forEach((step, i) => { step.hidden = i !== index })
      previous.disabled = index === 0
      next.disabled = index === frames.length - 1
      progress.textContent = `Step ${index + 1} of ${frames.length}`
      const frame = frames[index]
      loading.hidden = frame.complete
      error.hidden = !(frame.complete && frame.naturalWidth === 0)
      if (!timer || index === frames.length - 1) stop()
    }
    frames.forEach(frame => {
      frame.addEventListener("error", () => {
        if (frames[index] === frame) { frame.hidden = true; loading.hidden = true; error.hidden = false; stop() }
      })
      frame.addEventListener("load", () => {
        if (frames[index] === frame) { frame.hidden = false; loading.hidden = true; error.hidden = true }
      })
    })
    previous.addEventListener("click", () => { stop(); show(Math.max(0, index - 1)) })
    next.addEventListener("click", () => { stop(); show(Math.min(frames.length - 1, index + 1)) })
    play.addEventListener("click", () => {
      if (timer) { stop(); return }
      if (index === frames.length - 1) show(0)
      play.textContent = "Pause walkthrough"
      play.setAttribute("aria-pressed", "true")
      timer = setInterval(() => show(Math.min(frames.length - 1, index + 1)), 3000)
    })
    document.addEventListener("visibilitychange", () => { if (document.hidden) stop() })
    window.addEventListener("pagehide", stop)
    root.querySelector("#replay-controls").hidden = false
    show(0)
  })
}
