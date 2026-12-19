// The camera navigation spec's criteria, before and after: reads two nav-check runs (a
// directory of *.jsonl, one file per device, or a single .jsonl) and gives, for each
// criterion id and device, the baseline and after values, the threshold and each run's
// verdict (pass, fail or n/a), with a count per device.
//
//   node assets/viewer-test/nav-report.mjs <baselineDir> <afterDir> [--md out.md] [--json out.json] [--spec spec.md]
//
// Without --md the Markdown goes to stdout. --spec reads each criterion's title, devices and
// the spec's own baseline from the §7 table of the camera navigation spec.
//
// A criterion that several scenarios measure passes on a device when every scenario that
// ran there passes, fails when any fails (a scenario that threw fails), and is n/a
// otherwise (not run there, or a verdict nav-check can't give, such as real-device
// traces). It is missing when the run has no line for it on that device, as when the
// device's run crashed. A run from an older nav-check has no verdicts; its lines borrow
// their criteria from the other run. Each criterion lists how its scenarios made their
// input (`synthetic`): real browser input, or events dispatched in the page.
//
// It exits 1 when a criterion fails after, or passed in the baseline and doesn't after
// (fails, n/a or missing), so a broken run can't read as a clean one.

import {readFileSync, readdirSync, statSync, writeFileSync} from "node:fs"
import {basename, join} from "node:path"

const DEVICES = ["desktop-chromium", "desktop-webkit", "desktop-firefox", "phone-webkit", "phone-shell-webkit"]
const NOT_RUN = "not run on this device"

const args = process.argv.slice(2)
const flag = name => {
  const i = args.indexOf(name)
  return i < 0 ? null : args.splice(i, 2)[1]
}
const [mdOut, jsonOut, specFile] = [flag("--md"), flag("--json"), flag("--spec")]
const [baseDir, afterDir] = args
if (!baseDir || !afterDir) {
  console.error("usage: node nav-report.mjs <baselineDir> <afterDir> [--md out.md] [--json out.json] [--spec spec.md]")
  process.exit(2)
}

// device -> scenario -> line
const load = path => {
  const files = statSync(path).isDirectory() ? readdirSync(path).filter(f => f.endsWith(".jsonl")).sort().map(f => join(path, f)) : [path]
  const runs = new Map()
  for (const file of files) {
    for (const text of readFileSync(file, "utf8").split("\n")) {
      if (!text.trim()) continue
      const line = JSON.parse(text)
      if (!runs.has(line.device)) runs.set(line.device, new Map())
      runs.get(line.device).set(line.scenario, line)
    }
  }
  return runs
}
const runs = {baseline: load(baseDir), after: load(afterDir)}

// A line's criteria; a line from an older nav-check borrows them from the other run, on the
// same device where it can, since a scenario can measure different criteria per device.
const named = new Map()
for (const run of Object.values(runs)) {
  for (const [device, lines] of run) {
    for (const [name, l] of lines) {
      if (!l.criteria?.length) continue
      named.set(`${device} ${name}`, l.criteria)
      if (!named.has(name)) named.set(name, l.criteria)
    }
  }
}
const criteriaOf = l => l.criteria || named.get(`${l.device} ${l.scenario}`) || named.get(l.scenario) || []

// The §7 table: | id | phase | criterion | scenario | pass | baseline |
const spec = new Map()
if (specFile) {
  for (const row of readFileSync(specFile, "utf8").split("\n")) {
    const cells = row.split("|").map(c => c.trim())
    if (/^P\d-\d\d$/.test(cells[1] || "")) spec.set(cells[1], {title: cells[3], scenarios: cells[4], pass: cells[5], baseline: cells[6]})
  }
}

const ids = [...new Set([...named.values()].flat())].sort((a, b) => a.localeCompare(b, "en", {numeric: true}))
const devices = DEVICES.filter(d => runs.baseline.has(d) || runs.after.has(d)).concat([...new Set([...runs.baseline.keys(), ...runs.after.keys()])].filter(d => !DEVICES.includes(d)).sort())

const show = v => (v === null || v === undefined ? null : typeof v === "object" ? Object.entries(v).map(([k, x]) => `${k}: ${show(x) ?? "none"}`).join("; ") : String(v))

// One run's verdict on one criterion and device.
const judge = (run, device, id) => {
  const lines = [...(runs[run].get(device)?.values() || [])].filter(l => criteriaOf(l).includes(id))
  if (!lines.length) return {ran: false, verdict: "missing", scenarios: []}
  const ran = lines.filter(l => l.reason !== NOT_RUN && !l.skipped)
  const scenarios = ran.map(l => ({
    scenario: l.scenario,
    pass: "pass" in l ? l.pass : null,
    value: show(l.value),
    reason: l.reason || (l.error ? `error: ${l.error}` : "pass" in l ? null : "no verdict in this run (older nav-check)"),
  }))
  const verdict = !scenarios.length ? "n/a" : scenarios.some(s => s.pass === false) ? "fail" : scenarios.every(s => s.pass === true) ? "pass" : "n/a"
  return {ran: scenarios.length > 0, verdict, scenarios}
}

