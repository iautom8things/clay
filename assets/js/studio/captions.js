export const THINK_HINT = "Big designs can take several minutes to think through. Stop starts the thinking over."

const GRAMMAR = {
  tool_started: "Working on the design", tool_completed: "The next step is ready",
  tool_failed: "That step needs another look", render_started: "Building the parts",
  part_completed: "A part is ready", part_failed: "This part needs another look",
  render_completed: "The parts are ready", render_failed: "The render needs another look",
  sheet: "Drawing the design", check: "Checking the design", note: "A note about the design",
  measure: "Measuring the design", look: "Inspecting the design",
  ask: "Your input is needed", copy: "Placing the parts in Main", reply: "Putting the result into words",
}

const humanize = id => String(id || "").replace(/\.scad$/i, "").replace(/[_-]+/g, " ").trim()
const titleize = s => s ? s.charAt(0).toUpperCase() + s.slice(1) : ""

function partName(id, names = {}) {
  if (!id) return null
  const key = typeof id === "string" ? id : id.id
  if (!key) return null
  const known = names[key] || names[key.replace(/\.scad$/i, "")]
  if (known) return known
  return titleize(humanize(key))
}

function targetParts(targets = [], summary = "", names = {}) {
  const list = (Array.isArray(targets) ? targets : [])
    .map(t => partName(t, names))
    .filter(Boolean)
  if (list.length) return list
  const lead = String(summary || "").split(" · ")[0]?.trim()
  if (lead && /^[a-z0-9_.-]+$/i.test(lead) && !/^(az|el|t|iso|front|back|left|right|top|bottom)$/i.test(lead)) {
    const resolved = partName(lead, names)
    if (resolved) return [resolved]
  }
  return []
}

function joinParts(parts) {
  if (!parts.length) return null
  if (parts.length === 1) return parts[0]
  if (parts.length === 2) return `${parts[0]} and ${parts[1]}`
  return `${parts[0]} +${parts.length - 1}`
}

function parseParamHint(summary = "") {
  const match = String(summary).match(/(?:^|· |, )([a-z][a-z0-9_]*) = ([^,·]+)/i)
  if (!match) return null
  return {name: humanize(match[1]), value: match[2].trim().replace(/^"|"$/g, "")}
}

export function formatElapsed(ms) {
  if (!Number.isFinite(ms) || ms < 1000) return null
  const s = Math.floor(ms / 1000)
  return s < 3600
    ? `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`
    : `${Math.floor(s / 3600)} h ${Math.floor(s / 60) % 60} min`
}

