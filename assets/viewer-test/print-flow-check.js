// Real routed Print flow. Requires a printable project named c4_print_evidence in your workspace.
// make viewer-check CHECK=print-flow DEVICE=desktop PORT=4825 (repeat DEVICE=phone).
// PRINT_URL overrides the complete Print route, including a different fixture name.
// Make passes it as ?printUrl=<encoded route> on the harness URL.
// Both browser configurations are headless. iOS emulation checks the Save gesture;
// a physical iPhone save remains an operator check.
// 12 checks: make viewer-check CHECK=print-flow DEVICE=desktop (and phone).
async page => {
  const results = []
  const check = (name, pass, detail = "") => results.push({ok: !!pass, name: detail ? `${name}: ${detail}` : name})
  try {
  const out = "/tmp/clay-print-flow"
  const phone = page.viewportSize().width < 600
  const device = phone ? "phone" : "desktop"
  const url = await page.evaluate(() => new URL(location.href).searchParams.get("printUrl")) || "http://localhost:4825/p/c4_print_evidence?tab=print"
  await page.goto(url)
  await page.waitForSelector(".phx-connected #print-download")
  await page.waitForSelector("#print-download[href]", {timeout: 90000})
  await page.waitForSelector("#export-body:not([data-client-platform=unknown])")
  const mac = await page.evaluate(() => /Mac/.test(navigator.platform) && navigator.maxTouchPoints <= 1 && !/iPad|iPhone|iPod/.test(navigator.userAgent))
  const open = await page.locator("#print-open").count()
  if (open !== (mac ? 1 : 0)) throw new Error(`client Open mismatch: mac=${mac}, open=${open}`)
  check("client Open policy, source, printer and plates", await page.locator("#print-source-picker").count() === 1 && await page.locator("#print-printer-picker").count() === 1 && await page.locator("[id^=print-plate-]").count() > 0)
  const rect = await page.locator("#print-download").boundingBox()
  check("primary delivery stays visible with a 44px target", rect && rect.height >= 44 && rect.y >= 0 && rect.y + rect.height <= page.viewportSize().height)
  check("advice starts as one closed quiet disclosure", await page.locator("#print-ready:not([open]) > summary").count() === 1 && await page.locator("#print-ready .k-status[data-tone=warn]").count() === 0)
  check("actual stage strip stays beside the primary action", (await page.locator("#print-stages li > span:not(.sr-only)").allTextContents()).map(x => x.trim()).filter(Boolean).join(" / ") === "Render / Orient / Lay out / Slice" && await page.locator("#print-delivery-card #print-download").count() === 1)
  const flow = await page.evaluate(() => {
    const card = document.querySelector("#print-delivery-card").getBoundingClientRect()
    const controls = document.querySelector("#print-controls").getBoundingClientRect()
    return card.bottom <= controls.top && getComputedStyle(document.querySelector(".k-print-action")).position === "static"
  })
  check("delivery reserves its space before secondary controls", flow)
  const href = await page.locator("#print-download").getAttribute("href")
  const response = await page.request.get(await page.evaluate(href => new URL(href, location.href).href, href))
  const expected = await response.body()
  const saving = page.waitForEvent("download")
  await page.locator("#print-download").click()
  const download = await saving
  const filename = `${out}/${device}-print.3mf`
  await download.saveAs(filename)
  const stream = await download.createReadStream()
  const bytes = []
  for await (const chunk of stream) bytes.push(...chunk)
  const sha = await page.evaluate(async bytes => Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new Uint8Array(bytes)))).map(x => x.toString(16).padStart(2, "0")).join(""), bytes)
  check("native download saves the exact scoped package bytes", response.ok() && bytes.length === expected.length && bytes.every((x, i) => x === expected[i]) && bytes.length > 84, sha)
  check("print advice remains present beside delivery", await page.locator("#print-ready").count() === 1 && await page.locator("#print-download[href]").count() === 1)
  await page.locator("#print-parts").click()
  await page.waitForSelector("#print-parts-page a[href*='.stl']")
  check("Parts keeps the scoped STL", await page.locator("#print-parts-page a[href*='.stl']").count() > 0)
  await page.locator("#print-back").click()
  await page.locator("#print-filament").click()
  await page.waitForSelector("#print-filament-page")
  check("filament page and Back survive", await page.locator("#print-filament-page").count() === 1)
  await page.locator("#print-back").click()
  await page.reload()
  await page.waitForSelector(".phx-connected #print-download[href]")
  check("reload retains the exact package", await page.locator("#print-download").getAttribute("href") === href)
  for (const theme of ["light", "dark"]) {
    await page.evaluate(theme => localStorage.setItem("phx:theme", theme), theme)
    await page.reload()
    await page.waitForSelector(`html[data-theme=${theme}] .phx-connected #print-download[href]`)
    await page.screenshot({path: `${out}/${device}-${theme}.png`})
  }
  await page.locator("#print-ready > summary").click()
  await page.locator("button[id^=print-advice-]").first().click()
  await page.locator("#viewer").focus()
  await page.keyboard.press("r")
  await page.waitForSelector("#print-download:not([href])", {timeout: 20000})
  // The explicit reslice starts and arms the same selected source.
  const ios = await page.evaluate(() => /iPad|iPhone|iPod/.test(navigator.userAgent) || (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1))
  const automatic = ios ? null : page.waitForEvent("download", {timeout: 90000})
  await page.locator("#print-download").click()
  if (ios) {
    await page.waitForSelector("[data-target] a[download]", {timeout: 90000})
    const save = page.locator("[data-target] a[download]")
    check("early delivery exposes iOS Save without Open", await save.isVisible() && await page.locator("#print-open").count() === 0)
    await page.screenshot({path: `${out}/phone-save-ready.png`})
    const saving = page.waitForEvent("download")
    await save.click()
    await (await saving).saveAs(`${out}/${device}-armed-print.3mf`)
  } else {
    await (await automatic).saveAs(`${out}/${device}-armed-print.3mf`)
    check("early delivery downloads without another press", true)
  }
  await page.waitForSelector("#export-body[data-state=ready] #print-download[href]")
  check("terminal state has one ready primary action", await page.locator("#export-body[data-state=ready] #print-download[href]").count() === 1 && await page.locator("#print-cancel").count() === 0)
  return results
  } catch (error) { return [...results, {ok: false, name: `flow completed: ${error.message}`}] }
}
