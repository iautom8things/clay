# Mixed Take source planning and confirmation

I1 registers source closure, I2 registers recoverable landing, and I3 registers
per-part confirmation, composed preview and saved chat/review provenance.
The subject stays draft until installed Local evidence exists.

```yaml spec-meta
id: agents.proposals_mixed_pick
kind: workflow
status: draft
summary: Explicit immutable part sources and dependency closure before mixed Take.
surface:
  - lib/clay_web/live/project/compare.ex
  - lib/clay_web/live/project/comparison.ex
  - lib/clay_web/live/project/parts.ex
  - assets/js/studio/mixed_take.js
  - lib/clay/proposals/mixed_pick.ex
  - lib/clay/proposals/pick_journal.ex
  - lib/clay/proposals.ex
  - lib/clay/proposals/mixed_plan.ex
  - lib/clay/workpad/drafts/copy.ex
decisions:
  - agents.decision.per_part_pick
  - agents.decision.proposals_are_hidden_projects
  - agents.decision.proposal_undo_uses_history_restore
```

```yaml spec-requirements
- id: agents.proposals_mixed_pick.verdict
  priority: must
  statement: "Partial/mixed picks must retain the parent agent and record no league win. Persist full part/source provenance in round, chat, review and saved eval while preserving old whole-pick decoding and snapshot independence. Whole Take retains its existing win and default-on switch behavior."
- id: agents.proposals_mixed_pick.selection
  priority: must
  statement: "The person must be able to choose independent base from A and latch from B. An immutable plan must map every displayed part to contender snapshot and transitive sources/includes/family, show required additions before Take and never silently take extra objects. Connected cut families remain indivisible when separation violates identity. Keyboard and phone must offer the same choices and composed preview."
- id: agents.proposals_mixed_pick.source_closure
  priority: must
  statement: "The planner must accept independent base from A and latch from B. An immutable plan must map every selected, required and retained Main object to its contender snapshot and transitive sources/includes/family, distinguish selected objects from required additions before Take and never silently take extra objects. Connected cut families must remain indivisible when separation violates identity. Planning and revalidation must write and render nothing."
- id: agents.proposals_mixed_pick.conflicts
  priority: must
  statement: "Different versions of a shared source/include, moved Main, removed parents, missing bytes, expired fork or stale round verdict must refuse before writes with named files/parts and actionable Rename in one contender. Equal common includes may share; automatic source surgery is forbidden. A round the person stopped or closed is not stale: per-part Take must plan it as whole Take takes it."
- id: agents.proposals_mixed_pick.atomic
  priority: must
  statement: "Accepted mixed Take must persist its pending round and plan identity before preparation, then stage and validate all closures in supervised work independent of the page. Recheck Main/round generation under the existing locks and journal every publication. Reconnecting views must observe pending work and its saved success or explicit recoverable failure. Recovery after each crash boundary must yield old Main or complete new Main, never half A/half B. Duplicate requests and two-tab races must commit once and preserve unrelated Main edits."
- id: agents.proposals_mixed_pick.relations
  priority: must
  statement: "The composed result must preserve valid relations and explicitly name dropped invalid cross-source joints. Full checks run as advice after the composed snapshot exists; neither unknown checks nor dropped relations may be hidden."
- id: agents.proposals_mixed_pick.backend_verdict
  priority: must
  statement: "Partial/mixed picks must retain the parent agent and record no league win. Persist full part/source provenance in round and saved eval while preserving old whole-pick decoding and snapshot independence. Whole Take retains its existing win and default-on switch behavior. Chat and review presentation use the verdict requirement."
- id: agents.proposals_mixed_pick.undo_repick
  priority: must
  statement: "Mixed landing must persist before/after identities and before_revision for one immediate Undo and subsequent replacement/repick. Reload, lost forks, prior Undo and later unrelated edits must retain conflict safety and honest verdict state."
- id: agents.proposals_mixed_pick.replace_main
  priority: must
  statement: "Per-part Take must show a part Main also changed since the baseline with its Collides with Main reason, and the person must not be able to choose it. Replace Main's version must first open a confirmation that names those parts and says Undo brings Main's version back. Only the parts it named may then be chosen. A part a choice brings in that Main also changed, such as a family member the contender left alone, must make Preview refuse with that reason and then get the same confirmation. The plan must record them, the saved verdict must name them, and every other collision must refuse before writes. Undo of that Take must restore Main's version. A colliding proposal's card must point to Choose sources by part while whole Take stays closed."
```

