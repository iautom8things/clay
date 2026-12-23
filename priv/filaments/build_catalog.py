"""Writes bambu_colors.json, the filament colours the colour picker offers, from Bambu Studio.

Bambu Studio ships every Bambu filament colour in profiles/BBL/filament/filaments_color_codes.json.
Clay Local in Docker has no Bambu Studio, so the lines Clay prints with (export3mf.FILAMENT_LINES) are
copied here: single colours only, in Bambu's own order, keyed by Clay's material id so a picked
swatch carries its line (PLA Basic Jade White and PLA Matte Ivory White are both #FFFFFF).

Run from anywhere after a Bambu Studio update:
    python3 priv/filaments/build_catalog.py [path/to/filaments_color_codes.json]
"""

import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
SOURCE = Path("/Applications/BambuStudio.app/Contents/Resources/profiles/BBL/filament/filaments_color_codes.json")
# Clay's material id -> Bambu's line name, as py/src/clay_py/export3mf.py FILAMENT_LINES has them.
LINES = {"pla": "PLA Basic", "pla_matte": "PLA Matte", "petg": "PETG HF", "abs": "ABS"}


def main():
    source = Path(sys.argv[1]) if len(sys.argv) > 1 else SOURCE
    rows = json.loads(source.read_text())["data"]
    lines = []
    for material, line in LINES.items():
        seen = set()
        colours = []
        for r in rows:
            if r.get("fila_type") != line or len(r.get("fila_color") or []) != 1:
                continue
            hex = r["fila_color"][0][:7].lower()
            name = r["fila_color_name"]["en"]
            if (hex, name) in seen:
                continue
            seen.add((hex, name))
            colours.append({"name": name, "color": hex, "code": r.get("fila_color_code")})
        lines.append({"material": material, "line": line, "colors": colours})
    out = {"source": "Bambu Studio filaments_color_codes.json", "lines": lines}
    (HERE / "bambu_colors.json").write_text(json.dumps(out, indent=1) + "\n")
    print(f"wrote {sum(len(l['colors']) for l in lines)} colours in {len(lines)} lines")


if __name__ == "__main__":
    main()
