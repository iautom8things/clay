// Run on a project with a completed Compare round whose contenders can be taken:
// make viewer-check CHECK=multicam-dock DEVICE=phone ROUND_URL=http://localhost:4747/p/<id>
// (and DEVICE=desktop). Make passes ROUND_URL as ?roundUrl=; run by hand, it checks the open page.
// 9 checks: one per size, Talk open and collapsed, Grid and Lead (desktop adds a
// third size, so 13 there), then one for the end control.
async page => {
  const roundUrl = new URL(page.url()).searchParams.get('roundUrl')
  if (roundUrl) await page.goto(roundUrl)
  await page.waitForSelector('.phx-connected #viewer')
  const repick = page.getByRole('button', {name: 'Pick a different one', exact: true})
  if (await repick.isVisible()) await repick.click()
  await page.waitForFunction(() => window.liveSocket?.main?.getHook(document.getElementById('viewer'))?.studio?.viewer?.stage.visible.length > 1)
  const expectedTakes = await page.evaluate(() => liveSocket.main.getHook(document.getElementById('viewer')).studio.viewer.stage.multicam.round.contenders.length)
  if (expectedTakes < 2) throw Error('The check requires at least two takeable contenders')
  const original = page.viewportSize(), results = []
  const sizes = original.width < 640 ? [original, {width: 844, height: 390}] : [original, {width: 1280, height: 800}, {width: 1024, height: 768}]
  const strip = page.locator('.mc-views')
  for (const size of sizes) {
    await page.setViewportSize(size)
    for (const collapsed of [false, true]) {
      const shell = page.locator('.shell').first()
      const isCollapsed = await shell.evaluate(el => el.hasAttribute('data-collapsed'))
      if (collapsed !== isCollapsed) {
        await page.getByRole('button', {name: collapsed ? 'Collapse conversation' : 'Talk', exact: true}).click()
      }
      // A one-row capsule that runs out of room scrolls its view controls. Each
      // must come fully into view when it takes focus, clear of the end control.
      const overflows = await strip.evaluate(el => el.scrollWidth > el.clientWidth)
      if (size.height <= 500 || overflows) {
        for (const control of await page.locator('.mc-controls :is(button, select):visible').all()) {
          await control.focus()
          await control.scrollIntoViewIfNeeded()
          const reach = await control.evaluate(el => {
            const r = el.getBoundingClientRect(), bar = el.closest('.mc-controls')
            const hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2)
            return {touch: getComputedStyle(el).touchAction, stripTouch: getComputedStyle(bar).touchAction,
              rect: [r.x, r.y, r.width, r.height], inside: r.left >= 0 && r.right <= innerWidth,
              reachable: hit === el || el.contains(hit)}
          })
          const touch = size.height > 500 || (reach.touch === 'pan-x' && reach.stripTouch === 'pan-x')
          if (!touch || reach.rect[3] < 44 || !reach.inside || !reach.reachable) {
            throw Error('A comparison control is unreachable: ' + JSON.stringify({size, collapsed, ...reach}))
          }
        }
        await strip.evaluate(el => {el.scrollLeft = 0; document.activeElement?.blur()})
      }
      // The end control stays in the bar and uncovered wherever the strip scrolls.
      for (const at of ['start', 'end']) {
        await strip.evaluate((el, at) => {el.scrollLeft = at === 'start' ? 0 : el.scrollWidth}, at)
        const placed = await page.locator('#multicam-end-control').evaluate(el => {
          const r = el.getBoundingClientRect(), bar = el.closest('.mc-controls').getBoundingClientRect()
          const hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2)
          return {rect: [r.x, r.y, r.width, r.height], label: el.textContent,
            inBar: r.left >= bar.left - 0.5 && r.right <= bar.right + 0.5 && r.top >= bar.top - 0.5 && r.bottom <= bar.bottom + 0.5,
            inside: r.left >= 0 && r.right <= innerWidth, reachable: hit === el || el.contains(hit)}
        })
        if (!placed.inBar || !placed.inside || !placed.reachable || placed.rect[2] === 0) {
          throw Error('The end control left the bar: ' + JSON.stringify({size, collapsed, at, ...placed}))
        }
      }
      await strip.evaluate(el => {el.scrollLeft = 0})
      for (const mode of ['Grid', 'Lead']) {
        await page.getByRole('button', {name: mode, exact: true}).click()
        await page.evaluate(() => liveSocket.main.getHook(document.getElementById('viewer')).studio.viewer.stage.multicam.queue)
        await page.waitForFunction(() => {
          const v = liveSocket.main.getHook(document.getElementById('viewer')).studio.viewer
          return !v.state.notice && !document.querySelector('.shell').getAnimations({subtree: true}).some(a => a.playState === 'running' && a.effect?.getTiming().iterations !== Infinity)
        })
        // A closed Take is disabled and still on show: it counts, and it must clear
        // the tile's words like an open one.
        const controls = await page.evaluate(() => [...document.querySelectorAll('.mc-actions button, .cv-bar button')].filter(el => (!el.disabled || el.closest('.mc-actions')) && el.getClientRects().length).map(el => {
          const r = el.getBoundingClientRect(), hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2)
          const tile = el.closest('.mc-tile')
          const labels = tile ? [...tile.querySelectorAll('.mc-label, .mc-status, .mc-reason')].filter(label => label.getClientRects().length).map(label => label.getBoundingClientRect().toJSON()) : []
          const clearOfLabels = labels.every(b => {
            return r.right <= b.left || r.left >= b.right || r.bottom <= b.top || r.top >= b.bottom
          })
          return {label: el.getAttribute('aria-label') || el.textContent, feed: tile?.dataset.feed || 'viewer', width: r.width, height: r.height, rect: [r.x,r.y,r.width,r.height], labels: labels.map(b => [b.x,b.y,b.width,b.height]), clearOfLabels,
            inside: r.left >= 0 && r.top >= 0 && r.right <= innerWidth && r.bottom <= innerHeight,
            reachable: hit === el || el.contains(hit)}
        }))
        // Every contender's reason shows at least one line, on a tile of any size.
        const reasons = await page.evaluate(() => [...document.querySelectorAll('.mc-tile .mc-reason')].map(el => ({
          feed: el.closest('.mc-tile').dataset.feed, height: el.getClientRects().length ? el.getBoundingClientRect().height : 0,
          line: parseFloat(getComputedStyle(el).lineHeight)})))
        const takes = controls.filter(c => /^Take\b/.test(c.label)).length
        const ok = takes === expectedTakes && reasons.every(r => r.height >= r.line - .5) &&
          controls.every(c => c.inside && c.reachable && c.clearOfLabels && c.width >= 44 && c.height >= 44)
        results.push({ok, name: `${size.width} x ${size.height}, Talk ${collapsed ? 'collapsed' : 'open'}, ${mode}${ok ? '' : `: ${JSON.stringify({takes, expectedTakes, reasons, controls})}`}`})
        await page.getByRole('button', {name: /^Fit/}).click()
      }
    }
  }
  await page.setViewportSize(original)
  // The capsule's end control acts through the LiveView's hidden #multicam-end. With
  // proposals left to take, End comparison asks first, and Keep comparing keeps the round.
  const end = page.locator('#multicam-end-control')
  const label = (await end.textContent()).trim()
  if (label === 'End comparison') {
    await end.click()
    await page.locator('#comparison-end-sheet:not([hidden]) #comparison-end-keep').click()
    await page.locator('#comparison-end-sheet').waitFor({state: 'hidden'})
    if (!(await end.isVisible())) throw Error('Keep comparing left the round')
  } else if (label === 'Close') {
    // A repick reads Close: it leaves the stage, and the round stays open.
    await end.click()
    await page.locator('#multicam-controls').waitFor({state: 'hidden'})
  } else {
    throw Error('Unexpected end control on a finished round: ' + label)
  }
  results.push({ok: true, name: `The end control reads ${label} and keeps the round open`})
  return results
}
