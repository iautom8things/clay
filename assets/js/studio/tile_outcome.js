// What a multicam tile says. The server decides each contender's outcome
// (Clay.Proposals.Outcome); the tile only lays the words out. `live` is a running
// contender's live line (ClayWeb.Project.Compare.tile_live/1): while it works the
// tile shows its activity, the time it has worked (`since`, which the HUD ticks),
// its newest note and picture, its live stats, and once its turn ends, how it ended.
export function tileText(contender, {seed = false, compact = false, mainLabel, live = null} = {}) {
  if (!contender) return {label: mainLabel || "Main · reference", status: "Reference", reason: null, take: null, tone: null}
  const working = contender.state === "running" && live ? live : null
  const feed = contender.source?.startsWith("draft:") ? "Draft" : "Main"
  const label = contender.letter ? `${contender.letter} · ${contender.label}` : contender.label
  const stats = mergeStats(contender.stats, working?.stats)
  if (working && !working.ended) {
    // A compact tile hides its status line, so the activity takes the reason's place.
    const note = seed || compact ? null : working.note || null
    return {
      label,
      status: seed ? "Starting from Main" : `${feed} · ${working.line}`,
      reason: compact ? working.line : note,
      take: false,
      tone: "neutral",
      working: true,
      since: working.since || stats?.since || null,
      picture: seed || compact ? null : working.picture || null,
      badge: {text: "LIVE", tone: "live"},
      stats,
    }
  }
  const outcome = working ? {...contender.outcome, ...working.ended, take: false} : contender.outcome || {}
  const reason = seed ? null : outcome.reason || null
  const status = seed
    ? (outcome.setup && outcome.label ? `${feed} · ${outcome.label}` : "Starting from Main")
    : `${feed} · ${outcome.label || "Not measured"}`
  const badge = tileBadge(contender, outcome, working?.ended)
  const result = {
    label,
    status,
    // A compact tile hides its status line, so its reason leads with the outcome.
    reason: compact && reason ? `${outcome.label} · ${reason}` : reason,
    take: !!outcome.take,
    // Colours the reason: a contender still working is neutral, not a warning.
    tone: outcome.tone || "neutral",
  }
  if (badge) result.badge = badge
  if (stats) result.stats = stats
  return result
}

function tileBadge(contender, outcome, ended) {
  if (!contender.letter && !ended) return null
  if (ended?.tone === "fail" || contender.state === "failed") return {text: "FAILED", tone: "fail"}
  if (contender.state === "stopped" || ended?.label === "Stopped") return {text: "STOPPED", tone: "warn"}
  if (contender.state === "running" && !ended) return {text: "LIVE", tone: "live"}
  if (contender.state === "queued") return {text: "QUEUED", tone: "neutral"}
  if (outcome.label === "Picked") return {text: "PICKED", tone: "pass"}
  if (contender.state === "done" || ended) {
    return {text: "DONE", tone: outcome.tone === "pass" ? "pass" : outcome.tone === "warn" ? "warn" : "neutral"}
  }
  return null
}

function mergeStats(base, live) {
  if (!base && !live) return null
  const out = {...(base || {})}
  for (const [k, v] of Object.entries(live || {})) if (v !== null && v !== undefined) out[k] = v
  return out
}

// The time a contender has worked, from `since` (ISO 8601 or unix ms), as the
// board's activity line counts it: 0:12, 1:05, then 1 h 2 min.
export function clockText(since, now = Date.now()) {
  const start = /^\d+$/.test(String(since)) ? +since : Date.parse(since)
  if (!Number.isFinite(start)) return ""
  return formatDuration(Math.max(0, Math.floor((now - start) / 1000)))
}

export function formatDuration(seconds) {
  if (!Number.isFinite(seconds)) return ""
  const s = Math.max(0, Math.floor(seconds))
  return s < 3600 ? `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}` : `${Math.floor(s / 3600)} h ${Math.floor(s / 60) % 60} min`
}

export function formatCost(usd) {
  if (!Number.isFinite(usd)) return ""
  return usd >= 1000 ? `$${Math.round(usd).toLocaleString("en-US")}` : `$${usd.toFixed(2)}`
}

