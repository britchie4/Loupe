#!/usr/bin/env python3
"""Builds the two public pictures from one raw 2x capture.

  compose.py card   <raw.png> <left,top,width> <out.png>           the 1280x640 share card
  compose.py readme <raw.png> <left,top,width> <out.jpg> [px wide]  the README picture

left,top,width are in screen points. The height follows from the picture's shape. The share card
keeps every pixel of the current card (icon, name, headline, shadow) and swaps only what is
inside the rounded picture frame.
"""
import sys
from PIL import Image, ImageDraw
AREA_LEFT, AREA_TOP, SCALE = 60, 60, 2           # must match AREA in common.sh
BASE = 'docs/social-preview.png'
FRAME = (672, 108, 568, 416); RADIUS = 22        # measured from the current card

def crop(raw, spec, ratio):
    l, t, w = (float(v) for v in spec.split(','))
    h = w / ratio
    box = tuple(round(v) for v in ((l - AREA_LEFT) * SCALE, (t - AREA_TOP) * SCALE, (l + w - AREA_LEFT) * SCALE, (t + h - AREA_TOP) * SCALE))
    im = Image.open(raw).convert('RGB')
    assert box[0] >= 0 and box[1] >= 0 and box[2] <= im.width and box[3] <= im.height, f'outside the capture: {box} of {im.size}'
    return im.crop(box)

kind, raw, spec, out = sys.argv[1:5]
if kind == 'card':
    base = Image.open(BASE).convert('RGB')
    x, y, w, h = FRAME
    panel = crop(raw, spec, w / h).resize((w, h), Image.LANCZOS)
    k = 8
    mask = Image.new('L', (w * k, h * k), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, w * k - 1, h * k - 1), RADIUS * k, fill=255)
    base.paste(panel, (x, y), mask.resize((w, h), Image.LANCZOS))
    base.save(out, optimize=True)
    print(out, base.size)
else:
    im = crop(raw, spec, 860 / 630)
    if len(sys.argv) > 5:
        px = int(sys.argv[5]); im = im.resize((px, round(px * 630 / 860)), Image.LANCZOS)
    im.save(out, quality=92, subsampling=0, optimize=True, progressive=True)
    print(out, im.size)
