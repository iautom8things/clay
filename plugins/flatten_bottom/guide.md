Use it for
- Phone scans, photogrammetry meshes, or imported STLs with uneven or rocky bases that don't sit flat on the build plate.
- Trimming a small slice off the bottom so the part gets strong first-layer bed adhesion on Z = 0.

Best practice
- Leave `cut_mm` at 0 (auto) first; it stops as soon as a solid flat base section is exposed.
- Pass an explicit `cut_mm` (for example 2.0) when a scan has a taller ragged skirt to remove.

Params that matter
- `cut_mm`: height in mm to slice off from the lowest point. 0 auto-detects the flat section.

After it runs
- Check the underside and bed contact in Printability.
