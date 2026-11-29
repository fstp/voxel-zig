# ADR 0061 — Every tree is hero geometry: crown taper, four levels, no procedural tier

Status: accepted, 2026-11-29 (task 15.8)

## Context

ADR 0060 gave the hero tier three levels and a dissolve, but the tree *species* problem stayed: the
procedural tree is a stack of clean cones while the Modular Tree crown was rounded, so the boundary
at 32 m swapped between silhouettes. At the same time the request was to drop the procedural tree
entirely: every tree should be hero geometry.

## Decision

**Taper the crown in the generator.** `--taper <f>` shrinks x/z linearly with height on both the
bark and the leaf mesh (`f = 1 - taper * y / height`, floored at 0.05). This is applied after the
split and before export, so both halves stay aligned. The committed assets use `--taper 0.55`, which
turns the barrel crown into a cone without touching the branch skeleton.

**Four levels, last one solid.** L0-L2 keep alpha-tested leaf cards. L3 is generated with
`--leaf-solid`: the leaf cards are 20-triangle ico clumps with a flat palette colour, no texture.
`loadHeroTreeLevel` detects that (no albedo in the leaf GLB) and folds the clumps into the bark mesh
with palette colours, so the level is one opaque mesh — cheap, and it does not need the atlas.

| level | generation | triangles | use |
|---|---|---|---|
| L0 | density 4.2, cards 190 @ 0.68 | 39,056 + 20,330 | < 12 m |
| L1 | density 3.0, cards 120 @ 0.75 | 27,874 + 9,038 | 12-22 m |
| L2 | density 1.6, cards 60 @ 0.85 | 17,518 + 2,762 | 22-34 m |
| L3 | density 0.45, solid clumps, radial 4 | 2,112 + 740 = 2,852 | 34 m + |

**No procedural tier, no aggregate.** `drawTrees` no longer partitions by projected pixel size and
no longer draws the merged far aggregate: `updateHeroTreeSelection` takes every tree within
`HERO_TREE_DISTANCE` (now 4096 m, i.e. all of them) and `drawHeroTrees` draws the bands with the
dissolve from ADR 0060. `uploadTrees` is no longer called from `dc_main`.

**Leaf node limit.** `HERO_TREES` is 2048 so the whole scatter (1129 trees at the spawn patch) fits;
the bucket array lives on `PropRenderer`, not the stack, because 4 x 8 x 2048 props is ~1.5 MB.

## Measurements

- Load: L0 59,386 / L1 36,912 / L2 20,280 / L3 2,852 triangles, each scaled to 6.50 m.
- Spawn patch: 1129 trees, **all** on the imported chain, 0 on procedural meshes.
- `tree.sav` spawn: **60.7 fps, worst frame 16.79-16.89 ms** — the same as the old 84-triangle forest,
  with the whole forest at hero geometry. The far field is 1000 instances of the 2,852-tri L3.
- Visual: the forest reads as one species at every distance; the crown is conical, and the L0/L1/L2/L3
  dissolve is in place. Some far trees thin out where the solid clumps are few — expected at 34 m+.

## Follow-up in the same day: the "translucent trees" bug

Trees inside a dissolve window looked faded, as if alpha-blended down. An A/B with the windows off
(`VOXEL_HERO_TREE_FADE=0.001`) showed the effect is the dissolve itself. The ADR 0060 scheme drew the
two levels with *complementary* dither coverage, which only works when both levels cover the same
pixels — these are different meshes, so the pixels one level discarded were not the pixels the other
covered, and the sky showed through: a translucent green veil over every tree in a window.

Fix: the coarse level is always drawn whole, and the fine level dithers out on top of it. Coverage can
only grow, never gap. Measured after: no veil in the same crop, 60.7 fps, worst frame 16.83-17.07 ms.
The ADR 0060 description of complementary coverage is superseded by this paragraph.

## Dead code removed in the same pass

`uploadTrees`, `clearAggregates`, the `Aggregate` struct, `buildTree`, `replaceTreeMeshFromGlb`,
`assetIdForLod`, `drawLod`, `logTreeStats`, the `tree_lod0/1/2` assets, `tree_instances`,
`imported_tree*`, `aggregate_*`, `lod_focal`, `force_lod`, `last_lod`, and the two procedural-tree
tests are gone. `VOXEL_TREE_GLB`, `VOXEL_TREE_AGG`, `VOXEL_TREE_AGG_DIST`, `VOXEL_TREE_FORCE_LOD` and
`VOXEL_TREE_DEBUG` are gone with them. `zig build` and `zig build test` are green after the removal.

