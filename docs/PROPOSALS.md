# Comparing agents

Compare sends one request to two to four agents at once and lets you pick the
result you like best. This document covers how Compare copies a project, runs
the contenders, measures and checks their work, and lands a pick in Main. It is
for contributors who work on Compare and for anyone who wants to know exactly
what a pick changes.

Compare runs one request on two to four independent hidden projects under
`.clay/proposals/<round>/<letter>/`. Each has its own chat, drafts, MCP token,
History and conversation. The normal project route opens a proposal for follow-up.
Listings and workspace import omit proposal projects. Compare is disabled in
hosted Clay and the packaged Clay Local release.

`Clay.Proposals.start/4` saves a "Before comparing" History revision, recorded in
`round.baseline["revision"]`. It clones Main, dependencies, rendered meshes, media,
scan sidecars, plugin runs, and visible root files, including measurements and
reference folders. It excludes drafts, History, other rounds and export/build
folders. APFS clones fall back to copies. Absolute source paths are rewritten.
The child flag lives in Postgres, outside files an agent can edit. Before copying,
Compare resolves each omitted model or effort from the parent's effective CLI
choice. Default lineup entries show those resolved choices before starting.
The proposal records those values and its protected agent_settings pass
them explicitly, so the agent kept after a pick runs the choices that were compared. Starting runs
unlinked from the page, so closing it does not abandon half-copied projects. It
waits up to 30 seconds for Main's render lock. The `:clay` application setting
`:proposal_render_wait_ms` overrides that wait in milliseconds. If the wait expires,
starting returns plain words without creating a round or proposals. Once Main's
render finishes, retrying starts one round normally. The deadline bounds the lock
wait, not the copying after Clay acquires the lock.

Contenders post assumptions and build a complete proposal in drafts, then copy
into their own Main. Claude blocks file-tool writes outside the fork. Shells use
a private temporary folder and project-bound permissions. Proposal tools refuse
changes to saved shop measurements, which would affect the parent and other projects.

Codex app-server proposals disable hooks, plugins, Apps and notify commands,
then disable every MCP server except Clay before opening their thread.
They retain the named filesystem profile and private temp folder. App-server
still loads user config and execpolicy rules; its stable CLI has no equivalent
to exec's ignore-config and ignore-rules flags.

At most eight proposal turns run across all rounds. Further requests wait in the
agent's message queue. Stopping one keeps its files and leaves siblings running.
Agent processes do not restart automatically. Startup marks interrupted turns
failed and admits only contenders that have never started. A queued follow-up
cannot survive a restart in memory. Its card asks the person to send it again. Draft renders
run inline in three shared slots. Proposals can use two slots, leaving one for
ordinary projects. Main renders run inline without a draft slot.

Measurements come from saved chat and usage. The first measurement is saved before
a queued follow-up can start. Follow-ups refresh the card's latest turn, while `metrics["first_run"]` preserves the original time, cost, tokens and tool
count and end state for the league. Both measurements retain the reported payer
and latest plan window, plus the pricing source. Only completed first runs enter its medians.
A pick records the final measurements of turns it stops. Later turns keep the
comparison measurements fixed, while refreshing the copy's activity timestamp. Unchanged
Main is not pickable and receives no checks. Questions and uncopied drafts remain
visible as outcomes. Generic checks reuse `Clay.Eval.Score`, including saved print
rotations and alternative faces. Printability skips laser parts. Checks use their
own two-job queue, shared with initial proposal renders, outside the agent process. Missing or timed-out results are
unknown. Startup reschedules checks lost during a restart.

The board counts only proposals with finished parts and recorded Main changes as
ready. Finished proposals that cannot be picked name their uncopied drafts, report
no change, or explain that Main changes are not confirmed yet. Chat rows name the
model and effort. Chips keep effort when two proposals share a provider and model.
Setup links open a separate tab so the request and photos stay in Clay.

