// Run through playwright-cli run-code on an owned printable project's Print route.
// Both viewports use one headless session. No export or scene fixture is injected.
// @tag spec: "clay.studio_shell.phone"
async page => {
  const route = await page.evaluate(() => {
    const route = new URL(location.href)
    route.searchParams.set('tab', 'print')
    return route.href
  })
  const results = []
  const settled = () => page.waitForFunction(() => {
    const root = Object.values(window.liveSocket?.roots || {}).find(r => r?.viewHooks)
    const viewer = Object.values(root?.viewHooks || {}).find(h => h.el.id === 'viewer')?.viewer
    const sheet = document.querySelector('#project-sheet-panel')?.getBoundingClientRect()
    const inset = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--k-inset-bottom'))
    const sheetSettled = innerWidth >= 600 || sheet && Math.abs(sheet.height - inset) < 1
    return sheetSettled && viewer?.plates.targets?.size > 0 && !viewer.tween && !viewer.plates.anims.size
  })
  const inspect = async name => {
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
    await settled()
    const measurements = await page.evaluate(() => {
      const root = Object.values(window.liveSocket.roots).find(r => r?.viewHooks)
      const v = Object.values(root.viewHooks).find(h => h.el.id === 'viewer').viewer
      const rect = selector => document.querySelector(selector).getBoundingClientRect()
      const free = v.freeRect(), canvas = v.root.getBoundingClientRect()
      const box = v.plates.box()
      const points = Array.from({length: 8}, (_, i) => {
        const p = box.min.clone().set(i & 1 ? box.max.x : box.min.x, i & 2 ? box.max.y : box.min.y, i & 4 ? box.max.z : box.min.z).project(v.camera)
        return [canvas.left + (p.x + 1) / 2 * canvas.width, canvas.top + (1 - p.y) / 2 * canvas.height]
      })
      const bounds = {left: Math.min(...points.map(p => p[0])), right: Math.max(...points.map(p => p[0])), top: Math.min(...points.map(p => p[1])), bottom: Math.max(...points.map(p => p[1]))}
      const space = {
        left: canvas.left + (free.cx - free.w + 1) / 2 * canvas.width,
        right: canvas.left + (free.cx + free.w + 1) / 2 * canvas.width,
        top: canvas.top + (1 - free.cy - free.h) / 2 * canvas.height,
        bottom: canvas.top + (1 - free.cy + free.h) / 2 * canvas.height,
      }
      const tools = rect('.cv-bar'), chip = rect('.cv-plates-chip'), sheet = rect('#project-sheet-panel')
      return {bounds, space, tools: tools.toJSON(), chip: chip.toJSON(), sheet: sheet.toJSON(), width: innerWidth, bottomRow: v.ui.fixedBottom().includes(v.ui.bar), sideRail: v.ui.fixedSide().includes(v.ui.bar)}
    })
    const {bounds: b, space: s, tools, chip, sheet, width} = measurements
    const fail = message => {throw new Error(`${name}: ${message}: ${JSON.stringify(measurements)}`)}
    if (!measurements.bottomRow || measurements.sideRail) fail('shell tools must reserve bottom space')
    if (b.left < s.left - 1 || b.right > s.right + 1 || b.top < chip.bottom || b.bottom > tools.top) fail('plate overlaps chrome')
    if (Math.abs((b.left + b.right - s.left - s.right) / 2) > 12 || Math.abs((b.top + b.bottom - s.top - s.bottom) / 2) > 12) fail('plate is off center')
    if (width < 600 && (b.right - b.left < (s.right - s.left) / 2 || b.bottom > sheet.top || tools.bottom > sheet.top)) fail('phone plate is too small or below the sheet')
    results.push({name, pass: true, ...measurements})
  }
  for (const [device, width, height] of [['desktop', 1440, 900], ['phone', 390, 844]]) {
    await page.setViewportSize({width, height})
    for (const theme of ['light', 'dark']) {
      await page.evaluate(theme => {localStorage.setItem('phx:theme', theme); sessionStorage.clear()}, theme)
      await page.goto(route)
      await inspect(`${device}-${theme}-open`)
      await page.locator('#viewer [data-tool=fit]').click()
      await inspect(`${device}-${theme}-fit`)
    }
  }
  await page.setViewportSize({width: 1440, height: 900})
  await inspect('phone-to-desktop-resize')
  await page.setViewportSize({width: 390, height: 844})
  await inspect('desktop-to-phone-resize')
  return results
}
