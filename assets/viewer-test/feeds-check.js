// Real Stage feeds, one context, phone CPU release and loss/restore.
async (page) => {
  const results = [], errors = []
  page.on('pageerror', error => errors.push(error.message))
  page.on('console', message => { if (message.type() === 'error') errors.push(message.text()) })
  const check = (name, ok, detail) => results.push(`${ok ? 'PASS' : 'FAIL'} ${name}${detail === undefined ? '' : ' ' + JSON.stringify(detail)}`)
  await page.waitForFunction(() => window.viewerTest?.viewer()?.state.hasContent && !viewerTest.viewer().state.loading)
  const evidence = await page.evaluate(() => new URL(location.href).searchParams.get('evidence')) || '/tmp/evidence/e3'
  const cube = await page.evaluate(() => {
    const T = viewerTest.THREE, geometry = new T.BoxGeometry(20, 20, 20).toNonIndexed().translate(4, 5, 6)
    const p = geometry.attributes.position, n = geometry.attributes.normal
    let text = 'solid cube\n'
    for (let i = 0; i < p.count; i += 3) {
      text += `facet normal ${n.getX(i)} ${n.getY(i)} ${n.getZ(i)}\nouter loop\n`
      for (let j = 0; j < 3; j++) text += `vertex ${p.getX(i+j)} ${p.getY(i+j)} ${p.getZ(i+j)}\n`
      text += 'endloop\nendfacet\n'
    }
    geometry.dispose()
    return text + 'endsolid cube\n'
  })
  await page.route('**/fixtures/fix-cube.stl*', route => route.fulfill({status: 200, contentType: 'model/stl', body: cube}))
  const lease = await page.evaluate(async () => {
    const v = viewerTest.viewer(), s = v.stage, originalPhone = s.phone, original = s.gpuGeometry
    s.phone = true
    let unblock
    try {
      const manifest = {objects: [{id: 'same', role: 'part', url: 'fixtures/fix-cube.stl'}]}
      v.registerFeed('lease_a', manifest); v.registerFeed('lease_b', manifest)
      await v.showFeeds(['main', 'lease_a']); await v.showFeeds(['main'])
      const source = s.cache.records.get('lease_a'), buffer = source.feed.objects.get('same').resource.geometry.attributes.position.buffer
      const gl = v.renderer.getContext(), before = gl.isBuffer(buffer)
      let reached
      const boundary = new Promise(resolve => {reached = resolve})
      s.gpuGeometry = async function(...args) {
        reached()
        await new Promise(resolve => {unblock = resolve})
        s.gpuGeometry = original
        return original.apply(this, args)
      }
      const pending = v.showFeeds(['main', 'lease_b'])
      await boundary
      const evicted = s.cache.evict(source), during = gl.isBuffer(buffer)
      unblock(); await pending
      const after = gl.isBuffer(buffer)
      await v.showFeeds(['main'])
      s.cache.evict(s.cache.records.get('lease_b'))
      return {before, evicted, during, after, released: !gl.isBuffer(buffer)}
    } finally {unblock?.(); s.gpuGeometry = original; s.phone = originalPhone}
  })
  check('source eviction during destination cap/environment upload preserves actual GL buffers', Object.values(lease).every(Boolean), lease)

  await page.evaluate(async () => {
    const v = viewerTest.viewer()
    await v.setScene({objects: [{id: 'same', role: 'part', color: '#ff0000', url: 'fixtures/fix-cube.stl'}]})
    v.registerFeed('cap_test', {objects: [{id: 'same', role: 'part', color: '#0000ff', url: 'fixtures/fix-cube.stl'}]})
    await v.showFeeds(['main', 'cap_test'])
    await v.setFeedDiff('cap_test', {onlyChanges: true, ghosts: true})
  })
  check('same verified hash with a different explicit color stays visible and creates Main ghost', await page.evaluate(() => {
    const v = viewerTest.viewer(), f = v.stage.cache.records.get('cap_test').feed
    return f.objects.get('same').resource.key === v.objects.get('same').resource.key && f.objects.get('same').group.visible &&
      f.objects.style.changes.has('same') && f.ghosts.entries.size === 1
  }))
  const capPixels = async label => page.evaluate(label => {
    const v = viewerTest.viewer(), f = v.stage.cache.records.get('cap_test').feed, T = viewerTest.THREE, r = v.renderer
    const rows = []
    const pixels = (objects, axis) => {
      const rootParent = objects.root.parent, capsParent = objects.caps.parent
      const scene = new T.Scene(), target = new T.WebGLRenderTarget(128, 128, {stencilBuffer: true})
      scene.add(objects.root, objects.caps, new T.AmbientLight(0xffffff, 2))
      const camera = new T.OrthographicCamera(-15, 15, 15, -15, 0.1, 200)
      camera.position.set(4, 5, 6); camera.position[axis] += axis === 'y' ? -60 : 60
      camera.up.set(0, 0, 1)
      if (axis === 'z') camera.up.set(0, 1, 0)
      camera.lookAt(4, 5, 6)
      const draw = visible => {
        objects.caps.visible = visible
        r.resetState(); r.setRenderTarget(target); r.setScissorTest(false); r.setViewport(0, 0, 128, 128)
        r.state.buffers.color.setMask(true); r.state.buffers.depth.setMask(true); r.state.buffers.stencil.setMask(0xff)
        r.clear(true, true, true); r.render(scene, camera)
        const data = new Uint8Array(128 * 128 * 4)
        r.readRenderTargetPixels(target, 0, 0, 128, 128, data)
        return data
      }
      try {
        const withCap = draw(true), withoutCap = draw(false)
        return Array.from({length: 128 * 128}, (_, i) => [0,1,2].some(c => Math.abs(withCap[i*4+c] - withoutCap[i*4+c]) > 2) ? 1 : 0)
      } finally {
        objects.caps.visible = true; rootParent.add(objects.root); capsParent.add(objects.caps)
        target.dispose(); r.setRenderTarget(null); r.resetState()
      }
    }
    if (label === 'after restore') {
      Object.assign(v.state, {section: true, sectionAxis: 'z', sectionPos: 3, sectionFlip: false})
      v.objects.setStyle({section: true}); v.updatePlane()
      const main = pixels(v.objects, 'z'), object = pixels(f.objects, 'z'), ghost = pixels(f.ghosts, 'z')
      rows.push({label: 'restored state before any section update', axis: 'z', main: main.reduce((a,b) => a+b, 0),
        object: object.reduce((a,b) => a+b, 0), ghost: ghost.reduce((a,b) => a+b, 0),
        objectMismatch: main.filter((n,i) => n !== object[i]).length,
        ghostMismatch: main.filter((n,i) => n !== ghost[i]).length})
    }
    for (const axis of ['x', 'y', 'z']) {
      Object.assign(v.state, {section: true, sectionAxis: axis, sectionPos: 3, sectionFlip: false})
      v.objects.setStyle({section: true}); v.updatePlane()
      f.setSection({axis, position: 3})
      const main = pixels(v.objects, axis), object = pixels(f.objects, axis), ghost = pixels(f.ghosts, axis)
      const count = mask => mask.reduce((sum, n) => sum + n, 0)
      rows.push({label, axis, main: count(main), object: count(object), ghost: count(ghost),
        objectMismatch: main.filter((n,i) => n !== object[i]).length,
        ghostMismatch: main.filter((n,i) => n !== ghost[i]).length})
    }
    v.state.section = false; v.objects.setStyle({section: false}); v.updatePlane()
    f.setSection({axis: 'z', position: 3}); v.stage.requestRender()
    return rows
  }, label)
  const beforeCaps = await capPixels('before loss')
  check('nonzero X/Y/Z object and ghost cap pixels match Main', beforeCaps.every(r => r.main > 1000 && r.objectMismatch === 0 && r.ghostMismatch === 0), beforeCaps)
  await page.screenshot({path: evidence + '/' + (page.viewportSize().width < 500 ? 'phone' : 'desktop') + '-section-before.png'})
  await page.evaluate(() => {
    const ext = viewerTest.viewer().renderer.getContext().getExtension('WEBGL_lose_context')
    window.fixContext = ext; ext.loseContext()
  })
  await page.waitForFunction(() => viewerTest.viewer().stage.contextLost)
  await page.evaluate(() => fixContext.restoreContext())
  await page.waitForFunction(() => !viewerTest.viewer().stage.contextLost && !viewerTest.viewer().stage.restoring, {timeout: 60000})
  const afterCaps = await capPixels('after restore')
  check('restored X/Y/Z object and ghost cap pixels match Main', afterCaps.every(r => r.main > 1000 && r.objectMismatch === 0 && r.ghostMismatch === 0), afterCaps)
  await page.screenshot({path: evidence + '/' + (page.viewportSize().width < 500 ? 'phone' : 'desktop') + '-section-restored.png'})
  await page.evaluate(async () => {
    const v = viewerTest.viewer(), s = v.stage
    await v.showFeeds(['main'])
    for (const record of s.cache.records.values()) if (record.id !== 'main') s.cache.evict(record)
  })
  await page.evaluate(async () => {
    const v = viewerTest.viewer()
    v.setRendering(false)
    await v.setScene({objects: [{id: 'same', role: 'part', url: 'fixtures/cleat.stl'}]})
    for (const id of ['a', 'b', 'c', 'd']) v.registerFeed(id, {objects: [{id: 'same', role: 'part', color: id === 'b' ? '#e18c4c' : '#61a6a6', url: id === 'b' ? 'fixtures/holder.stl' : 'fixtures/cleat.stl'}]})
    await v.showFeeds(['main', 'a', 'b', 'c'])
    v.fit(null, undefined, {animate: false})
  })
  await page.waitForTimeout(800)
  await page.screenshot({path: evidence + '/' + (page.viewportSize().width < 500 ? 'phone' : 'desktop') + '-four.png'})
  const state = await page.evaluate(() => {
    const v = viewerTest.viewer(), s = v.stage
    const feeds = [...s.cache.records.values()].filter(r => r.feed)
    return {canvas: v.root.querySelectorAll('canvas').length, views: s.visible.length,
      same: feeds.map(r => r.feed.objects.get('same')?.resource?.key),
      rects: s.visible.map(id => s.feedViews.get(id).rect), resources: s.resources,
      cpuOnly: feeds.filter(r => r.id !== 'main').every(r => !s.phone || r.feed.objects.gpuOnly && r.feed.objects.cache.size === 0)}
  })
  check('one renderer canvas draws four feeds', state.canvas === 1 && state.views === 4, state.rects)
  check('same IDs with different bytes keep distinct content identities', state.same[0] === state.same[1] && state.same[0] !== state.same[2], state.same)
  check('phone non-primary feeds keep no CPU mesh leases', state.cpuOnly)
  check('four-feed memory stays within admission limits', await page.evaluate(() => {const s = viewerTest.viewer().stage; return s.resources.cpuBytes <= s.cache.cpuLimit && s.resources.gpuBytes <= s.cache.gpuLimit}), state.resources)
  check('sections and selection stay feed-local', await page.evaluate(() => {
    const s = viewerTest.viewer().stage, a = s.cache.records.get('a').feed, b = s.cache.records.get('b').feed
    a.setSection({axis: 'z', position: 3}); a.objects.setStyle({selected: 'same'}); s.requestRender()
    return a.plane !== b.plane && a.objects.style.selected === 'same' && b.objects.style.selected === null && !b.objects.style.section
  }))
  check('ID-buffer picking returns the correct feed without triangle CPU data', await page.evaluate(() => {
    const v = viewerTest.viewer(), s = v.stage, view = s.feedViews.get('b')
    view.follow(v.camera)
    const e = view.feed.objects.get('same'), centre = view.feed.objects.worldBox(e).getCenter(v.controls.target.clone()).project(view.camera)
    const rect = v.renderer.domElement.getBoundingClientRect()
    const x = rect.left + view.rect.x + (centre.x + 1) * view.rect.w / 2
    const y = rect.top + s.height - view.rect.y - (centre.y + 1) * view.rect.h / 2
    const hit = s.pick(x, y)
    return hit?.feed === 'b' && hit.entry.id === 'same' && hit.point.toArray().every(Number.isFinite)
  }))
  const orbit = await page.evaluate(async () => {
    const v = viewerTest.viewer(), s = v.stage, times = [], long = []
    const observer = typeof PerformanceObserver === 'function' ? new PerformanceObserver(list => long.push(...list.getEntries().map(e => e.duration))) : null
    try {observer?.observe({type: 'longtask', buffered: false})} catch {}
    for (let i = 0; i < 60; i++) {
      await new Promise(requestAnimationFrame)
      v.controls.orbitBy(0.01, 0)
      v.renderFrame(); times.push(performance.now())
    }
    observer?.disconnect()
    return {pose: [...s.feedViews.values()].filter(view => s.visible.includes(view.feed.id)).every(view => view.camera.position.distanceTo(v.camera.position) < 0.001),
      interval: times.slice(1).map((t, i) => t - times[i]).sort((a,b) => a-b)[55], long, frames: s.frames}
  })
  check('four views orbit with one shared pose', orbit.pose, orbit)
  check('settled orbit meets the profile interval and long-task limits', orbit.interval > 0 && orbit.interval <= (await page.evaluate(() => viewerTest.viewer().stage.phone) ? 33.3 : 20) && orbit.long.every(ms => ms <= 50), orbit)
  await page.waitForFunction(() => {const v = viewerTest.viewer(); return !v.tween && !v.controls.coast && !v.pulseUntil && !v.changedPulse && !v.state.playing && v.objects.sweep.uRender.value === 0})
  const idle = await page.evaluate(async () => {
    const s = viewerTest.viewer().stage
    await new Promise(resolve => setTimeout(resolve, 600))
    const before = [s.frames, s.callbacks]
    await new Promise(resolve => setTimeout(resolve, 10000))
    return [s.frames - before[0], s.callbacks - before[1]]
  })
  check('four views idle with zero frames and scheduler callbacks for ten seconds', idle.every(n => n === 0), idle)
  await page.evaluate(async () => {
    const v = viewerTest.viewer()
    await v.setFeedDiff('b', {onlyChanges: true, ghosts: true})
  })
  check('changed hashes produce independent Main ghosts', await page.evaluate(() => {
    const f = viewerTest.viewer().stage.cache.records.get('b').feed
    return f.objects.style.changes.has('same') && f.ghosts.entries.size === 1 && f.ghosts.get('same').meshes[0].material !== f.objects.get('same').meshes[0].material
  }))
  await page.evaluate(() => {
    const v = viewerTest.viewer(), gl = v.renderer.getContext(), ext = gl.getExtension('WEBGL_lose_context')
    window.feedContext = ext
    ext.loseContext()
  })
  await page.waitForFunction(() => viewerTest.viewer().stage.contextLost)
  await page.evaluate(() => feedContext.restoreContext())
  await page.waitForFunction(() => !viewerTest.viewer().stage.contextLost && !viewerTest.viewer().stage.restoring, {timeout: 60000})
  check('context restore rebuilds four views with selected section and ghost state', await page.evaluate(() => {
    const s = viewerTest.viewer().stage
    return s.visible.length === 4 && s.feedViews.size >= 4 && s.cache.records.get('a').feed.state.section && s.cache.records.get('b').feed.ghosts?.entries.size === 1
  }))
  const flips = await page.evaluate(async () => {
    const v = viewerTest.viewer(), s = v.stage, start = s.resources
    for (let i = 0; i < 20; i++) {
      await v.showFeeds(['main'])
      for (const r of s.cache.records.values()) if (r.id !== 'main') s.cache.evict(r)
      await v.showFeeds(i % 2 ? ['a', 'b', 'c', 'd'] : ['main', 'a', 'b', 'c'])
    }
    const hidden = !s.visible.includes('main') && s.cache.records.get('main').feed === v.feed
    await v.showFeeds(['main'])
    for (const r of s.cache.records.values()) if (r.id !== 'main') s.cache.evict(r)
    return {start, end: s.resources, hidden, views: s.visible.length, leases: s.resources.store.leases}
  })
  check('four contenders retain hidden Main without a fifth tile', flips.hidden)
  check('twenty eviction flips recover within baseline plus 10 MB', flips.end.cpuBytes <= flips.start.cpuBytes + 10 * 1024 ** 2 && flips.end.gpuBytes <= flips.start.gpuBytes + 10 * 1024 ** 2, flips)
  check('last eviction returns to primary-only leases', flips.views === 1 && flips.leases === 1, flips)
  check('mode entry exits Multicam and binds Main', await page.evaluate(async () => {
    const v = viewerTest.viewer(); await v.showFeeds(['main', 'a'])
    v.tool('move')
    const ok = v.stage.visible.join() === 'main' && v.state.move
    v.setMove(false)
    return ok
  }))
  await page.evaluate(() => {
    const v = viewerTest.viewer()
    window.dispatchEvent(new CustomEvent('phx:studio:state', {detail: {project_id: 'fixture', turn_id: 'turn', running: true}}))
    window.dispatchEvent(new CustomEvent('phx:studio:cues', {detail: {project_id: 'fixture', turn_id: 'turn', cues: [
      {project_id: 'fixture', turn_id: 'turn', feed_id: 'a', kind: 'part_completed', generation: 9, seq: 100, result: {id: 'same', role: 'part', url: 'fixtures/holder.stl'}},
    ]}}))
  })
  await page.waitForFunction(() => {
    const record = viewerTest.viewer().stage.cache.records.get('a')
    return record.manifest.objects[0].url === 'fixtures/holder.stl' && !record.feed.state.loading
  })
  check('the window cue bridge updates a hidden resident without selecting it or replacing Main', await page.evaluate(() => {
    const v = viewerTest.viewer(), a = v.stage.cache.records.get('a').feed
    return v.stage.visible.join() === 'main' && a.objects.get('same').resource.key !== v.objects.get('same').resource.key
  }))
  await page.route('**/fixtures/cue-failed.stl', route => route.fulfill({status: 200, body: '', headers: {'content-length': '0'}}))
  const siblingFailure = await page.evaluate(async () => {
    const v = viewerTest.viewer(), s = v.stage, scope = v.feedScope
    const ids = ['cue_a', 'cue_b', 'cue_other']
    const cue = (feed_id, seq, url) => ({project_id: 'fixture', turn_id: 'failure', feed_id, seq, generation: 1,
      kind: 'part_completed', result: {id: 'same', role: 'part', url}})
    const page = cues => ({project_id: 'fixture', turn_id: 'failure', cues})
    try {
      for (const id of ids) v.registerFeed(id, {objects: [{id: 'same', role: 'part', url: 'fixtures/fix-cube.stl'}]})
      await v.showFeeds(['main', ...ids]); await v.showFeeds(['main', 'cue_a'])
      v.feedScope = {project_id: 'fixture', turn_id: 'failure', running: true}
      const main = v.objects.get('same'), mainManifest = v.feed.manifest
      const a = s.cache.records.get('cue_a'), b = s.cache.records.get('cue_b'), other = s.cache.records.get('cue_other')
      const unrelated = other.feed.objects.get('same'), unrelatedManifest = other.manifest
      let rejected = false
      try {await v.applyFeedCues(page([cue('cue_a', 1, 'fixtures/cue-failed.stl'), cue('cue_b', 2, 'fixtures/fix-cube.stl?cue=2')]))}
      catch (error) {rejected = /Can't measure these views/.test(error.message)}
      const published = b.manifest, object = b.feed.objects.get('same'), generation = b.generation
      const updated = published.objects[0].url === 'fixtures/fix-cube.stl?cue=2' && b.feed.manifest === published &&
        object.url === 'fixtures/fix-cube.stl?cue=2' && b.cueSeq === 2 && !b.error
      await v.applyFeedCues(page([cue('cue_b', 2, 'fixtures/must-not-load.stl')]))
      return {rejected, updated, residentHidden: !!b.feed && !s.visible.includes('cue_b'),
        acceptedFailure: a.manifest.objects[0].url === 'fixtures/cue-failed.stl' && a.cueSeq === 1 && !!a.error,
        replay: b.manifest === published && b.feed.objects.get('same') === object && b.generation === generation,
        main: v.objects.get('same') === main && v.feed.manifest === mainManifest && s.cache.records.get('main').cueSeq === undefined,
        unrelated: other.manifest === unrelatedManifest && other.feed.objects.get('same') === unrelated && other.cueSeq === undefined,
        selection: s.visible.join() === 'main,cue_a'}
    } finally {
      v.feedScope = scope
      await v.showFeeds(['main'])
      for (const id of ids) {s.cache.evict(s.cache.records.get(id)); s.cache.records.delete(id)}
    }
  })
  check('resident load failure preserves hidden sibling publication, replay, Main and unrelated feeds', Object.values(siblingFailure).every(Boolean), siblingFailure)
  let releaseSlow, reachedSlow
  const slowStarted = new Promise(resolve => {reachedSlow = resolve}), slowRelease = new Promise(resolve => {releaseSlow = resolve})
  await page.route('**/fixtures/cue-slow.stl', async route => {
    if (route.request().method() === 'HEAD') {reachedSlow(); await slowRelease}
    await route.fulfill({status: 200, contentType: 'model/stl', body: cube})
  })
  try {
    await page.evaluate(async () => {
      const v = viewerTest.viewer(), s = v.stage
      window.cueRace = {scope: v.feedScope, main: v.objects.get('same')}
      for (const id of ['race_a', 'race_b']) v.registerFeed(id, {objects: [{id: 'same', role: 'part', url: 'fixtures/fix-cube.stl'}]})
      await v.showFeeds(['main', 'race_a', 'race_b']); await v.showFeeds(['main', 'race_a'])
      v.feedScope = {project_id: 'fixture', turn_id: 'race', running: true}
      cueRace.page = cues => ({project_id: 'fixture', turn_id: 'race', cues})
      cueRace.cue = (feed_id, seq, url) => ({project_id: 'fixture', turn_id: 'race', feed_id, seq, generation: 1,
        kind: 'part_completed', result: {id: 'same', role: 'part', url}})
      cueRace.first = v.applyFeedCues(cueRace.page([cueRace.cue('race_a', 1, 'fixtures/cue-slow.stl'), cueRace.cue('race_b', 2, 'fixtures/fix-cube.stl?old')]))
    })
    await slowStarted
    await page.evaluate(() => {
      const v = viewerTest.viewer(), {page, cue} = cueRace
      cueRace.second = v.applyFeedCues(page([cue('race_b', 3, 'fixtures/fix-cube.stl?new')]))
      cueRace.stale = v.applyFeedCues(page([cue('race_b', 2, 'fixtures/must-not-load.stl')]))
    })
    releaseSlow()
    const overlap = await page.evaluate(async () => {
      await Promise.all([cueRace.first, cueRace.second, cueRace.stale])
      const v = viewerTest.viewer(), b = v.stage.cache.records.get('race_b')
      return {newest: b.manifest.objects[0].url === 'fixtures/fix-cube.stl?new' && b.feed.manifest === b.manifest && b.cueSeq === 3,
        main: v.objects.get('same') === cueRace.main, selection: v.stage.visible.join() === 'main,race_a'}
    })
    check('overlapping real cue loads serialize before newer and stale hidden-feed pages', Object.values(overlap).every(Boolean), overlap)
  } finally {
    releaseSlow()
    await page.evaluate(async () => {
      const v = viewerTest.viewer(), s = v.stage
      v.feedScope = cueRace.scope
      await v.showFeeds(['main'])
      for (const id of ['race_a', 'race_b']) {s.cache.evict(s.cache.records.get(id)); s.cache.records.delete(id)}
      delete window.cueRace
    })
  }
  if (await page.evaluate(() => new URLSearchParams(location.search).has('isolation'))) {
    check('no browser exceptions or console errors', errors.length === 0, errors)
    return results.join('\n')
  }
  const matrix = await page.evaluate(async () => {
    const v = viewerTest.viewer(), s = v.stage
    const response = await fetch('fixtures/perf/manifest.json')
    if (!response.ok) throw new Error('Prepare the owned A1 fixtures before the final feeds check')
    const {fixtures, feeds} = await response.json()
    const local = value => {
      if (Array.isArray(value)) return value.map(local)
      if (value && typeof value === 'object') return Object.fromEntries(Object.entries(value).map(([k, child]) => [k, local(child)]))
      return typeof value === 'string' && value.startsWith('/files/perf_') ? value.replace('/files/', 'fixtures/perf/') : value
    }
    const manifest = async fixture => local(await (await fetch(`fixtures/perf/${fixture.slug}/.clay/out/scene.json`)).json())
    const reset = async () => {
      await v.showFeeds(['main'])
      for (const r of s.cache.records.values()) if (r.id !== 'main') s.cache.evict(r)
      await v.setScene({objects: []})
    }
    const samples = []
    for (const name of ['p50', 'p90', 'large']) {
      await reset()
      const fixture = fixtures.find(f => f.name === name)
      await v.setScene(await manifest(fixture)); v.fit(null, undefined, {animate: false})
      v.renderFrame()
      samples.push({name, sha: fixture.output_scene_sha256, triangles: fixture.triangles, ...s.resources})
    }
    await reset()
    await v.setScene(await manifest(fixtures.find(f => f.name === 'p90')))
    for (let i = 1; i <= 4; i++) {
      const fixture = fixtures.find(f => f.name === `contender_${i}`)
      v.registerFeed(`matrix_${i}`, await manifest(fixture))
    }
    const four = []
    for (const ids of [['main', 'matrix_1', 'matrix_2', 'matrix_3'], ['matrix_1', 'matrix_2', 'matrix_3', 'matrix_4']]) {
      s.memoryPeak = null
      try { await v.showFeeds(ids) } catch (error) {
        throw new Error(JSON.stringify({error: error.message, ids, resources: s.resources,
          residents: [...s.cache.records.values()].filter(r => r.feed).map(r => ({id:r.id, loading:r.feed.state.loading, gpuOnly:r.feed.objects.gpuOnly}))}))
      }
      v.fit(null, undefined, {animate: false}); v.renderFrame()
      four.push({ids, ...s.resources})
    }
    let refused = !s.phone
    if (s.phone) {
      v.registerFeed('refusal', await manifest(fixtures.find(f => f.name === 'phone_refusal')))
      const before = s.visible.join()
      try {await v.showFeeds(['main', 'refusal'])} catch (error) {refused = /40 MB/.test(error.message) && s.visible.join() === before}
    }
    await v.showFeeds(['main'])
    for (const r of s.cache.records.values()) if (r.id !== 'main') s.cache.evict(r)
    const baseline = s.resources
    const eviction = []
    for (let i = 0; i < 20; i++) {
      await v.showFeeds(i % 2 ? ['matrix_1', 'matrix_2', 'matrix_3', 'matrix_4'] : ['main', 'matrix_1', 'matrix_2', 'matrix_3'])
      v.renderFrame()
      await v.showFeeds(['main'])
      for (const r of s.cache.records.values()) if (r.id !== 'main') s.cache.evict(r)
      eviction.push(s.resources)
    }
    await reset()
    return {samples, four, refused, baseline, eviction, end: s.resources, cpuLimit: s.cache.cpuLimit, gpuLimit: s.cache.gpuLimit}
  })
  check('hashed p50, p90 and 26-part fixtures draw real single-feed geometry', matrix.samples.length === 3 && matrix.samples.every(s => s.triangles > 0 && s.gpuBytes > 0), matrix.samples)
  check('A1 Main plus three and four contenders include hidden Main within caps', matrix.four.length === 2 && matrix.four.every(s => s.cpuPeakBytes <= matrix.cpuLimit && s.gpuPeakBytes <= matrix.gpuLimit), matrix.four)
  check('real greater-than-40 MB phone fixture refuses before replacing the view', matrix.refused)
  check('memory matrix returns to baseline plus 10 MB after release', matrix.end.cpuBytes <= 10e6 && matrix.end.gpuBytes <= 10e6 && matrix.eviction.length === 20 && matrix.eviction.every(r => r.cpuBytes <= matrix.baseline.cpuBytes + 10e6 && r.gpuBytes <= matrix.baseline.gpuBytes + 10e6), {end: matrix.end, baseline: matrix.baseline, rounds: matrix.eviction.length})
  check('no browser exceptions or console errors', errors.length === 0, errors)
  return results.join('\n')
}
