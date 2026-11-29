#!/usr/bin/env python3
"""Measure the visual error of a hero-tree LOD swap, in pixels.

Why this exists: "the trees pop" is a judgement, and a frame strip is a weak test. This runs the
same pose twice with every tree pinned to a different level (VOXEL_HERO_TREE_PIN) and animation
frozen (VOXEL_ANIM=0), then reports how far the two images differ. A swap nobody can see is a small
number; a species change is a large one. Run it before and after touching bands, levels or assets.

The two captures must be pixel-identical apart from the trees, so the tool also diffs a pin against
itself first and refuses to report if that baseline is not clean.

Run on the machine with the display (burken):

  python3 tools/lod_metric.py --sav tree.sav --pairs 0:1,1:2,2:3

Options: --binary, --seconds (settle time), --game-dir, --scale (capture width), --keep.
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time

from PIL import Image, ImageChops, ImageStat

HUD_CROP = (0, 260, 1.0, 0.94)  # left, top, right fraction, bottom fraction - skips the debug HUD


def run_capture(args, pin, out_path):
    env = dict(os.environ)
    env["DISPLAY"] = env.get("DISPLAY", ":0")
    env.setdefault("XAUTHORITY", "/home/fstp/.Xauthority")
    env["VOXEL_DC_SAVE"] = args.sav
    env["VOXEL_HERO_TREE_PIN"] = str(pin)
    env["VOXEL_ANIM"] = "0"

    proc = subprocess.Popen(
        [args.binary],
        cwd=args.game_dir,
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    try:
        time.sleep(args.seconds)
        geom = subprocess.check_output(
            ["xdotool", "getwindowgeometry", "--shell",
             subprocess.check_output(["xdotool", "search", "--name", "dc spike"]).split()[0].decode()]
        ).decode()
        vals = dict(
            (k, v) for k, v in (line.split("=") for line in geom.strip().splitlines() if "=" in line)
        )
        width, height, x, y = (int(vals["WIDTH"]), int(vals["HEIGHT"]), int(vals["X"]), int(vals["Y"]))
        subprocess.run(
            ["ffmpeg", "-y", "-loglevel", "error", "-f", "x11grab",
             "-video_size", f"{width}x{height}", "-framerate", "5",
             "-i", f":0.0+{x},{y}", "-frames:v", "1",
             "-vf", f"scale={args.scale}:-2", out_path],
            check=True,
        )
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()


def crop(im):
    w, h = im.size
    left, top, right, bottom = HUD_CROP
    return im.crop((left, top, int(w * right), int(h * bottom)))


def diff_stats(a_path, b_path):
    a = crop(Image.open(a_path).convert("RGB"))
    b = crop(Image.open(b_path).convert("RGB"))
    d = ImageChops.difference(a, b)
    stat = ImageStat.Stat(d)
    total = a.size[0] * a.size[1]
    # Count pixels over a few thresholds without numpy: convert to greyscale and use the histogram.
    grey = d.convert("L")
    hist = grey.histogram()
    over8 = sum(hist[9:])
    over32 = sum(hist[33:])
    bbox = d.getbbox()
    return {
        "mean": sum(stat.mean) / 3.0,
        "max": max(stat.extrema[i][1] for i in range(3)),
        "pct8": 100.0 * over8 / total,
        "pct32": 100.0 * over32 / total,
        "bbox": bbox,
    }


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--sav", default="tree.sav")
    p.add_argument("--pairs", default="0:1,1:2,2:3")
    p.add_argument("--binary", default="./zig-out/bin/voxel-zig")
    p.add_argument("--game-dir", default=os.path.expanduser("~/github/voxel-zig"))
    p.add_argument("--seconds", type=float, default=14.0)
    p.add_argument("--scale", type=int, default=1920)
    p.add_argument("--keep", action="store_true", help="keep the captures next to the script")
    args = p.parse_args()

    tmp = tempfile.mkdtemp(prefix="lodmetric-")
    try:
        # Baseline: the same pin twice. If this is not ~zero the scene is not static and no
        # comparison below it means anything.
        a = os.path.join(tmp, "base_a.png")
        b = os.path.join(tmp, "base_b.png")
        run_capture(args, 1, a)
        run_capture(args, 1, b)
        base = diff_stats(a, b)
        print(f"baseline (pin 1 vs pin 1): mean {base['mean']:.2f}, >8 levels {base['pct8']:.3f}%, "
              f">32 {base['pct32']:.3f}%, bbox {base['bbox']}")
        if base["pct8"] > 0.5:
            print("BASELINE NOT CLEAN - the scene is not static; fix that before trusting the numbers",
                  file=sys.stderr)
            return 2

        print(f"{'pair':>6}  {'mean':>6}  {'max':>4}  {'>8 lvl':>8}  {'>32 lvl':>8}  bbox")
        for pair in args.pairs.split(","):
            lo, hi = (int(x) for x in pair.split(":"))
            pa = os.path.join(tmp, f"p{lo}.png")
            pb = os.path.join(tmp, f"p{hi}.png")
            run_capture(args, lo, pa)
            run_capture(args, hi, pb)
            s = diff_stats(pa, pb)
            print(f"{pair:>6}  {s['mean']:6.2f}  {s['max']:4d}  {s['pct8']:7.3f}%  {s['pct32']:7.3f}%  {s['bbox']}")
            if args.keep:
                for src, tag in ((pa, f"lod{lo}"), (pb, f"lod{hi}")):
                    shutil.copy(src, os.path.join(os.getcwd(), f"{tag}.png"))
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
