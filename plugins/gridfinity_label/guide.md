Use it for
- "labels for my M3, M4 and M5 nut bins", "label the screw bins", "a label for the hex keys". It draws gridfinity labels with gflabel, one mesh per physical label, with icons for the hardware catalog's screws, nuts, washers, inserts and magnets.
- Not for text on a part itself: emboss (plugins_search "emboss text") puts letters on any surface.

Best practice
- Pass catalog ids as icons and let the text default: {"icons": ["m3_nut"]} says "M3" beside a nut; {"icons": ["m3_shcs"], "text": "M3x8"} draws the hex drive and a socket head bolt 8 mm long. The length comes from the text (M3x8), else `length`, else the catalog's usual length. Wood screws say their inch length (#6×3/4").
- Leave two_color 1: the text is a print_extras colour volume, white on a dark label by default, so export_print prints it from a second AMS slot. With one colour loaded it still reads as raised text.
- Pick the style the user's bins take. pred is the common one (labels that slide into Pred's bins and kennetek bins with label slots). Clay's own gridfinity_bin has no label slot: for those, plain labels glued or taped to the front.
- One label per bin: keep divisions 1. Use divisions 2 or 3 with a wider label (width 2) for a bin split into compartments.

Params that matter
- labels: [{"text", "icons", "length"}]. Icons: catalog ids (m3_shcs, m3_button, m3_flat, wood6_flat, m3_nut, m3_washer, m3_insert, magnet_6x3), tools (hex_key, torx_key, phillips, screwdriver), or raw gflabel fragments such as {nut}, {washer}, {bolt(10, countersunk)}, {head(torx)}, {magnet}, {qr(https://...)}.
- style: pred (default, 37.8 x 11.5 mm per unit), predbox (4 to 7 units, 5 by default), tailorbox (5 units), modern (3 to 8 units, 4 by default), cullenect (36 x 11 mm per unit), plain (a flat 12 mm tag).
- width: units; 0 is the style's usual width.
- text_color, base_color: #rrggbb.

Caveats
- Long text shrinks to fit the label; more than about 10 characters beside an icon gets small. Use "\n" for a second line.
- gflabel can't draw some icon and text pairs on one line (a wood screw's tapping tip beside its size); the plugin then puts the words under the icon on its own.
- The first run installs gflabel and build123d (about 600 MB, under a minute); later runs take a few seconds.

After it runs
- Look at the picture, then export_print: the labels print flat, top up, about 10 minutes each; the export adds the text colour's AMS slot. Tell the user which bin each label is for, in order.