The board, pick confirmation and Comparisons put tokens and the reported plan
window first for plan turns, with a visible API equivalent dollar figure rounded
to cents. The closed API-equivalent estimate, not billed disclosure keeps the
precise figure and its pricing source. API-key, Clay and Claude extra-usage payers
keep dollars primary. An older
measurement with no payer shows tokens and an API equivalent without
claiming billing or a plan. Missing prices show tokens without inventing dollars.
Missing plan windows name the known plan without a
percentage. Round totals and model medians separate providers and payers. The
model record keeps each group's pricing sources and shows the latest reported window, never a median
percentage. Partial totals say recorded so far while agents are working, then
recorded; other usage not measured when every proposal has finished.

Closing a busy Compare or Pick sheet hides it while the operation continues. A later
failure appears on the board or in a toast, and the sheet can reopen for another try.
A proposal's own page never offers its parent's proposal chips.

Take opens a tray with the proposal's added, changed and removed objects since the
comparison baseline. Sources and dependencies expand below them. Named uncopied
drafts stay outside Main. The tray rereads files on confirmation and asks for
another confirmation if its preview changed. Keep talking to the chosen agent is
on by default. Only a committed pick closes the tray, returns to Main and plays
the settling fade. Failure keeps the tray available and shows the engine's reason.

Picking compares the baseline, current Main and proposal by portable object hashes.
It copies changes and removals through `Drafts.Copy`, preserves unrelated Main edits,
and refuses collisions or an incomplete copy plan before changing Main or History.
`pick_async/4` claims the round and runs unlinked from its caller. PubSub reports
committed `picking`, `picked` and `failed` states. A journal keeps old and new bytes
until the verdict commits. Recovery completes a fully copied pick or restores every
affected file before requests are served. The stored `before_revision` makes Undo
work even when Main was empty. Undo restores files and leaves the agent choice and
verdict. Picking another proposal restores the saved base and applies the
replacement as one new revision. Undo restores the design
immediately before that replacement. While the previous pick remains in Main,
a later edit refuses replacement and names the changed object. After Undo,
picking again keeps unrelated new Main parts and edits through the ordinary merge.
Those edits become part of the saved base, so later replacements keep them too.
A collision still refuses without changing Main. Picking again overwrites the
round's verdict; the league counts its latest pick.

The default pick switches backend and model settings. `switch_agent: false` keeps
the parent's choice. An existing conversation for that backend always stays. When
none exists, Codex can carry its conversation id and Claude copies its session file
into the parent's encoded folder. Claude keys that folder from the physical
path, including macOS directory aliases. A carried conversation leaves the proposal to
avoid two projects appending to it. When carry fails, the next fresh turn gets a
one-shot note describing the picked design.

Seven inactive days later the sweep removes losing fork folders and project records.
It retains running or queued contenders and the current winner, including its chat,
sheets and pictures. Requests, verdicts and measurements stay in Postgres.

Save as eval must use the recorded baseline revision, not current Main or an edited
proposal. History keeps 100 revisions, so conversion must refuse a pruned baseline.
Scenario setup paths outside the repository must be absolute.

The verdict remains recorded after Undo, but the row and saved board say
Pick undone and remove their Undo action. A new confirmation acknowledges the
Undo instead of describing an active pick as being replaced. Redo restores the
active wording. History records the restore target and time, so an edit after
Undo does not make the old pick appear active again. If the next proposal leaves
that edited part alone, the pick preserves it. A collision names the part and
does not tell someone who already undid the pick to undo it again.

### Live contender progress

The authorized parent subscribes to each open round contender's studio journal,
including its draft feeds. Each subscription has its own acknowledged cursor.
Round close, pick, ownership revocation and page exit remove those subscriptions.
Cue pages retain the contender project ID and draft feed ID. The parent receives
working geometry before it is copied into the contender's Main.

Activity, narration, questions, pictures and reported usage update card projections
from events. Initial hydration reads saved chat once. Activity does not schedule
`comparison_tick` or reread contender chat. Live usage emits at most once every
five seconds per turn. Saved terminal usage remains independent of this cadence
and preserves the reported payer, plan window and pricing source.

