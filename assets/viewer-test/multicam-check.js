// 48 checks: make viewer-check CHECK=multicam DEVICE=phone (and desktop) fails when fewer pass.
async (page) => {
  if (page === null) {
    const {strict: assert} = await import('node:assert')
    const {Multicam, gridRect} = await import('./assets/js/studio/multicam.js')
    const {Stage} = await import('./assets/js/viewer/stage.js')
    const T = await import('./assets/node_modules/three/build/three.module.js')
    let clock = 0, frames = 0
    const c = Object.assign(Object.create(Multicam.prototype), {
      now: () => clock, mode: 'grid', follow: true, lastFrame: -Infinity,
      round: {contenders: ['a', 'b', 'c', 'd'].map((id, i) => ({id, score: i}))},
      selected: 'a', blinkPartner: 'main', paint() {},
      stage: {cache: {records: new Map()}, requestRender() { frames++ },
        tileView: () => ({camera: {aspect: 1}}),
        view: {camera: new T.PerspectiveCamera(35), controls: {target: new T.Vector3(), stopCoast() {}, setPose() {frames++}}}},
    })
    globalThis.document = {activeElement: null}
    const box = new T.Box3(new T.Vector3(-1,-1,-1), new T.Vector3(1,1,1))
    for (const id of ['a','b','c','d']) c.stage.cache.records.set(id, {feed: {state: {}, objects: {list: () => [{}], worldBox: () => box}}})
    const pose = c.stage.view.camera.position.toArray()
    c.setLeader(); c.frameLeader()
    assert.equal(c.leader, 'd'); assert.deepEqual(c.stage.view.camera.position.toArray(), pose); assert.equal(frames, 0)
    c.mode = 'lead'; c.setLeader(); c.frameLeader(); assert.equal(c.lastFrame, 0)
    c.round.contenders[0].score = 10; clock = 4999; c.setLeader(); c.frameLeader()
    assert.equal(c.lastFrame, 0); clearTimeout(c.frameTimer)
    clock = 5000; c.frameLeader(); assert.equal(c.lastFrame, 5000)
    c.held = true; clock = 10000; c.round.contenders[1].score = 20; c.setLeader(); c.frameLeader()
    assert.equal(c.lastFrame, 5000)
    c.present = () => {}
    c.toggleFollow(); assert.equal(c.follow, true); assert.equal(c.held, false); assert.equal(c.selected, c.leader)
    c.blink = true; assert.equal(c.ids().length, 4); assert.ok(c.ids().includes('main'))
    c.blink = false; c.mode = 'grid'; c.round.contenders.pop()
    assert.deepEqual(c.ids(), ['a','b','c','main'])
    assert.deepEqual(gridRect(3,4,{x:0,y:0,w:390,h:844}), {x:195,y:0,w:195,h:422})
    for (let count = 2; count <= 4; count++) {
      c.round.contenders = ['a','b','c','d'].slice(0,count).map(id => ({id}))
      assert.equal(c.ids().length, Math.min(4,count+1))
    }
    const stage = Object.assign(Object.create(Stage.prototype), {cache: {records: new Map()}, feedViews: new Map(), seedViews: new Map([['a', {seed:true}]])})
    assert.equal(stage.tileView('a').seed, true)
    const record = {manifest: {objects: []}}
    const diffStage = Object.assign(Object.create(Stage.prototype), {cache: {records: new Map([['a',record]])}, updateFeed: async () => true})
    await diffStage.setDiff('a', {onlyChanges:true,ghosts:true})
    assert.deepEqual(record.diff, {onlyChanges:true,ghosts:true})
    const manifest = {objects:[{id:'part',url:'http://localhost/large.stl'}]}
    const phone = Object.assign(Object.create(Stage.prototype), {view:{feed:{manifest}}, cache:{records:new Map([['main',{}],['a',{manifest}]])}})
    const previousFetch=globalThis.fetch
    try {
      globalThis.fetch=async()=>({ok:true,headers:new Headers({'content-length':'41000000'})})
      await assert.rejects(phone.admit(['main','a']), /40 MB.*step/)
    } finally {globalThis.fetch=previousFetch}
    return 'PASS production layout, leader cadence, hold and four-view blink policies'
  }
  const results = [], errors = []
  const check = (name, ok, detail) => { results.push(`${ok ? 'PASS' : 'FAIL'} ${name}${detail === undefined ? '' : ' ' + JSON.stringify(detail)}`) }
  page.on('pageerror', error => errors.push(error.message))
  page.on('console', message => { if (message.type() === 'error') errors.push(message.text()) })
  await page.waitForFunction(() => window.viewerTest?.viewer()?.state.hasContent && !viewerTest.viewer().state.loading)
  // Use the production CSS, without changing the shared viewer harness.
  await page.addStyleTag({path: 'assets/css/multicam.css'})
  const evidence = '/tmp/evidence/f2fix', device = (await page.viewportSize()).width < 600 ? 'phone' : 'desktop'
  await page.screenshot({path: `${evidence}/${device}-before.png`})
  const seeded = await page.evaluate(async () => {
    const v = viewerTest.viewer(), m = v.stage.multicam
    const manifest = v.manifest
    const contenders = ['A','B','C','D'].map((id,i) => ({id:`contender:${id}`,project_id:id,proposal_id:id,label:`${id} · Working`,state:'running',score:i,source:'main',manifest}))
    const start = performance.now(), batches = []
    v.stage.onBatch = ids => batches.push({ids, at:performance.now()})
    m.update({id:'browser-round', contenders:contenders.slice(0,3)})
    await new Promise(resolve => requestAnimationFrame(resolve))
    v.renderFrame()
    return {elapsed: performance.now()-start, first:batches[0], count:v.stage.visible.length}
  })
  check('three seeded contenders and Main within 420 ms', seeded.count === 4 && seeded.first?.ids.length === 4 && seeded.elapsed <= 420, seeded)
  await page.evaluate(() => viewerTest.viewer().stage.multicam.queue)
  const cameras = await page.evaluate(() => {
    const s = viewerTest.viewer().stage, m = s.multicam, camera = s.view.camera
    const pose = camera.position.toArray()
    m.round.contenders[1].score = 50; m.setLeader(); m.frameLeader(); viewerTest.viewer().renderFrame()
    return {unchanged:camera.position.toArray().every((n,i) => n === pose[i]), shared:s.visible.every(id => s.tileView(id).camera.position.equals(camera.position)), contexts:document.querySelectorAll('canvas').length}
  })
  check('Grid leader never reframes and every rect follows one camera', cameras.unchanged && cameras.shared && cameras.contexts === 1, cameras)
  await page.screenshot({path:`${evidence}/${device}-grid.png`})
  // A contender's tile at each size a 360 to 390 px phone draws it, laid out by
  // layoutHUD and multicam.css: Lead thumbnails 130 px wide from 62 to 150 px
  // tall, compact Grid tiles 180 to 195 px wide. Two contenders on one backend
  // show enough of their labels to tell them apart, for each pair of real
  // Catalog.label/3 labels below, and on a squeezed tile the reason shares the
  // label's line and both contenders' short names show whole, the leader's too
  // (contender B leads, from above). The reason shows, clears Focus and Take,
  // stays inside the tile and breaks only between words.
  const tiles = await page.evaluate(() => {
    const m = viewerTest.viewer().stage.multicam, stage = m.stage, tileView = stage.tileView
    const outcomes = m.round.contenders.map(c => c.outcome), labels = m.round.contenders.map(c => c.label)
    const pairs = [['Claude · Opus 5.5 · High', 'Claude · Sonnet 5.5 · High'], ['Claude · Opus 5.5 · High', 'Claude · Opus 5.5 · Max'],
      ['Codex · GPT-6.1 Sol · Medium', 'Codex · GPT-6.1 Terra · Medium']]
    m.round.contenders.forEach(c => {
      c.outcome = {label: 'Collides with Main', reason: 'Main changed bell_50_bottom and 9 more since this comparison started', take: false, tone: 'warn'}
    })
    const box = el => el?.getClientRects().length ? el.getBoundingClientRect() : null
    // The text a contender's name shows: its characters inside the box that
    // clips it and, when the text runs past that box, short of the ellipsis.
    // WebKit gives a cut character no width; Chromium keeps it where it would
    // have been. The label holds " · Leading" after the name, so it is not read.
    const seen = el => {
      const pen = document.createElement('canvas').getContext('2d')
      pen.font = getComputedStyle(el).font
      const end = el.getBoundingClientRect().right - (el.scrollWidth > el.clientWidth ? pen.measureText('…').width : 0)
      let text = ''
      const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT)
      for (let node = walker.nextNode(); node; node = walker.nextNode()) for (let i = 0; i < node.length; i++) {
        const range = document.createRange()
        range.setStart(node, i); range.setEnd(node, i + 1)
        const rect = range.getClientRects()[0]
        if (rect?.width && rect.right <= end + .5) text += node.data[i]
      }
      return text
    }
    // Each label shows a letter or digit past the text the two share.
    const apart = ([a, b]) => {
      let shared = 0
      while (shared < a.length && a[shared] === b[shared]) shared++
      return [a, b].every(text => /[\p{L}\p{N}]/u.test(text.slice(shared)))
    }
    const overlap = (a, b) => !!a && !!b && a.right > b.left + .5 && b.right > a.left + .5 && a.bottom > b.top + .5 && b.bottom > a.top + .5
    const inside = (a, t) => !a || (a.left >= t.left - .5 && a.right <= t.right + .5 && a.top >= t.top - .5 && a.bottom <= t.bottom + .5)
    // Where a line ends inside a word: the text around each break with no space, "_" or "-" at it.
    const midWord = el => {
      const text = [], chars = [], walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT)
      for (let node = walker.nextNode(); node; node = walker.nextNode()) for (let i = 0; i < node.length; i++) {
        const range = document.createRange()
        range.setStart(node, i); range.setEnd(node, i + 1)
        const rect = range.getClientRects()[0]
        if (rect?.width) chars.push({at: text.length, top: rect.top})
        text.push(node.data[i])
      }
      const breaks = []
      for (let k = 1; k < chars.length; k++) {
        const [a, b] = [chars[k - 1], chars[k]]
        if (b.top > a.top + 1 && !/[ _-]/.test(text.slice(a.at, b.at).join(''))) breaks.push(text.slice(Math.max(0, a.at - 8), b.at + 8).join(''))
      }
      return breaks
    }
    const out = []
    for (const pair of pairs) for (const [w, h] of [[130, 62], [130, 79], [130, 85], [130, 92], [130, 150], [180, 85], [187, 85], [195, 85]]) {
      [...pair, 'Antigravity · Gemini 3 Pro · High'].forEach((label, i) => { if (m.round.contenders[i]) m.round.contenders[i].label = label })
      stage.tileView = id => { const view = tileView.call(stage, id); return view && Object.assign(Object.create(view), {seed: false, rect: {x: 0, y: 0, w, h}}) }
      m.layoutHUD()
      // The pair's tiles by feed, whatever order the stage draws them in.
      const [tile, peer] = m.round.contenders.slice(0, 2).map(c => document.querySelector(`.mc-tile[data-feed="${c.id}"]`))
      const words = tile.querySelector('.mc-reason'), name = tile.querySelector('.mc-label')
      const names = [tile, peer].map(t => t.querySelector('.mc-name'))
      const t = box(tile), reason = box(words), label = box(name), actions = box(tile.querySelector('.mc-actions'))
      const line = parseFloat(getComputedStyle(words).lineHeight), squeezed = tile.dataset.squeezed === 'true'
      const shows = names.map(seen)
      // A squeezed tile names a contender by its short name alone, so all of it shows.
      const whole = names.map(n => n.scrollWidth <= n.clientWidth)
      out.push({size: `${w} x ${h}`, pair: pair.join(' and '), squeezed, line, shows, whole, reason: reason?.toJSON(), label: label?.toJSON(), actions: actions?.toJSON(),
        shown: !!reason && reason.height >= line - .5 && apart(shows) && (!squeezed || whole.every(Boolean)) && !!label && label.height >= line - .5,
        named: !squeezed || (!!label && !!reason && Math.abs(label.top - reason.top) < .5 && label.right <= reason.left + .5),
        clear: !overlap(reason, actions) && !overlap(label, actions),
        inside: [reason, label, actions].every(r => inside(r, t)),
        midWord: midWord(words)})
    }
    delete stage.tileView
    m.round.contenders.forEach((c, i) => { c.outcome = outcomes[i]; c.label = labels[i] })
    m.layoutHUD()
    return out
  })
  for (const tile of tiles) check(`a ${tile.size} px tile tells ${tile.pair} apart and shows its reason clear of Focus and Take, breaking between words`,
    tile.shown && tile.named && tile.clear && tile.inside && tile.midWord.length === 0, tile)
  // Every block of a tile's words sits on glass, so it reads over the model. The
  // label's glass is on the name and Leading it holds.
  const glass = await page.evaluate(() => [...document.querySelectorAll('.mc-tile :is(.mc-label > *, .mc-status, .mc-reason)')]
    .filter(el => el.getClientRects().length).map(el => getComputedStyle(el).backgroundColor))
  check('every shown block of tile text sits on glass', glass.length >= 4 && glass.every(c => c !== 'rgba(0, 0, 0, 0)' && c !== 'transparent'), glass)
  // The Blink picker is as wide as the partner it shows, Main, not as its longest
  // option. A phone sets it to one and a half tap targets, and the select fills
  // that, so a tap under the chevron opens it.
  const picker = await page.evaluate(() => {
    const select = document.querySelector('#multicam-partner'), css = getComputedStyle(select)
    const pen = document.createElement('canvas').getContext('2d')
    pen.font = `${css.fontWeight} ${css.fontSize} ${css.fontFamily}`
    return {width: select.closest('.k-picker').getBoundingClientRect().width, select: select.getBoundingClientRect().width,
      text: pen.measureText(select.selectedOptions[0].text).width,
      tap: parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--k-tap')),
      phone: matchMedia('(max-width: 600px)').matches, fieldSizing: CSS.supports('field-sizing', 'content')}
  })
  check('the Blink picker is as wide as the partner it shows',
    picker.phone ? [picker.width, picker.select].every(width => Math.abs(width - picker.tap * 1.5) < 1) : picker.width <= picker.text + picker.tap, picker)
  // A picture of the words over the model: the camera moves in, then back.
  await page.evaluate(() => {
    const v = viewerTest.viewer(), camera = v.stage.view.camera, target = v.stage.view.controls.target
    v.closeUp = camera.position.clone()
    camera.position.sub(target).multiplyScalar(.4).add(target)
    v.renderFrame()
  })
  await page.screenshot({path: `${evidence}/${device}-words-over-model.png`})
  await page.evaluate(() => { const v = viewerTest.viewer(); v.stage.view.camera.position.copy(v.closeUp); v.renderFrame() })
  await page.locator('#multicam-lead').click()
  await page.evaluate(() => viewerTest.viewer().stage.multicam.queue)
  check('Lead enlarges and frames the known non-first leader', await page.evaluate(() => {
    const m=viewerTest.viewer().stage.multicam
    return m.selected==='contender:B' && m.stage.visible[0]===m.selected && m.framed.startsWith(m.selected)
  }))
  // A Lead swipe starts on the focused tile's label, so the label spans its row,
  // however short its text.
  const handle = await page.evaluate(() => {
    const m = viewerTest.viewer().stage.multicam, tile = document.querySelector(`.mc-tile[data-feed="${m.selected}"]`)
    const text = tile.querySelector('.mc-text'), css = getComputedStyle(tile), box = tile.getBoundingClientRect()
    const row = getComputedStyle(text).display === 'contents'
      ? {left: box.left + parseFloat(css.paddingLeft), right: box.right - parseFloat(css.paddingRight)} : text.getBoundingClientRect()
    return {label: tile.querySelector('.mc-label').getBoundingClientRect().toJSON(), row: {left: row.left, right: row.right},
      name: tile.querySelector('.mc-name').getBoundingClientRect().width}
  })
  check("the focused tile's label spans its row, where a Lead swipe starts",
    handle.label.left <= handle.row.left + .5 && handle.label.right >= handle.row.right - .5 && handle.name < handle.row.right - handle.row.left, handle)
  const cadence = await page.evaluate(() => {
    const m=viewerTest.viewer().stage.multicam, original=m.now
    let clock=0
    m.now=()=>clock; m.lastFrame=-Infinity; m.framed=null; m.follow=true; m.held=false
    m.setLeader(); m.frameLeader()
    const first=m.lastFrame
    m.round.contenders[0].score=51; m.setLeader(); clock=4999; m.frameLeader()
    const before=m.lastFrame
    clearTimeout(m.frameTimer); clock=5000; m.frameLeader()
    const after=m.lastFrame, pose=m.stage.view.camera.position.toArray()
    m.held=true; m.round.contenders[2].score=52; m.setLeader(); clock=10000; m.frameLeader()
    const held=m.lastFrame===after && m.stage.view.camera.position.toArray().every((n,i)=>n===pose[i])
    m.now=original; m.lastFrame=-Infinity; m.held=false
    return {first,before,after,held}
  })
  check('Lead uses the real camera with a five-second framing gap and personal hold', cadence.first===0 && cadence.before===0 && cadence.after===5000 && cadence.held, cadence)

  // Use the same visible controls as the routed viewer, through ModelViewer's
  // onCameraInput hook. A pending leader frame must not replace the new view.
  for (const action of ['fit', 'view']) {
    await page.evaluate(() => {
      const m=viewerTest.viewer().stage.multicam
      m.follow=true; m.held=false; m.lastFrame=m.now(); m.framed=null; m.frameLeader()
    })
    if (action==='fit') await page.locator('[data-tool=fit]:visible').first().click()
    else {
      await page.locator('[data-tool=view]:visible').click()
      await page.locator('[data-view=front]:visible').click()
    }
    check(`${action} holds Multicam before the camera changes`, await page.evaluate(() => {
      const m=viewerTest.viewer().stage.multicam, frame=m.lastFrame
      m.lastFrame=-Infinity; m.framed=null; m.frameLeader()
      const held=m.held && m.lastFrame===-Infinity
      m.lastFrame=frame
      return held && document.querySelector('#multicam-follow').textContent==='Resume leader'
    }))
  }
  const next = await page.evaluate(() => {
    const m=viewerTest.viewer().stage.multicam, ids=m.round.contenders.map(c=>c.id)
    return ids[(ids.indexOf(m.selected)+1)%ids.length]
  })
  await page.locator('#multicam-next').click()
  await page.evaluate(() => viewerTest.viewer().stage.multicam.queue)
  check('visible focus and step actions', await page.evaluate(next => { const m=viewerTest.viewer().stage.multicam; return m.mode==='lead' && m.follow===false && m.selected===next }, next))
  await page.screenshot({path:`${evidence}/${device}-lead.png`})
  await page.evaluate(async () => {
    const v = viewerTest.viewer(), m=v.stage.multicam, contenders=m.round.contenders
    m.update({...m.round,contenders:[...contenders,{...contenders[0],id:'contender:D',project_id:'D',proposal_id:'D',label:'D · Working'}]})
    await m.queue
    m.setMode('grid'); await m.queue
  })
  await page.locator('#multicam-blink').click()
  await page.evaluate(() => viewerTest.viewer().stage.multicam.queue)
  check('four contenders blink with named Main, four rects maximum', await page.evaluate(() => {
    const s=viewerTest.viewer().stage
    return s.visible.length===4 && s.visible.includes('main') && document.querySelector('#multicam-blink').textContent==='Blink with Main'
  }))
  await page.screenshot({path:`${evidence}/${device}-blink.png`})
  await page.locator('#multicam-blink').click()
  await page.evaluate(() => viewerTest.viewer().stage.multicam.queue)
  await page.locator('#multicam-diff').click()
  await page.evaluate(() => viewerTest.viewer().stage.multicam.queue)
  check('changes-only uses verified feed differences and Main ghosts', await page.evaluate(() => {
    const s=viewerTest.viewer().stage
    return s.visible.every(id => { const r=s.cache.records.get(id); return r.diff.onlyChanges && r.diff.ghosts && r.feed.objects.style.changes.size===0 })
  }))
  // @tag spec: "agents.proposals_multicam.tile_source"
  check('repeated part cues keep the resident tile and accept the settled version', await page.evaluate(async () => {
    const m = viewerTest.viewer().stage.multicam, c = m.round.contenders[0]
    const record = m.stage.cache.records.get(c.id), feed = record.feed, generation = record.generation
    const main = structuredClone(record.manifest)
    main.version = 128
    const cue = {project_id: c.project_id, turn_id: 'warm', feed_id: 'main', kind: 'part_completed', seq: 1, generation: 1, result: main.objects[0]}
    m.cuePage({contender_id: c.project_id, project_id: c.project_id, turn_id: 'warm', cues: [cue], manifests: {main}})
    await m.queue
    m.cuePage({contender_id: c.project_id, project_id: c.project_id, turn_id: 'warm', cues: [{...cue, seq: 2}]})
    await m.queue
    await viewerTest.viewer().setScene(structuredClone(viewerTest.viewer().manifest))
    return record.feed === feed && record.generation === generation && feed.manifest.version === 128 && record.manifest === feed.manifest
  }))
  check('Main changes refresh the comparison only while changes are shown', await page.evaluate(async () => {
    const v = viewerTest.viewer(), m = v.stage.multicam
    const record = m.stage.cache.records.get(m.round.contenders[0].id)
    const main = v.manifest, edit = structuredClone(main)
    const row = edit.objects.find(o => o.role === 'part' && o.url)
    row.color = '#349966'
    await v.setScene(edit)
    const changed = record.feed.objects.style.changes.has(row.id)
    m.diff(); await m.queue
    const feed = record.feed, generation = record.generation
    await v.setScene(main)
    return changed && !feed.objects.style.changes && record.feed === feed && record.generation === generation
  }))
  const live = await page.evaluate(async () => {
    const v=viewerTest.viewer(), m=v.stage.multicam, c=m.round.contenders[0], record=v.stage.cache.records.get(c.id)
    const row={...record.manifest.objects.find(o=>o.url), id:'new-part', color:'#ff0000'}
    const cue={project_id:c.project_id,turn_id:'live',feed_id:'draft:working',kind:'part_completed',seq:1,generation:1,result:row}
    m.cuePage({contender_id:c.project_id, project_id:c.project_id,turn_id:'live',cues:[cue]}); await m.queue
    const loaded=!!record.feed.objects.get('new-part')
    m.cuePage({contender_id:c.project_id,project_id:'foreign',turn_id:'live',cues:[{...cue,seq:2,result:{...row,id:'foreign'}}]}); await m.queue
    return {loaded,rejected:!record.feed.objects.get('foreign')}
  })
  check('F1 contender cue updates the actual resident draft and rejects foreign delivery', live.loaded && live.rejected, live)
  const switched = await page.evaluate(async () => {
    const m=viewerTest.viewer().stage.multicam, c=m.round.contenders[0], record=m.stage.cache.records.get(c.id)
    const row=record.manifest.objects.find(o=>o.url), main=m.manifests.get(c.id).get('main')
    const deliver=async (feed,seq,objects) => {
      m.cuePage({contender_id:c.project_id,project_id:c.project_id,turn_id:'switch',
        manifests:{main,[feed]:{objects}},cues:[{project_id:c.project_id,turn_id:'switch',feed_id:feed,
          kind:'part_completed',seq,generation:1,result:objects[0] || {id:'removed'}}]})
      await m.queue
      return record.manifest.objects.map(o=>o.id).sort()
    }
    await deliver('draft:a',1,[{...row,id:'only-a'},{...row,id:'removed'}])
    const b=await deliver('draft:b',2,[{...row,id:'only-b'},{...row,id:'existing-b'}])
    const a=await deliver('draft:a',3,[{...row,id:'only-a'}])
    return {b,a,expectedB:[...main.objects.map(o=>o.id),'only-b','existing-b'].sort(),expectedA:[...main.objects.map(o=>o.id),'only-a'].sort()}
  })
  check('draft switches replace geometry, retain Main and remove deleted objects',
    JSON.stringify(switched.b)===JSON.stringify(switched.expectedB) && JSON.stringify(switched.a)===JSON.stringify(switched.expectedA), switched)
  // The stage a 390 x 844 phone gives a round, with Talk resting at peek while the
  // round is on it (DESIGN.md 4.4). These are the shell's numbers there: the
  // header's 60 px above; below, the 150 px peek sheet, the 52 px Point, Fit and
  // Section row and a 12 px gap on each side of it. Grid tiles keep at least 180
  // px and Lead's focused tile at least 300 px, each a full tile, not compact.
  const size = page.viewportSize()
  await page.setViewportSize({width: 390, height: 844})
  const phoneStage = await page.evaluate(async () => {
    const m = viewerTest.viewer().stage.multicam, root = document.documentElement.style
    const frame = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
    await frame()
    root.setProperty('--k-inset-top', '60px'); root.setProperty('--k-inset-bottom', '226px')
    const tiles = async mode => {
      m.setMode(mode); await m.queue; await frame()
      return [...document.querySelectorAll('.mc-tile')].map(t => ({h: Math.round(t.getBoundingClientRect().height), compact: t.dataset.compact}))
    }
    const out = {grid: await tiles('grid'), lead: await tiles('lead')}
    root.removeProperty('--k-inset-top'); root.removeProperty('--k-inset-bottom')
    return out
  })
  await page.setViewportSize(size)
  await page.evaluate(async () => { const m = viewerTest.viewer().stage.multicam; m.setMode('grid'); await m.queue })
  check('a 390 x 844 phone with Talk at peek gives Grid tiles 180 px and the Lead tile 300 px',
    phoneStage.grid.length === 4 && phoneStage.grid.every(t => t.h >= 180 && t.compact === 'false') && phoneStage.lead[0]?.h >= 300 && phoneStage.lead[0].compact === 'false', phoneStage)
  // Talk raised to medium mid-round leaves the same phone a 167 px stage: Grid
  // tiles 84 px tall, and in Lead a 100 px tile over 67 px thumbnails. Fit
  // frames each tile's model in the room its words, Focus and Take leave, so a
  // pick under any of them finds no part, and every tile, Main's too, draws its
  // model. Two contenders with real outcomes, so Main has a tile.
  await page.setViewportSize({width: 390, height: 844})
  const shortTiles = await page.evaluate(async () => {
    const v = viewerTest.viewer(), s = v.stage, m = s.multicam, root = document.documentElement.style
    const frame = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
    const {contenders, main_label} = m.round, {selected, onlyChanges} = m
    Object.assign(m, {selected: contenders[0].id, onlyChanges: false, blink: false})
    const outcomes = [{label: 'Needs your answer', reason: 'It asked a question. No change to your design.', take: false, tone: 'warn'},
      {label: 'Collides with Main', reason: "Main changed bell_50_bottom, bottom_half and 9 more since this comparison started. Choose sources by part to replace Main's.", take: false, tone: 'warn'}]
    m.update({...m.round, main_label: 'Main now, changed since this comparison started', contenders: contenders.slice(0, 2).map((c, i) => ({...c, outcome: outcomes[i]}))})
    root.setProperty('--k-inset-top', '60px'); root.setProperty('--k-inset-bottom', '516px')
    const out = {}
    for (const mode of ['grid', 'lead']) {
      m.setMode(mode); await m.queue; await frame()
      v.fit(undefined, undefined, {animate: false}); v.renderFrame()
      out[mode] = s.visible.map(id => {
        const tile = document.querySelector(`.mc-tile[data-feed="${id}"]`), t = tile.getBoundingClientRect()
        const blocks = [...tile.querySelectorAll('.mc-label > *, .mc-status, .mc-reason, .mc-actions')]
          .filter(el => el.getClientRects().length).map(el => el.getBoundingClientRect())
        let drawn = 0, covered = 0
        for (let y = t.top + 3; y < t.bottom; y += 6) for (let x = t.left + 3; x < t.right; x += 6) {
          if (!s.pick(x, y)) continue
          drawn++
          if (blocks.some(r => x >= r.left && x <= r.right && y >= r.top && y <= r.bottom)) covered++
        }
        return {id, size: `${Math.round(t.width)} x ${Math.round(t.height)}`, brief: tile.dataset.brief === 'true', drawn, covered}
      })
    }
    root.removeProperty('--k-inset-top'); root.removeProperty('--k-inset-bottom')
    Object.assign(m, {selected, onlyChanges})
    m.update({...m.round, main_label, contenders}); m.setMode('grid'); await m.queue
    return out
  })
  await page.setViewportSize(size)
  for (const mode of ['grid', 'lead'])
    check(`with Talk at medium a phone's ${mode} tiles each draw their model clear of their words, Focus and Take`,
      shortTiles[mode].length === 3 && shortTiles[mode].every(t => t.drawn > 0 && t.covered === 0), shortTiles[mode])
  await page.evaluate(async () => {
    const m=viewerTest.viewer().stage.multicam, stage=m.stage
    m.originalAdmit=stage.admit; m.originalPhone=stage.phone; stage.phone=true
    stage.admit=async()=>{throw new Error('Multicam exceeds 40 MB on this phone. Open one feed or step through them.')}
    m.setMode('grid'); await m.queue
  })
  check('phone refusal offers an explicit step fallback', await page.locator('#multicam-fallback').isVisible())
  await page.screenshot({path:`${evidence}/${device}-refusal.png`})
  await page.locator('#multicam-fallback').click()
  await page.evaluate(() => viewerTest.viewer().stage.multicam.queue)
  check('explicit fallback selects a single feed', await page.evaluate(()=>viewerTest.viewer().stage.visible.length===1))
  await page.locator('#multicam-next').click()
  await page.evaluate(() => viewerTest.viewer().stage.multicam.queue)
  check('single-feed fallback keeps step available', await page.evaluate(()=>viewerTest.viewer().stage.visible.length===1))
  await page.evaluate(async()=>{
    const m=viewerTest.viewer().stage.multicam
    m.stage.admit=m.originalAdmit; m.stage.phone=m.originalPhone
    m.update(null); await m.queue
  })
  check('dismiss restores Main and removes capsule', await page.evaluate(()=>viewerTest.viewer().stage.visible.join()==='main' && document.querySelector('#multicam-controls').hidden))
  check('no browser console errors', errors.length===0, errors)
  return results.join('\n')
}