const report = {
  baseline: baseDir,
  after: afterDir,
  devices,
  criteria: ids.map(id => {
    const thresholds = new Map()
    const inputs = new Map()
    for (const run of Object.values(runs)) {
      for (const lines of run.values()) {
        for (const l of lines.values()) {
          if (!l.criteria?.includes(id)) continue
          if (l.threshold) thresholds.set(l.scenario, l.threshold)
          const synthetic = l.synthetic ?? Object.values(l.bySheet || {}).find(x => x?.synthetic != null)?.synthetic
          if (synthetic != null) inputs.set(l.scenario, synthetic === false ? "real browser input (trusted events)" : String(synthetic))
        }
      }
    }
    const byDevice = {}
    for (const d of devices) {
      const b = judge("baseline", d, id)
      const a = judge("after", d, id)
      if (b.ran || a.ran) byDevice[d] = {baseline: b, after: a}
    }
    return {id, ...(spec.get(id) || {}), thresholds: Object.fromEntries(thresholds), inputs: Object.fromEntries(inputs), byDevice}
  }),
}
const count = (run, d) => {
  const c = {pass: 0, fail: 0, "n/a": 0, missing: 0}
  for (const k of report.criteria) if (k.byDevice[d]) c[k.byDevice[d][run].verdict]++
  return c
}
report.summary = Object.fromEntries(devices.map(d => [d, {baseline: count("baseline", d), after: count("after", d)}]))

// ---- Markdown, in plain prose.
const cell = s => (s ?? "").replace(/\|/g, "\\|").replace(/\n/g, " ")
const said = s => (s.pass !== true && s.reason ? (s.value ? `${s.value} (${s.reason})` : s.reason) : s.value)
const valueOf = j => {
  if (!j.ran) return j.verdict === "missing" ? "no line" : "not run"
  if (j.scenarios.length === 1) return said(j.scenarios[0]) || "none"
  return j.scenarios.map(s => `${s.scenario}: ${said(s) || "none"}`).join("; ")
}
const md = []
const tally = c => `${c.pass} pass, ${c.fail} fail, ${c["n/a"]} n/a${c.missing ? `, ${c.missing} missing` : ""}`
md.push("# Camera navigation, before and after", "")
md.push(`Baseline: \`${baseDir}\`. After: \`${afterDir}\`. Each criterion of the spec's section 7 that nav-check measures is judged per device. A scenario that errored fails; n/a means it did not run there or needs a real device or a check outside nav-check; missing means the run has no line for it on that device.`, "")
md.push("## Summary", "")
md.push("| Device | Criteria | Baseline | After |", "|---|---|---|---|")
for (const d of devices) {
  const s = report.summary[d]
  md.push(`| ${d} | ${report.criteria.filter(k => k.byDevice[d]).length} | ${tally(s.baseline)} | ${tally(s.after)} |`)
}
md.push("")
const old = Object.keys(runs).filter(run => [...runs[run].values()].some(lines => [...lines.values()].some(l => !("pass" in l))))
if (old.length) md.push(`The ${old.join(" and ")} run came from an older nav-check without verdicts, so its values show as n/a; compare its raw numbers in the JSONL.`, "")
const moved = report.criteria.flatMap(k => Object.entries(k.byDevice).filter(([, x]) => x.baseline.verdict !== "pass" && x.after.verdict === "pass").map(([d]) => `${k.id} on ${d}`))
const broke = report.criteria.flatMap(k => Object.entries(k.byDevice).filter(([, x]) => x.baseline.verdict === "pass" && x.after.verdict !== "pass").map(([d, x]) => `${k.id} on ${d} (${x.after.verdict})`))
const failing = report.criteria.flatMap(k => Object.entries(k.byDevice).filter(([, x]) => x.after.verdict === "fail").map(([d]) => `${k.id} on ${d}`))
report.regressions = broke
report.failing = failing
md.push(moved.length ? `Now passing: ${moved.join(", ")}.` : "No criterion moved to pass.", "")
md.push(broke.length ? `Passed in the baseline and not after: ${broke.join(", ")}.` : "Everything that passed in the baseline passes after.", "")
md.push(failing.length ? `Failing after: ${failing.join(", ")}.` : "Nothing fails after.", "")
md.push("## Criteria", "")
for (const k of report.criteria) {
  md.push(`### ${k.id}${k.title ? ` ${k.title}` : ""}`, "")
  if (k.pass) md.push(`Spec: ${k.pass}. Spec baseline: ${k.baseline}.`, "")
  for (const [scenario, t] of Object.entries(k.thresholds)) md.push(`- \`${scenario}\`: ${t}`)
  for (const [scenario, how] of Object.entries(k.inputs)) md.push(`- \`${scenario}\` input: ${how}`)
  md.push("")
  const rows = Object.entries(k.byDevice)
  if (!rows.length) {
    md.push("No run measured it.", "")
    continue
  }
  md.push("| Device | Baseline | Verdict | After | Verdict |", "|---|---|---|---|---|")
  for (const [d, x] of rows) md.push(`| ${d} | ${cell(valueOf(x.baseline))} | ${x.baseline.verdict} | ${cell(valueOf(x.after))} | ${x.after.verdict} |`)
  md.push("")
}
const markdown = md.join("\n")

if (jsonOut) writeFileSync(jsonOut, `${JSON.stringify(report, null, 1)}\n`)
if (mdOut) {
  writeFileSync(mdOut, `${markdown}\n`)
  for (const d of devices) console.log(`${d}: baseline ${tally(report.summary[d].baseline)}; after ${tally(report.summary[d].after)}`)
  console.log(`wrote ${basename(mdOut)}`)
} else console.log(markdown)
if (broke.length || failing.length) {
  console.error(`${failing.length} failing, ${broke.length} passed in the baseline and not after`)
  process.exitCode = 1
}
