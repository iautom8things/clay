// The ready link is a real gesture on iOS. Desktop can finish an armed download.
export const PrintDelivery = {
  mounted() {
    const ios = /iPad|iPhone|iPod/.test(navigator.userAgent) ||
      (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1)
    this.pushEventTo(this.el, "print_client", {
      platform: navigator.userAgentData?.platform || navigator.platform || "",
      user_agent: navigator.userAgent,
      touch_points: navigator.maxTouchPoints,
    })
    this.handleEvent("print:reset", ({target}) => {
      if (target !== this.el.dataset.target) return
      this.delivered = null
      this.el.replaceChildren()
    })
    this.handleEvent("print:deliver", ({target, url, package: identity}) => {
      if (target !== this.el.dataset.target || this.delivered === identity) return
      this.delivered = identity
      this.el.replaceChildren()
      const link = document.createElement("a")
      link.href = url
      link.download = ""
      link.className = "k-btn k-btn-filled k-btn-lg k-btn-block"
      link.textContent = "Save print file"
      if (ios) {
        const note = document.createElement("p")
        note.textContent = "Your print file is ready. Tap Save to keep it."
        note.setAttribute("role", "status")
        link.addEventListener("click", () => setTimeout(() => this.el.replaceChildren(), 0), {once: true})
        this.el.append(note, link)
      } else {
        this.el.append(link)
        link.click()
        this.el.replaceChildren()
      }
    })
  },
}
