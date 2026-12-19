let api

function loadAPI() {
  if (window.turnstile) return Promise.resolve(window.turnstile)
  if (!api) {
    api = new Promise((resolve, reject) => {
      const script = document.createElement("script")
      script.src = "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit"
      script.async = true
      script.onload = () => resolve(window.turnstile)
      script.onerror = () => { script.remove(); api = null; reject(new Error("Human check unavailable")) }
      document.head.appendChild(script)
    })
  }
  return api
}

export const Turnstile = {
  mounted() {
    this.token = this.el.querySelector("input")
    this.status = this.el.querySelector("[data-challenge-status]")
    this.retry = this.el.querySelector("[data-retry]")
    this.retry.addEventListener("click", () => this.renderWidget())
    this.handleEvent("reset-turnstile", () => {
      this.token.value = ""
      this.status.textContent = "Checking again…"
      this.retry.hidden = true
      if (this.widget != null) {
        window.turnstile.reset(this.widget)
      } else {
        this.renderWidget()
      }
    })
    this.themeObserver = new MutationObserver(() => this.renderWidget())
    this.themeObserver.observe(document.documentElement, {attributes: true, attributeFilter: ["data-theme"]})
    this.renderWidget()
  },
  async renderWidget() {
    const renderID = this.renderID = (this.renderID || 0) + 1
    this.token.value = ""
    this.status.textContent = "Loading the human check…"
    this.retry.hidden = true
    try {
      const turnstile = await loadAPI()
      if (this.gone || renderID !== this.renderID) return
      if (this.widget != null) turnstile.remove(this.widget)
      this.widget = turnstile.render(this.el.querySelector("[data-widget]"), {
        sitekey: this.el.dataset.sitekey,
        action: this.el.dataset.action || "founder_reservation",
        size: "flexible",
        theme: document.documentElement.dataset.theme || "auto",
        "response-field": false,
        callback: token => {
          this.token.value = token
          this.status.textContent = "Human check complete"
          this.retry.hidden = true
        },
        "expired-callback": () => {
          this.token.value = ""
          this.status.textContent = "Human check expired. Please try again."
          this.retry.hidden = false
        },
        "error-callback": () => {
          this.token.value = ""
          this.status.textContent = "Couldn't load the human check. Please try again."
          this.retry.hidden = false
        },
      })
    } catch (_) {
      if (this.gone || renderID !== this.renderID) return
      this.status.textContent = "Couldn't load the human check. Please try again."
      this.retry.hidden = false
    }
  },
  destroyed() {
    this.gone = true
    this.themeObserver.disconnect()
    if (this.widget != null) window.turnstile.remove(this.widget)
  },
}
