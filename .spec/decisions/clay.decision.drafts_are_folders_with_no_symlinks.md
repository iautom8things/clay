---
id: clay.decision.drafts_are_folders_with_no_symlinks
status: accepted
date: "2026-11-03"
affects:
  - clay.drafting_areas
  - clay.drafting_views
---

# A draft is a folder inside the project, with no symlink

## Context

Work sharing one scene and one set of files would collide, so labels alone can't keep versions apart. Every path, lock,
cache and broadcast Clay derives from a project comes from its `dir`. `Projects.scratch/3` builds a work folder by linking,
which is safe for a folder deleted a moment later and wrong for one that stays. `SafePath` refuses every symlink under the
root, `Retention.Files.walk/2` fails an owner's whole export on one, and `move_to_title/1` renames the folder, which breaks
absolute links. The largest project has 7,060 root files.

## Decision

A draft is `.clay/drafts/<id>/`, laid out like a project. A tool on it runs with
`%{project | id: nil, dir: draft_dir, slug: project.slug <> "__draft_" <> id, main: nil, title: name}`, so no tool has
per-call code. It starts empty or from objects pulled in, and takes nothing else from the root. It holds no symlink, and
`draft.json` holds no path. Every `.scad` in it is a copy. Only `.clay/media`, `frames`, `traces`, reference files and the plugin
run folders its objects name are hard links. Objects move only through `copy_objects`, which brings what they need and
changes nothing else.

## Consequences

Opening costs no OpenSCAD and under 0.1 s on any project, and a moved folder or a data export keeps working. A draft's manifests
stay on its own topic. Assembly also sends render start, completion and errors to the parent topic with the draft id, so the page
can refresh that draft when it is on screen. These messages never replace Main's scene or trigger auto-follow. Tool completion
through `Clay.MCP.DraftCalls` controls following and clears the working dot. A row written under a
draft's key would reach nobody, so `ask_user`, `render`, history, guide/laser exports and plugin runs refuse `draft`. As amended by
`clay.decision.draft_cues_reach_the_page`, export_print snapshots copied inputs
under parent .clay/out/drafts/ and writes only parent-keyed jobs and chat. It
never changes the source or Main and retains packages outside draft sweep. An agent's own `.scad` can't
`use` a root file until it's pulled or copied in. A manifest's URLs hold the draft's hash, so `Drafts.viewer_manifest/2` maps them to
`/files/<real id>/.clay/drafts/...`. Cache keys hold absolute paths, so a draft can't use main's renders as they stand, and each draft
keeps its own, capped at 500 MB per project and swept after 24 idle hours, on a Mac whose disk is at 98%.
