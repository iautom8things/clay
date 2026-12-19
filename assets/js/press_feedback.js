// A selection answers immediately, then the server confirms or restores it.
// Keep these attributes out of LiveView's sticky JS operations so later picks
// from the viewer, the URL or automatic draft following can still update them.
export function selectBeforePush(event) {
  const {group, closest, attr, current, confirm} = event.detail
  if (!["aria-selected", "aria-pressed"].includes(attr)) return
  const container = closest ? event.target.closest(closest) : document.querySelector(group)
  if (!container) return
  const options = [...container.querySelectorAll("[data-server-selected]")]
  const source = event.target.closest("[data-server-selected]")
  if (!options.includes(source)) return

  const paint = selected => options.forEach(option => {
    const on = selected(option)
    option.setAttribute(attr, String(on))
    if (current) {
      option.setAttribute("aria-current", String(on))
      option.toggleAttribute("data-selected", on)
    }
  })
  paint(option => option === source)
  if (!confirm) return

  const observer = new MutationObserver(() => {
    if (source.classList.contains("phx-click-loading")) return
    paint(option => option.dataset.serverSelected === "true")
    observer.disconnect()
  })
  observer.observe(source, {attributes: true, attributeFilter: ["class"]})
}
