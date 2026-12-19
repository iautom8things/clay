// Legacy event names still open chapter detail. No modal or focus trap owns it.
export class ChapterDetail {
  constructor() {
    this.abort = new AbortController()
    document.addEventListener("k:open", event => {
      if (!["history-sheet", "pad-sheet"].includes(event.target.id) || event.target.getAttribute("role") !== "region") return
      event.target.hidden = false
      event.target.dataset.show = "true"
      const loading = event.target.querySelector("[data-detail-loading]")
      if (loading) loading.hidden = false
    }, {capture: true, signal: this.abort.signal})
    document.addEventListener("keydown", event => {
      if (event.key !== "Escape" || event.defaultPrevented) return
      if (document.querySelector(":popover-open, .k-sheet-root[data-modal=true]:not([hidden])")) return
      const pad = document.getElementById("pad-sheet")
      if (pad && !pad.hidden) {
        event.preventDefault()
        document.getElementById("chapter-detail-close")?.click()
        return
      }
      const history = document.getElementById("history-sheet")
      if (history && !history.hidden) {
        event.preventDefault()
        document.getElementById("history-close")?.click()
      }
    }, {signal: this.abort.signal})
  }
  destroy() { this.abort.abort() }
}
