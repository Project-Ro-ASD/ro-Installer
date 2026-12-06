#!/usr/bin/env python3
"""Split the Ro-ASD logo into a tinted ring and a tinted wordmark.

Usage: split_logo.py <roasd-logo.png> <output-dir>

The ring (navy pixels) becomes #B39CFF and the wordmark (grey pixels)
becomes #C9C9CE; both keep the source alpha and size so they overlay
exactly. The ring rotates around (780.55, 785.2) of the 1645 px source.
"""
import sys

import numpy as np
from PIL import Image

RING = (0xB3, 0x9C, 0xFF)
WORDMARK = (0xC9, 0xC9, 0xCE)


def main(src: str, out: str) -> None:
    rgba = np.array(Image.open(src).convert("RGBA")).astype(int)
    r, g, b, a = rgba[..., 0], rgba[..., 1], rgba[..., 2], rgba[..., 3]
    ring = (a > 100) & (b > r + 30)
    word = (a > 100) & (abs(r - g) < 14) & (abs(g - b) < 14) & (r > 80)
    for name, mask, colour in (
        ("roasd-ring.png", ring, RING),
        ("roasd-wordmark.png", word, WORDMARK),
    ):
        layer = np.zeros(rgba.shape, dtype=np.uint8)
        layer[..., 0], layer[..., 1], layer[..., 2] = colour
        layer[..., 3] = np.where(mask, a, 0)
        Image.fromarray(layer, "RGBA").save(f"{out}/{name}", optimize=True)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
