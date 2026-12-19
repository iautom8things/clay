// Signal theme matrix through the production shell, viewer and paint materials.
// 29 checks: make viewer-check CHECK=theme DEVICE=desktop|phone.
async page => {
  const results = []
  const check = (name, ok, detail = "") => results.push(`${ok ? "PASS" : "FAIL"}  ${name}  ${typeof detail === "string" ? detail : JSON.stringify(detail)}`)
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  const base = page.url().replace(/[?#].*$/, "")
  // Deterministic file boundary. All parsing, materials, theme events and drawing
  // below run the production code, including paint in an old role-default color.
  const vertices = [[0,0,0],[30,0,0],[0,30,0],[0,0,30]]
  const faces = [[0,2,1],[0,1,3],[0,3,2],[1,2,3]]
  const stl = `solid theme\n${faces.map(face => `facet normal 0 0 0\nouter loop\n${face.map(i => `vertex ${vertices[i].join(" ")}`).join("\n")}\nendloop\nendfacet`).join("\n")}\nendsolid theme`
  const matrix = x => [1,0,0,x, 0,1,0,0, 0,0,1,0, 0,0,0,1]
  const object = (id, x, color) => ({id, name: id, role: "part", url: "fixtures/theme.stl", matrix: matrix(x), color, visible: true})
  const manifest = {version: 1, objects: [object("default", -40, "#f59e0b"), {...object("painted", 0, "#BF5425"), paint: {url: "fixtures/theme.paint.bin", colors: ["#f59e0b"]}}, object("filament", 40, "#E8E8E8")]}
  await page.route("**/fixtures/scene.json", route => route.fulfill({json: manifest}))
  await page.route("**/fixtures/theme.stl", route => route.fulfill({body: stl}))
  await page.route("**/fixtures/theme.paint.bin", route => route.fulfill({body: "\u0001\u0001\u0000\u0000"}))
  // Load the real app entry. Its unrelated Phoenix transport is the only stub;
  // the harness already mounts the production ModelViewer with a hook shim.
  await page.route("**/signal-app.js", route => route.fulfill({path: "assets/js/app.js", contentType: "text/javascript"}))
  await page.route("**/studio_loader.js", route => route.fulfill({contentType: "text/javascript", body: 'export class LiveSocket {}; export class Socket {}; export const colocatedHooks={}, ModelViewer={}, AreaSwitcher={}, Turnstile={}, uploaders={}, areaHold=()=>null; export function boot() {}'}))
  await page.emulateMedia({colorScheme: "light"})
  await page.goto(base)
  await page.waitForFunction(() => window.viewerTest && viewerTest.viewer().state.count === 3 && !viewerTest.viewer().state.loading && !viewerTest.viewer().tween)
  await page.evaluate(() => {
    const csrf = document.createElement("meta"); csrf.name = "csrf-token"; csrf.content = "test"; document.head.append(csrf)
    const chrome = document.createElement("meta"); chrome.name = "theme-color"; document.head.append(chrome)
    localStorage.removeItem("phx:theme")
  })
  await page.addScriptTag({type: "module", url: `${base}signal-app.js`})
  await page.waitForFunction(() => document.documentElement.dataset.themePreference === "system")
  await page.evaluate(() => viewerTest.viewer().select("painted"))
  const viewTool = page.locator('.cv-btn[data-tool="view"]')
  const panel = await viewTool.isVisible() ? "Views" : "More tools"
  await page.locator(`.cv-btn[data-tool="${panel === "Views" ? "view" : "more"}"]`).click()
  const openPanel = page.locator(`.cv-pop[aria-label="${panel}"]`)
  check("a real viewer panel is open", await openPanel.isVisible())
  const identity = () => page.evaluate(() => {
    const v = viewerTest.viewer(), e = v.objects.get("painted")
    return {rows: JSON.stringify(v.manifest.objects), base: e.meshes[0].material.color.getHexString(), paint: Array.from(e.film.geometry.attributes.color.array), filament: v.objects.get("filament").meshes[0].material.color.getHexString()}
  })
  const before = await identity()
  // The switcher's rendered structure is covered by signal_theme_test. Exercise
  // its scoped styles beside an ordinary person-colored dot and real controls.
  await page.evaluate(() => {
    const proof = document.createElement("div")
    proof.id = "theme-controls"
    Object.assign(proof.style, {position: "fixed", top: "8px", left: "8px", zIndex: "100", display: "flex", flexWrap: "wrap", gap: "8px", maxWidth: "calc(100% - 16px)", background: "var(--k-canvas)"})
    proof.innerHTML = `<nav class="shell-areas" aria-label="Design views">
      <button class="k-chip k-chip-filter" aria-pressed="true">Main</button>
      <button id="theme-working" class="k-chip k-chip-filter" aria-pressed="false"><span class="k-dot" style="--k-dot: var(--k-tint)"></span>Working draft</button>
    </nav><span id="theme-person" class="k-dot" style="--k-dot: var(--k-tint)"></span>
    <button class="k-btn k-btn-glass k-btn-tint-text">Print</button>
    ${["tint", "agent", "live", "pass", "warn", "fail", "note"].map(tone => `<span class="k-badge" data-tone="${tone}">${tone}</span>`).join("")}`
    document.body.append(proof)
  })
  const measure = () => page.evaluate(() => {
    const css = getComputedStyle(document.documentElement)
    const probe = document.createElement("span")
    document.body.append(probe)
    const parse = color => {
      probe.style.color = color
      const channels = getComputedStyle(probe).color.match(/[\d.]+/g).map(Number)
      return [...channels.slice(0,3).map(v => v / 255), channels[3] ?? 1]
    }
    const rgba = name => parse(css.getPropertyValue(name).trim())
    const luminance = rgb => rgb.slice(0,3).map(v => v <= .04045 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4).reduce((a,v,i) => a + v * [.2126,.7152,.0722][i], 0)
    const ratio = (a,b) => { const l = [luminance(a), luminance(b)].sort((a,b) => b-a); return (l[0]+.05)/(l[1]+.05) }
    const glass = rgba("--k-glass"), strong = rgba("--k-glass-strong")
    const backgrounds = [glass,strong].flatMap(g => [0,1].map(back => g.slice(0,3).map(v => v*g[3]+back*(1-g[3]))))
    const worst = name => Math.min(...backgrounds.map(bg => ratio(rgba(name), bg)))
    const coloredText = Object.fromEntries(["accent", "agent", "live", "pass", "warn", "fail", "info"].map(role => [role, worst(`--k-${role}-text`)]))
    const controls = [...document.querySelectorAll(".cv-ask, #theme-controls .k-btn, #theme-controls .k-badge")].map(el => {
      const style = getComputedStyle(el), fg = parse(style.color), bg = parse(style.backgroundColor)
      return {control: el.className, tone: el.dataset.tone, contrast: Math.min(...[0,1].map(back => ratio(fg, bg.slice(0,3).map(v => v*bg[3]+back*(1-bg[3])))))}
    })
    const working = getComputedStyle(document.querySelector("#theme-working .k-dot")).backgroundColor
    const person = getComputedStyle(document.querySelector("#theme-person")).backgroundColor
    const selectedChip = getComputedStyle(document.querySelector('#theme-controls [aria-pressed="true"]')).color
    const expectedAgent = rgba("--k-agent"), expectedPerson = rgba("--k-accent"), expectedPersonText = rgba("--k-accent-text")
    const v = viewerTest.viewer()
    v.objects.pulseOutline(["default"], 1)
    const agentOutline = v.objects.outlines.get("object:default").material.uniforms.uColor.value.getHexString()
    v.objects.pulseOutline(["default"], 0)
    const measurements = {agentOutline, accent: css.getPropertyValue("--k-accent").trim(), agent: css.getPropertyValue("--k-agent").trim(), live: css.getPropertyValue("--k-live-mark").trim(), theme: document.documentElement.dataset.theme, preference: document.documentElement.dataset.themePreference,
      body: worst("--k-label"), secondary: worst("--k-label-2"), outline: worst("--k-outline"), selection: worst("--k-scene-selection"), coloredText, controls,
      working, person, selectedChip, expectedAgent, expectedPerson, expectedPersonText,
      canvas: css.getPropertyValue("--k-canvas").trim(), chrome: document.querySelector("meta[name=theme-color]").content,
      part: v.objects.get("default").meshes[0].material.color.getHexString(),
      sky: v.ambient.color.getHexString(), expectedSky: css.getPropertyValue("--k-light-sky").trim().slice(1),
      selected: v.objects.outlines.get("object:painted").material.uniforms.uColor.value.getHexString(),
      expectedSelected: rgba("--k-scene-selection").slice(0,3).map(v => Math.round(v*255).toString(16).padStart(2,"0")).join("")}
    probe.remove()
    return measurements
  })
  for (const theme of ["light", "dark"]) {
    await page.emulateMedia({colorScheme: theme})
    await page.waitForFunction(theme => viewerTest.viewer().theme.dark === (theme === "dark") && document.documentElement.dataset.theme === theme, theme)
    await page.evaluate(async () => {
      await Promise.all(document.getAnimations().filter(a => a.effect?.getTiming().iterations !== Infinity).map(a => a.finished.catch(() => {})))
    })
    const m = await measure()
    check(`${theme}: person, agent and live retain distinct Signal roles`, m.accent === (theme === "dark" ? "#51a2f8" : "#0c69ce") && m.agent === (theme === "dark" ? "#b082f7" : "#834cd4") && m.live === (theme === "dark" ? "#2cecf5" : "#0094a2") && m.agentOutline === (theme === "dark" ? "b58afb" : "611ba7"), m)
    check(`${theme}: System resolves live`, m.theme === theme && m.preference === "system" && m.chrome === m.canvas, m)
    check(`${theme}: body on worst-case glass reaches 4.5:1`, m.body >= 4.5 && m.secondary >= 4.5, {body: m.body, secondary: m.secondary})
    check(`${theme}: colored body text and controls reach 4.5:1`, Object.values(m.coloredText).every(ratio => ratio >= 4.5) && m.controls.length === 9 && m.controls.every(control => control.contrast >= 4.5), {text: m.coloredText, controls: m.controls})
    const rgb = rgba => `rgb(${rgba.slice(0,3).map(v => Math.round(v*255)).join(", ")})`
    check(`${theme}: working draft marker uses agent violet`, m.working === rgb(m.expectedAgent), {working: m.working, expected: rgb(m.expectedAgent)})
    check(`${theme}: person dot and selected chip retain person blue`, m.person === rgb(m.expectedPerson) && m.selectedChip === rgb(m.expectedPersonText), {person: m.person, selectedChip: m.selectedChip})
    check(`${theme}: meaningful outlines reach 3:1`, m.outline >= 3 && m.selection >= 3, {outline: m.outline, selection: m.selection})
    check(`${theme}: default part and lighting read runtime tokens`, m.part === (theme === "dark" ? "9dc7c7" : "61a6a6") && m.sky === m.expectedSky, m)
    check(`${theme}: selection uses exact Signal color`, m.selected === m.expectedSelected, m)
    check(`${theme}: explicit base, filament and facet paint remain identical`, JSON.stringify(await identity()) === JSON.stringify(before))
    check(`${theme}: panel stays open through system changes`, await openPanel.isVisible())
    await page.waitForFunction(() => [...document.querySelectorAll(".cv-pop:not([hidden]), .cv-selbar:not([hidden])")].every(el => Number(getComputedStyle(el).opacity) >= .99))
    await page.evaluate(async () => {
      await Promise.all(document.getAnimations().filter(a => a.effect?.getTiming().iterations !== Infinity).map(a => a.finished.catch(() => {})))
    })
    await page.locator("#theme-controls").screenshot({path: `/tmp/evidence/b3-fix/${page.viewportSize().width}-${theme}-roles.png`})
    await page.locator("#theme-controls").evaluate(el => { el.style.visibility = "hidden" })
    await page.screenshot({path: `/tmp/evidence/b3-fix/${page.viewportSize().width}-${theme}.png`})
    await page.locator("#theme-controls").evaluate(el => { el.style.visibility = "" })
  }
  const pick = preference => page.evaluate(preference => {
    const target = document.createElement("button"); target.dataset.phxTheme = preference; document.body.append(target)
    target.dispatchEvent(new Event("phx:set-theme", {bubbles: true})); target.remove()
  }, preference)
  await pick("light")
  await page.emulateMedia({colorScheme: "dark"})
  check("explicit Light overrides system Dark", (await measure()).theme === "light")
  await pick("dark")
  await page.emulateMedia({colorScheme: "light"})
  await page.waitForFunction(() => viewerTest.viewer().theme.dark)
  check("explicit Dark overrides system Light", (await measure()).theme === "dark")
  await pick("system")
  await page.waitForFunction(() => !viewerTest.viewer().theme.dark)
  check("System restores the current system and clears the stored override", await page.evaluate(() => document.documentElement.dataset.theme === "light" && localStorage.getItem("phx:theme") === null))
  await page.evaluate(() => {
    localStorage.setItem("phx:theme", "dark")
    window.dispatchEvent(new StorageEvent("storage", {key: "phx:theme", newValue: "dark"}))
  })
  await page.waitForFunction(() => viewerTest.viewer().theme.dark)
  check("a cross-tab preference updates the open viewer", (await measure()).preference === "dark")
  await page.evaluate(() => {
    localStorage.setItem("phx:theme", "invalid")
    window.dispatchEvent(new StorageEvent("storage", {key: "phx:theme", newValue: "invalid"}))
  })
  check("invalid cross-tab preferences resolve safely", (await measure()).preference === "system")
  check("no browser exceptions", errors.length === 0, errors)
  return results.join("\n")
}
