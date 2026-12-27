#!/usr/bin/env python3
"""only_ours.py <name> ... : compares a picture of the screen (<name>.png) with one of only our own windows
(<name>-only.png). The only thing the screen should add is window shadows: darker, soft, and near a window.
Anything brighter or much darker means something else was in front."""
import sys
from PIL import Image, ImageChops
import pathlib
S = str(pathlib.Path(__file__).parent / 'work/shots') + '/'
def over(im, limit):  # where any channel is above the limit
    r, g, b = (c.point(lambda v: 255 if v > limit else 0) for c in im.split())
    m = ImageChops.lighter(ImageChops.lighter(r, g), b)
    return m.getbbox(), m.histogram()[255]
for n in sys.argv[1:]:
    a, b = Image.open(S + n + '.png').convert('RGB'), Image.open(S + n + '-only.png').convert('RGB')
    up, down = ImageChops.subtract(a, b), ImageChops.subtract(b, a)
    print(n, a.size, '| brighter by more than 12:', *over(up, 12), '| darker by more than 12:', *over(down, 12), '| most darkening', max(v for _, v in down.getextrema()))
