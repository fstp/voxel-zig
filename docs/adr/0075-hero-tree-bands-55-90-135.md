# ADR 0075: hero-tree bands widened to 55 / 90 / 135 m

Status: superseded by 0078 (2026-11-30): bands 28 / 58 / 105 m on a chain derived from one skeleton.

## The complaint

Walking around the trees, the level of detail changes visibly too close: a trunk or a crown swaps to
the next coarser mesh while it is still large on screen. ADR 0061 had already pushed the chain out
once (12/22/34 -> 20/34/52 m) for the same reason; this is the second pass, made from measurements
rather than from another walk-through.

## What was measured

`VOXEL_HERO_TREE_STATS=1` (commit `f4f1818`) prints, once per second, the trees actually drawn per
level and the triangles they submit; the band override `VOXEL_HERO_TREE_BANDS` sweeps the chain
without a rebuild. 4K, `tree.sav`, `VOXEL_DC_FREEZE=1`, median of 18 one-second windows after a 12 s
warm-up. Two poses at the same spot (`117 70.4 124`): the spawn panorama (`yaw 0, pitch 0`) and a
trunk-level view (`yaw 2.46, pitch -0.75`, the only pose that has trees inside 20 m - spacing is
~14 m, so most poses have none in the top band).

Only the top edge moving, outer bands fixed at 90/135, spawn panorama:

| L0 edge | fps | worst ms | M tris | props ms | L0 draws |
|---|---|---|---|---|---|
| 20 | 61.0 | 17.04 | 8.42 | 3.97 | 0 |
| 40 | 54.4 | 19.03 | 8.81 | 5.26 | 12 |
| 55 | 50.2 | 20.86 | 9.52 | 5.74 | 44 |
| 70 | 45.8 | 22.86 | 10.88 | 6.68 | 96 |

The same sweep with the whole chain shifted, at the trunk-level pose: 60.7-60.9 fps and 17.0-17.1 ms
at every edge from 20 to 70 m, 1.78 -> 2.88 M triangles.

## Decision

L0 0-55 m, L1 55-90, L2 90-135, L3 beyond. The ±1.0 m dissolve window and the 1.5 m hysteresis are
unchanged: they are what keeps the swap from being a hard edge, and the switch now happens at a
distance where the two levels are much closer on screen, so the pop itself is smaller as well as
further away.

## Consequence, stated plainly

The spawn panorama pays for this: 60.7 -> 50.4 fps, worst frame 17.1 -> 20.9 ms, i.e. it leaves the
60 Hz budget whenever the whole valley is in view. Standing among the trees - where the pop was
reported and where a player actually walks - costs nothing measurable, because the frustum plus the
260 m cutoff leave only a handful of trees in the band.

The cost is per near L0 *draw*, not per triangle: 12 extra L0 trees at the panorama add 0.39 M
triangles but 1.3 ms of props GPU time. L0 is 39k bark + 20k leaf triangles per tree and its leaf
cards are alpha-tested, so close-range fill is what is paid for.

## Alternatives rejected

- **40 m.** Costs 6 fps instead of 10 at the panorama but leaves the swap at a distance where a
  passing trunk is still large; the tree the user walks past was the complaint.
- **Narrower bands with a shorter fade.** Does not move the swap out; it only shortens the window.
- **A cheaper L0 beyond ~30 m** (fewer leaf cards, i.e. an L0b asset). This is the right next lever
  if the panorama cost has to come back, and it needs a generator run per level
  (`tools/tree_gen/gen_tree.py`), not a band change.

## Verification

`hero tree bands: 4 level(s), 55/90/135/4096 m, fade +/-1.0 m` in the log, `zig build test` green,
`tools/lod_metric.py` unchanged (it pins levels, so the band edges do not move it; the dissolve it
measures is the same code path).
