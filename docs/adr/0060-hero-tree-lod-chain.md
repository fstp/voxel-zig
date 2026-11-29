# ADR 0060 — Hero tree LOD chain and dithered cross-fade

Status: accepted, 2026-11-29 (task 15.7)

## Context

ADR 0059 shipped one hero mesh: 59,386 triangles for the nearest 20 trees inside 32 m, then a hard
drop to the 84-triangle procedural cone. Everything between the last hero metre and the procedural
tier was one switch, so a tree changed detail by a factor of 700 in a single frame.

## Decision

**Three levels from one seed.** `tools/tree_gen/gen_tree.py` already takes the branch and leaf
parameters, so L1/L2 are generated from the same seed with lower branch density and fewer, larger
leaf cards. Same seed means the same skeleton: the levels differ in tessellation, not shape.

| level | branch density | leaf density / scale | triangles | width / height |
|---|---|---|---|---|
| L0 | 4.2 | 190 / 0.68 | 39,056 + 20,330 = 59,386 | 9.42 / 15.44 = 0.610 |
| L1 | 3.0 | 120 / 0.75 | 27,874 + 9,038 = 36,912 | 9.24 / 15.75 = 0.586 |
| L2 | 1.6 | 60 / 0.85 | 17,518 + 2,762 = 20,280 | 9.58 / 15.42 = 0.621 |

**Bands and a dissolve.** L0 < 14 m, L1 < 24 m, L2 < 32 m, procedural beyond. Around each band
boundary a tree is drawn twice over a ±2 m window: the finer level with `u_dither = 1 - u`, the
coarser with `u_dither = u`. Coverage is complementary, so every pixel is written by exactly one
level — no hole, no double draw, no sort. The dither is `fract(sin(dot(gl_FragCoord.xy, ...)))`
against the uniform, in both the colour and the depth shader, so a dissolving tree casts a
dissolving shadow.

Trees are bucketed by (level, dither step) with 8 steps, which keeps the tier at a handful of
instanced draws: ~20 trees never produce more than a few non-empty buckets.

**Degradation.** The chain loads level by level and stops at the first missing or unparseable pair,
then `updateHeroTreeBands` lays out the bands for however many levels exist (1 = the old single
cutoff). `VOXEL_HERO_TREE=""` still disables the tier entirely; `VOXEL_HERO_TREE_BANDS=5,8,11` moves
the bands so all three levels and both windows can be inspected in one frame.

## Measurements

- Load: L0 59,386, L1 36,912, L2 20,280 triangles, all scaled to 6.50 m.
- Spawn pose (`tree.sav`, 20 heroes at 2.4-12.6 m, so all L0): 60.5-60.9 fps, worst frame
  16.89-17.02 ms — within noise of the single-level tier (16.86-16.94 ms).
- Strafing 18 m across the bands with streaming active: 60.8-60.9 fps, worst frame 24.7 ms on patch
  swap frames (streaming, not the LOD chain).
- Forced bands 5/8/11 put all three levels and both dissolves in one frame; the dissolve reads as a
  fine screen-door texture on the trees inside a window and no tree loses half its crown.

## Known gaps

1. **The hero still does not match the procedural cone's shape.** Width and height agree (0.61 vs
   0.59) but the procedural tree is a stack of clean cones while the hero crown is rounded and
   layered, so at the 32 m boundary the swap reads as a detail change *between different silhouettes*.
   Matching the ratio was necessary but not sufficient; the crown needs a taper (branch length
   falling with height) before this reads as one species.
2. **The last boundary is still hard.** L2 → procedural at 32 m has no dissolve, because the
   procedural tier draws through a different path (per-LOD instance buffers, no per-tree dither).
   Extending the dither there is the obvious next step if the asset gap is fixed first.
3. Only one species, and L1/L2 leaf cards are visibly coarser (0.75/0.85 m) — invisible at their own
   distances, obvious if the bands are forced down as they were for the stills.
