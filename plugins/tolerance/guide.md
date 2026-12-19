Use it for
- "print a tolerance test", "calibrate my fits", "my pegs are too tight", "what clearance should I use": mode make adds the coupon to the project.
- "the peg slides into .15", "the 0.3 hinge turns": mode record saves those readings for that printer and material. Every part then uses them: clay_holes widens catalog holes by hole, clay_fit("slip"/"press"/"free"/"slop") returns them, and check_assembly judges press fits by press.
- One part that came out tight is not a reason to run it: change that part. Run it once per printer and filament, and again after a nozzle or filament brand change.

Best practice
- make with the user's printer and material (ask if you don't know: X1C or A1 mini; PLA, PETG or ABS). Print it as is: the pieces lie flat, need no support, share one colour and carry print.test (the checks skip them).
- The whole coupon is about an hour on the X1C (19 g of PLA); alone, the holes and peg take 30 minutes, the hinges 20, the thread and bolt 20 (the printer's start included). When the user needs one fit, make just that piece with pieces: ["holes"] for slip, press and hole, ["hinges"] for free, ["thread"] for slop.
- Export with export_print and the same printer and filament as the parts it is for.
- Read it with the user, one reading at a time, with ask_user. Options are the labels (0, .05, .10, .15, .20, .25, .30, .40); give a look close-up of the piece as the picture (look with "center" on tolerance_holes, "size" 40).
- The pieces and what each reading means (every label is mm per side):
  - tolerance_holes and tolerance_pegs. slip: the tightest upright hole the peg slides into and out of by hand. press: the tightest upright hole the peg can be pressed into (thumb, vise or a light tap) without cracking the plate. The holes through the wall are the same ladder lying down, printed as teardrops the way Clay cuts horizontal holes; if they read tighter than the upright ones, say so in note.
  - hole: try a real steel 6 mm dowel or a 6 mm drill shank in the upright holes and record its label as steel. Clay works out hole, the mm added to every catalog hole's diameter, so dowels and screws fit as the catalog intends. Give hole directly only when the user already knows the delta.
  - tolerance_hinges. free: break each hinge loose (bend it firmly once), then the tightest that turns freely. If only 0.4 turns, free is 0.4.
  - tolerance_thread and tolerance_bolt (M8, needs the bosl2 plugin). slop: the tightest hole the bolt turns into by hand.
- Record what the user has; values left out keep what is saved. Add their words in note.

Params that matter
- make: printer, material, pieces. nominal only when the user wants another peg size (a steel dowel reading needs 3, 4, 5 or 6 mm).
- record: printer and material of the print, and any of slip, press, free, slop, steel, hole, note.

Caveats
- A fit belongs to one printer and one material. Parts carry no printer: a part uses the fit of its print.material on the default printer (Clay.Settings), so measure the printer you print on most.
- Readings by feel vary a little; when the user is between two holes, take the looser.
- Recorded values change renders: the next render re-cuts every part that calls clay_holes or clay_fit, and every pocket around a fixture at the default 0.4 clearance (it moves with slip). Tell the user their parts will shift by the delta. Users can also record slip and press themselves at /fit.
- The thread sample is left out, with a warning, when the bosl2 plugin isn't installed.

After it runs
- make: look at the picture, then export_print it with print.test pieces on their own plate. Ask the user to print it and tell you what fits.
- record: say what was saved (the plugin_run text names it). Re-render and, if the project has hardware, run check_assembly: holes and press fits now use the measured numbers.
