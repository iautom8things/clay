async (page) => {
  if (page !== null) {
    const results = []
    const check = (name, ok, detail) => {
      if (!ok) throw new Error(`FAIL ${name}: ${JSON.stringify(detail)}`)
      results.push(`PASS ${name}`)
    }
    if (await page.locator('#mixed-sources-form').count() === 0) {
      const details = page.locator('details.mc-details')
      if (await details.count() && (await details.getAttribute('open')) === null) {
        await details.locator('summary').first().click()
      }
      await page.locator('#comparison-parts').click()
    }
    const base = page.locator('#mixed-source-base'), latch = page.locator('#mixed-source-latch')
    const a = await base.locator('option').nth(1).getAttribute('value')
    const b = await latch.locator('option').nth(2).getAttribute('value')
    await base.selectOption(a)
    await latch.selectOption(b)
    await page.locator('#mixed-preview').click()
    await page.locator('#mixed-ready').waitFor({timeout: 120000})
    check('A base and B latch retain separate sources',
      await base.inputValue() === a && await latch.inputValue() === b)
    check('source closure and advisory checks are visible',
      await page.locator('#mixed-inputs').isVisible() && await page.locator('#mixed-advice').isVisible())
    check('mixed Take offers no agent switch', await page.locator('#comparison-switch-agent').count() === 0)
    await page.waitForFunction(() => document.querySelector('#mixed-stage-preview')?.textContent.includes('Main unchanged'))
    await page.waitForFunction(() => document.querySelectorAll('#viewer canvas').length === 1)
    check('composed preview uses the sole canvas', await page.locator('#viewer canvas').count() === 1)
    if (page.viewportSize().width < 600) {
      await page.waitForFunction(() => document.querySelector('#comparison-pick-sheet-panel')?.getBoundingClientRect().top > innerHeight * .3)
      check('phone keeps composed geometry visible above the tray', true)
    }
    return results.join('\n')
  }
  const {strict: assert} = await import('node:assert')
  const {MixedTake} = await import('./assets/js/studio/mixed_take.js')
  const log = [], records = new Map(), evicted = []
  const stage = {
    cache: {records, evict(record) {evicted.push(record.id); return true}},
    registerFeed(id, manifest) {records.set(id, {id, manifest})},
    async showFeeds(ids) {log.push(ids); if (this.failure) throw new Error('Preview unavailable')},
  }
  const m = {stage, root: null, bar: {hidden: false}, hud: {hidden: false}, round: {},
    queue: Promise.resolve(), schedule(fn) {this.queue = this.queue.then(fn); return this.queue},
    present() {this.schedule(() => stage.showFeeds(['a', 'b', 'main']))},
  }
  const mixed = Object.assign(Object.create(MixedTake.prototype), {
    multicam: m, stage, generation: 0, panel: {}, status: {}, retry: {}, layout() {}, observer: {observe() {}},
  })
  globalThis.document = {querySelector: () => null, getElementById: () => null}
  mixed.show({id: 'first', manifest: {objects: [{id: 'base', hash: 'A'}, {id: 'latch', hash: 'B'}]}})
  await m.queue
  assert.deepEqual(log.at(-1), ['mixed:first'])
  assert.equal(mixed.active, true)
  assert.match(mixed.status.textContent, /Main unchanged/)
  assert.equal(records.get('mixed:first').manifest.objects[1].hash, 'B')
  stage.failure = true
  mixed.show({id: 'error', manifest: {objects: []}})
  await m.queue
  assert.equal(mixed.retry.hidden, false)
  assert.match(mixed.status.textContent, /Retry/)
  stage.failure = false
  mixed.show({id: 'retry', manifest: {objects: []}})
  await m.queue
  assert.equal(mixed.retry.hidden, true)
  assert.ok(evicted.includes('mixed:error'))
  mixed.close()
  await m.queue
  assert.equal(mixed.active, false)
  assert.deepEqual(log.at(-1), ['a', 'b', 'main'])
  assert.ok(evicted.includes('mixed:retry'))
  mixed.show({id: 'stale', manifest: {objects: []}})
  mixed.close()
  await m.queue
  assert.ok(!log.some(ids => ids.includes('mixed:stale')))
  globalThis.getComputedStyle = () => ({getPropertyValue: () => '12'})
  globalThis.document.querySelector = () => ({getBoundingClientRect: () => ({width:390,top:405,left:0})})
  const visibleArea = MixedTake.prototype.bounds.call({
    multicam: {root: {getBoundingClientRect: () => ({left:0,top:0,bottom:844,width:390,height:844})}},
    panel: {getBoundingClientRect: () => ({bottom:140})},
  }, {x:0,y:700,w:390,h:1})
  assert.ok(visibleArea.h > 200)
  assert.ok(visibleArea.y + visibleArea.h <= 844 - 140)
  return 'PASS composed feed identity, single-view admission, retry, return, stale cancellation and visible phone bounds'
}