export function describeTool(tool, {targets = [], summary = "", names = {}, kind = "tool_started", lines = 0} = {}) {
  const parts = targetParts(targets, summary, names)
  const label = joinParts(parts)
  const chip = parts[0] || null
  const done = kind === "tool_completed"
  const failed = kind === "tool_failed"
  if (failed) {
    return {text: label ? `${label} needs another look` : `${titleize(humanize(tool))} failed`, part: chip || titleize(humanize(tool)), step: "needs attention", tone: "fail"}
  }
  switch (tool) {
    case "measure":
      return {
        text: label ? (done ? `Measured ${label}` : `Measuring clearance on ${label}`) : (done ? "Measured the design" : "Measuring geometry"),
        part: chip || "Measure", step: "measure",
      }
    case "render":
      return {
        text: label ? (done ? `Rendered ${label}` : `Rendering ${label}`) : (done ? "Parts are rendered" : "Rendering parts"),
        part: chip || "Render", step: "render",
      }
    case "look":
    case "show_user": {
      const section = /section/i.test(summary)
      return {
        text: section ? (label ? `Inspecting cross-section of ${label}` : "Inspecting a cross-section")
          : label ? `Inspecting ${label}` : "Inspecting the model",
        part: chip || "View", step: section ? "section" : "agent view",
      }
    }
    case "check_fit":
      return {
        text: label ? `Checking fit on ${label}` : "Checking how the parts fit",
        part: chip || "Fit", step: "fit check",
      }
    case "check_assembly":
      return {text: "Checking how the assembly holds together", part: "Assembly", step: "assembly check"}
    case "printability":
      return {
        text: label ? `Checking how ${label} prints` : "Checking printability",
        part: chip || "Print", step: "printability",
      }
    case "draw_sheet":
      return {text: done ? "Sheet is ready" : "Sketching the layout", part: "Sheet", step: "plan and side view"}
    case "update_object":
    case "set_params": {
      const param = parseParamHint(summary)
      if (param && label) {
        return {text: `${done ? "Updated" : "Editing"} ${param.name} on ${label}`, part: label, step: `${param.name} = ${param.value}`}
      }
      if (param) {
        return {text: `${done ? "Set" : "Setting"} ${param.name} to ${param.value}`, part: chip || "Tune", step: "parameters"}
      }
      return {text: label ? `${done ? "Updated" : "Editing"} ${label}` : "Updating the design", part: chip || "Edit", step: "edit"}
    }
    case "add_object":
    case "new_part":
    case "add_hardware":
    case "add_traced": {
      const carve = /(?:^| · )carve ([a-z0-9_]+)/i.exec(summary)
      if (carve) {
        const host = partName(carve[1], names)
        return {text: `${done ? "Carved" : "Carving"} ${host}`, part: host, step: "carve"}
      }
      return {text: label ? `${done ? "Added" : "Adding"} ${label}` : "Adding a part", part: chip || "Part", step: "build"}
    }
    case "remove_object":
      return {text: label ? `${done ? "Removed" : "Removing"} ${label}` : "Removing a part", part: chip || "Edit", step: "remove"}
    case "copy_objects":
      return {text: label ? `Copying ${label} into Main` : "Copying parts into Main", part: chip || "Copy", step: "copy"}
    case "open_draft":
      return {text: summary ? `Opening draft ${summary}` : "Opening a draft", part: "Draft", step: "draft"}
    case "variants":
      return {text: label ? `Drawing options for ${label}` : "Drawing design options", part: chip || "Options", step: "variants"}
    case "pin":
    case "joint":
    case "set_motion":
      return {text: label ? `Connecting ${label}` : "Connecting the parts", part: chip || "Joint", step: "motion"}
    case "export_print":
      return {text: "Slicing print files", part: "Print", step: "export"}
    case "Write":
    case "Edit":
    case "MultiEdit":
    case "edit":
    case "write_file":
    case "edit_file":
    case "replace_file_content":
    case "multi_replace_file_content": {
      const file = summary ? summary.split(" · ")[0] : null
      const lineSuffix = lines > 1 ? ` · ${lines} lines` : ""
      return {
        text: file ? `Editing ${file}${lineSuffix}` : `Editing the model${lineSuffix}`,
        part: chip || (file ? titleize(humanize(file)) : "Code"),
        step: file || "model code",
      }
    }
    case "scene":
    case "project_status":
    case "Read":
    case "Grep":
    case "Glob":
    case "read_file":
    case "view_file":
    case "grep_search":
    case "find_by_name":
    case "list_dir":
      return {text: label ? `Reading ${label}` : "Reading the design", part: chip || "Design", step: "inspect"}
    case "Bash":
    case "shell":
    case "run_command":
      return {text: "Running a check", part: "Check", step: "command"}
    default:
      if (!tool) return null
      return {
        text: label ? `${titleize(humanize(tool))} on ${label}` : `${titleize(humanize(tool))}`,
        part: chip || titleize(humanize(tool)),
        step: "working",
      }
  }
}

