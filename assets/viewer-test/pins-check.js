// 29 checks
async page => {
  const results = [], errors = []
  const check = (name, ok, detail) => results.push({name, ok: !!ok, detail})
  page.on("pageerror", error => errors.push(error.message))
  page.on("console", message => { if (message.type() === "error") errors.push(message.text()) })
  const evidence = await page.evaluate(() => new URL(location.href).searchParams.get("evidence")) || "/tmp/clay-h3"
  try {
  const admissionURL = await page.evaluate(() => new URL(location.href).searchParams.get("admission"))
  if (admissionURL) await page.evaluate(url => {
    window.pinAdmission = async payload => {
      const response = await fetch(url, {method: "POST", headers: {"content-type": "application/json"}, body: JSON.stringify(payload)})
      return response.json()
    }
  }, admissionURL)
  await page.setViewportSize({width: 1440, height: 900})
  await page.waitForFunction(() => window.viewerTest?.hook?.pins)
  const cube = await page.evaluate(() => {
    const g = new viewerTest.THREE.BoxGeometry(10, 10, 10).toNonIndexed(), p = g.attributes.position
    let stl = "solid latch\n"
    for (let i = 0; i < p.count; i += 3) {
      stl += "facet normal 0 0 0\nouter loop\n"
      for (let j = 0; j < 3; j++) stl += `vertex ${p.getX(i + j)} ${p.getY(i + j)} ${p.getZ(i + j)}\n`
      stl += "endloop\nendfacet\n"
    }
    g.dispose(); return stl + "endsolid latch\n"
  })
  await page.route("**/fixtures/pin-latch.stl*", route => route.fulfill({status: 200, contentType: "model/stl", body: cube}))
  await page.evaluate(async () => {
    const v = viewerTest.viewer(), T = viewerTest.THREE
    const existing = viewerTest.hook.pins
    existing.anchors = []; existing.comments.clear(); existing.input.value = ""; existing.uncertain = false; existing.mode = false; existing.project = null
    sessionStorage.clear()
    const matrix = new T.Matrix4().makeRotationZ(Math.PI / 3).scale(new T.Vector3(2, 1, 0.5)).toArray()
    const row = {id: "latch", name: "Latch", role: "part", h: "pin-fixture-v1", url: "fixtures/pin-latch.stl",
      matrix, bbox: {min: [-5, -5, -5], max: [5, 5, 5], size: [10, 10, 10]}}
    await v.setScene({objects: [row]})
    v.fit(); v.cancelCamera(); v.requestRender()
    viewerTest.push("studio:state", {project_id: "pins-owned-project", turn_id: null, feed_id: "main", running: false, held: false})
    const pins = viewerTest.hook.pins
    pins.send = (event, payload, callback) => {
      window.pinRequest = {event, payload}
      if (payload.pin_action === "mount") callback?.({comments: []})
      else callback?.({comment: {id: crypto.randomUUID(), text: payload.comment.text, pin: payload.pin, state: "next"}})
      return true
    }
    window.pinAccept = pins.send
    pins.mount()
    window.pinTarget = () => {
      const e = v.objects.get("latch"), p = new T.Vector3(0, 0, 5).applyMatrix4(e.group.matrixWorld).project(v.camera)
      const r = v.renderer.domElement.getBoundingClientRect()
      return {x: r.left + (p.x + 1) / 2 * r.width, y: r.top + (1 - p.y) / 2 * r.height}
    }
  })
  await page.waitForFunction(() => !viewerTest.viewer().state.loading)
  await page.evaluate(() => viewerTest.viewer().renderFrame())
  const geometry = await page.evaluate(() => {
    const v = viewerTest.viewer(), pins = viewerTest.hook.pins, at = pinTarget(), T = viewerTest.THREE
    const hit = v.stage.pick(at.x, at.y, {ghosts: false})
    if (!hit) return {hit: false, at}
    pins.add(at.x, at.y)
    const a = pins.anchors[0]
    const roundTrip = new T.Vector3(...a.point).applyMatrix4(hit.entry.group.matrixWorld).distanceTo(hit.point)
    const worldNormal = new T.Vector3(...a.normal).applyMatrix3(new T.Matrix3().getNormalMatrix(hit.entry.group.matrixWorld)).normalize()
    const normalRoundTrip = worldNormal.distanceTo(hit.normal)
    return {hit: true, point: a.point, normal: a.normal, world: hit.normal.toArray(), roundTrip, normalRoundTrip, faceError: Math.abs(a.normal[2] - 1)}
  })
  check("GPU face point and normal stay object-local under rotation and nonuniform scale", geometry.hit && geometry.roundTrip < 0.001 && geometry.normalRoundTrip < 0.001 && geometry.faceError < 0.02, geometry)
  await page.getByRole("textbox", {name: "Pin comment", exact: true}).fill("Give the latch a softer edge")
  await page.evaluate(() => {
    const pins = viewerTest.hook.pins, at = pinTarget()
    document.activeElement.blur(); pins.add(at.x, at.y)
  })
  check("multi-pin draft keeps typed text and two original hashes", await page.evaluate(() => {
    const p = viewerTest.hook.pins
    return p.anchors.length === 2 && p.input.value === "Give the latch a softer edge" && p.anchors.every(a => a.h === "pin-fixture-v1")
  }))
  await page.screenshot({path: `${evidence}/desktop-light-compose.png`})
  await page.evaluate(() => { document.documentElement.dataset.theme = "dark" })
  await page.waitForTimeout(250)
  await page.screenshot({path: `${evidence}/desktop-dark-compose.png`})
  await page.click("#pin-submit")
  check("idle attaches through comment endpoint and keeps truthful next-message receipt", await page.evaluate(() => {
    const p = window.pinRequest
    return p.event === "pad_comment" && p.payload.pin.anchors.length === 2 && p.payload.comment.text === "Give the latch a softer edge" &&
      !viewerTest.hook.pins.anchors.length && document.querySelector("#pin-receipts").textContent.includes("Goes with your next message")
  }))
  await page.evaluate(() => viewerTest.push("studio:state", {project_id: "pins-owned-project", turn_id: null, feed_id: "draft:other", running: false, held: false}))
  check("a foreign feed hides the receipt without losing its pending comment", await page.evaluate(() => {
    const p = viewerTest.hook.pins
    return p.receipts.hidden && p.panel.hidden && p.comments.size === 1
  }))
  await page.evaluate(() => viewerTest.push("studio:state", {project_id: "pins-owned-project", turn_id: null, feed_id: "main", running: false, held: false}))
  check("returning to the pinned feed restores the same truthful receipt", await page.evaluate(() => {
    const p = viewerTest.hook.pins
    return !p.receipts.hidden && p.comments.size === 1 && p.receipts.textContent.includes("Goes with your next message")
  }))
  await page.evaluate(async () => {
    const v = viewerTest.viewer(), m = v.stage.multicam, pins = viewerTest.hook.pins
    const comment = [...pins.comments.values()][0]
    window.pinOriginalComment = comment
    pins.comments.set(comment.id, {...comment, pin: {...comment.pin, anchors: comment.pin.anchors.map(a => ({...a, feed_id: "contender:A"}))}})
    m.update({id: "pins-round", contenders: ["A", "B"].map(id => ({id: `contender:${id}`, project_id: id, proposal_id: id, label: id, state: "done", source: "main", manifest: v.manifest}))})
    await m.queue
    m.single = true; m.selected = "contender:A"; m.present(); await m.queue
  })
  await page.waitForFunction(() => !viewerTest.hook.pins.receipts.hidden)
  await page.locator("#multicam-next").click()
  await page.evaluate(() => viewerTest.viewer().stage.multicam.queue)
  await page.waitForFunction(() => viewerTest.hook.pins.receipts.hidden)
  check("local Compare Next hides a receipt without a server patch", await page.evaluate(() => {
    const p = viewerTest.hook.pins
    return p.panel.hidden && p.comments.size === 1 && viewerTest.viewer().stage.visible[0] === "contender:B"
  }))
  await page.locator("#multicam-prev").click()
  await page.evaluate(() => viewerTest.viewer().stage.multicam.queue)
  await page.waitForFunction(() => !viewerTest.hook.pins.receipts.hidden)
  check("local Compare Previous restores the retained receipt", await page.evaluate(() =>
    viewerTest.hook.pins.receipts.textContent.includes("Goes with your next message")))
  await page.evaluate(async () => {
    const m = viewerTest.viewer().stage.multicam
    m.update(null); await m.queue
    viewerTest.hook.pins.comments.set(pinOriginalComment.id, pinOriginalComment)
  })
  await page.evaluate(() => { viewerTest.hook.pins.comments.clear(); viewerTest.hook.pins.paint(); viewerTest.viewer().renderer.domElement.focus() })
  await page.keyboard.press("p")
  check("P enables visible Point mode", await page.getAttribute("#studio-point", "aria-pressed") === "true")
  const target = await page.evaluate(() => pinTarget())
  const pointTarget = await page.evaluate(() => pinTarget())
  await page.mouse.click(pointTarget.x, pointTarget.y)
  check("Point gesture creates an anchor without moving the object", await page.evaluate(() => viewerTest.hook.pins.anchors.length === 1), await page.evaluate(() => ({count:viewerTest.hook.pins.anchors.length, mode:viewerTest.hook.pins.mode})))
  await page.click("#pin-clear")
  await page.evaluate(() => { viewerTest.hook.pins.toggle(false); document.activeElement.blur() })
  const optionTarget = await page.evaluate(() => pinTarget())
  await page.keyboard.down("Alt"); await page.mouse.click(optionTarget.x, optionTarget.y); await page.keyboard.up("Alt")
  check("Option-click creates an anchor", await page.evaluate(() => viewerTest.hook.pins.anchors.length === 1))
  await page.getByRole("textbox", {name: "Pin comment", exact: true}).fill("Keep this text across reconnect")
  check("typed draft persists by project and no send is replayed", await page.evaluate(() => {
    const pins = viewerTest.hook.pins
    const saved = JSON.parse(sessionStorage.getItem(pins.key))
    const before = window.pinRequest
    pins.disconnected(); pins.project = null; pins.update()
    return pins.input.value === saved.text && pins.anchors.length === saved.anchors.length && window.pinRequest.payload.pin_action === "mount" && before.payload.comment.text === "Give the latch a softer edge"
  }))
  const stale = await page.evaluate(() => {
    const pins = viewerTest.hook.pins, entry = viewerTest.viewer().objects.get("latch"), original = pins.anchors[0].h
    entry.row.h = "replacement-hash"; pins.paint(); pins.renderMarkers()
    return {original, retained: pins.anchors[0].h, disabled: pins.submit.disabled, label: pins.list.textContent, markers: pins.markers.length}
  })
  check("changed mesh keeps original hash, shows stale and refuses framing/submission", stale.original === stale.retained && stale.disabled && stale.label.includes("Mesh changed") && stale.markers === 0, stale)
  await page.screenshot({path: `${evidence}/desktop-dark-stale.png`})
  await page.evaluate(() => { viewerTest.viewer().objects.get("latch").row.h = "pin-fixture-v1"; viewerTest.hook.pins.paint() })
  await page.setViewportSize({width: 390, height: 844})
  await page.screenshot({path: `${evidence}/phone-dark-compose.png`})
  await page.evaluate(() => { document.documentElement.dataset.theme = "light" })
  await page.waitForTimeout(250)
  await page.screenshot({path: `${evidence}/phone-light-compose.png`})
  const phone = await page.evaluate(() => {
    const p = document.querySelector("#studio-pins").getBoundingClientRect(), input = document.getElementById("pin-text"), s = document.querySelector("#pin-submit").getBoundingClientRect()
    return {left: p.left, right: p.right, width: innerWidth, font: parseFloat(getComputedStyle(input).fontSize), target: s.height}
  })
  check("phone composer stays in viewport with 16px input and 44px target", phone.left >= 0 && phone.right <= phone.width && phone.font >= 16 && phone.target >= 44, phone)
  await page.click("#pin-clear")
  await page.evaluate(() => { viewerTest.hook.pins.toggle(false); document.activeElement.blur() })
  const touch = await page.evaluate(() => {
    const at = pinTarget()
    window.pinFinger = viewerTest.finger(at.x, at.y)
    return at
  })
  await page.waitForTimeout(650)
  await page.evaluate(at => pinFinger.up(at.x, at.y), touch)
  check("long press adds one pin and no ordinary message", await page.evaluate(() => viewerTest.hook.pins.anchors.length === 1 && window.pinRequest.payload.pin_action === "mount"))
  for (const [device, width, height] of [["desktop", 1440, 900], ["phone", 390, 844]]) {
    await page.setViewportSize({width, height})
    await page.evaluate(() => {
      const p = viewerTest.hook.pins
      p.accepted(); p.comments.clear(); p.send = pinAccept
      const at = pinTarget(); p.add(at.x, at.y)
      p.input.value = "Keep the text, points and crop"
      p.crop = {path: "pin-crop.png", token: "owned-crop-token"}; p.save()
      window.pinDraft = JSON.stringify({text: p.input.value, anchors: p.anchors, crop: p.crop})
      p.send = (event, payload, callback) => {
        if (payload.pin_action === "mount") return pinAccept(event, payload, callback)
        window.pinRefused = payload
        if (window.pinAdmission) pinAdmission(payload).then(reply => { window.pinRefusal = reply; callback(reply) })
        else { window.pinRefusal = {error: "Too many attempts. Wait 10s."}; callback(pinRefusal) }
        return true
      }
      p.paint()
    })
    await page.click("#pin-submit")
    await page.waitForFunction(() => viewerTest.hook.pins.retryable && !viewerTest.hook.pins.busy)
    check(`${device}: ${admissionURL ? "real rate-limit" : "structured"} refusal preserves draft and offers Retry`, await page.evaluate(() => {
      const p = viewerTest.hook.pins
      return pinRefusal.error.includes("Too many attempts") && !p.uncertain && !p.retry.hidden && !p.retry.disabled &&
        JSON.stringify({text: p.input.value, anchors: p.anchors, crop: p.crop}) === pinDraft
    }))
    await page.screenshot({path: `${evidence}/${device}-refused-retry.png`})
    await page.evaluate(() => { viewerTest.hook.pins.send = pinAccept })
    await page.click("#pin-retry")
    check(`${device}: explicit Retry sends the same client id, text, anchors and crop`, await page.evaluate(() => {
      const p = viewerTest.hook.pins, sent = pinRequest.payload
      return JSON.stringify(sent) === JSON.stringify(pinRefused) && !p.input.value && !p.anchors.length && !p.crop && !p.uncertain
    }))
    check(`${device}: null and empty replies never clear or throw`, await page.evaluate(() => {
      const p = viewerTest.hook.pins
      return [null, {}].every(reply => {
        p.accepted(); const at = pinTarget(); p.add(at.x, at.y)
        p.input.value = "Unconfirmed comment"; p.crop = {path: "retained.png", token: "retained-token"}
        const before = JSON.stringify({text: p.input.value, anchors: p.anchors, crop: p.crop})
        p.send = (_event, _payload, callback) => { callback(reply); return true }
        p.submitComment()
        return p.uncertain && !p.busy && !p.retry.hidden && !p.retry.disabled &&
          JSON.stringify({text: p.input.value, anchors: p.anchors, crop: p.crop}) === before
      })
    }))
    check(`${device}: reconnect before acceptance unlocks Retry without resending`, await page.evaluate(() => {
      const p = viewerTest.hook.pins
      p.accepted(); const at = pinTarget(); p.add(at.x, at.y)
      p.input.value = "Reconnect before acceptance"; p.crop = {path: "reconnect.png", token: "reconnect-token"}
      p.send = (_event, payload) => { window.pinBeforeReconnect = payload; return true }
      p.submitComment(); p.disconnected()
      const saved = sessionStorage.getItem(p.key)
      p.send = (event, payload, callback) => { window.pinMount = payload; return pinAccept(event, payload, callback) }
      p.project = null; p.update()
      const draft = JSON.parse(saved)
      return pinMount.pin_action === "mount" && pinMount.pin_client_id === draft.clientID &&
        !p.busy && !p.uncertain && !p.retry.disabled && !p.retry.hidden && p.clientID === draft.clientID &&
        p.input.value === draft.text && JSON.stringify(p.anchors) === JSON.stringify(draft.anchors) && JSON.stringify(p.crop) === JSON.stringify(draft.crop)
    }))
    await page.screenshot({path: `${evidence}/${device}-reconnected-retry.png`})
    await page.click("#pin-retry")
    check(`${device}: reconnect Retry sends the preserved request once`, await page.evaluate(() =>
      JSON.stringify(pinRequest.payload) === JSON.stringify(pinBeforeReconnect) && !viewerTest.hook.pins.anchors.length))
    check(`${device}: durable receipt on mount clears uncertainty without a second send`, await page.evaluate(() => {
      const p = viewerTest.hook.pins
      const at = pinTarget(); p.add(at.x, at.y); p.input.value = "Accepted before reconnect"
      p.send = (_event, payload) => { window.pinLostAck = payload; return true }; p.submitComment(); p.disconnected()
      let sends = 0
      p.send = (_event, payload, callback) => {
        sends++
        if (payload.pin_action === "mount") callback({comments: [{id: "durable-receipt", text: pinLostAck.comment.text, pin: pinLostAck.pin, state: "received"}]})
        return true
      }
      p.project = null; p.update()
      return sends === 1 && !p.uncertain && !p.busy && !p.input.value && !p.anchors.length && p.retry.hidden && p.comments.has("durable-receipt")
    }))
    check(`${device}: explicit sent result clears the draft`, await page.evaluate(() => {
      const p = viewerTest.hook.pins, at = pinTarget()
      p.add(at.x, at.y); p.input.value = "Explicitly sent"
      p.send = (_event, _payload, callback) => { callback({sent: true}); return true }
      p.submitComment(); p.send = pinAccept
      return !p.uncertain && !p.input.value && !p.anchors.length
    }))
  }
  check("no browser console errors", errors.length === 0, errors)
  await page.evaluate(summary => { window.pinCheckSummary = summary }, {passed: results.filter(r => r.ok).length, failed: results.filter(r => !r.ok).length})
  return results
  } catch (error) { return {results, error: String(error), errors} }
}
