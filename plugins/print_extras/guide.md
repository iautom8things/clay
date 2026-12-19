**Use it for**
- AMS colours on part of a part: raised text or a logo in white on an orange lid, a red stripe, the surface the user selected in the viewer. A whole part in one colour needs no plugin: give the part its `color`.
- Fuzzy skin on a grip or a handle, or a whole part for a matte look.
- Per-part print settings: stronger walls and infill for a loaded bracket, ironing on a lid's top, a brim on a tall thin part. Settings for every part are the export's (4 walls, crosshatch, Arachne): don't repeat them here.
- Everything lands in the 3MF at `export_print`; the run itself only stores the part's entry, so it is quick and undoable like any run.
- Text or a logo that should stand out in relief: `emboss` first, then paint its raised faces here.

**Best practice**
- Paint raised or recessed features, not flat areas: paint follows whole triangles, and a flat face of a CAD part is two big triangles. Pick raised text with a `z` band above the face it stands on (`{"include": [{"z": [4.1, 6]}]}` when the lid's top is at z = 4) or a `normal`/`side` rule; for anything irregular ask the user to select it in the viewer (Select surface, then Send) and use `{"selection": "<id>"}`.
- Keep paint a few layers tall: tops, raised or sunk text, a band. Every layer that prints two colours costs a filament change and a purge, so a stripe up the side of an 86 mm handle took 400 changes and 13 h instead of 1 h (the run warns past 3 mm). For a tall area of another colour, make it its own part.
- Same material for paint as the part (the default): PLA paint on PETG bonds poorly.
- Each paint colour is one more filament slot. One AMS (and the A1 mini's AMS lite) holds 4; the export warns past that.
- Fuzzy skin: the default region (every side) sets Bambu's fuzzy skin on the outer walls only, so holes and the first layer stay smooth. Keep it off faces that slide or mate with another part: it moves the wall by up to half the thickness. A narrower region (a `z` band for a grip) paints just those faces.
- "Stronger": `strength: "strong"` (6 walls, 30% gyroid, 6 top, 5 bottom). "As strong as it gets": `max`. Walls add more strength than infill.
- Runs merge: settings, fuzzy skin and paint from earlier runs stay unless you change them. Paint for the same region replaces the old paint. `clear: true` starts over.

**Colors: paint by parts**
- On a figure or any organic model, paint whole parts of it (the head, a sleeve, a shoe) with a part rule: `{"part": {"at": [x, y, z]}}` is the natural part at that point on the surface, bounded by the model's creases, as the user's Colors mode picks it. `at` is a point on the part's surface in its own STL frame: read it off `look` and the part's bounding box.
- When the user has Clay open, propose rather than apply: `show_user {"color": {"object": "boy", "strokes": [{"color": "#f7e6de", "material": "pla", "part": {"at": [0.4, -11.8, 88.2]}}]}}` opens Colors with your strokes on the model, unapplied, so they check them, fix a stroke and apply. `{"erase": true, "part": ...}` takes paint off a part. A smaller part's stroke sits on top of a bigger one's in any order; equal parts go later over earlier.
- To apply yourself, `paint` takes the same entries with `region: {"include": [{"part": ...}]}`; `repaint: true` replaces the part's earlier part-rule paint instead of adding to it, and `repaint: true` with `paint: []` takes it all off. Paint from other rules stays under it. `paint` goes later over earlier: list bigger parts first, as Colors does.
- Name colours by catalog filament (PLA Basic Beige `#f7e6de`) so they print as a real spool, and keep a whole print to 4 filaments for one AMS.

**Params that matter**
- `paint`: `[{"color": "#ffffff", "region": {...}}]`; `material` only when the user names another filament.
- `fuzzy_skin`: `{"on": true}` for the whole part's outer walls; add `region` for part of it; `thickness` 0.3 mm is Bambu's default, 0.5 for a rougher grip; `{"on": false}` removes it.
- `strength`, then `settings` for anything specific: `wall_loops` (1 to 20), `sparse_infill_density` (0 to 100 %), `sparse_infill_pattern` (crosshatch, grid, gyroid, cubic, adaptivecubic, honeycomb, 3dhoneycomb, triangles, zig-zag, lightning), `top_shell_layers`, `bottom_shell_layers`, `brim_type` (auto_brim, outer_only, no_brim), `brim_width` (mm), `ironing_type` (no ironing, top, topmost, solid), `enable_support` ("0" or "1": the export turns tree supports on for any overhang it finds; "0" keeps them off a printed thread's flanks or a lithophane). A null value drops one.

**Caveats**
- Paint and painted fuzzy skin are face sets of the part's current mesh. When the part changes, run print_extras on it again (no params needed): regions follow the new shape, viewer selections can't and are dropped with a warning. The export also warns when a part changed since.
- A region that picks no faces is an error; one that picks a flat side of a box paints that whole side.
- Bambu only fuzzes walls, never tops or bottoms.

**After it runs**
- Look at the picture: each paint shows in its colour, painted fuzzy skin in a lighter tint of the part.
- `export_print` writes it into the 3MF and slices it; its text lists the filaments and each plate's filament changes. Tell the user how many filament slots the print needs.

**Seams: choose where the mark belongs**

Before exporting a decorative or organic part, use `look` from front, iso,
back and the angles people see in use. Read each half in its assembled pose,
then choose source-frame faces. A football's two halves can have different
assembly transforms even when both print flat-side-down. Prefer one narrow
rearward line away from the plaque and normal front viewing angle. On a faceted
part, a concave corner or sharp edge hides a start better than a smooth face.
Do not put blobs on sliding, socket, snap or mating contact faces.

`seam: {"position": "aligned", "note": "Rearward meridian away from the plaque.",
"enforce": {"include": [{"box": [[0, 0.15, -0.6], [40, 30, 0.6]]}],
"exclude": [{"box": [[0, 0, -2], [25, 6, 2]]},
            {"box": [[12, 0, -4], [20, 12, 4]]}]}}` is an example for a football
half whose long axis is X and dome is +Y. Inspect that part's dimensions and
preview before reusing the numbers. The thin Z band prefers the +X branch.
The excluded boxes leave the mating face and the 11 mm deep pin socket unpainted. Use a different region
when the geometry or frame differs. Regions pick whole triangles, so a band on
coarse triangles can be wider than the numbers suggest.

- `aligned` tries to align starts and can favor corners, but alone does not
  select the side you chose. Painted `enforce` faces prefer your narrow line.
- `back` chooses bed +Y after `print.rotate` and the export's packing rotation.
  It is not necessarily the assembled rear. Use painting when packing can turn it.
- `nearest` favors short travel and can wander between layers. `random` scatters
  starts over the wall, often making a smooth display part look rough.
- `avoid` discourages starts on its region. Prefer a narrow `enforce` corridor;
  blocking everything else did worse on the trophy. The regions must not overlap.
- Empty `enforce`/`avoid` means no paint. Leaving `seam` out keeps it;
  `seam: {"on": false}` clears only its plan. `clear: true` clears all extras.
- `note` is required and says where and why, plus unavoidable exceptions.
  The report calls this expected placement. Raised laces and separate islands
  have their own wall starts, and painting cannot make them all invisible.
- Scarf seams taper the extrusion across a join. `settings.seam_slope_type`
  takes `none`, `external` or `all`; Bambu's smart/material scarf settings also
  affect it. It can soften the mark but does not choose a hidden location.
  Avoid scarf joins on precision fit faces; do not turn them on without a reason.

The preview marks preferred faces green and avoided faces red, with front,
iso and back source views. Also look at the assembled front and rear with Clay's
`look`, since a source preview does not establish visibility in use. Export
writes per-object `seam_position` metadata and `paint_seam` on triangles;
source-face paint follows print rotation and packing. A stale mesh or missing
seam faces stops export. Run print_extras again after reshaping; a stale viewer
selection must be selected again. `printability` names the seam plan or its
absence. Give one short reason for the line in the agent's reply.

Pass object or selection IDs in seam regions, including nested `enforce` and
`avoid`. Clay resolves `inside`, `near` and `selection` references and checks
project containment, the selected object and its current STL hash. Do not
supply `file` or `stl` paths. Saved seam regions retain these IDs, so reruns use
fresh host resolution. A geometry edit that makes the preferred and avoided
regions overlap stops the run. Choose separate regions and inspect the new
preview before export.

Saved seam face archives must be regular files in the current project.
Symlinks in an archive or any parent directory stop export and preview reads.
If that check fails, rerun print_extras to create a fresh archive in the project.
