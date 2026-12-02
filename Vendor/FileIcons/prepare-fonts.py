"""Convert the Atom icon fonts to TrueType and add glyphs missing from the font.

Run with fonttools[woff] and pass the Atom and file-icons/icons checkouts,
the original Font Awesome 4.7.0 TTF and Octicons 4.4.0 TTF, and the resource directory.
"""

import json
import shutil
import sys
from pathlib import Path
from xml.etree import ElementTree

from fontTools.pens.cu2quPen import Cu2QuPen
from fontTools.pens.transformPen import TransformPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.svgLib.path import SVGPath
from fontTools.ttLib import TTFont

atom, source, fontawesome, octicons, resources = map(Path, sys.argv[1:])
glyphs = json.loads((resources / "AtomFileIcons.json").read_text())["glyphs"]
svg_names = {}
for line in (source / "icons.tsv").read_text().splitlines()[1:]:
    code, _, _, filename, _ = line.split("\t")
    svg_names[int(code.removeprefix("U+"), 16)] = filename

for name in ("file-icons", "devopicons", "mfixx"):
    font = TTFont(atom / "fonts" / f"{name}.woff2", recalcTimestamp=False)
    font.flavor = None
    cmap = font.getBestCmap()
    for definition in glyphs.values():
        code = definition["codePoint"]
        if definition["font"] != name or code in cmap:
            continue
        source_path = source / "svg" / svg_names[code]
        svg = ElementTree.parse(source_path).getroot()
        width = float(svg.attrib["width"].removesuffix("px"))
        height = float(svg.attrib["height"].removesuffix("px"))
        scale = font["head"].unitsPerEm / height
        pen = TTGlyphPen(None)
        outline = TransformPen(Cu2QuPen(pen, 1.0), (scale, 0, 0, -scale, 0, height * scale))
        SVGPath(source_path).draw(outline)

        glyph_name = f"u{code:04X}"
        font.setGlyphOrder([*font.getGlyphOrder(), glyph_name])
        font["glyf"][glyph_name] = pen.glyph()
        font["hmtx"][glyph_name] = (round(width * scale), 0)
        for table in font["cmap"].tables:
            if table.isUnicode() and (table.format == 12 or code <= 0xFFFF):
                table.cmap[code] = glyph_name
    font.save(resources / f"AtomFileIcons-{name}.ttf")

shutil.copyfile(fontawesome, resources / "AtomFileIcons-fontawesome.ttf")
shutil.copyfile(octicons, resources / "AtomFileIcons-octicons.ttf")
