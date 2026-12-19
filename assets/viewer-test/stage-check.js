// 30 checks: make viewer-check CHECK=stage DEVICE=desktop|phone
async page => {
  const results = [], errors = []
  const check = (name, ok, detail = '') => results.push(`${ok ? 'PASS' : 'FAIL'}  E1 ${name}  ${JSON.stringify(detail)}`)
  const root = page.url().replace(/[?#].*$/, '')
  const profile = page.viewportSize().width < 500 ? 'phone' : 'desktop'
  page.on('pageerror', error => errors.push(error.message))
  await page.goto(`${root}?scene=figure`)
  await page.waitForFunction(() => window.viewerTest?.viewer()?.state.count === 2 && !viewerTest.viewer().state.loading && !viewerTest.viewer().tween)
  const ownership = await page.evaluate(() => {
    const v = viewerTest.viewer()
    return {stage: v.renderer === v.stage.renderer, feed: v.objects === v.feed.objects && v.scene === v.feed.scene && v.state === v.feed.state,
      view: v.camera === v.view.camera && v.controls === v.view.controls && v.ui === v.view.ui,
      canvases: document.querySelectorAll('#viewer canvas').length,
      rect: v.view.rect, size: {w: v.root.clientWidth, h: v.root.clientHeight}}
  })
  check('one canvas and renderer behind Viewer', ownership.stage && ownership.canvases === 1, ownership)
  check('Feed owns scene objects and mutable state', ownership.feed)
  check('View owns camera, navigation and chrome', ownership.view)
  check('view rectangle follows its root', ownership.rect.w === ownership.size.w && ownership.rect.h === ownership.size.h, ownership.rect)

  await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.select('figure')
    v.set({section: true, sectionAxis: 'x', sectionPos: 0, sectionFlip: false})
    v.fit(null, undefined, {animate: false})
  })
  await page.waitForTimeout(800)
  const before = await page.evaluate(() => {
    const v = viewerTest.viewer(), e = v.objects.get('figure')
    window.stageBefore = {renderer: v.renderer, entry: e, plane: v.plane, mesh: e.meshes[0], labels: Array.from(e.paint.labels),
      matrix: e.group.matrixWorld.toArray(), png: v.snapshot().png}
    return {paint: !!e.film?.visible, section: e.cap.visible && e.stencil.visible, selected: v.state.selected,
      png: stageBefore.png.length, programs: v.renderer.info.programs.length}
  })
  check('paint and stencil section are visible before loss', before.paint && before.section, before)
  check('selection and snapshot survive the adapter', before.selected === 'figure' && before.png > 1000, before)
  const evidence = `/tmp/evidence/e1/${profile}`
  await page.screenshot({path: `${evidence}-before.png`})

  // Promise listeners observe actual context events. No synthetic restore event.
  const lost = await page.evaluate(async () => {
    const v = viewerTest.viewer(), canvas = v.renderer.domElement
    window.stageExtension = v.renderer.getContext().getExtension('WEBGL_lose_context')
    if (!stageExtension) return false
    const event = new Promise(resolve => canvas.addEventListener('webglcontextlost', () => resolve(true), {once: true}))
    stageExtension.loseContext()
    return event
  })
  check('WEBGL_lose_context causes real context loss', lost)
  if (!lost) throw new Error('Required WEBGL_lose_context is unavailable')
  const during = await page.evaluate(async () => {
    const v = viewerTest.viewer(), frames = v.stage.frames, callbacks = v.stage.callbacks
    v.requestRender()
    v.renderFrame()
    await new Promise(resolve => setTimeout(resolve, 250))
    return {lost: v.stage.contextLost, frames: v.stage.frames - frames, callbacks: v.stage.callbacks - callbacks}
  })
  check('lost context draws and schedules nothing', during.lost && during.frames === 0 && during.callbacks === 0, during)
  await page.evaluate(async () => {
    const v = viewerTest.viewer(), canvas = v.renderer.domElement
    const event = new Promise(resolve => canvas.addEventListener('webglcontextrestored', resolve, {once: true}))
    stageExtension.restoreContext()
    await event
  })
  await page.waitForFunction(() => !viewerTest.viewer().stage.contextLost && viewerTest.viewer().stage.frames > 0)
  const restored = await page.evaluate(async () => {
    const v = viewerTest.viewer(), e = v.objects.get('figure'), old = stageBefore
    const png = v.snapshot().png
    const pixels = async src => {
      const image = new Image()
      image.src = src
      await image.decode()
      const canvas = document.createElement('canvas')
      canvas.width = image.width; canvas.height = image.height
      const ctx = canvas.getContext('2d')
      ctx.drawImage(image, 0, 0)
      return ctx.getImageData(0, 0, canvas.width, canvas.height).data
    }
    const a = await pixels(old.png), b = await pixels(png)
    let changed = 0, ink = 0
    for (let i = 0; i < a.length; i += 4) {
      if (Math.abs(a[i] - b[i]) + Math.abs(a[i + 1] - b[i + 1]) + Math.abs(a[i + 2] - b[i + 2]) > 15) changed++
      if (Math.max(a[i], a[i + 1], a[i + 2]) - Math.min(a[i], a[i + 1], a[i + 2]) > 20) ink++
    }
    return {sameRenderer: v.renderer === old.renderer, identity: e === old.entry && e.meshes[0] === old.mesh && v.plane === old.plane,
      paint: e.film.visible && JSON.stringify(Array.from(e.paint.labels)) === JSON.stringify(old.labels),
      section: v.state.section && v.state.sectionAxis === 'x' && v.state.sectionPos === 0 && e.cap.visible && e.stencil.visible,
      selected: v.state.selected === 'figure', matrix: JSON.stringify(e.group.matrixWorld.toArray()) === JSON.stringify(old.matrix),
      pixelDifference: changed / (a.length / 4), ink, programs: v.renderer.info.programs.length,
      shadow: !!v.shadow.children.find(o => o.isLight)?.shadow.map,
      error: v.renderer.getContext().getError()}
  })
  check('restore retains the renderer and mode mesh identities', restored.sameRenderer && restored.identity, restored)
  check('restore retains paint labels and film', restored.paint)
  check('restore retains the clipping plane and stencil caps', restored.section)
  check('restore retains selected object and world transform', restored.selected && restored.matrix)
  check('restored paint and section match the prior pixels', restored.pixelDifference < 0.01 && restored.ink > 100, restored)
  check('restore rebuilds programs and contact shadow target', restored.programs > 0 && restored.shadow, restored)
  check('restore keeps exactly one canvas', await page.locator('#viewer canvas').count() === 1)
  check('restore leaves no WebGL error', restored.error === 0, restored.error)
  await page.screenshot({path: `${evidence}-restored.png`})

  // Observe renderer calls and scheduler callbacks independently, with an external timer.
  await page.waitForTimeout(1000)
  const idle = await page.evaluate(async () => {
    const v = viewerTest.viewer(), stage = v.stage, render = v.renderer.render, request = stage.requestFrame
    let draws = 0, callbacks = 0
    v.renderer.render = function(...args) {draws++; return render.apply(this, args)}
    stage.requestFrame = fn => request(() => {callbacks++; fn()})
    try {
      await new Promise(resolve => setTimeout(resolve, 10_000))
      return {draws, callbacks}
    } finally {v.renderer.render = render; stage.requestFrame = request}
  })
  check('ten seconds at rest draw zero frames', idle.draws === 0, idle)
  check('ten seconds at rest run zero scheduler callbacks', idle.callbacks === 0, idle)

  const presence = await page.evaluate(async () => {
    const v = viewerTest.viewer()
    v.setRendering(true)
    await new Promise(resolve => setTimeout(resolve, 700))
    const start = v.stage.frames, at = performance.now()
    await new Promise(resolve => setTimeout(resolve, 2000))
    const fps = (v.stage.frames - start) * 1000 / (performance.now() - at)
    // Advance only presence's age, then observe a real ten-second static window.
    v.sweepStart = performance.now() - 60_000
    v.requestRender()
    await new Promise(resolve => setTimeout(resolve, 250))
    const frames = v.stage.frames, callbacks = v.stage.callbacks
    await new Promise(resolve => setTimeout(resolve, 10_000))
    return {fps, pending: v.state.rendering, band: v.objects.sweep.uPhase.value,
      frames: v.stage.frames - frames, callbacks: v.stage.callbacks - callbacks}
  })
  check('presence alone stays at or below thirty fps', presence.fps > 0 && presence.fps <= 30, presence)
  check('sixty-second held job stays pending with a still band', presence.pending && presence.band === -1, presence)
  check('held pending job runs no frames or callbacks for ten seconds', presence.frames === 0 && presence.callbacks === 0, presence)

  // Exercise the remaining legacy mode entry points through the production adapter.
  await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.setRendering(false)
    v.set({section: false})
    const tile = document.createElement('canvas')
    tile.width = tile.height = 4
    const ctx = tile.getContext('2d')
    ctx.fillStyle = '#ffffff'; ctx.fillRect(0, 0, 4, 4)
    ctx.fillStyle = '#000000'; ctx.fillRect(0, 0, 2, 4)
    v.setTexture({on: true, object: 'figure', base: 'figure', tool: 'brush', params: {scale: 5, depth: 0.5, projection: 'triplanar'}, tile: {url: tile.toDataURL('image/png')}})
  })
  await page.waitForFunction(() => viewerTest.viewer().texture.on && viewerTest.viewer().texture.tile && !viewerTest.viewer().tween)
  check('Texture builds and draws its GPU preview through Stage', await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.renderFrame()
    return v.texture.mesh.visible && v.texture.mesh.parent === v.objects.get('figure').group && v.snapshot().png.length > 1000
  }))
  await page.evaluate(() => viewerTest.viewer().texture.run('all'))
  await page.waitForTimeout(400)
  check('Texture paint still reaches its legacy callback', await page.evaluate(() => viewerTest.pushes.some(p => p.event === 'viewer:texture_paint' && p.payload.object === 'figure' && p.payload.triangles.length > 0)))
  check('leaving Texture restores the stored scene content', await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.setTexture({on: false})
    return !v.texture.on && v.objects.get('figure').content.visible
  }))
  check('Guide draws and exits through the legacy API', await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.setGuide({on: true, step: 1, total: 1, title: 'Inspect the figure', shown: ['figure', 'stand'], focus: ['figure'], current: []})
    v.renderFrame()
    const shown = v.guide.on && v.guide.overlay.isConnected && v.snapshot().png.length > 1000
    v.setGuide({on: false})
    return shown && !v.guide.on && v.objects.restylers.size === 0
  }))
  await page.evaluate(() => viewerTest.viewer().setLegacy({modelUrl: 'fixtures/holder.stl?v=stage', refUrl: 'fixtures/scan.glb?v=stage'}))
  await page.waitForFunction(() => viewerTest.viewer().state.count === 2 && !viewerTest.viewer().state.loading && !viewerTest.viewer().tween)
  check('legacy GLB loads and switches to its photo materials', await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.set({photo: true})
    const ref = v.objects.get('reference')
    v.renderFrame()
    return !!ref.resource.object && ref.meshes.some(m => m.userData.photo && m.material === m.userData.photo)
  }))
  check('legacy GLB snapshots still include a real scene draw', await page.evaluate(() => viewerTest.viewer().snapshot().png.length > 1000))

  await page.evaluate(() => viewerTest.viewer().setScene({objects: [
    {id: 'stand', name: 'Stand', role: 'part', url: 'fixtures/figure_stand.stl'},
    {id: 'lamp', name: 'Lamp', role: 'part', url: 'fixtures/holder.stl'},
    {id: 'stand_hole', name: 'Hole', role: 'volume', parent: 'stand', volume: {of: 'stand', kind: 'carve'}},
  ]}))
  check('volume selection outlines its owner without loading another mesh', await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.select('stand_hole')
    v.renderFrame()
    return v.state.count === 2 && !v.objects.get('stand_hole') && v.objects.style.selected === 'stand' &&
      v.state.selected === 'stand_hole' && v.state.selection.role === 'Carves' && !v.state.selectionHideable && !v.state.selectionMovable
  }))
  check('volume isolation and snapshot retain the legacy volume identity', await page.evaluate(() => {
    const v = viewerTest.viewer()
    v.tool('isolate')
    const visible = v.objects.list().filter(e => e.group.visible).map(e => e.id)
    return v.state.isolated === 'stand' && visible.join() === 'stand' && v.snapshot().selected === 'stand_hole'
  }))
  check('no browser exceptions', errors.length === 0, errors)
  return results.join('\n')
}
