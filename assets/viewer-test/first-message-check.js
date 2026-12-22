// A first message sent from the projects page with a photo goes out once, or says why not.
// It drives a real Clay server (?appUrl=<origin>) and makes projects there, so point it at a
// scratch one whose agent CLIs are stubs: every message that goes out starts a turn.
// The upload's WebSocket frames are slowed or held, as a loaded machine would.
// 13 checks.
async page => {
  const results = []
  const check = (name, ok, detail = {}) => results.push({name, ok: !!ok, ...detail})
  const app = await page.evaluate(() => new URL(location.href).searchParams.get("appUrl"))
  if (!app) throw new Error("appUrl must name a scratch Clay server")
  page.setDefaultTimeout(60000)

  // How the server's answers to upload chunks travel: at once, late, or not until released.
  const link = {delay: 0, hold: false, held: [], drop: null}
  await page.routeWebSocket(/live\/websocket/, ws => {
    const server = ws.connectToServer()
    const joins = new Set()
    // LiveView reloads the page on a 1000 close; a lost network isn't one.
    link.drop = () => ws.close({code: 4000})
    ws.onMessage(message => {
      const join = typeof message === "string" && message.match(/^\["(\d+)","\d+","lvu:\d+","phx_join"/)
      if (join) joins.add(join[1])
      server.send(message)
    })
    server.onMessage(async message => {
      const reply = typeof message === "string" && message.match(/^\["(\d+)","(\d+)","lvu:\d+","phx_reply"/)
      const chunk = reply && !(joins.has(reply[1]) && reply[1] === reply[2])
      if (chunk && link.hold) return link.held.push(() => ws.send(message))
      if (chunk && link.delay) await page.waitForTimeout(link.delay)
      ws.send(message)
    })
  })

  const connected = () => page.waitForFunction(() =>
    !!window.liveSocket?.main?.isConnected() && !!document.querySelector("#composer"))
  const sent = text => page.evaluate(text =>
    [...document.querySelectorAll("#chat-entries > [id]")].filter(e => e.innerText.includes(text)).length, text)
  const field = () => page.locator("#composer").inputValue()
  const notice = () => page.locator("#held-notice")
  const start = async text => {
    await page.goto(app + "/")
    await page.waitForSelector(".phx-connected #make")
    await page.fill("#make [name=text]", text)
    // Noise doesn't compress, so the photo takes several chunks.
    await page.evaluate(async () => {
      const canvas = document.createElement("canvas")
      canvas.width = canvas.height = 900
      const context = canvas.getContext("2d"), image = context.createImageData(900, 900)
      for (let i = 0; i < image.data.length; i++) image.data[i] = i % 4 === 3 ? 255 : Math.random() * 256
      context.putImageData(image, 0, 0)
      const blob = await new Promise(done => canvas.toBlob(done))
      const files = new DataTransfer()
      files.items.add(new File([blob], "rail.png", {type: "image/png"}))
      const picker = document.getElementById("make-files")
      picker.files = files.files
      picker.dispatchEvent(new Event("change", {bubbles: true}))
    })
    await page.waitForSelector("#make-tray")
    await page.click("#make-send")
    await page.waitForURL(/\/p\//)
    await connected()
  }
  const reload = async () => { await page.reload(); await connected(); await page.waitForTimeout(1000) }
  const once = async (name, text, photo = true) => {
    await page.waitForFunction(text => document.querySelector("#chat-entries")?.innerText.includes(text), text)
    await page.waitForTimeout(1500)
    await reload()
    const count = await sent(text), photos = await page.locator("#chat-entries img").count()
    check(name, count === 1 && photos > 0 === photo && await field() === "" && await notice().count() === 0, {count, photos})
  }

  link.delay = 2000
  await start("Slow rail hook")
  await once("a throttled upload sends once", "Slow rail hook")
  link.delay = 0

  link.hold = true
  await start("Stalled rail hook")
  check("the text is in the field during the upload", await field() === "Stalled rail hook")
  await notice().waitFor()
  check("a stalled upload says so", (await notice().innerText()).includes("rail.png not uploaded yet"))
  check("and keeps the text unsent", await field() === "Stalled rail hook" && await sent("Stalled rail hook") === 0)
  link.hold = false
  await page.click("#held-retry")
  await page.waitForFunction(() => document.querySelector("#chat-entries")?.innerText.includes("Stalled rail hook"))
  link.held.splice(0).forEach(release => release())
  await once("Try again sends once, and the late upload adds nothing", "Stalled rail hook")

  link.hold = true
  await start("Reloaded rail hook")
  await reload()
  check("a reload keeps the text", await field() === "Reloaded rail hook")
  check("and says the photo didn't arrive", (await notice().innerText()).includes("rail.png didn't arrive"))
  check("and sends nothing by itself", await sent("Reloaded rail hook") === 0)
  await page.click("#held-send")
  await once("Send without it sends once", "Reloaded rail hook", false)

  await start("Impatient rail hook")
  await page.click("#composer-send")
  await notice().waitFor()
  check("Send during a stall waits", await sent("Impatient rail hook") === 0)
  await page.click("#held-send")
  await once("Send, then Send without it, sends once", "Impatient rail hook", false)

  await start("Dropped rail hook")
  link.hold = false
  await link.drop()
  await once("a dropped connection uploads again and sends once", "Dropped rail hook")

  link.hold = true
  await start("Left rail hook")
  link.hold = false
  await page.locator('a[title="Projects"]').click()
  await page.waitForSelector(".phx-connected #make")
  await page.goBack()
  await once("leaving mid-upload and coming back sends once", "Left rail hook")
  return results
}