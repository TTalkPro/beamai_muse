#!/usr/bin/python3 -I
"""zoom.py FILE: enlarge a cropped screenshot in place (M14; not in OpenMuse).

scrot --autoselect crops a region at screen resolution; this scales it up by
an integer factor (at most 4) so it fits in 1280x800, then writes a JPEG.
Prints `WxH FACTOR` on stdout.
"""
import sys

from PIL import Image

MAX_W, MAX_H, MAX_FACTOR = 1280, 800, 4


def main(path):
    img = Image.open(path)
    w, h = img.size
    f = max(1, min(MAX_FACTOR, MAX_W // max(w, 1), MAX_H // max(h, 1)))
    if f > 1:
        img = img.resize((w * f, h * f), Image.LANCZOS)
    img.convert("RGB").save(path, "JPEG", quality=85)
    print("%dx%d %d" % (w * f, h * f, f))


if __name__ == "__main__":
    main(sys.argv[1])
