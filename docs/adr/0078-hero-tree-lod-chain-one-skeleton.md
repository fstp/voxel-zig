# 0078 - Hero-tree LOD chain from one skeleton; bands 28 / 58 / 105 m

Status: accepted (2026-11-30). Tasks 15.38 (#145) and 15.39 (#149). Supersedes 0075.

## Context

ADR 0075 pushed L0 out to 55 m so a passing tree would not swap while still large on screen; the
spawn panorama paid for it (46-50 fps at 4K). Profiling that pose showed where the time went: props
5.65 ms plus shadows 3.39 + 2.70 ms. Both are alpha-tested leaf-card fill and full-L0 shadow casters
in both cascades, not triangle count.

The pop itself was structural. Each level was grown separately with its own branch density
(4.2 / 3.0 / 1.6 / 0.45), so adjacent levels had different branch layouts: `tools/lod_metric.py`
showed 45.9 % of pixels shifting by more than 8 levels on L0:L1 and ~46-50 % on every swap. A wider
dissolve between two different trees reads as ghosting, and it double-draws more trees.

## Decision

1. **One skeleton, four levels.** `gen_tree.py --derive-chain` grows the master once and derives
   every level from it, so a swap changes card count and bark density, not the branch layout:

   | level | bark ratio | weld (m) | leaf cards kept | card scale | tris (bark + leaf) |
   |---|---|---|---|---|---|
   | L0 | 0.55 | 0.0001 | 100 % | 1.00 | 36,327 (19,703 + 16,624) |
   | L1 | 0.55 | 0.08 | 52 % | 1.24 | 10,638 (1,994 + 8,644) |
   | L2 | 0.50 | 0.16 | 24 % | 1.52 | 5,350 (1,360 + 3,990) |
   | L3 | 0.45 | 0.30 | solid clumps | - | 3,703 (743 + 2,960) |

   `decimate_bark_mesh` welds at the level's distance, dissolves degenerates, drops loose vertices,
   decimates only above 64 polys and restores the exact base/tip height. Command:
   `blender --background --python tools/tree_gen/gen_tree.py -- --taper 0.55 --leaf-density 155
   --leaf-scale 0.72 --derive-chain --out assets/trees/pine_hero`.
2. **Bands 28 / 58 / 105 m** with a distance-scaled dissolve: half-width
   `clamp(0.12 x band, 2.5, 10)` m, i.e. 3.4 / 7.0 / 10 m (`VOXEL_HERO_TREE_FADE` overrides). The
   dither is continuous per instance (carried in `Prop.tint`, read via `u_inst_dither`), so each
   level is one instanced draw instead of eight dither buckets. Hysteresis is keyed by a position
   hash, because instance indices change whenever the ring's prop union is rebuilt.
3. **Shadow LOD.** Cascade 0 keeps L0 for L0 trees and casts every other tree one level coarser;
   cascade 1 casts the solid L3 (its ~25 cm texels cannot resolve card cutouts).
   `VOXEL_TREE_SHADOW_LOD=0` casts exactly the colour-pass level (A/B).

## Measured

Same build, 4K, free-running (ADR 0077), spawn panorama `117 70.4 124 0 0`, median of 8 s:

| configuration | fps | frame ms | props ms | shadow ms |
|---|---|---|---|---|
| old chain, 55/90/135, +/-1 m, shadow = colour level | 48.2 | 20.77 | 5.74 | 3.73 + 3.03 |
| new chain and bands, shadow = colour level | 59.2 | 16.91 | 4.98 | 1.96 + 1.73 |
| new chain, bands and shadow LOD (default) | 62.6 | 15.97 | 5.78 | 1.20 + 0.63 |

Trunk-level pose (`yaw 2.46 pitch -0.75`) 113 fps, sea pose (`46 66 140 3.1416 -0.12`) 103 fps.

Swap metric (`lod_metric.py --pairs 0:1,1:2,2:3`, pixels shifting > 8 levels at the swap):
**9.5 % / 7.7 % / 13.7 %**, against 45.9 % (L0:L1) and ~46-50 % for the old chain.

## Consequences

- L0 now ends at 28 m. From 28 to 58 m a tree is L1, about a third of L0's triangles with fewer,
  larger cards. The low swap metric is what makes that acceptable; the trade is less needle detail
  at mid range for no visible swap.
- The props pass is still the largest GPU item at the panorama (~5.8 ms), the sky second (~3.7 ms
  when the horizon is in view).
- `assets/trees/pine_hero*.{glb,json}` are regenerated; the json records ratio, weld and keep.

## Alternatives rejected

- **A wider dissolve on the old chain.** More trees double-drawn (more overdraw) and the two
  skeletons ghost through each other.
- **A separate L0b asset** (#145's first idea). The derived L1 is that asset, and it shares the
  skeleton.
