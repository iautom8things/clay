---
id: clay.decision.print_delivery
status: accepted
date: "2026-11-07"
affects:
  - clay.print_flow
  - clay.print_export
  - clay.ui_feedback
  - clay.studio_composition
  - clay.print_flow.two_presses
  - clay.print_flow.ios_save
  - clay.print_flow.errors
  - clay.studio_shell
  - clay.connector_printing
---

# Deliver the selected print package in two presses

## Context

Print stopped after laying out plates and asked for another export action.
Separate download and Mac open actions competed with each other. An early
press could not express the person's intent to save the eventual file.

## Decision

Opening Print starts layout and continues to the shared export job. Reuse
current packages. After a plate edit, require an explicit Slice and download.
One primary action delivers the selected package or arms its delivery. Mac
browsers can choose Open in Bambu Studio when the server also supports it.
The delivery hook reports browser platform, user agent and touch points at mount.
The server hides Open until that report identifies a Mac, excludes iPhone and
iPad including desktop mode, and refuses Open events from all other clients.
iOS gets a ready Save link that supplies its required gesture. Report actual stages without invented slice percentages.

Group actual Render, Orient, Lay out and Slice states, the plate summary and
delivery near the top. Keep delivery and the ready Save action in normal flow.
Start advice as one quiet closed disclosure with its count. Keep physical
refusals and operational errors visible outside it. Source, printer, plates
and Arrange follow the delivery group. Advice rows with an object ID
frame that object. Parts/STLs, filament, BOM, MakerWorld and guide remain
reachable. Retry a package through Export.again inside the cancellable job,
retaining source, replacement identity and all existing validation. Keep
operational errors and verified STL recovery separate from physical refusals.

## Consequences

A desktop early press can finish without another confirmation. iOS requires
its final Save gesture. No download may substitute latest-full for a selected
package. Real iPhone saving and Mac application opening need operator evidence;
headless browser checks prove the web flow and downloaded byte identity only.
