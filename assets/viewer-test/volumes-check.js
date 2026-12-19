// Volumes in the app (docs/SCENES.md "Volumes", docs/DESIGN.md 7.4), desktop Chromium or
// iPhone WebKit emulation, against a dev server on its own port: the Hole's row takes a real tap, the
// viewer outlines the Stand for it without offering Hide, Isolate isolates the Stand, and
// Tune keeps showing the Stand's parameters while the Hole is selected.
//
// The project: a scad Stand with a `width` slider and a "top" anchor, a Hole carved into it
// from that anchor (role volume, id stand_hole), and a scad Lamp with a `shade` slider.
//
//   PORT=4853 CLAY_WORKSPACE=<scratch> DATABASE_URL=<own db> CLAY_MCP_TOKEN=x mix phx.server
//   playwright-cli -s=volumes-check open --config=assets/viewer-test/iphone-webkit.json http://localhost:4853/p/<id>
//   playwright-cli -s=volumes-check run-code "$(cat assets/viewer-test/volumes-check.js)"
//   playwright-cli -s=volumes-check close
// Repeat with desktop-chromium.json. Optional ?volumesEvidence=<absolute directory>
// saves the selected Hole, tool restrictions, isolation, Lamp and Stand Tune states.
//
// 11 checks. Returns one line per check, including failures, without skipping later checks.
async page => {
  const results = []
  const check = (name, pass, detail = "") => results.push(`${pass ? "PASS" : "FAIL"}  ${name}  ${typeof detail === "string" ? detail : JSON.stringify(detail)}`)
  const base = page.url().replace(/[?#].*$/, "")
  const out = await page.evaluate(() => new URL(location.href).searchParams.get("volumesEvidence"))
  const phone = page.viewportSize().width < 600
  const device = phone ? "phone" : "desktop"
  const capture = async name => {
    if (out) await page.screenshot({path: `${out}/${device}-${name}.png`})
  }
  const tapEl = async selector => {
    const el = page.locator(selector).first()
    await el.scrollIntoViewIfNeeded()
    if (phone) await el.tap()
    else await el.click()
    await page.waitForTimeout(400)
  }
  const openTools = async () => {
    await tapEl('#parts-sections button:has-text("Tools")')
    await page.waitForSelector("#studio-commands:popover-open")
  }
  // The shell puts secondary viewer tools in the command palette.
  const tool = async id => {
    await openTools()
    await tapEl(`#command-view-${id}`)
  }
  // The viewer behind the ModelViewer hook.
  const viewer = () =>
    page.evaluate(() => {
      const el = document.getElementById("viewer")
      let v
      window.liveSocket.owner(el, view => (v = view.getHook(el).viewer))
      const tools = [...document.querySelectorAll("#studio-commands [data-viewer-tool]:not([disabled])")].map(b => b.dataset.viewerTool)
      return {
        selected: v.state.selected,
        outlined: v.objects.style.selected,
        chip: v.state.selection && `${v.state.selection.name} · ${v.state.selection.role}`,
        isolated: v.state.isolated,
        visible: v.objects.list().filter(e => e.group.visible).map(e => e.id).sort(),
        loaded: v.objects.list().map(e => e.id).sort(),
        count: v.state.count,
        movable: v.state.selectionMovable,
        tools,
      }
    })

  await page.goto(`${base}?tab=objects`)
  await page.waitForFunction(
    () => {
      const el = document.getElementById("viewer")
      let v
      if (el && window.liveSocket) window.liveSocket.owner(el, view => (v = view.getHook(el)?.viewer))
      return v && v.state.count === 2 && !v.state.loading && !v.state.rendering && v.objects.volumeOf.has("stand_hole")
    },
    null,
    {timeout: 120000},
  )
  await page.waitForTimeout(600)
  // The sheet up, so the list is in reach of a finger.
  await page.evaluate(() => document.querySelector("#row-stand_hole")?.scrollIntoView({block: "center"}))

  let v = await viewer()
  check("the Hole loads as a live volume entry without inflating part count", v.loaded.includes("stand_hole") && v.count === 2, v.loaded)

  await tapEl("#row-stand_hole .obj-hit")
  await page.waitForSelector("#object-form-stand_hole", {timeout: 10000})
  v = await viewer()
  check(`a real ${phone ? "tap" : "click"} on the Hole's row selects it`, v.selected === "stand_hole", v.selected)
  check("the Hole outlines itself, and the chip names the Hole", v.outlined === "stand_hole" && v.chip === "Hole · Carves", {outlined: v.outlined, chip: v.chip})
  await capture("hole-selected")
  await openTools()
  check("Hide isn't offered as an available tool", !v.tools.includes("hide") && await page.locator("#command-view-hide").isDisabled(), v.tools)
  const moveEnabled = !(await page.locator("#command-view-move").isDisabled())
  check("Move is enabled on a selected volume", moveEnabled && v.movable === true, {enabled: moveEnabled, movable: v.movable})
  await capture("restrictions")
  await page.keyboard.press("Escape")

  await tool("isolate")
  v = await viewer()
  check("Isolate isolates the Stand and its Hole", v.isolated === "stand" && v.visible.includes("stand") && !v.visible.includes("lamp"), {isolated: v.isolated, visible: v.visible})
  check("and the Hole stays selected", v.selected === "stand_hole", v.selected)
  await capture("isolated")
  await tool("isolate")
  v = await viewer()
  check("Isolate again shows everything", !v.isolated && v.visible.includes("lamp") && v.visible.includes("stand"), v.visible)
  await capture("unisolate")

  // On Tune, pick the Lamp, then come back with the Hole selected: Tune shows the Stand.
  await tapEl("#tab-tune")
  await tapEl("button.k-menu-trigger[popovertarget=tune-picker]")
  await tapEl("#tune-pick-lamp")
  await page.waitForSelector("#tune-tab [name=shade]", {timeout: 10000})
  check("Lamp Tune selection shows Shade", await page.locator("#tune-pick-lamp[aria-checked=true]").count() === 1 && await page.locator("#tune-tab [name=width]").count() === 0)
  await capture("lamp-tune")
  check("Tune lists no volume", (await page.locator("#tune-pick-stand_hole").count()) === 0)
  await tapEl("#tab-objects")
  await page.waitForSelector("#inspector-back", {timeout: 10000})
  // A volume's Back goes to its owner before returning to the list.
  for (let i = 0; i < 2 && await page.locator("#inspector-back").count(); i++) await tapEl("#inspector-back")
  await page.waitForSelector("#row-stand_hole", {timeout: 10000})
  await page.evaluate(() => document.querySelector("#row-stand_hole")?.scrollIntoView({block: "center"}))
  await tapEl("#row-stand_hole .obj-hit")
  await page.waitForSelector("#object-form-stand_hole", {timeout: 10000})
  await tapEl("#tab-tune")
  await page.waitForSelector("#tune-tab", {timeout: 10000})
  const tune = await page.evaluate(() => ({
    width: !!document.querySelector("#tune-tab [name=width]"),
    shade: !!document.querySelector("#tune-tab [name=shade]"),
  }))
  v = await viewer()
  check("with the Hole selected, Tune shows the Stand's parameters", tune.width && !tune.shade && v.selected === "stand_hole", {...tune, selected: v.selected})
  await capture("hole-stand-tune")

  if (out) {
    const saved = page.waitForEvent("download")
    await page.evaluate(lines => {
      const url = URL.createObjectURL(new Blob([lines], {type: "text/plain"}))
      const link = document.createElement("a")
      link.href = url
      link.download = "volumes-results.txt"
      link.click()
      setTimeout(() => URL.revokeObjectURL(url), 1000)
    }, results.join("\n"))
    await (await saved).saveAs(`${out}/${device}-results.txt`)
  }
  return results.join("\n")
}
