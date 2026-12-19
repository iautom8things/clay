Use it for
- "make it fit the A1 mini", "shrink it", "scale it down to fit": decor, figures, trophies, scans and other models where exact size doesn't matter.
- Not for functional parts. A part that has to keep its size (it holds a tool, takes screws, mates with another part) gets split to fit instead: plugins_search "split to fit". Ask the user with ask_user when it isn't clear which they want.

Best practice
- Pass the printer the user named; A1 mini when they say "the small printer" or "the family printer", X1C otherwise.
- The default 2 mm margin keeps the model off the bed's edge and the purge area. Leave it.
- It shrinks evenly about the middle of the model's footprint and keeps its floor, so it stays where it was in the scene.

Params that matter
- printer: x1c (244 x 244 x 250 mm usable) or a1mini (168 x 168 x 180 mm usable).
- margin: room per side, in mm.

Caveats
- Everything shrinks by the same factor: thin walls, text and pegs get thinner. Below 50% it warns.
- A part with hardware in its holes is refused: the holes would shrink too. So is a part with a hole Clay carves (a volume).
- It never turns the model; a long model that would fit lying diagonally still shrinks.

After it runs
- Look at the picture, then run printability on it. Tell the user the new size in the reply.
