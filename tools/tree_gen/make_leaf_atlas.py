#!/usr/bin/env python3
"""Build the leaf-cluster atlas used by the Modular Tree hero assets.

One 512x512 RGBA tile, transparent background, a fan of 7 leaves filling the
canvas. Cards are mapped 1:1 onto it, so leaves must reach the edges but not
bleed past them (the mip chain would smear the border otherwise).

Run:  python3 tools/tree_gen/make_leaf_atlas.py assets/trees/leaf_cluster.png
"""

import math
import sys

from PIL import Image, ImageDraw, ImageFilter

SIZE = 512


def leaf_polygon(cx, cy, length, width, angle, bend):
    """Outline of one leaf pointing along `angle`, bowed by `bend`."""
    pts = []
    steps = 24
    for i in range(steps + 1):
        t = i / steps
        # half width follows sin(pi t), peak at the middle, zero at tip and base
        w = width * math.sin(math.pi * t) ** 0.7
        # slight S-curve along the spine
        spine = math.sin(math.pi * t) * bend
        bx = cx + math.cos(angle) * (t * length) - math.sin(angle) * spine
        by = cy + math.sin(angle) * (t * length) + math.cos(angle) * spine
        nx, ny = -math.sin(angle), math.cos(angle)
        pts.append((bx + nx * w, by + ny * w))
    for i in range(steps, -1, -1):
        t = i / steps
        w = width * math.sin(math.pi * t) ** 0.7
        spine = math.sin(math.pi * t) * bend
        bx = cx + math.cos(angle) * (t * length) - math.sin(angle) * spine
        by = cy + math.sin(angle) * (t * length) + math.cos(angle) * spine
        nx, ny = -math.sin(angle), math.cos(angle)
        pts.append((bx - nx * w, by - ny * w))
    return pts


def needle_tuft(draw, cx, cy, count, length, spread_deg, shade):
    """A fan of thin needles out of one branchlet, for conifer cards."""
    # Bright enough to land on the procedural cone's green (palette FOLIAGE 0.075/0.20/0.065 linear
    # is about 77,125,71 in sRGB): the cards sit edge-on to the sun more often than a cone does, so
    # an atlas painted at the "true" leaf value reads half as bright in game.
    base = (int(66 * shade + 10), int(118 * shade + 18), int(60 * shade + 10), 255)
    tip = (int(88 * shade + 16), int(148 * shade + 26), int(78 * shade + 14), 255)
    import random

    rnd = random.Random(7)
    for i in range(count):
        ang = math.radians(-spread_deg / 2 + spread_deg * i / max(count - 1, 1) + rnd.uniform(-4, 4))
        ln = length * rnd.uniform(0.72, 1.0)
        # needles sweep back from the branchlet tip
        x0 = cx + math.cos(ang) * 12
        y0 = cy + math.sin(ang) * 12
        x1 = cx + math.cos(ang) * ln
        y1 = cy + math.sin(ang) * ln
        w = 5 if ln > length * 0.85 else 4
        draw.line([(x0, y0), (x1, y1)], fill=base, width=w)
        draw.line([(x0, y0), ((x0 + x1) / 2, (y0 + y1) / 2)], fill=tip, width=max(1, w - 1))


def main_needles(out_path):
    img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    c = SIZE * 0.5
    # three tufts, so one card covers a branch end rather than a single rosette. Needles are drawn
    # thick on purpose: thin 2 px lines vanish by the second mip and a distant card turns invisible.
    needle_tuft(draw, c, c - 60, 40, 220, 150, 1.0)
    needle_tuft(draw, c - 70, c + 40, 32, 180, 135, 0.88)
    needle_tuft(draw, c + 70, c + 40, 32, 180, 135, 0.8)
    alpha = img.getchannel("A").filter(ImageFilter.GaussianBlur(0.5))
    img.putalpha(alpha)
    img.save(out_path)
    print(f"wrote {out_path} {img.size[0]}x{img.size[1]} (needle)")


def main_fan(out_path):
    img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)

    centre = SIZE * 0.5
    leaves = [
        # (angle deg, length, width, bend, shade)
        (-90, 190, 52, 14, 1.00),
        (-38, 176, 48, 10, 0.92),
        (-142, 176, 48, 10, 0.92),
        (14, 156, 44, 8, 0.84),
        (166, 156, 44, 8, 0.84),
        (62, 132, 38, 6, 0.76),
        (-118, 132, 38, 6, 0.76),
    ]
    for deg, length, width, bend, shade in leaves:
        a = math.radians(deg)
        poly = leaf_polygon(centre, centre, length, width, a, bend)
        base = (
            int(30 * shade + 8),
            int(74 * shade + 12),
            int(28 * shade + 8),
            255,
        )
        draw.polygon(poly, fill=base)
        # midrib, slightly lighter, half the length
        rib_end = (
            centre + math.cos(a) * length * 0.92,
            centre + math.sin(a) * length * 0.92,
        )
        draw.line(
            [(centre, centre), rib_end],
            fill=(int(base[0] * 1.35) + 6, int(base[1] * 1.3) + 8, int(base[2] * 1.3) + 4, 255),
            width=3,
        )

    # soften the silhouette by a pixel so alpha-to-coverage is not razor thin
    alpha = img.getchannel("A").filter(ImageFilter.GaussianBlur(0.6))
    img.putalpha(alpha)
    img.save(out_path)
    print(f"wrote {out_path} {img.size[0]}x{img.size[1]} (broadleaf)")


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    target = args[0] if args else "assets/trees/leaf_cluster.png"
    if "--style=needle" in sys.argv:
        main_needles(target)
    else:
        main_fan(target)
