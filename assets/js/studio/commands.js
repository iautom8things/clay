export const StudioCommands = {
  mounted() {
    const el = this.el
    const input = el.querySelector('input')
    let before
    const filter = () => {
      const query = input.value.toLocaleLowerCase().trim()
      let count = 0
      for (const item of el.querySelectorAll('[data-command-label]')) {
        item.hidden = !item.dataset.commandLabel.toLocaleLowerCase().includes(query)
        if (!item.hidden) count++
      }
      el.querySelector('#command-empty').hidden = count !== 0
    }
    const open = event => {
      before = document.activeElement
      input.value = event?.detail?.filter || ''
      filter()
      el.showPopover()
      input.focus({preventScroll: true})
    }
    const toggleShortcuts = () => {
      const modal = document.getElementById('shortcuts-modal')
      if (!modal) return
      if (modal.matches(':popover-open')) modal.hidePopover()
      else modal.showPopover()
    }
    const inText = target => !!target?.closest?.('input:not([type=range]):not([type=checkbox]):not([type=radio]):not([type=button]):not([type=submit]), textarea, select, [contenteditable]')
    const keys = event => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'p') {
        const print = el.querySelector('#command-print:not([disabled])')
        if (print) {
          event.preventDefault()
          print.click()
        }
        return
      }
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') {
        event.preventDefault()
        el.matches(':popover-open') ? el.hidePopover() : open()
        return
      }
      if (event.key === '?' && !event.metaKey && !event.ctrlKey && !event.altKey && !inText(event.target)) {
        event.preventDefault()
        if (el.matches(':popover-open')) el.hidePopover()
        toggleShortcuts()
        return
      }
      if (!el.matches(':popover-open')) return
      const items = [...el.querySelectorAll('[data-command-label]:not([hidden]):not([disabled])')]
      if (event.key === 'Enter' && event.target === input) {
        event.preventDefault()
        items[0]?.click()
      } else if (['ArrowDown', 'ArrowUp'].includes(event.key)) {
        event.preventDefault()
        const index = items.indexOf(document.activeElement)
        items[(index + (event.key === 'ArrowDown' ? 1 : -1) + items.length) % items.length]?.focus()
      }
    }
    const click = event => {
      if (!event.target.closest('[data-command-label]:not([disabled])')) return
      el.hidePopover()
    }
    const toggle = event => {
      if (event.newState === 'closed' && (document.activeElement === document.body || el.contains(document.activeElement))) before?.focus({preventScroll: true})
    }
    const availability = event => {
      for (const item of el.querySelectorAll('[data-viewer-tool]')) {
        item.disabled = item.dataset.serverUnavailable === 'true' || !event.detail[item.dataset.viewerTool]
      }
    }
    window.addEventListener('keydown', keys)
    window.addEventListener('clay:commands', open)
    window.addEventListener('clay:shortcuts', toggleShortcuts)
    window.addEventListener('clay:tool-availability', availability)
    el.addEventListener('input', filter)
    el.addEventListener('click', click)
    el.addEventListener('toggle', toggle)
    window.dispatchEvent(new CustomEvent('clay:request-tools'))
    this.filter = filter
    this.cleanup = () => {
      window.removeEventListener('keydown', keys)
      window.removeEventListener('clay:commands', open)
      window.removeEventListener('clay:shortcuts', toggleShortcuts)
      window.removeEventListener('clay:tool-availability', availability)
      el.removeEventListener('input', filter)
      el.removeEventListener('click', click)
      el.removeEventListener('toggle', toggle)
    }
  },
  updated() { this.filter(); window.dispatchEvent(new CustomEvent('clay:request-tools')) },
  destroyed() { this.cleanup() },
}