```yaml spec-scenarios
- id: agents.proposals_mixed_pick.scenario.selection
  given: ["Owned contenders change independent base and latch files or a shared source family."]
  when: ["The person chooses sources in Parts or the Take tray and previews the selection."]
  then:
    - "Keyboard and phone use the same labelled native choices without hover."
    - "The rendered composition and checks use the commit engine's prepared hashes."
    - "Required additions need confirmation; conflicts retain editable choices and leave Main unchanged."
  covers: [agents.proposals_mixed_pick.selection]
- id: agents.proposals_mixed_pick.scenario.verdict
  given: ["A partial or mixed Take has committed from the routed project page."]
  when: ["Chat and review reload, the person saves an eval, undoes and repicks."]
  then:
    - "Saved provenance names every source with no winner or agent switch."
    - "Undo restores before_revision and whole Take still records a win and agent switch."
  covers: [agents.proposals_mixed_pick.verdict]
- id: agents.proposals_mixed_pick.scenario.source_closure
  given: ["Owned contenders have an independent base and latch, shared source siblings, transitive includes, volumes, plugin sources, used fixtures and connected cut hosts."]
  when: ["The copy planner builds a mixed selection and revalidates its immutable snapshot."]
  then:
    - "Independent choices succeed with exact source/file provenance and retained Main identities."
    - "Shared source and family additions appear separately as required objects before any writes."
    - "Connected cut hosts and connector come from one contender snapshot."
  covers: [agents.proposals_mixed_pick.source_closure]
- id: agents.proposals_mixed_pick.scenario.conflicts
  given: ["A selection has conflicting shared bytes, missing dependencies, removed parents, expired forks or a changed Main or round verdict."]
  when: ["Planning or revalidation checks the actual owned input files through Drafts.Copy."]
  then:
    - "The named refusal leaves every Main and contender file hash unchanged."
    - "Conflicting shared files name the affected objects and offer Rename in one contender."
    - "Equal common includes share; a change that would affect a retained Main object refuses."
  covers: [agents.proposals_mixed_pick.conflicts]
- id: agents.proposals_mixed_pick.scenario.landing
  given: ["Independent base and latch contenders and unrelated Main edits."]
  when: ["Take commits, races, recovers at publication boundaries, and is undone and replaced."]
  then:
    - "Recovery preserves old Main or the complete new composition and one landing revision."
    - "Valid joints survive and dropped joints and advice remain in the stored verdict."
    - "The backend keeps the agent, records no league winner, and exports immutable provenance."
    - "Undo uses before_revision; replacement revalidates current Main and forks."
  covers:
    - agents.proposals_mixed_pick.atomic
    - agents.proposals_mixed_pick.relations
    - agents.proposals_mixed_pick.backend_verdict
    - agents.proposals_mixed_pick.undo_repick
- id: agents.proposals_mixed_pick.scenario.replace_main
  given: ["Main changed base after the round started, and both contenders changed base and latch."]
  when: ["The person opens Choose sources by part, confirms Replace Main's version, takes base from one contender and then presses Undo."]
  then:
    - "Before the confirmation, base reads Collides with Main with its reason and cannot be chosen, while latch can."
    - "The confirmation names base and says Undo brings it back."
    - "A stale or forged choice of a colliding part is refused by name and leaves Main unchanged."
    - "The Take lands the contender's base, the saved verdict names it as replaced, and Undo restores Main's base."
  covers: [agents.proposals_mixed_pick.replace_main]
- id: agents.proposals_mixed_pick.scenario.page_shutdown
  given: ["An accepted mixed Take is preparing or publishing its journaled files."]
  when: ["The page closes and a fresh routed view opens while the worker continues or is interrupted."]
  then:
    - "The pending round retains the accepted plan token before preparation starts."
    - "Page shutdown leaves the supervised worker running and the fresh view observes its saved mixed verdict."
    - "Worker interruption recovers the unchanged Main with a saved reason and a retry path."
  covers: [agents.proposals_mixed_pick.atomic]
- id: agents.proposals_mixed_pick.scenario.cached_league_undo
  given: ["Saved mixed and whole rounds already have their undo state resolved for the comparisons view."]
  when: ["Proposals.league/2 computes the model record with that undo cache."]
  then: ["Mixed verdicts remain excluded from whole-winner counts and cached undo entries produce the same league totals as uncached league/1."]
  covers: [agents.proposals_mixed_pick.verdict]
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - agents.proposals_mixed_pick.selection
    - agents.proposals_mixed_pick.verdict
    - agents.proposals_mixed_pick.source_closure
    - agents.proposals_mixed_pick.conflicts
    - agents.proposals_mixed_pick.atomic
    - agents.proposals_mixed_pick.relations
    - agents.proposals_mixed_pick.backend_verdict
    - agents.proposals_mixed_pick.undo_repick
    - agents.proposals_mixed_pick.replace_main
```

## Speed overhaul

`Proposals.league/2` adds an optional `undone_cache` map for `/comparisons` while
preserving `Proposals.league/1` and all mixed-pick verdict and league semantics.
