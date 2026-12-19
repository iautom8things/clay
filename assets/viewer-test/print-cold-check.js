// Start on a fresh owned clone with no Print cache. Its geometry must yield advice.
// ?coldPrintUrl=<encoded project URL> selects it; no agent turn is sent.
// 5 checks. The phone profile proves emulated delivery, not physical iOS Save.
async page => {
  const results = []
  const check = (name, ok, detail = {}) => results.push({name, ok: !!ok, ...detail})
  const route = await page.evaluate(() => new URL(location.href).searchParams.get("coldPrintUrl"))
  if (!route) throw new Error("coldPrintUrl must name a fresh owned project")
  await page.goto(route)
  await page.waitForSelector(".phx-connected #print-button:not([disabled])")
  await page.locator("#print-button").click()
  await page.waitForSelector("#print-download:not([href])")
  check("first press opens a busy Print chain", await page.locator("#export-body[data-state=busy]").count() === 1)
  const ios = await page.evaluate(() => /iPad|iPhone|iPod/.test(navigator.userAgent) || (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1))
  const saving = ios ? null : page.waitForEvent("download", {timeout: 90000})
  await page.locator("#print-download").click()
  await page.waitForFunction(() => document.getElementById("print-download")?.textContent.includes("armed"))
  check("second press arms the running chain", (await page.locator("#print-download").textContent()).includes("armed"))
  if (ios) await page.waitForSelector("[data-target] a[download]", {timeout: 90000})
  const ready = page.locator("#export-body[data-state=ready] #print-download[href]")
  // iOS replaces the primary action with the explicit Save link while armed.
  await ready.waitFor({state: "attached", timeout: 90000})
  const href = await ready.getAttribute("href")
  const expected = await (await page.request.get(await page.evaluate(href => new URL(href, location.href).href, href))).body()
  const device = ios ? "phone" : "desktop"
  if (ios) {
    check("phone exposes a separate Save gesture and no Open", await page.locator("[data-target] a[download]").isVisible() && await page.locator("#print-open").count() === 0)
    await page.screenshot({path: `/tmp/clay-print-flow/${device}-cold-save.png`})
  } else check("desktop delivers after two presses", true)
  const download = ios ? page.waitForEvent("download") : saving
  if (ios) await page.locator("[data-target] a[download]").click()
  const saved = await download
  await saved.saveAs(`/tmp/clay-print-flow/${device}-cold.3mf`)
  const chunks = []
  for await (const chunk of await saved.createReadStream()) chunks.push(...chunk)
  const hash = await page.evaluate(async bytes => Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new Uint8Array(bytes)))).map(x => x.toString(16).padStart(2, "0")).join(""), chunks)
  check("cold download equals this chain's immutable package", chunks.length === expected.length && chunks.every((b, i) => b === expected[i]), {href, sha256: hash, bytes: chunks.length})
  await page.locator("#print-ready > summary").click()
  check("real report has actionable advice after delivery", await page.locator("button[id^=print-advice-]").count() > 0)
  await page.screenshot({path: `/tmp/clay-print-flow/${device}-cold-advice.png`})
  return results
}