Eight contender turns may run. The monitored draft-render scheduler admits at
most three calls globally and at most two from contenders. Waiting cards show
actual scheduler order. An ordinary draft can use the reserved third slot while
contenders wait. A caller crash releases its slot; sibling work continues. Calls
waiting ten minutes return the existing nothing-ran error, with a warning after
sixty seconds. Main and the existing slot-free read tools keep their behavior.

A successful copy into a contender's Main invalidates its previous copy checks.
Copies debounce for 300 ms. Fit and mechanics checks run without print rotations
or full evaluation scoring, in the existing queue of two. Results must match both
the latest copy generation and current input hashes. Timeouts remain unknown.
Full `Clay.Eval.Score` runs only after a contender finishes. First-run measurements
remain immutable and continue to supply league medians.

### Mixed Take planning

`Clay.Proposals.MixedPlan.build(main, round, choices)` prepares a partial or mixed
Take from a freshly loaded round. `choices` maps object IDs to contender IDs.
For example, `%{"base" => a.id, "latch" => b.id}` takes independent sources from
A and B. Naming a baseline object absent from the chosen contender selects its
deletion. An object absent from both the baseline and contender refuses.

The returned plan separates `selected` IDs from `required` additions. Its `parts`
map records each object's contender, immutable snapshot, source fields and hashes
of all transitive inputs. Retained Main objects use `contender: :main`.
`deletions` retains source provenance too. `sources` holds the actual Drafts.Copy
plans, including raw input bytes and joints. `files` deduplicates portable bytes
by project-relative path and records every contributing object and snapshot.
Portable bytes normalize absolute project includes through the existing copy
planner. They are planned inputs, not a published Main package.

Shared source siblings, changed dependency users, volumes, hardware, plugin
sources/runs, outputs sharing a plugin source and used fixtures appear as required
additions. Connected cut hosts
and their connector must come from one contender snapshot. Different bytes for
the same file refuse with its name, affected parts and Rename in one contender.
Equal common includes may share. A planned write that would change an unselected
Main object refuses. Missing parents, missing bytes, expired or busy forks,
colliding Main edits and split connected families also refuse without writes.
Unrelated Main edits made before the first preview remain in the plan.

The caller must show the exact selected and required objects before confirmation.
It must reload the round and call `MixedPlan.revalidate(main, current_round, plan)`
under its commit locks. Main movement after preview, source changes and stale
round verdicts invalidate the plan. The planner writes and renders nothing and
starts no turns. It trusts the caller's freshly loaded round and its authorized
Main, as the existing whole-pick engine does.

The planner covers source selection only. Keyboard and phone choices and the
composed preview belong to the UI. The planner alone does not land parts or
record a verdict.

`Proposals.preview_mixed(main, round_id, choices)` plans a first Take or a safe
replacement. Pass that exact plan to `Proposals.pick_mixed/4`, including
`confirmed_required: plan.required` after showing the additions. A stale preview,
changed fork, unconfirmed addition or edited accepted result refuses. After Undo,
planning uses the original round baseline and preserves unrelated accepted edits.

The engine composes and renders an owned scratch scene, then runs full checks as
advice against that composition. It stores failed or unknown advice and names
each dropped invalid joint. Valid joints stay, including valid cross-source
joints. Under the History, render and scene locks it rechecks Main and the round,
claims one transaction and journals all input writes before publishing the scene.
Restart recovery restores every old input or finishes the complete new result.
History records one landing revision and its `before_revision`; recovery reuses
an already saved landing revision. Replacement restores omitted prior choices
from the saved baseline. Missing forks refuse, while recovery of an already
published journal does not need those forks.

`pick_data.kind` is `partial` or `mixed`; `picked_proposal_id` stays nil. The
record keeps choices, immutable per-part snapshots/input hashes, selected
source metadata, before/after identities, named joint notices and advice. The
parent agent stays and no league win is recorded. Saved evals retain this mapping
in `metadata.verdict` and keep independent setup inputs. Older whole-pick records
and evals continue to load. Chat and review wording and the confirmation UI sit
outside the engine.
