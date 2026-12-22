const unconfirmed = "Could not confirm your request. Check your conversation before sending it again."
const key = el => `clay:unsent:${el.dataset.project}`

function read(el) {
  try { return JSON.parse(sessionStorage.getItem(key(el))) } catch { return null }
}

function write(el, state) {
  try {
    if (state) sessionStorage.setItem(key(el), JSON.stringify(state))
    else sessionStorage.removeItem(key(el))
  } catch { /* The field still keeps its text if storage is unavailable. */ }
}

function note(form, text) {
  let line = form.querySelector("[data-delivery-note]")
  if (!line) {
    line = document.createElement("p")
    line.dataset.deliveryNote = ""
    line.className = "kc-footnote kc-queued"
    line.setAttribute("role", "status")
    form.appendChild(line)
  }
  line.textContent = text
  line.hidden = false
}

function clearNote(form) {
  const line = form.querySelector("[data-delivery-note]")
  if (line) {
    line.textContent = ""
    line.hidden = true
  }
}

export function canQueueComposer(el) {
  return !document.getElementById('open-question') && !el.form.querySelector('.kc-attachments')
}

export const composerDelivery = {
  refresh(el) {
    const saved = read(el)
    if (saved?.state === "queued") note(el.form, "Sends when Clay reconnects")
    else if (saved?.state === "held") note(el.form, "Review this message before sending it.")
    else if (saved?.state === "sent-unconfirmed" && saved.recovered) note(el.form, unconfirmed)
    else clearNote(el.form)
  },
  edited(el) {
    const saved = read(el)
    if (["sent-unconfirmed", "held"].includes(saved?.state) && el.value !== saved.text) {
      this.confirm(el)
      return
    }
    if (saved?.state !== "queued") return
    if (el.value.trim() === "") this.confirm(el)
    else {
      write(el, {...saved, text: el.value})
      this.refresh(el)
    }
  },
  recover(el) {
    const saved = read(el)
    if (!saved || typeof saved.text !== "string") {
      this.confirm(el)
      return
    }
    // The server still holds this first message, so it certainly wasn't sent.
    if (el.dataset.held && saved.state === "sent-unconfirmed" && saved.text.trim() !== "") {
      el.value = saved.text
      el.dispatchEvent(new Event("input", {bubbles: true}))
      this.confirm(el)
      return
    }
    if (saved.text.trim() === "" ||
        (["sent-unconfirmed", "held"].includes(saved.state) && el.value.trim() !== "" && el.value !== saved.text)) {
      this.confirm(el)
      return
    }
    if (saved.state === "queued" && !canQueueComposer(el)) saved.state = "held"
    write(el, {...saved, recovered: true})
    el.value = saved.text
    el.dispatchEvent(new Event("input", {bubbles: true}))
    this.refresh(el)
    // A queued request never reached LiveView. An unconfirmed one may have.
    if (saved.state === "queued") queueMicrotask(() => {
      if (read(el)?.state === "queued") el.form.requestSubmit()
    })
  },
  confirm(el) {
    write(el, null)
    clearNote(el.form)
  },
}

export function guardSubmits(liveSocket) {
  window.addEventListener("input", event => {
    if (event.target.matches?.("#composer-form textarea[data-project]")) {
      composerDelivery.edited(event.target)
    }
  }, true)

  window.addEventListener("click", event => {
    const stop = event.target.closest?.(".kc-stop")
    if (!stop || liveSocket.main?.isConnected() === true) return
    event.preventDefault()
    event.stopImmediatePropagation()
    note(stop.closest("form") || document.querySelector("#composer-form") || stop.parentElement,
      "Offline. Stop works when Clay reconnects.")
  }, true)

  window.addEventListener("submit", event => {
    const form = event.target
    if (!form.matches("form[phx-submit]")) return
    const connected = liveSocket.main?.isConnected() === true
    const composer = form.id === "composer-form" && form.querySelector("textarea[data-project]")

    if (!connected) {
      event.preventDefault()
      event.stopImmediatePropagation()
      if (composer && canQueueComposer(composer)) {
        if (composer.value.trim() === "") {
          composerDelivery.confirm(composer)
          return
        }
        const saved = read(composer)
        // A second tap cannot turn a possibly delivered request into an automatic retry.
        const uncertain = saved?.state === "sent-unconfirmed" && saved.text === composer.value
        write(composer, {text: composer.value, state: uncertain ? "sent-unconfirmed" : "queued", recovered: uncertain})
        composerDelivery.refresh(composer)
      } else {
        note(form, "Offline. Try again when Clay reconnects.")
      }
    } else {
      clearNote(form)
      if (composer) {
        write(composer, composer.value.trim() === "" ? null : {text: composer.value, state: "sent-unconfirmed"})
      }
    }
  }, true)
}