## L3 density and boundary verification (same day)

L3's clumps were visibly blockier than the cards, so it was regenerated denser and smaller:
`--leaf-density 50 --leaf-scale 0.75` instead of 12 @ 1.1. L3 is now 2,112 bark + 2,920 leaf =
5,032 triangles (was 2,852). At ~1000 far trees that is ~5 M triangles and it still holds
59.9-62.2 fps at `tree.sav`, with one 30.9 ms frame on a patch swap.

Boundary check: recorded a 6 s walk forward and a 5 s strafe at 8-10 fps and stepped through 12
frames at 2 fps. Trees crossing the 22 m and 12 m bands change detail between frames without a
visible pop, and no crown shows ghosting or see-through patches after the dissolve fix. The walk
passes through trunks (props have no collision), which is a separate, pre-existing behaviour.

## Stability pass: hysteresis, wider bands, culling

Three changes after a strafe showed trees changing level too eagerly:

**Bands moved out.** L0 < 20 m, L1 < 34 m, L2 < 52 m, L3 beyond (was 12/22/34). Mid-distance trees
now keep the carded levels much further out.

**Hysteresis (1.5 m).** Each tree carries its current level (`hero_tree_level`, indexed by scatter
index). A level only changes once the tree is `HERO_TREE_HYST` past the band edge, so a tree grazing a
boundary cannot flip back and forth. The dissolve window now *ends at the switch point* (span
`fade + hysteresis`), so the moment the fine level has dithered to nothing the level changes — no
state where a stopped camera leaves a tree permanently half-speckled.

**CPU culling.** `Frustum.fromMatrix` builds the six planes from the view-projection; every tree is
rejected on the CPU if its bounding sphere is outside, and anything past `hero_tree_far` (260 m, long
after fog has swallowed it) is dropped. The shadow pass uses the light's frustum, not the camera's.

Measured, `tree.sav`, 4K:
- Standing still: **60.7 fps, worst 16.82-16.93 ms**, and the level-change counter (`lodsw` in the fps
  line) sits frozen at 1129 — one assignment per tree, then zero changes.
- Strafing ~25 m: 1129 -> 1681 switches, then flat again; trees cross a band once, not repeatedly.
  fps 60.7-60.8, worst 16.99-30.49 ms (the 30 ms frames are patch swaps, not trees).

## The LOD pop metric (tools/lod_metric.py)

"Trees pop" is a judgement, and a frame strip cannot settle it. `VOXEL_HERO_TREE_PIN=0..3` draws every
tree at one fixed level with the dissolve off, and `VOXEL_ANIM=0` freezes the scene, so two captures at
the same pose differ **only** by the level. `tools/lod_metric.py` runs each pin, captures the window
with ffmpeg, and reports mean/max channel delta and the fraction of pixels over 8 and 32 levels.

It also diffs a pin against itself first: if that baseline is not ~0 the scene is not static and the
tool refuses to report. At `tree.sav` the baseline is mean 0.01 / 0.000% over 8 levels, i.e. the frame
is deterministic, so the pair numbers are trustworthy.

Current numbers (whole view, 1920 px wide crop, every tree pinned):

| pair | mean | > 8 levels | > 32 levels |
|---|---|---|---|
| L0 : L1 | 15.33 | 45.9 % | 13.7 % |
| L1 : L2 | 15.36 | 47.8 % | 13.2 % |
| L2 : L3 | 22.24 | 50.3 % | 22.1 % |

The reading that matters: L2 -> L3 is clearly the worst swap, exactly where cards become solid clumps.
The first two are near-identical, so if fidelity work happens it should start at L3. The metric is
comparative (it pins every tree, not just the one crossing the band), so it answers "did this change
make the swap better or worse", not "how many pixels does one tree pop".

## Remaining follow-ups

1. No automated pop metric across the boundaries — the check is a frame strip read by eye. A pixel
   diff around a known tree would be the next step if this ever regresses.
2. L3 still resolves fewer branch tiers than L2; at 34 m the dissolve hides the change but a side-by-side
   still shows the difference in crown structure.
