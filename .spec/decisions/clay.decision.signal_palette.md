---
id: clay.decision.signal_palette
status: accepted
date: "2026-11-07"
affects:
  - clay.studio_shell.palette
---

# Signal colors preserve design intent

## Context

Interface colors and saved design colors have different responsibilities.
The old theme duplicated dark tokens and converted viewer colors twice.

## Decision

Use Signal semantic tokens with tide blue for the person, violet for the agent
and cyan only for live state. Keep one light block and one resolved dark block.
Resolve System/Light/Dark in the shell and update open panels, browser chrome,
viewer materials and lighting live. Keep legacy Kiln aliases during migration.
Only substitute presentation role defaults. Preserve stored scene colors,
explicit paint and filament values through save and export. Legacy serialized
role defaults retain their existing interpretation; arbitrary saved colors win.

## Consequences

B3 amends DESIGN and executes contrast and saved/exported color checks.
Theme changes cannot rewrite design intent. Body text needs 4.5:1 contrast on
worst-case glass and meaningful outlines need 3:1. Field borders use the stronger
Signal text tone to meet that glass budget. Future stage work reuses these tokens.