export class Captions {
  constructor(now = () => performance.now()) { this.now = now; this.reset() }
  reset() {
    this.phase = null
    this.since = null
    this.stepSince = null
    this.tokens = null
    this.text = "Working on your design"
    this.part = null
    this.step = null
    this.tone = null
    this.long = false
    this.narration = null
    this.lastNarration = null
    this.names = {}
    this.startedAt = null
    this.hasSpecific = false
  }
  setContext({names, started_at: startedAt} = {}) {
    if (names && typeof names === "object") this.names = names
    if (Number.isFinite(startedAt)) this.startedAt = startedAt
  }
  setNarration(text) {
    const clean = typeof text === "string" && text.trim() ? text.trim().slice(0, 280) : null
    if (clean !== this.lastNarration) {
      this.lastNarration = clean
      this.narration = clean
    }
  }
  activity(activity = {}) {
    const phase = activity?.phase
    if (phase !== this.phase) {
      this.phase = phase
      this.since = this.now()
      this.long = false
    }
    this.tokens = activity?.tokens
    this.long = !!activity?.long
    if (phase === "thinking") {
      this.text = "Working out the design"
      this.part = null
      this.step = null
      this.tone = null
      this.hasSpecific = false
    } else if (phase === "replying") {
      this.text = "Putting the result into words"
      this.part = "Reply"
      this.step = "writing"
      this.tone = null
    } else if (phase === "writing" && activity?.tool) {
      const desc = describeTool(activity.tool, {summary: activity.target || "", names: this.names, lines: activity.lines || 0})
      if (desc) this.applyDesc(desc)
    } else if (phase === "running" && activity?.tool) {
      const desc = describeTool(activity.tool, {summary: activity.target || "", names: this.names})
      if (desc) this.applyDesc(desc)
    }
  }
  applyDesc(desc) {
    this.text = desc.text
    this.part = desc.part || null
    this.step = desc.step || null
    this.tone = desc.tone || null
    this.stepSince = this.now()
    this.hasSpecific = true
    // A fresh concrete tool/cue description supersedes older narrator lines until new narration arrives.
    this.narration = null
  }
  cue(cue) {
    if (cue.kind === "phase") return this.activity(cue.result)
    this.phase = null; this.long = false
    const res = cue.result || {}
    const narration = typeof res.narration === "string" && res.narration.trim() ? res.narration.trim().slice(0, 280) : null
    const parts = targetParts(cue.targets, res.summary || res.object || res.id || "", this.names)
    const label = joinParts(parts)
    const chip = parts[0] || null

    if (narration) {
      this.applyDesc({text: narration, part: chip, step: res.tool ? humanize(res.tool) : null})
      return
    }
    if (["tool_started", "tool_completed", "tool_failed"].includes(cue.kind) && res.tool) {
      const desc = describeTool(res.tool, {targets: cue.targets, summary: res.summary || "", names: this.names, kind: cue.kind})
      if (desc) { this.applyDesc(desc); return }
    }
    if (cue.kind === "measure") {
      const text = label
        ? (res.label ? `Measured ${label}: ${res.label}` : `Measuring ${label}`)
        : (res.label ? `Measured ${res.label}` : "Measuring geometry")
      this.applyDesc({text, part: chip || "Measure", step: "measure", tone: res.tone || null})
      return
    }
    if (cue.kind === "look") {
      const view = res.label ? res.label.toLowerCase() : "view"
      const text = label ? `Inspecting ${label} (${view})` : (res.label ? `Inspecting ${res.label}` : "Inspecting the design")
      this.applyDesc({text, part: chip || "View", step: "agent view"})
      return
    }
    if (cue.kind === "note" && res.text) {
      this.applyDesc({text: res.text.slice(0, 200), part: chip || "Note", step: res.note || "note", tone: res.note === "problem" ? "warn" : null})
      return
    }
    if (cue.kind === "part_completed") {
      this.applyDesc({text: label ? `${label} is ready` : GRAMMAR.part_completed, part: chip || "Part", step: "rendered", tone: "pass"})
      return
    }
    if (cue.kind === "part_failed") {
      this.applyDesc({text: label ? `${label} needs another look` : GRAMMAR.part_failed, part: chip || "Part", step: "failed", tone: "fail"})
      return
    }
    if (cue.kind === "render_started") {
      this.applyDesc({text: label ? `Rendering ${label}` : GRAMMAR.render_started, part: chip || "Render", step: "render"})
      return
    }
    if (cue.kind === "render_completed") {
      this.applyDesc({text: label ? `${label} rendered` : GRAMMAR.render_completed, part: chip || "Render", step: "ready", tone: "pass"})
      return
    }
    if (cue.kind === "check") {
      const checkLabel = res.check?.label
      const tone = res.check?.tone || null
      this.applyDesc({
        text: checkLabel ? (label ? `${label}: ${checkLabel}` : checkLabel) : (label ? `Checking ${label}` : GRAMMAR.check),
        part: chip || "Check",
        step: "check",
        tone,
      })
      return
    }
    if (cue.kind === "sheet") {
      const title = res.title
      if (title) {
        this.applyDesc({text: `Drawing sheet: ${title}`, part: "Sheet", step: "plan and side view"})
      } else {
        this.text = GRAMMAR.sheet
        this.part = null
        this.step = null
        this.tone = null
        this.stepSince = null
        this.narration = null
      }
      return
    }
    if (cue.kind === "copy") {
      this.applyDesc({text: label ? `Copying ${label} into Main` : GRAMMAR.copy, part: chip || "Copy", step: "copy", tone: "pass"})
      return
    }
    this.text = GRAMMAR[cue.kind] || "Working on your design"
    this.part = chip
    this.step = null
    this.tone = null
    this.stepSince = null
    this.narration = null
  }
  value() {
    const thinking = this.phase === "thinking"
    const long = thinking && (this.long || this.now() - this.since >= 90_000)
    const elapsed = this.startedAt ? formatElapsed(Date.now() - this.startedAt) : (this.stepSince ? formatElapsed(this.now() - this.stepSince) : null)
    const detail = thinking
      ? [Number.isFinite(this.tokens) ? `${this.tokens.toLocaleString("en-US")} thinking tokens` : null, elapsed, long ? THINK_HINT : null].filter(Boolean).join(" · ")
      : [this.step, elapsed].filter(Boolean).join(" · ")
    return {
      text: long ? "Working out the design" : (this.narration || this.text),
      part: thinking ? null : this.part,
      step: thinking ? null : this.step,
      tone: thinking ? null : this.tone,
      detail,
    }
  }
}