// Plain human caption for a live studio cue so tiles react before LiveView catches up.
export function cueCaption(cue) {
  if (!cue) return null
  const target = Array.isArray(cue.targets) && cue.targets[0] ? humanizeId(cue.targets[0]) : null
  if (cue.kind === "tool_started") {
    const tool = cue.result?.tool
    switch (tool) {
      case "check_fit": case "check_assembly": return "Checking the fit"
      case "printability": return "Checking printability"
      case "update_object": return target ? `Editing ${target}` : "Editing part"
      case "add_object": case "new_part": return target ? `Building ${target}` : "Building part"
      case "remove_object": return target ? `Removing ${target}` : "Removing part"
      case "copy_objects": return "Copying parts"
      case "open_draft": return "Opening a draft"
      case "look": case "render": return "Rendering view"
      case "measure": return "Measuring parts"
      case "scene": return "Inspecting the scene"
      case "draw_sheet": return "Drawing a sheet"
      default: return tool ? humanizeId(tool) : null
    }
  }
  if (cue.kind === "phase") {
    switch (cue.result?.phase) {
      case "thinking": return "Thinking"
      case "writing": return "Writing code"
      default: return null
    }
  }
  return null
}

const humanizeId = id => String(id).replace(/_/g, " ").replace(/^\w/, c => c.toUpperCase())

// The shortest tile that fits its label, its status, two reason lines and the
// action row with the gaps around them. A shorter tile is drawn compact, and so
// is a contender's tile too narrow for reasonBeside.
export const fullTileHeight = ({line, tap, gap}) => 4 * line + tap + 3 * gap

// A compact tile sets its reason in a column beside Focus and Take, which take
// about 100 px. On a tile narrower than four tap targets that column would hold
// a word or two per line, so the tile is compact at any height and the reason
// runs across it above the buttons instead.
export const reasonBeside = ({width, tap}) => width >= 4 * tap

// The caption line height in px, from the --k-caption-lh token as the root's
// computed style returns it: unresolved text. A rem value scales with the root
// font size; a px value is already in px.
export const captionLine = (lh, rootPx) => {
  const value = parseFloat(lh) || 0
  return /px\s*$/.test(lh) ? value : value * rootPx
}

// Where a tile draws its model, in px from the tile's top left: below its words,
// and above Focus and Take or beside them, whichever leaves more room. `tile`,
// `words` (the shown blocks) and `actions` are client rects; a tile with no
// layout has no room.
export function modelRoom(tile, words, actions) {
  if (!tile.height) return null
  const top = Math.max(0, ...words.map(r => r.bottom - tile.top))
  const above = {x: 0, y: top, w: tile.width, h: (actions ? actions.top : tile.bottom) - tile.top - top}
  if (!actions) return above
  const beside = {x: 0, y: top, w: actions.left - tile.left, h: tile.height - top}
  return area(beside) > area(above) ? beside : above
}

// A tile is roomy while its words leave the model a third of it or more. One
// that isn't shows fewer words (Multicam.layoutHUD).
export const roomy = (room, tile) => !room || area(room) >= tile.width * tile.height / 3

const area = r => Math.max(0, r.w) * Math.max(0, r.h)

// Tiles in one group, every Grid tile or every Lead thumbnail, draw their
// models at one scale: each frames the shortest room among them, centred in its
// own. A tile with no room frames the whole tile (null).
export function oneScale(tiles) {
  const shortest = new Map()
  for (const {group, room} of tiles) if (room) shortest.set(group, Math.min(shortest.get(group) ?? Infinity, room.h))
  return tiles.map(({group, room}) => {
    const h = room && shortest.get(group)
    return h > 0 && room.w > 0 ? {...room, y: room.y + (room.h - h) / 2, h} : null
  })
}

// How many whole lines of `line` px fit in `room` px, at most `max`. Half a pixel
// of rounding still fits a line.
export const wholeLines = (room, line, max = Infinity) =>
  Math.max(0, Math.min(max, Math.floor((room + .5) / line)))

// What a squeezed tile calls each contender: its backend when no other
// contender in the round shares it. Otherwise the label segments ("Backend ·
// Model · Effort", Catalog.label/3) where the backend's contenders differ, less
// the words they all start with, as long as each keeps one ("GPT-6.1 Sol" and
// "GPT-6.1 Terra" read "Sol" and "Terra"). Contenders with identical labels go
// by their letter in the round, which the server sends (Round.letter/1), so a
// tile and the Take tray agree even when a proposal before them has no tile.
export function shortNames(contenders) {
  const labels = contenders.map(c => (c.label || "").split(" · "))
  const names = labels.map(([backend, ...rest]) => {
    const peers = labels.filter(([other]) => other === backend)
    if (peers.length === 1) return backend
    return rest.map((segment, k) => {
      const values = peers.map(p => p[k + 1] || "")
      if (values.every(v => v === segment)) return ""
      const words = values.map(v => v.split(" "))
      let shared = 0
      while (words.every(w => w.length > shared + 1 && w[shared] === words[0][shared])) shared++
      return segment.split(" ").slice(shared).join(" ")
    }).filter(Boolean).join(" · ")
  })
  return names.map((name, i) =>
    name && names.indexOf(name) === names.lastIndexOf(name) ? name : contenders[i].letter)
}
