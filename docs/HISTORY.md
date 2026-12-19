# History: every version of a design, one tap from restore

This document describes Clay's revision history. It covers what a revision
holds, when Clay saves one, and how restore, undo and redo work through the
Elixir API, the MCP tools and the phone UI. It is for contributors and for
anyone who wants to know what Undo brings back.

The contract for revisions. If code and this file disagree, fix one of them in
the same change.

## What a revision is

A folder `.clay/history/<n>/`, where `n` counts up from 1 (zero-padded to 4
digits: `0001`). It holds:

- copies of every `*.scad` file in the project root
- on local turns, main's object sources, includes and literal imports, stored under `inputs/` with their project-relative paths
- `.clay/scene.json`, when there is one, saved as `scene.json`
- `.clay/guide.json`, the assembly guide's editable steps (docs/ASSEMBLY.md 5), when there is one, saved as `guide.json`
- `thumb.png`: a copy of `.clay/out/views.png` when it shows these files, that
  is, when it was drawn after every saved file and every rendered object's STL
  (`.clay/out/objects/*.stl`) last changed. mtimes are whole seconds, so the
  same second doesn't count as after. A fit check or a cached render rewrites
  the manifest but no STL, so neither makes the picture stale. Otherwise the
  revision starts without one, and a background task draws it: while the
  files still match the revision, it renders what changed and draws
  `views.png`; once they've moved on (the edit a "Before edits" revision is
  taken for lands at once), it renders the revision's own files in a scratch
  copy of the project. (The agent's tools render without drawing `views.png`,
  so after a turn it's usually behind.) A project that never rendered gets no
  thumbnail.
- `meta.json`:
  `{"n", "at" (ISO 8601), "label", "source": "agent"|"user"|"restore", "files": [...], "hash"}`.
  `files` are project-relative: `"holder.scad"`, `".clay/scene.json"`.

`hash` is the sha256 of the copied files' names and contents. A checkpoint
whose hash equals the latest revision's is skipped, so repeated checkpoints
cost nothing. Clay keeps the newest 100 revisions and deletes older ones;
numbers keep counting up.

Every label is one line of at most 80 characters. A blank one becomes "Agent
turn", "Saved from the phone" or "Before a restore".

## When revisions are made

- `source: "agent"`: when an agent turn finishes and changed anything, that
  is, when the root `*.scad` files, main's referenced inputs or the scene differ from when the turn
  started (`fingerprint/1` then and now). Comparing with the latest revision
  isn't enough: after a restore, that one holds the state the restore
  replaced. The label is the first sentence of the agent's last reply, at
  most 80 characters, or of its first reply when the turn called `ask_user`,
  since the last one then explains the question. Also `history` with `save`,
  labelled as the agent says, like the user's "Save version".
- `source: "user"`: when the user taps "Save version" (label typed, or
  "Saved from the phone"). Also before a scene edit from the Objects panel,
  but at most once per 5 minutes of editing, labelled "Before edits
  (<time>)", the time on the editor's clock.
- `source: "restore"`: automatically, just before a restore, labelled "Before
  restoring #<n>", so a restore can always be undone.

## Elixir API (`Clay.History`)

- `checkpoint(project, label, source)`: returns `{:ok, meta}` (with `"thumb_url"`, as in `list`), `:unchanged` or `{:error, msg}`
- `list(project)`: newest first, as maps from meta.json plus `"thumb_url"` (nil when no thumbnail)
- `get(project, n)` :: meta | nil. `n` is a number, or a string such as `"12"` or `"#12"`.
- `restore(project, n)`: checkpoints the current state (source "restore"), copies the revision's files back, removes project-root `*.scad` files the revision doesn't have and `.clay/scene.json` and `.clay/guide.json` when the revision has none (they're safe in the "before" checkpoint), then renders. Returns `{:ok, meta}` of revision `n` plus `"before"`, the number of the revision holding the state it replaced (what "Undo" restores; when nothing had changed since the latest revision, that one), and `"render_error"` when the restored files don't render. `{:error, msg}` when nothing was restored.
- `diff(project, n)` :: text. A unified diff from the revision's files (`-` lines, `--- #12/holder.scad`) to the current ones (`+` lines, `+++ now/holder.scad`), for the agent.
- `first_sentence(reply)`: the label of an agent revision.
- `fingerprint(project)`: the `hash` a revision of the current files would
  get; equal fingerprints mean nothing a revision saves has changed.

Broadcast `{:history, :changed}` on the project topic after a checkpoint or a
restore.

## MCP tools

- `history`: the list, one line each (`#12 · 14:03 · agent · Added a lock tongue`).
  `save: "<label>"` saves the current state now instead, as the user's "Save version"
  does, and says when nothing changed.
- `restore(n)`: restores and returns the new look image.
- `diff(n)`: returns `Clay.History.diff/2`.

## Phone UI

The ⋮ menu gets a "History" item that opens a sheet:

- newest first, each row with a thumbnail, the label, the relative time and a
  source badge
- tapping a row shows the big thumbnail and a "Restore this version" button,
  with a confirmation
- a "Save version" button at the top
- after a restore, a toast says "Restored #n. Undo" (which restores the
  "before" revision); after an undo it says "Undone, back to #n." with its own
  Redo when History kept the state that Undo replaced

The "Before edits" revision is taken when an edit from the phone starts: the
Objects panel, a Tune slider, the viewer's Move gizmo, or adding objects (the
Add sheet, traced tools, a template). A new one waits 5 minutes after the last,
per open page, and a restore resets that wait.

Nothing in `.clay/workpad/` or `.clay/drafts/` belongs to a revision. A turn of only looks or changes inside drafts saves no version. Copying objects into main is an agent edit: the turn's revision saves the resulting main design, with one revision for all copies in that turn. A copy adds no separate revision. Undo restores the state before the turn and leaves open drafts alone.

At turn start, Clay keeps Main's revision inputs and their hash in the agent process. When the turn changes Main, Clay saves those inputs as a hidden "Before this turn" revision unless the latest revision already holds them, then saves the agent revision. Allowance pauses use the same path. The first landing therefore has Undo too. Seen ignores these late baseline revisions when identifying user restores, while real Undo and History restores still count. A baseline draws its thumbnail from its saved files rather than reusing the current views.png. A turn that changes only drafts saves neither revision. A process crash loses the pending baseline, as it loses the end-of-turn revision.

An object first added by a draft can be copied again after Undo removes it, and its reminder must not ask for an impossible pull. A removal through a copy retires that object's pulled and clean records, so the same draft can add it again. An object originally pulled from Main still refuses if Main deleted or changed it.

Local revisions include the sources and includes main reads, including meshes and source files in subfolders. Unrelated files and drafts stay outside the revision. Unchanged inputs can share bytes with an earlier immutable local revision, never with an editable project file. A scratch thumbnail creates real folders for saved nested inputs and links only their untouched neighbours, so restoring a thumbnail cannot write through into the live project. Hosted revisions retain their existing file coverage and separate file copies. Old revisions retain their original file coverage.

After Undo, the toast offers Redo when History returned the replaced state. Redo uses the existing restore path, and its toast can offer Undo again.

The last successful restore records its revision and time in `.clay/history/restored.json`.
`History.restored_to?/3` checks that record against a revision and an earlier
action time. Later design edits and checkpoints leave it intact; another
restore replaces it. Compare uses it to recognize Undo after someone edits a
part the earlier proposal changed. The record is separate from revision inputs
and does not change a design fingerprint.
