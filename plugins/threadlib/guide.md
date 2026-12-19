Use it for
- Threads named by a standard, so you never look up a diameter or pitch: G (BSPP) pipe threads G1/16 to G6 (garden taps and hose fittings in Europe are G3/4 and G1/2), "GHT" for US garden hoses, hose bibs and spigots (3/4-11.5 NH, ASME B1.20.7), metric coarse and fine M0.25 to M600 ("M8", "M8x1"), UNC, UNF, UNEF and the UN series ("UNC-1/4" is the 1/4-20 tripod screw, "UNC-3/8" the 3/8-16 tripod head mount), PCO-1881 and PCO-1810 bottle necks, RMS microscope threads.
- GHT and G3/4 are both about 27 mm but don't mate: GHT is 11.5 TPI with a 60° form, G3/4 is 14 TPI with 55°. Ask where the user lives when a hose fitting's country isn't clear.
- Nearby: tapered NPT pipe threads (US plumbing; NPS is their straight cousin and doesn't seal the same way) are BOSL2's npt_threaded_rod. A catalog screw into a part is add_hardware with the `thread` hole. Plain metric threads with BOSL2's $slop are bosl2's threaded_rod.

Best practice
- include <threadlib/threadlib.scad>, then:
  - bolt("G1/2", turns = 6): a male thread on its core. Add the body (a hex, a barb) below it.
  - nut("G1/2", turns = 6, Douter = 30): a female thread in a ring.
  - tap("G1/2", turns = 6): the cutter for a threaded hole; difference() it from the part, poking 0.01 mm out of each face.
  - thread("G1/2-ext", turns = 6) or "-int": the thread alone; thread_specs("G1/2-ext") gives [pitch, radius, support diameter, profile].
- turns = ceil(length / pitch) + 1. The pitch is thread_specs(...)[0].
- Pass fn = 72 (it defaults to 120): plenty for printing, and half the triangles.
- Threads print best with their axis vertical. A fitting that must seal against a metal part needs PTFE tape or an O-ring face; a printed BSPP thread doesn't seal by itself. A GHT fitting seals with the rubber washer inside the female coupling pressing on the male's end face: keep that end flat and its bore 12 mm or less, so the washer has a ring to press on.
- threadlib's sizes follow the standards' tolerances (the middle of the metric pitch-diameter range, UN class 2, BSPP class A): made for a printed part meeting a metal one. Printed male into printed female may bind: print a short test ring first.

Params that matter
- The designator string, exactly as listed above ("G1 1/4" has a space; "M8" means coarse, "M8x1" fine).
- turns, and Douter for a nut.

Caveats
- An unknown designator stops the render with "Designator: 'X' not found".
- printability flags a vertical thread's lower flanks as overhangs (60° for metric, 62.5° for G threads). They print fine without support; say so instead of adding any.
- GHT is Clay's addition to THREAD_TABLE.scad (threadlib has no hose threads): the external thread runs from the standard's max minor to its mean major, the internal one from its min major to its mean minor, both through the mean pitch diameter.
- Clay ships its own thread_profile.scad (straight_thread, one polyhedron) in place of the original and its two helper libraries, which carry no licence. It makes the same mesh: a G1/2 bolt and nut compared triangle for triangle and volume for volume, in half the time.

Measured on Clay's OpenSCAD 2026.09.29, manifold, median of 3 (s, triangles; all closed and manifold):

| idiom | s | triangles |
|---|---|---|
| G1/2 to 13 mm hose barb adapter | 0.15 | 6,828 |
| 40 mm plate with a G1/2 tapped hole | 0.16 | 6,030 |
| M24 nut, 40 mm across | 0.17 | 7,484 |
| 1/4-20 (UNC-1/4) stub, 8 turns | 0.17 | 7,204 |
| US garden hose (GHT) to 13 mm barb adapter | 0.16 | 6,266 |

After it runs
- render, then look with a section through the thread.
- printability: the thread's axis vertical, and no flat shoulder hanging over air (chamfer it 45°, as the adapter's hex).
- Tell the user which standard it follows ("G1/2, BSPP, parallel: seal with tape or a washer"; "GHT, US garden hose: the washer in the female seals on the male's end, not the thread").
