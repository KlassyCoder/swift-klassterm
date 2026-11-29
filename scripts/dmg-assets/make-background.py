#!/usr/bin/env python3
"""
make-background.py - render the KlassTerm DMG window background.

Adapted from Flightdeck. See docs/release.md for the geometry contract.

Produces, next to this script:
    background.png      1x  (600 x 420 points)
    background@2x.png   2x  (1200 x 840 px, Retina)
    background.tiff     multi-resolution TIFF that Finder picks the right rep from

The window geometry constants here MUST match the AppleScript layout in
scripts/release.sh (window size, icon centers, icon size). If you move an icon
in one place, move it in the other. release.sh hard-asserts the persisted
.DS_Store window size is 600x420 and aborts the release if it is not.

TITLE must match APP_NAME in scripts/release.sh. The light green background
keeps Finder's icon labels legible, and the arrow uses the app icon's green.

Regenerate after editing:  python3 scripts/dmg-assets/make-background.py
Commit background.png, background@2x.png, and background.tiff alongside it.
"""

import os
import subprocess
from PIL import Image, ImageDraw, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))

# ---- identity (keep TITLE in sync with APP_NAME in release.sh) -------------
TITLE = "KlassTerm"
HINT = "Drag the app into your Applications folder to install"

# ---- geometry (points; keep in sync with release.sh AppleScript) -----------
W, H = 600, 420          # window content size in points
APP_CENTER = (150, 205)  # app icon center
APPS_CENTER = (450, 205) # Applications alias center
ICON = 128               # Finder icon size

# ---- palette ---------------------------------------------------------------
TOP = (246, 251, 246)    # #F6FBF6
BOTTOM = (225, 240, 225) # #E1F0E1
INK = (11, 15, 26)       # #0B0F1A
INK_SOFT = (11, 15, 26, 170)
ACCENT = (0, 149, 0)     # #009500

SCALE = 2  # render at 2x, then downsample for the 1x rep


def font(size, weight="Regular"):
    """SF Pro from the system; fall back to Helvetica if SFNS is unavailable."""
    for path, idx in (("/System/Library/Fonts/SFNS.ttf", 0),
                      ("/System/Library/Fonts/HelveticaNeue.ttc", 0)):
        if os.path.exists(path):
            try:
                f = ImageFont.truetype(path, size, index=idx)
                # SFNS is variable; nudge weight via set_variation if available.
                if path.endswith("SFNS.ttf") and weight != "Regular":
                    try:
                        f.set_variation_by_name(weight)
                    except Exception:
                        pass
                return f
            except Exception:
                continue
    return ImageFont.load_default()


def centered(draw, cx, y, text, fnt, fill):
    l, t, r, b = draw.textbbox((0, 0), text, font=fnt)
    draw.text((cx - (r - l) / 2, y), text, font=fnt, fill=fill)
    return b - t


def render(scale):
    w, h = W * scale, H * scale
    img = Image.new("RGB", (w, h), TOP)
    px = img.load()

    # vertical gradient
    for y in range(h):
        t = y / (h - 1)
        r = round(TOP[0] + (BOTTOM[0] - TOP[0]) * t)
        g = round(TOP[1] + (BOTTOM[1] - TOP[1]) * t)
        b = round(TOP[2] + (BOTTOM[2] - TOP[2]) * t)
        for x in range(w):
            px[x, y] = (r, g, b)

    d = ImageDraw.Draw(img, "RGBA")

    # title + hint
    centered(d, w / 2, 40 * scale, TITLE, font(28 * scale, "Bold"), INK)
    centered(d, w / 2, 360 * scale, HINT, font(13 * scale, "Regular"), INK_SOFT)

    # arrow from the app icon toward the Applications folder, sitting on the
    # icon centerline between the two slots.
    y = APP_CENTER[1] * scale
    x0 = (APP_CENTER[0] + ICON / 2 + 18) * scale
    x1 = (APPS_CENTER[0] - ICON / 2 - 18) * scale
    shaft = 7 * scale
    head = 26 * scale
    tip = x1
    d.line([(x0, y), (tip - head * 0.6, y)], fill=ACCENT, width=int(shaft))
    d.polygon([(tip, y),
               (tip - head, y - head * 0.62),
               (tip - head, y + head * 0.62)], fill=ACCENT)

    return img


def main():
    big = render(SCALE)                                  # 2x master
    small = big.resize((W, H), Image.LANCZOS)            # 1x

    p1 = os.path.join(HERE, "background.png")
    p2 = os.path.join(HERE, "background@2x.png")
    tiff = os.path.join(HERE, "background.tiff")
    small.save(p1)
    big.save(p2)

    # Combine into a single HiDPI-aware TIFF so Finder renders crisp on Retina.
    subprocess.run(["tiffutil", "-cathidpicheck", p1, p2, "-out", tiff],
                   check=True)
    print("wrote:", p1, p2, tiff, sep="\n  ")


if __name__ == "__main__":
    main()
