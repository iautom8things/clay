// Generate fixtures: CLAY_SHEETS_FIXTURES=assets/viewer-test/fixtures mix test test/clay/studio/sheets_test.exs
// Then build.sh and browser-run.sh with ?mode=none. Use a headless config.
// Mounted production Sheets and Viewer, using a real measured PNG and a real STL.
async page => {
  await page.unrouteAll()
  await page.context().unrouteAll()
  const results = []
  const check = (name, ok, detail) => results.push({name, ok: !!ok, detail})
  await page.waitForFunction(() => window.viewerTest?.hook?.sheets)
  const base = page.url().split("/").slice(0, 3).join("/")
  await page.context().route('**/files/g1/*', async route => {
    const name = route.request().url().split('?')[0].split('/').at(-1)
    await route.fulfill({response: await page.request.get(`${base}/fixtures/${name}`)})
  })
  const manifest = await page.request.get(`${base}/fixtures/g1.json`).then(r => r.json())
  const original = await page.request.get(`${base}/fixtures/g1.sheet`).then(r => r.json())
  const device = page.viewportSize().width < 500 ? 'phone' : 'desktop'
  const dir = 'tmp/viewer-check'
  for (const theme of ['light', 'dark']) {
    await page.evaluate(theme => document.documentElement.dataset.theme = theme, theme)
    const state = {project_id: 'g1', turn_id: `${device}-${theme}`, feed_id: 'main', running: true, held: false}
    await page.evaluate(async state => {
      viewerTest.push('studio:state', state)
      await viewerTest.push('viewer:scene', {version: 1, objects: [], collisions: []})
    }, state)
    const sheetCue = { ...state, kind: 'sheet', seq: 1, generation: 0, result: {sheet: '/files/g1/g1.sheet', image: '/files/g1/g1.png'} }
    await page.evaluate(async ({state, sheetCue}) => {
      await viewerTest.push('studio:cues', {...state, cues: [sheetCue]})
    }, {state, sheetCue})
    await page.waitForFunction(() => !viewerTest.viewer().tween && !viewerTest.hook.director.pending)
    check(`${device}/${theme}: followed drawing fits before any mesh, including sweep and dimensions`, await page.evaluate(() => {
      const v = viewerTest.viewer(), record = viewerTest.hook.sheets.records.get('main')
      const free = v.freeRect(), rect = v.root.getBoundingClientRect()
      const caption = v.root.querySelector('#studio-caption').getBoundingClientRect()
      const points = record.group.children.flatMap(mesh => {
        const {width, height} = mesh.geometry.parameters
        return [-1, 1].flatMap(x => [-1, 1].map(y => new viewerTest.THREE.Vector3(x * width / 2, y * height / 2, 0).applyMatrix4(mesh.matrixWorld).project(v.camera)))
      })
      return v.objects.list().length === 0 && !v.contentBox().isEmpty() && points.every(p =>
        p.x >= free.cx - free.w && p.x <= free.cx + free.w && p.y >= free.cy - free.h && p.y <= free.cy + free.h &&
        rect.top + (1 - p.y) * rect.height / 2 < caption.top)
    }))
    await page.screenshot({path: `${dir}/${device}-${theme}-following.png`})
    const heldPose = await page.evaluate(async ({state, sheetCue}) => {
      const v = viewerTest.viewer()
      viewerTest.hook.director.hold()
      const pose = v.camera.position.toArray().concat(v.controls.target.toArray())
      await viewerTest.push('studio:cues', {...state, cues: [{...sheetCue, seq: 2}]})
      return pose
    }, {state, sheetCue})
    check(`${device}/${theme}: a new sheet respects camera hold`, await page.evaluate(pose => {
      const v = viewerTest.viewer()
      return JSON.stringify(pose) === JSON.stringify(v.camera.position.toArray().concat(v.controls.target.toArray())) && !v.tween
    }, heldPose))
    check(`${device}/${theme}: structured cue paints two shared-mm canvas textures`, await page.evaluate(() => {
      const r = viewerTest.hook.sheets.records.get('main')
      return r.group.children.length === 2 && r.group.children.every(m => m.material.map.isCanvasTexture) && r.status === 'pending'
    }))
    check(`${device}/${theme}: world widths preserve the Python mm scale`, await page.evaluate(scale => {
      const r = viewerTest.hook.sheets.records.get('main')
      return r.group.children.every(m => Math.abs(m.geometry.parameters.width - m.material.map.image.width / scale) < 1e-8 && Math.abs(m.geometry.parameters.height - m.material.map.image.height / scale) < 1e-8)
    }, original.scale_px_per_mm))
    check(`${device}/${theme}: rendering status cannot cover the drawing with an empty placeholder`, await page.evaluate(() => {
      const v = viewerTest.viewer()
      v.setRendering(true)
      const hidden = getComputedStyle(v.root.querySelector('.cv-empty')).display === 'none'
      v.setRendering(false)
      return hidden
    }))
    await page.screenshot({path: `${dir}/${device}-${theme}-drawing.png`})
    await page.evaluate(async manifest => { await viewerTest.push('viewer:scene', manifest) }, manifest)
    check(`${device}/${theme}: mesh load alone cannot invent registration`, await page.evaluate(() => viewerTest.hook.sheets.records.get('main').status === 'pending'))
    await page.getByRole('button', {name: 'Fit', exact: true}).click()
    const arrival = {...state, kind: 'part_completed', seq: 4, generation: 2, result: manifest.objects[0]}
    await page.evaluate(async ({state, manifest, arrival}) => {
      await viewerTest.push('viewer:scene', {...manifest, objects: manifest.objects.map(row => ({...row, ghost: true}))})
      await viewerTest.hook.sheets.cues({...state, cues: [{...arrival, seq: 3, generation: 1, result: {...arrival.result, h: 'unloaded', url: '/files/g1/missing.stl'}}, arrival]})
    }, {state, manifest, arrival})
    check(`${device}/${theme}: unresolved anchored ghosts cannot register`, await page.evaluate(() => viewerTest.hook.sheets.records.get('main').status === 'pending'))
    const start = Date.now()
    await page.evaluate(async manifest => { await viewerTest.push('viewer:scene', manifest) }, manifest)
    check(`${device}/${theme}: newer loaded publication replaces the unloaded ghost candidate and starts registration`, await page.evaluate(() => viewerTest.hook.sheets.records.get('main').status === 'registering'))
    await page.waitForFunction(() => viewerTest.hook.sheets.records.get('main').status === 'registered')
    check(`${device}/${theme}: registration finishes in 400 ms plus frame scheduling`, Date.now() - start >= 390 && Date.now() - start < 900, Date.now() - start)
    check(`${device}/${theme}: loaded STL dimensions remain exact`, await page.evaluate(() => {
      const v = viewerTest.viewer(), box = v.objects.worldBox(v.objects.list().find(e => e.row.id === 'base'))
      return box.max.x - box.min.x === 66 && box.max.y - box.min.y === 44 && box.max.z - box.min.z === 20
    }))
    check(`${device}/${theme}: labels face the reader at a fixed screen size`, await page.evaluate(() => {
      const r = viewerTest.hook.sheets.records.get('main')
      const labels = r.group.children.flatMap(m => m.children)
      return labels.length >= 3 && labels.every(s => s.isSprite && s.material.sizeAttenuation === false && s.scale.y > 0)
    }))
    const savedPose = await page.evaluate(() => {
      const v = viewerTest.viewer()
      return {position: v.camera.position.toArray(), target: v.controls.target.toArray(), zoom: v.camera.zoom}
    })
    for (const facing of [true, false, true]) {
      await page.evaluate(facing => {
        const v = viewerTest.viewer(), mesh = viewerTest.hook.sheets.records.get('main').group.children[1]
        const center = mesh.getWorldPosition(new viewerTest.THREE.Vector3())
        const normal = new viewerTest.THREE.Vector3(0, 0, 1).transformDirection(mesh.matrixWorld)
        v.cancelCamera()
        v.controls.setPose({position: center.clone().addScaledVector(normal, facing ? 500 : -500), target: center, zoom: 1})
        v.requestRender()
      }, facing)
      await page.waitForFunction(facing => viewerTest.hook.sheets.records.get('main').group.children[1].children.every(s => s.material.opacity === (facing ? 1 : 0)), facing)
      check(`${device}/${theme}: side labels ${facing ? 'reappear facing the reader' : 'disappear from the rear'} and respect mesh depth`, await page.evaluate(facing => {
        const v = viewerTest.viewer(), labels = viewerTest.hook.sheets.records.get('main').group.children[1].children
        return labels.length === 2 && labels.every(s => s.material.opacity === (facing ? 1 : 0) && s.material.depthTest && !s.material.depthWrite && s.material.alphaTest > 0 &&
          Math.abs(s.scale.y * v.view.rect.h * v.camera.projectionMatrix.elements[5] / 2 - s.material.map.image.height * 16 / 40) < 0.01)
      }, facing))
      await page.screenshot({path: `${dir}/${device}-${theme}-${facing ? 'facing' : 'rear'}.png`})
      if (facing) {
        const occlusion = await page.evaluate(() => {
          const v = viewerTest.viewer(), T = viewerTest.THREE
          const plane = viewerTest.hook.sheets.records.get('main').group.children[1]
          const label = plane.children[1]
          const normal = new T.Vector3(0, 0, 1).transformDirection(plane.matrixWorld)
          const cover = new T.Mesh(new T.PlaneGeometry(60, 30), new T.MeshBasicMaterial({color: 0xff00ff, side: T.DoubleSide}))
          cover.position.copy(label.getWorldPosition(new T.Vector3())).addScaledVector(normal, 20)
          cover.quaternion.copy(plane.getWorldQuaternion(new T.Quaternion()))
          v.scene.add(cover)
          const sample = () => {
            v.requestRender(); v.renderFrame()
            const p = label.getWorldPosition(new T.Vector3()).project(v.camera)
            const dpr = v.renderer.getPixelRatio(), rect = v.view.rect
            const x = Math.round((rect.x + (p.x + 1) * rect.w / 2) * dpr)
            const y = Math.round(v.renderer.domElement.height - (rect.y + (1 - p.y) * rect.h / 2) * dpr)
            const pixel = new Uint8Array(4), gl = v.renderer.getContext()
            gl.readPixels(x, y, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, pixel)
            return [...pixel]
          }
          const hidden = sample()
          label.material.depthTest = false
          const leaking = sample()
          label.material.depthTest = true
          cover.removeFromParent(); cover.geometry.dispose(); cover.material.dispose()
          v.requestRender()
          return {hidden, leaking}
        })
        check(`${device}/${theme}: opaque geometry occludes a facing label`,
          occlusion.hidden[0] > 200 && occlusion.hidden[1] < 60 && occlusion.hidden[2] > 200 &&
          JSON.stringify(occlusion.hidden) !== JSON.stringify(occlusion.leaking), occlusion)
      }

    }
    await page.evaluate(pose => {
      const v = viewerTest.viewer()
      v.controls.setPose({position: new viewerTest.THREE.Vector3(...pose.position), target: new viewerTest.THREE.Vector3(...pose.target), zoom: pose.zoom})
      v.requestRender()
    }, savedPose)
    await page.screenshot({path: `${dir}/${device}-${theme}-registered.png`})
    const zoom = page.getByRole('link', {name: 'Open original dimensioned drawing to zoom'})
    check(`${device}/${theme}: original-image zoom has a 44px target`, await zoom.boundingBox().then(b => b.height >= 44))
    const popupPromise = page.waitForEvent('popup')
    await zoom.click()
    const popup = await popupPromise
    await popup.setViewportSize(page.viewportSize())
    await popup.waitForLoadState()
    check(`${device}/${theme}: zoom opens original PNG pixels`, await popup.locator('img').evaluate(img => img.naturalWidth === 1200))
    if (device === 'phone') {
      await popup.locator('img').click()
      check(`${device}/${theme}: native image zoom exposes full-size dimension pixels`, await popup.locator('img').evaluate(img => img.clientWidth === 1200))
    }
    await popup.screenshot({path: `${dir}/${device}-${theme}-zoom.png`})
    await popup.close()
    // An origin error changes registration, never the model's stored matrix.
    const bad = JSON.parse(JSON.stringify(original))
    bad.views[0].origin[0] = 4
    await page.context().route('**/files/g1/mismatch.sheet', route => route.fulfill({body: JSON.stringify(bad), contentType: 'application/json'}))
    const mismatch = {...sheetCue, seq: 5, generation: 2, result: {...sheetCue.result, sheet: '/files/g1/mismatch.sheet'}}
    await page.evaluate(async ({state, mismatch, arrival}) => {
      await viewerTest.hook.sheets.cues({...state, cues: [mismatch, {...arrival, seq: 6}]})
    }, {state, mismatch, arrival})
    check(`${device}/${theme}: mismatch falls beside stage at 30 percent`, await page.evaluate(() => {
      const r = viewerTest.hook.sheets.records.get('main')
      return r.status === 'fallback' && !r.group.visible && r.pane.style.opacity === '0.3' && r.pane.style.width === '30%'
    }))
    await page.screenshot({path: `${dir}/${device}-${theme}-fallback.png`})
    await page.emulateMedia({reducedMotion: 'reduce'})
    await page.waitForFunction(() => viewerTest.viewer().reduceMotion.matches)
    await page.evaluate(async ({state, sheetCue, arrival}) => {
      await viewerTest.hook.sheets.cues({...state, cues: [{...sheetCue, seq: 7, generation: 3}, {...arrival, seq: 8, generation: 3}]})
    }, {state, sheetCue, arrival})
    check(`${device}/${theme}: reduced motion registers a still without a loop`, await page.evaluate(() => {
      const r = viewerTest.hook.sheets.records.get('main')
      return r.status === 'registered' && r.frame == null
    }))
    await page.evaluate(async ({state, sheetCue}) => {
      await viewerTest.hook.sheets.cues({...state, cues: [sheetCue, {...sheetCue, turn_id: 'old', seq: 99}]})
    }, {state, sheetCue})
    check(`${device}/${theme}: duplicate and foreign-turn cues cannot replace registration`, await page.evaluate(() => viewerTest.hook.sheets.records.get('main').status === 'registered'))
    await page.evaluate(async ({state, sheetCue, manifest}) => {
      await viewerTest.push('viewer:scene', {version: 1, objects: [], collisions: []})
      await viewerTest.hook.sheets.cues({...state, cues: [
        {...sheetCue, seq: 9, generation: 4},
        {...state, kind: 'part_completed', seq: 10, generation: 4, result: {id: 'retired', h: 'missing', url: '/files/g1/missing.stl'}},
        {...state, kind: 'part_completed', seq: 11, generation: 5, result: manifest.objects[0]}
      ]})
      await viewerTest.push('viewer:scene', manifest)
    }, {state, sheetCue, manifest})
    check(`${device}/${theme}: a never-loaded publication cannot block a different loaded part`, await page.evaluate(() => viewerTest.hook.sheets.records.get('main').status === 'registered'))
    // The agent draws on Main, then builds in a draft of the same turn.
    await page.evaluate(state => viewerTest.push('studio:state', {...state, feed_id: 'draft:lid'}), state)
    check(`${device}/${theme}: the turn's sheet stays on stage while following its draft`, await page.evaluate(() => {
      const r = viewerTest.hook.sheets.records.get('main')
      return !viewerTest.hook.sheets.records.has('draft:lid') && r.group.visible && r.status === 'registered'
    }))
    await page.evaluate(state => viewerTest.push('studio:state', state), state)
    await page.emulateMedia({reducedMotion: 'no-preference'})
  }
  await page.evaluate(() => viewerTest.hook.sheets.destroy())
  check(`${device}: destroy removes drawing resources and zoom`, await page.getByRole('link', {name: 'Open original dimensioned drawing to zoom'}).count() === 0)
  if (results.some(result => !result.ok)) throw new Error(JSON.stringify(results.filter(result => !result.ok)))
  return results
}
