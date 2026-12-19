import {installFeedback} from './feedback'

export const StudioShell = {
  mounted() {
    const shell = this.el.closest('.shell')
    const panel = document.getElementById('project-sheet-panel')
    const pill = this.el.querySelector('#talk-pill')
    const sheet = document.getElementById('project-sheet')
    this.js().ignoreAttributes(shell, ['data-collapsed', 'data-reconnecting'])
    this.js().ignoreAttributes(sheet, ['inert', 'hidden', 'data-state'])
    let focusBefore = null
    const layout = () => shell.dispatchEvent(new CustomEvent('clay:shell-layout'))
    const collapse = () => {
      focusBefore = shell.contains(document.activeElement) ? document.activeElement : null
      shell.dataset.collapsed = 'true'
      sheet.inert = true
      pill.hidden = false
      pill.focus({preventScroll: true})
      layout()
    }
    const restore = () => {
      delete shell.dataset.collapsed
      sheet.inert = false
      pill.hidden = true
      layout()
      const focus = focusBefore?.isConnected ? focusBefore : document.getElementById('tab-chat')
      focus?.focus({preventScroll: true})
    }
    const placePicked = () => document.getElementById('area-switcher')?.hidePopover()
    const popover = event => document.getElementById(event.detail.id)?.showPopover()
    shell.addEventListener('clay:collapse', collapse)
    shell.addEventListener('clay:place-picked', placePicked)
    shell.addEventListener('clay:popover', popover)
    pill.addEventListener('click', restore)
    let revealOperations = false
    const scrollOperations = () => {
      const entries = document.getElementById('operation-entries')
      if (!revealOperations || !entries?.offsetParent) return
      entries.scrollIntoView({block: 'end'})
      revealOperations = false
    }
    const operations = new MutationObserver(scrollOperations)
    operations.observe(panel, {subtree: true, childList: true, attributes: true, attributeFilter: ['class', 'hidden']})
    const reveal = event => {
      if (shell.dataset.collapsed && event.target.closest('[phx-value-tab], [data-command-label]')) restore()
      if (event.target.closest('[data-job-signal]')) {
        sheet.dispatchEvent(new CustomEvent('k:set-detent', {detail: {detent: 'large'}}))
        revealOperations = true
        requestAnimationFrame(scrollOperations)
      }
    }
    shell.addEventListener('click', reveal)
    const resize = new ResizeObserver(layout)
    resize.observe(panel)
    this.feedback = installFeedback(shell, this.liveSocket)
    this.cleanup = () => {
      resize.disconnect()
      operations.disconnect()
      this.feedback.destroy()
      shell.removeEventListener('clay:collapse', collapse)
      shell.removeEventListener('clay:place-picked', placePicked)
      shell.removeEventListener('clay:popover', popover)
      shell.removeEventListener('click', reveal)
      pill.removeEventListener('click', restore)
    }
  },
  disconnected() { this.feedback?.setConnected(false) },
  reconnected() { this.feedback?.setConnected(true) },
  destroyed() { this.cleanup() },
}
