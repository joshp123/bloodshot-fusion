"""Rebuild the bundled MSDF and Lua metrics with CoreText on macOS."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ASSETS = HERE.parent / "assets"


def metrics(data):
    lines = [
        "-- Metrics for the bundled League Spartan ExtraBold atlas. See OFL.txt.",
        f"local PX_RANGE = {data['pxRange']:.6f}",
        f"local TEXELS_PER_EM = {data['texelsPerEm']:.6f}",
        f"local CELL_EM = {data['cellW'] / data['texelsPerEm']:.8f}",
        "local EM_CAL = 1.005",
        "local GLYPHS = {",
    ]
    for g in data["glyphs"]:
        values = f"{g['cell']},{g['adv']:.6f},{g['ink']},{g['x0']:.6f},{g['y1']:.6f}"
        lines.append(f"  [{g['cp']}]={{{values}}},")
    lines += ["}", "local KERN = {"]
    lines += [f'  ["{key}"]={value:.5f},' for key, value in data["kern"].items()]
    return "\n".join(lines + ["}", ""])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp)
        subprocess.run(["xcrun", "clang", "-O3", "-framework", "CoreFoundation", "-framework",
                        "CoreGraphics", "-framework", "CoreText", "-framework", "ImageIO",
                        HERE / "atlas.c", "-o", path / "atlas"], check=True)
        subprocess.run([path / "atlas", ASSETS / "LeagueSpartan-ExtraBold.ttf",
                        path / "font.png", path / "metrics.json"], check=True)
        table = metrics(json.loads((path / "metrics.json").read_text()))
        shutil.copyfile(path / "font.png", ASSETS / "spartan.png")
        (ASSETS / "spartan.lua").write_text(table)
