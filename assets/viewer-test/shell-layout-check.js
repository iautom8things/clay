// Use ?shellCheck=failures on an owned project with a model and failed job.
// @tag spec: "clay.studio_shell.phone"
// @tag spec: "clay.agent_runtime.stopping_feedback"
async (page, evidenceDir) => {
  // Use ?shellCheck=empty on an owned empty conversation. No hook overrides.
  const route = page.url(), results = []
  const settle = async () => {
    // Let viewport observers start their transitions before checking animation state.
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
    await page.waitForFunction(() => !document.querySelector('.shell').getAnimations({subtree: true})
      .some(a => a.playState === 'running' && a.effect?.getTiming().iterations !== Infinity))
  }
  const heading = async name => {
    await settle()
    await page.waitForFunction(() => {
      const chat = document.querySelector('#chat'), title = chat.querySelector('.k-empty-title')
      const c = chat.getBoundingClientRect(), t = title.getBoundingClientRect()
      return c.height > 0 && t.height > 0 && t.top >= c.top - 1 && t.bottom <= c.bottom + 1
    }, null, {timeout: 5000}).catch(error => {throw Error(`${name}: ${error.message}`)})
    const geometry = await page.locator('#chat').evaluate(el => ({
      viewport: [innerWidth, innerHeight], scrollTop: el.scrollTop,
      chat: el.getBoundingClientRect().toJSON(), title: el.querySelector('.k-empty-title').getBoundingClientRect().toJSON()
    }))
    results.push({name, pass: true, ...geometry})
    if (evidenceDir && /-portrait$|-landscape$|^desktop-empty$/.test(name)) await page.screenshot({path: `${evidenceDir}/${name}.png`})
  }
  const atBottom = () => page.waitForFunction(() => {
    const el = document.querySelector('#chat')
    return el.scrollHeight - el.clientHeight - el.scrollTop < 2
  })
  const composerFits = async (name, peek = true) => {
    const result = await page.evaluate(peek => {
      const safe = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--k-safe-b')) || 0
      const shown = selector => document.querySelector(selector)?.getClientRects().length > 0
      for (const selector of ['#composer-form', '#composer', '#composer-form .kc-attach']) {
        if (!shown(selector)) throw Error(`Composer is missing ${selector}`)
      }
      if (!shown('#composer-form .kc-send') && !shown('#composer-form .kc-stop')) throw Error('Composer has neither Send nor Stop')
      const line = document.querySelector('.kc-peek')
      if (peek && line && !line.getClientRects().length) throw Error('Peek hides its latest-message line')
      if (line && line.getClientRects().length) {
        const bounds = line.getBoundingClientRect(), sheet = document.querySelector('#project-sheet').getBoundingClientRect()
        if (bounds.height < 44 || bounds.top < sheet.top || bounds.bottom > document.querySelector('#composer-form').getBoundingClientRect().top) throw Error('Peek line lacks a full tap target or overlaps the composer')
        for (const y of [bounds.top + 1, bounds.bottom - 1]) {
          if (!line.contains(document.elementFromPoint(bounds.left + bounds.width / 2, y))) throw Error('Peek line tap target is covered')
        }
      }
      const form = document.querySelector('#composer-form')
      for (const el of [form, ...form.querySelectorAll('.kc-footnote')].filter(el => el.getClientRects().length)) {
        const r = el.getBoundingClientRect()
        if (r.top < 0 || r.bottom > innerHeight - safe + 1) throw Error('Composer form or note leaves viewport')
        for (let parent = el.parentElement; parent; parent = parent.parentElement) {
          const style = getComputedStyle(parent), b = parent.getBoundingClientRect()
          if (style.overflowY !== 'visible' && (r.top < b.top - 1 || r.bottom > b.bottom + 1)) throw Error('Composer form or note is clipped')
        }
      }
      const controls = [...document.querySelectorAll('#composer-form button, #composer-form .kc-attach, #composer')]
        .filter(el => el.getClientRects().length)
      return controls.map(el => {
        const visual = el.getBoundingClientRect(), input = el.id === 'composer'
        const cx = visual.left + visual.width / 2, cy = visual.top + visual.height / 2
        // Send/Stop extend their 36px circles with a 44px pseudo-element hit area.
        const width = input ? visual.width : Math.max(44, visual.width)
        const height = input ? visual.height : Math.max(44, visual.height)
        const r = {left: cx - width / 2, right: cx + width / 2, top: cy - height / 2, bottom: cy + height / 2, width, height}
        if (r.left < 0 || r.top < 0 || r.right > innerWidth || r.bottom > innerHeight - safe) throw Error(`Composer ${el.id || el.className} leaves viewport: ${JSON.stringify(r)}, safe=${safe}`)
        for (let parent = el.parentElement; parent; parent = parent.parentElement) {
          const style = getComputedStyle(parent), bounds = parent.getBoundingClientRect()
          if (style.overflowY !== 'visible' && (r.top < bounds.top - 1 || r.bottom > bounds.bottom + 1)) {
            throw Error(`Composer clipped by ${parent.id || parent.className}`)
          }
        }
        // Button hit areas extend into the field padding; check the input at its center.
        const points = input ? [[cx, cy]] : [[r.left + 1, cy], [r.right - 1, cy], [cx, r.top + 1], [cx, r.bottom - 1]]
        for (const [x, y] of points) {
          if (!el.contains(document.elementFromPoint(x, y))) throw Error(`Composer control is covered: ${el.id || el.className} at ${x},${y}`)
        }
        return {id: el.id || el.className, visual: visual.toJSON(), hitBounds: r}
      })
    }, peek)
    if (peek && await page.locator('#talk-history').isVisible()) throw Error('Peek shows History instead of the compact conversation')
    results.push({name, pass: true, controls: result})
    if (evidenceDir) await page.screenshot({path: `${evidenceDir}/${name}.png`})
  }
  const recordedTurnsOwnsTaps = async name => {
    const summary = page.locator('#talk-replays > summary')
    // Opening the list moves the row, so measure before each tap.
    const measure = () => summary.evaluate(el => {
      const r = el.getBoundingClientRect(), x = r.left + r.width / 2
      if (r.height < 44) throw Error('Recorded turns is shorter than 44px')
      for (const y of [r.top + 1, r.top + r.height / 2, r.bottom - 1]) {
        if (!el.contains(document.elementFromPoint(x, y))) throw Error(`Recorded turns is covered at ${x},${y}`)
      }
      return r.toJSON()
    })
    const boxes = []
    for (const [edge, open] of [['top', true], ['bottom', false]]) {
      const box = await measure(), y = edge === 'top' ? box.top + 2 : box.bottom - 2
      boxes.push(box)
      await page.mouse.click(box.left + box.width / 2, y)
      await page.waitForFunction(open => document.querySelector('#talk-replays').open === open, open, {timeout: 2000})
        .catch(() => {throw Error(`A tap on Recorded turns at y=${y} went elsewhere`)})
      if (!await page.locator('#tab-chat[aria-selected=true]').count()) throw Error('A tap on Recorded turns changed the tab')
      await settle()
    }
    results.push({name, pass: true, summary: boxes})
  }
  const detent = async value => {
    await page.locator('#project-sheet').evaluate((el, detent) => el.dispatchEvent(new CustomEvent('k:set-detent', {detail: {detent}})), value)
    await settle()
  }
  if (await page.evaluate(() => new URL(location.href).searchParams.get('shellCheck') === 'attachments')) {
    const draft = ['First line', 'Second line', 'Third line', 'Fourth line', 'Fifth line'].join('\n')
    for (const theme of ['light', 'dark']) {
      await page.setViewportSize({width: 390, height: 844})
      await page.evaluate(theme => localStorage.setItem('phx:theme', theme), theme)
      await page.goto(route)
      await page.waitForFunction(() => window.liveSocket?.main?.isConnected())
      if (!await page.locator('.kc-peek').count()) throw Error('Use an owned project with a stored reply or question')
      for (const kind of ['photo', 'snapshot']) {
        await detent('medium')
        if (kind === 'photo') {
          await page.locator('#composer-form input[type=file]').setInputFiles({
            name: 'J2-photo.png', mimeType: 'image/png', buffer: await page.screenshot()
          })
        } else {
          // The command menu uses this production tool event; the real viewer supplies the PNG.
          await page.evaluate(() => window.dispatchEvent(new CustomEvent('clay:tool', {detail: {tool: 'send'}})))
        }
        const remove = page.getByRole('button', {name: kind === 'photo' ? 'Remove J2-photo.png' : 'Remove this view', exact: true})
        await remove.waitFor()
        if (kind === 'snapshot') await page.waitForFunction(() => document.activeElement?.id === 'composer')
        await page.locator('#composer').fill(draft)
        await page.waitForFunction(() => document.querySelector('.shell-sheet').dataset.detent === 'large')
        await settle()
        await page.locator('#composer').blur()
        await page.waitForFunction(() => document.querySelector('.shell-sheet').dataset.detent === 'medium')
        for (const safe of [0, 34]) {
          await page.evaluate(safe => document.documentElement.style.setProperty('--k-safe-b', `${safe}px`), safe)
          await detent('peek')
          await composerFits(`${theme}-peek-${kind}-${safe}`)
          const sizes = await page.evaluate(() => {
            const sheet = document.querySelector('.shell-sheet'), root = getComputedStyle(document.documentElement)
            const inset = parseFloat(root.getPropertyValue('--k-inset-bottom'))
            const height = sheet.getBoundingClientRect().height
            const note = document.querySelector('#composer-form > .kc-footnote:not([hidden])')
            if (note) {
              const n = note.getBoundingClientRect(), form = document.querySelector('#composer-form').getBoundingClientRect()
              if (n.top < form.top || n.bottom > form.bottom) throw Error('Snapshot note clipped')
            }
            const viewerInset = parseFloat(getComputedStyle(document.querySelector('[phx-hook="ModelViewer"]')).getPropertyValue('--cv-shell-b'))
            return {height, inset, viewerInset}
          })
          if (!Object.values(sizes).every(Number.isFinite)) throw Error(`Sheet or inset is not a number: ${JSON.stringify(sizes)}`)
          if (sizes.height <= 150 || Math.abs(sizes.height - sizes.inset) > 1 || Math.abs(sizes.viewerInset - sizes.inset) > 1) throw Error('Canvas inset does not match attachment sheet')
          results.push({name: `${theme}-${kind}-inset-${safe}`, pass: true, ...sizes})
        }
        await page.evaluate(() => document.documentElement.style.removeProperty('--k-safe-b'))
        await page.setViewportSize({width: 844, height: 390}); await settle()
        for (const selector of ['.shell-tabs', '#talk-history-open', '#talk-history summary', '#chat', '#open-question']) {
          if (!await page.locator(selector).isVisible()) throw Error(`Rotation from peek hides ${selector}`)
        }
        await recordedTurnsOwnsTaps(`${theme}-${kind}-landscape-recorded-turns`)
        await page.locator('#open-question').scrollIntoViewIfNeeded()
        const pictures = await page.evaluate(() => {
          const q = document.querySelector('#open-question'), question = q.getBoundingClientRect()
          const chat = document.querySelector('#chat'), chatTop = chat.scrollTop, targets = []
          const transcript = document.querySelector('.kc-scroll-wrap').getBoundingClientRect()
          if (transcript.height < 64) throw Error('Attachments removed the bounded transcript')
          for (const pick of document.querySelectorAll('.kc-pick')) {
            for (const selector of ['.kc-pick-hit', '.kc-pick-zoom']) {
              const target = pick.querySelector(selector)
              let r = target.getBoundingClientRect()
              q.scrollTop += r.top + r.height / 2 - (question.top + question.height / 2)
              r = target.getBoundingClientRect()
              const x = r.left + r.width / 2, y = (Math.max(r.top, question.top) + Math.min(r.bottom, question.bottom)) / 2
              if (y - 22 < question.top || y + 22 > question.bottom) throw Error('Rotated picture target is shorter than 44px')
              for (const [dx, dy] of [[-20, 0], [20, 0], [0, -20], [0, 20]]) {
                if (!target.contains(document.elementFromPoint(x + dx, y + dy))) throw Error('Rotated picture target is covered')
              }
              targets.push({selector, x, y})
            }
          }
          if (targets.length !== 6 || chat.scrollTop !== chatTop) throw Error('Picture choices missing or scrolling moved the transcript')
          q.scrollTop = 0
          return {question: question.toJSON(), transcript: transcript.toJSON(), targets}
        })
        results.push({name: `${theme}-${kind}-direct-rotation-pictures`, pass: true, ...pictures})
        if (evidenceDir) await page.screenshot({path: `${evidenceDir}/${theme}-${kind}-landscape-question.png`})
        await page.locator('#agent-choice').scrollIntoViewIfNeeded()
        await page.locator('#agent-choice').evaluate(el => {
          const r = el.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2
          if (r.height < 44) throw Error('Model choice lost its 44px target')
          for (const [dx, dy] of [[-20, 0], [20, 0], [0, -20], [0, 20]]) {
            if (!el.contains(document.elementFromPoint(x + dx, y + dy))) throw Error('Model choice is covered')
          }
        })
        await page.locator('#composer-form').scrollIntoViewIfNeeded()
        await composerFits(`${theme}-${kind}-landscape-composer`, false)
        if (await page.locator('#composer').inputValue() !== draft) throw Error('Attachment rotation changed the draft')

        await page.setViewportSize({width: 390, height: 844}); await settle()
        await remove.click(); await remove.waitFor({state: 'detached'})
        await settle()
        await composerFits(`${theme}-peek-${kind}-removed`)
        const cleared = await page.evaluate(() => ({
          height: document.querySelector('.shell-sheet').getBoundingClientRect().height,
          inset: parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--k-inset-bottom')),
          viewerInset: parseFloat(getComputedStyle(document.querySelector('[phx-hook="ModelViewer"]')).getPropertyValue('--cv-shell-b'))
        }))
        if ([cleared.height, cleared.inset, cleared.viewerInset].some(n => !Number.isFinite(n) || Math.abs(n - 150) > 1)) throw Error('Removal did not restore compact sheet and viewer insets')
        if (await page.locator('#composer').inputValue() !== draft) throw Error('Attachment removal changed the draft')
        await page.locator('#composer').fill(''); await page.locator('#composer').blur()
        await settle()
      }
    }
    return {checks: results.length, results}
  }
  if (await page.evaluate(() => new URL(location.href).searchParams.get('shellCheck') === 'round')) {
    // Use ?shellCheck=round on an owned project with a stored comparison round.
    await page.setViewportSize({width: 390, height: 844})
    await page.goto(route)
    await page.waitForFunction(() => window.liveSocket?.main?.isConnected())
    await detent('medium')
    const details = page.locator('#comparison-details')
    if (!await details.count()) await page.locator('[phx-click="compare_open"]').first().click()
    await details.waitFor()
    if (!await details.evaluate(el => el.open)) await details.locator('> summary').click()
    await page.locator('#composer-form input[type=file]').setInputFiles({name: 'J2-round-photo.png', mimeType: 'image/png', buffer: await page.screenshot()})
    const remove = page.getByRole('button', {name: 'Remove J2-round-photo.png', exact: true})
    await remove.waitFor()
    const draft = 'First line\nSecond line\nThird line\nFourth line\nFifth line'
    await page.locator('#composer').fill(draft); await settle()
    await page.locator('#composer').blur(); await settle()
    for (const safe of [0, 34]) {
      await page.evaluate(safe => document.documentElement.style.setProperty('--k-safe-b', `${safe}px`), safe)
      await detent('peek')
      await composerFits(`round-peek-${safe}`)
      const state = await page.evaluate(() => {
        const round = document.querySelector('#comparison-details')
        return {
          roundVisible: round.getClientRects().length > 0, roundOpen: round.open,
          height: document.querySelector('.shell-sheet').getBoundingClientRect().height,
          inset: parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--k-inset-bottom'))
        }
      })
      if (state.roundVisible || !state.roundOpen) throw Error('Compact peek must hide Round details and keep them open')
      if (![state.height, state.inset].every(Number.isFinite) || Math.abs(state.height - state.inset) > 1) throw Error('Canvas inset does not match the round peek sheet')
      results.push({name: `round-peek-state-${safe}`, pass: true, ...state})
    }
    await page.evaluate(() => document.documentElement.style.removeProperty('--k-safe-b'))
    const restored = async name => {
      if (!await details.isVisible() || !await details.evaluate(el => el.open)) throw Error(`${name}: Round details did not come back open`)
      results.push({name, pass: true})
    }
    await detent('medium'); await restored('round-medium-restored')
    await detent('peek'); await page.setViewportSize({width: 844, height: 390}); await settle()
    await restored('round-wide-restored')
    if (await page.locator('#composer').inputValue() !== draft) throw Error('Round peek changed the draft')
    await page.setViewportSize({width: 390, height: 844}); await settle()
    await remove.scrollIntoViewIfNeeded(); await remove.click(); await remove.waitFor({state: 'detached'})
    await page.locator('#composer').fill(''); await page.locator('#composer').blur()
    return {checks: results.length, results, sourceWrites: false, hookOverrides: false}
  }
  if (await page.evaluate(() => new URL(location.href).searchParams.get('shellCheck') === 'empty')) {
    for (const theme of ['light', 'dark']) {
      await page.setViewportSize({width: 390, height: 844})
      await page.evaluate(theme => localStorage.setItem('phx:theme', theme), theme)
      await page.goto(route)
      await page.waitForFunction(() => window.liveSocket?.main?.isConnected() && document.querySelector('#chat'))
      if (await page.locator('#chat-entries > .kc-item:not([hidden]), #chat-draft, #chat-thinking, #operation-entries > *').count()) {
        throw Error('Use an owned empty conversation with no running operation')
      }
      await detent('medium')
      await heading(`${theme}-portrait`)
      await page.locator('#chat-entries').evaluate(el => {
        const row = document.createElement('div'); row.className = 'kc-item'; row.hidden = true
        row.dataset.emptyCheck = ''; row.textContent = 'Browser-only usage row'; el.append(row)
      })
      await heading(`${theme}-hidden-usage`)
      await detent('large'); await heading(`${theme}-large`)
      for (const safe of [0, 34]) {
        await page.evaluate(safe => document.documentElement.style.setProperty('--k-safe-b', `${safe}px`), safe)
        await detent('peek')
        if (await page.locator('#chat').isVisible()) throw Error('Peek must hide the transcript')
        await composerFits(`${theme}-peek-empty-${safe}`)
      }
      await page.evaluate(() => document.documentElement.style.removeProperty('--k-safe-b'))
      await page.setViewportSize({width: 844, height: 390}); await settle()
      for (const selector of ['.shell-tabs', '#talk-history-open', '#talk-history summary', '#chat']) {
        if (!await page.locator(selector).isVisible()) throw Error(`Empty rotation from peek hides ${selector}`)
      }
      await recordedTurnsOwnsTaps(`${theme}-empty-landscape-recorded-turns`)
      await heading(`${theme}-empty-direct-rotation`)
      await page.setViewportSize({width: 390, height: 844}); await settle()
      const draft = 'First line\nSecond line\nThird line\nFourth line\nFifth line'
      await page.locator('#composer').fill(draft)
      await page.waitForFunction(() => document.querySelector('.shell-sheet').dataset.detent === 'large')
      await settle()
      const expandedHeight = await page.locator('#composer').evaluate(el => el.getBoundingClientRect().height)
      await page.locator('#composer').blur()
      await page.waitForFunction(() => document.querySelector('.shell-sheet').dataset.detent === 'medium')
      await settle()
      for (const safe of [0, 34]) {
        await page.evaluate(safe => document.documentElement.style.setProperty('--k-safe-b', `${safe}px`), safe)
        await detent('peek')
        await composerFits(`${theme}-peek-five-lines-${safe}`)
        if (await page.locator('#composer').inputValue() !== draft) throw Error('Peek changed the draft text')
      }
      await page.evaluate(() => document.documentElement.style.removeProperty('--k-safe-b'))
      await page.locator('#composer').focus()
      await page.waitForFunction(() => document.querySelector('.shell-sheet').dataset.detent === 'large')
      await settle()
      const restoredHeight = await page.locator('#composer').evaluate(el => el.getBoundingClientRect().height)
      if (Math.abs(restoredHeight - expandedHeight) > 1 || await page.locator('#composer').inputValue() !== draft) throw Error('Expanded draft was not restored')
      results.push({name: `${theme}-draft-height-restored`, pass: true, expandedHeight, restoredHeight})
      await page.locator('#composer').fill('')
      await page.locator('#composer').focus()
      await page.waitForFunction(() => document.querySelector('.shell-sheet').dataset.detent === 'large')
      await page.locator('#composer').blur()
      await page.waitForFunction(() => document.querySelector('.shell-sheet').dataset.detent === 'medium')
      await settle()
      if (!await page.locator('#talk-history-open').isVisible() || !await page.locator('#talk-history summary').isVisible()) throw Error('History did not return after peek focus')
      results.push({name: `${theme}-peek-focus-restores`, pass: true})
      await detent('medium'); await heading(`${theme}-restored`)
      await page.setViewportSize({width: 844, height: 390}); await heading(`${theme}-landscape`)
      await page.setViewportSize({width: 390, height: 844}); await heading(`${theme}-rotated-back`)
      await page.locator('#chat').evaluate(el => {el.scrollTop = el.scrollHeight})
      await page.waitForFunction(() => {
        const chat = document.querySelector('#chat').getBoundingClientRect()
        const body = document.querySelector('#chat-empty .k-empty-body').getBoundingClientRect()
        return body.bottom <= chat.bottom + 1 && body.bottom > chat.top
      })
      results.push({name: `${theme}-welcome-body-reachable`, pass: true})
      await page.locator('#chat').evaluate(el => new Promise(resolve => {
        el.addEventListener('scroll', () => resolve(), {once: true})
        el.scrollTop = 0
      }))
      const distance = await page.locator('#chat').evaluate(el => el.scrollHeight - el.clientHeight - el.scrollTop)
      if (distance <= 80) throw Error('Empty welcome did not scroll beyond the normal following threshold')
      results.push({name: `${theme}-welcome-scrolled-up`, pass: true, distance})
      // Only DOM fixtures change; the routed page's production hook handles every mutation.
      for (const state of ['chat-thinking', 'chat-draft', 'operation']) {
        await page.evaluate(state => {
          const row = document.createElement('div'); row.dataset.emptyCheck = ''; row.style.minHeight = '400px'
          row.textContent = 'Browser-only live state'
          if (state !== 'operation') row.id = state
          document.querySelector(state === 'operation' ? '#operation-entries' : '#chat').append(row)
        }, state)
        await atBottom(); results.push({name: `${theme}-${state}-follows`, pass: true})
        await page.locator('[data-empty-check]').evaluateAll(rows => rows.forEach(row => row.remove()))
        await heading(`${theme}-${state}-cleared`)
      }
      await page.locator('#chat-entries').evaluate(el => {
        for (let i = 0; i < 20; i++) {
          const row = document.createElement('div'); row.className = 'kc-item'; row.dataset.emptyCheck = ''
          row.style.minHeight = '100px'; row.textContent = `Browser-only message ${i}`; el.append(row)
        }
      })
      await atBottom()
      await page.locator('#chat-entries').evaluate(el => {
        const row = el.lastElementChild.cloneNode(true); row.textContent = 'New message at bottom'; el.append(row)
      })
      await atBottom(); results.push({name: `${theme}-populated-follows`, pass: true})
      await page.locator('#chat').evaluate(el => {el.scrollTop = 100})
      await page.waitForFunction(() => {
        const el = document.querySelector('#chat'); return !liveSocket.main.getHook(el).stick
      })
      const before = await page.locator('#chat').evaluate(el => el.scrollTop)
      await page.locator('#chat-entries').evaluate(el => {
        const row = el.lastElementChild.cloneNode(true); row.textContent = 'New message while reading'; el.append(row)
      })
      await page.waitForFunction(() => document.querySelector('#chat-jump').dataset.shown === 'true')
      const after = await page.locator('#chat').evaluate(el => el.scrollTop)
      if (Math.abs(after - before) > 1) throw Error('An appended message moved the reading position')
      results.push({name: `${theme}-reading-position`, pass: true, before, after})
      await page.locator('#chat-jump').click(); await atBottom()
      results.push({name: `${theme}-jump-to-latest`, pass: true})
      await page.locator('#composer').fill(draft)
      await page.waitForFunction(() => document.querySelector('.shell-sheet').dataset.detent === 'large')
      await settle()
      await page.locator('#composer').blur()
      await page.waitForFunction(() => document.querySelector('.shell-sheet').dataset.detent === 'medium')
      await settle()
      // The server normally supplies this single line from the latest reply or open question.
      for (const text of ['Saved the design with its revised wall.', 'Which layout should I develop?']) {
        await page.locator('#chat-panel').evaluate((el, text) => {
          el.querySelector('[data-peek-fixture]')?.remove()
          const line = document.createElement('button')
          line.className = 'kc-peek'; line.dataset.emptyCheck = ''; line.dataset.peekFixture = ''
          const label = document.createElement('span'); label.className = 'kc-peek-text'; label.textContent = text
          line.append(label); el.prepend(line)
        }, text)
        for (const safe of [0, 34]) {
          await page.evaluate(safe => document.documentElement.style.setProperty('--k-safe-b', `${safe}px`), safe)
          await detent('peek')
          await composerFits(`${theme}-peek-${text.startsWith('Saved') ? 'message' : 'question'}-${safe}`)
        }
      }
      await page.evaluate(() => document.documentElement.style.removeProperty('--k-safe-b'))
      await detent('medium')
      if (!await page.locator('#talk-history-open').isVisible() || !await page.locator('#talk-history summary').isVisible()) throw Error('History did not return after populated peek')
      await page.locator('#composer').fill('')
      await page.locator('#composer').blur()
      await settle()
      await page.locator('[data-empty-check]').evaluateAll(rows => rows.forEach(row => row.remove()))
      await heading(`${theme}-empty-again`)
      await page.setViewportSize({width: 844, height: 390})
      await page.locator('#composer').fill(draft)
      await settle()
      await composerFits(`${theme}-landscape-five-lines`, false)
      if (!await page.locator('#talk-history-open').isVisible() || !await page.locator('#talk-history summary').isVisible()) throw Error('Landscape hid History')
      if (await page.locator('#composer').inputValue() !== draft) throw Error('Landscape changed the draft text')
      await page.setViewportSize({width: 390, height: 844})
      await settle()
      const portraitHeight = await page.locator('#composer').evaluate(el => el.getBoundingClientRect().height)
      if (Math.abs(portraitHeight - expandedHeight) > 1 || await page.locator('#composer').inputValue() !== draft) throw Error('Portrait draft was not restored')
      results.push({name: `${theme}-portrait-draft-restored`, pass: true, expandedHeight, portraitHeight})
      await page.locator('#composer').fill('')
      await page.locator('#composer').blur()
    }
    await page.setViewportSize({width: 1440, height: 900}); await heading('desktop-empty')
    return {checks: results.length, results, sourceWrites: false, hookOverrides: false}
  }
  if (await page.evaluate(() => new URL(location.href).searchParams.get('shellCheck') === 'failures')) {
    const route = page.url()
    const results = []
    const inspect = async name => {
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
      await page.waitForFunction(() => {
        const tools = document.querySelector('.cv-bar:not([hidden])')
        const sheet = document.querySelector('#project-sheet-panel')
        const collapsed = document.querySelector('.shell').hasAttribute('data-collapsed')
        const bottom = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--k-inset-bottom'))
        return tools && window.liveSocket?.main?.isConnected() &&
          (innerWidth >= 640 || Math.abs(bottom - (collapsed ? 0 : sheet.getBoundingClientRect().height)) < 1)
      })
      const result = await page.evaluate(() => {
        const pill = document.querySelector('#job-failures')
        const tools = document.querySelector('.cv-bar')
        const p = pill.getBoundingClientRect(), t = tools.getBoundingClientRect()
        if (p.left < t.right && p.right > t.left && p.top < t.bottom && p.bottom > t.top) throw new Error('Failure pill covers view tools')
        const notice = document.querySelector('.cv-status:not([hidden])')?.getBoundingClientRect()
        if (notice && p.left < notice.right && p.right > notice.left && p.top < notice.bottom && p.bottom > notice.top) throw new Error('Failure pill covers viewer notice')
        const targets = [pill, ...tools.querySelectorAll('.shell-stage-tool')]
        if (!['send', 'fit', 'section'].every(id => tools.querySelector(`.shell-stage-tool[data-tool=${id}]`))) throw new Error('Point, Fit or Section is missing')
        const talk = document.querySelector('#talk-pill:not([hidden])')
        if (talk) targets.push(talk)
        for (const target of targets) {
          const r = target.getBoundingClientRect()
          if (r.width < 44 || r.height < 44 || r.left < 0 || r.right > innerWidth || r.top < 0 || r.bottom > innerHeight) throw new Error('Target is too small or clipped')
          for (const x of [r.left + 4, r.right - 4]) {
            if (!target.contains(document.elementFromPoint(x, r.top + r.height / 2))) throw new Error('Target is covered')
          }
        }
        return {pill: p.toJSON(), tools: t.toJSON()}
      })
      results.push({name, pass: true, ...result})
      if (evidenceDir) await page.screenshot({path: `${evidenceDir}/${name}.png`})
    }
    for (const [device, width, height] of [['phone', 390, 844], ['desktop', 1440, 900]]) {
      await page.setViewportSize({width, height})
      for (const theme of ['light', 'dark']) {
        await page.evaluate(theme => localStorage.setItem('phx:theme', theme), theme)
        await page.goto(route)
        await page.locator('#job-failures').waitFor()
        if (device === 'phone') {
          await page.locator('#project-sheet').evaluate(el => el.dispatchEvent(new CustomEvent('k:set-detent', {detail: {detent: 'medium'}})))
        }
        await inspect(`${device}-${theme}-open`)
        await page.locator('#collapse-conversation').click()
        await inspect(`${device}-${theme}-collapsed`)
        if (device === 'phone') {
          await page.evaluate(() => document.documentElement.style.setProperty('--k-safe-b', '34px'))
          await inspect(`${device}-${theme}-safe-area`)
          await page.evaluate(() => document.documentElement.style.removeProperty('--k-safe-b'))
        }
        await page.locator('#job-failures').click()
        await page.waitForFunction(() => !document.querySelector('.shell').hasAttribute('data-collapsed') &&
          document.querySelector('#tab-chat[aria-selected=true]') && document.querySelector('#operation-entries'))
        const operation = page.locator('#operation-entries [data-status=error]')
        await operation.waitFor()
        const bounds = await operation.boundingBox()
        if (!bounds || bounds.y < 0 || bounds.y + bounds.height > height) throw new Error('Failure pill did not reveal the operation in Talk')
      }
    }
    return results
  }
  for (const [width, height] of [[1440, 900], [1280, 800], [844, 390], [390, 844]]) {
    await page.setViewportSize({width, height})
    await page.waitForFunction(() => document.querySelector('#open-question') && window.liveSocket?.main?.isConnected())
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
    await page.waitForFunction(() => !document.querySelector('.shell').getAnimations({subtree: true})
      .some(a => a.playState === 'running' && a.effect?.getTiming().iterations !== Infinity))
    await page.waitForFunction(() => {
      const wrap = document.querySelector('.kc-scroll-wrap').getBoundingClientRect()
      const scroll = document.querySelector('#chat').getBoundingClientRect()
      return wrap.height >= 64 && scroll.bottom <= wrap.bottom + 1
    }, null, {timeout: 5000})
    const result = await page.evaluate(() => {
      const node = selector => document.querySelector(selector)
      const rect = selector => {const r = node(selector).getBoundingClientRect(); return {top: r.top, bottom: r.bottom, height: r.height, width: r.width}}
      const wrap = rect('.kc-scroll-wrap'), transcript = rect('#chat'), question = rect('#open-question')
      const model = rect('#agent-choice'), composer = rect('#composer-form')
      const fail = message => {throw new Error(message)}
      if (wrap.height < 64 || transcript.bottom > wrap.bottom + 1 || transcript.top < wrap.top - 1) fail('Transcript has no bounded reading area')
      if (getComputedStyle(node('.kc-scroll-wrap')).overflow !== 'hidden') fail('Transcript is not clipped')
      if (wrap.bottom > question.top || question.bottom > model.top || model.bottom > composer.top) fail('Transcript, question, model or composer overlap')
      if (composer.top - model.bottom > 9 || composer.bottom > innerHeight) fail('Model metadata and composer are separated or clipped')
      const picks = [...document.querySelectorAll('.kc-pick')]
      if (picks.length !== 3) fail('The three-picture question fixture is missing')
      const [first, second] = picks.map(pick => pick.getBoundingClientRect())
      if (Math.abs(first.top - second.top) > 1 || first.width < 120) fail('Choices do not fill two usable columns')
      const q = node('#open-question'), chat = node('#chat'), before = chat.scrollTop
      for (const pick of picks) {
        for (const selector of ['.kc-pick-hit', '.kc-pick-zoom']) {
          const target = pick.querySelector(selector)
          if (!target) fail('Picture choice or zoom control is missing')
          let r = target.getBoundingClientRect()
          q.scrollTop += r.top + r.height / 2 - (question.top + question.height / 2)
          r = target.getBoundingClientRect()
          const x = r.left + r.width / 2
          const y = (Math.max(r.top, question.top) + Math.min(r.bottom, question.bottom)) / 2
          if (y - 22 < question.top || y + 22 > question.bottom) fail('Picture control has no visible 44px target')
          for (const [dx, dy] of [[-20, 0], [20, 0], [0, -20], [0, 20]]) {
            if (!target.contains(document.elementFromPoint(x + dx, y + dy))) fail('Picture choice or zoom is covered')
          }
        }
      }
      q.scrollTop = q.scrollHeight
      const last = picks[2].getBoundingClientRect()
      if (last.bottom > question.bottom + 1 || last.bottom <= question.top || chat.scrollTop !== before) fail('Question scrolling cannot reach the third choice independently')
      q.scrollTop = 0
      return {viewport: [innerWidth, innerHeight], wrap, transcript, question, model, composer}
    })
    results.push(result)
  }
  await page.evaluate(results => {window.b4LayoutResults = results}, results)
}
