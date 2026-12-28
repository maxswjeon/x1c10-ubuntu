#!/usr/bin/env python3
"""Give each colour emoji a plain outline made of its colour layers.

Qt measures a glyph by its plain outline. In Twemoji Mozilla that outline is empty, so Qt
draws nothing. Usage: emoji-outline.py FONTTOOLS_DIR INPUT.ttf OUTPUT.ttf
"""
import sys

sys.path.insert(0, sys.argv[1])
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont

font = TTFont(sys.argv[2], recalcTimestamp=False)
glyf, hmtx, colour = font["glyf"], font["hmtx"], font["COLR"].ColorLayers
filled = 0
for base, layers in colour.items():
    if glyf[base].numberOfContours != 0:
        continue
    names = [layer.name for layer in layers if glyf[layer.name].numberOfContours != 0]
    if not names:
        continue
    pen = TTGlyphPen(font.getGlyphSet())
    for name in dict.fromkeys(names):
        pen.addComponent(name, (1, 0, 0, 1, 0, 0))
    advance = hmtx[base][0]
    glyf[base] = pen.glyph()
    glyf[base].recalcBounds(glyf)
    hmtx[base] = (advance, glyf[base].xMin)
    filled += 1
font.save(sys.argv[3])
print(f"Filled {filled} of {len(colour)} emoji.")
