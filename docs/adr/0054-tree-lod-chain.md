# 0054 — Imported tree LOD chain, a world-space aggregate fix, and wind for imported foliage

- Status: **shipped** (2026-11-28)
- Task: Vikunja #107 (15.1, tree half); depends on ADR 0047 (loader), 0052 (hero-rock rule)
- Asset: Kenney Nature Kit 2.1 `tree_pineSmallC`, CC0, 54 triangles
- Supersedes: the "only LOD0 is replaced" caveat in ADR 0047

## What was wrong

`replaceTreeMeshFromGlb` replaced only `tree_lod0`. The LOD chooser switches to LOD1 at
`6.5 m * focal / 220 px` (about 45 m at the shipped 4K window), so an imported tree became a
procedural cone there, and at the 55 m aggregate cutoff the far merge used `buildTree` again.
The imported vertices also carried `rigid = 0`, so the foliage was static.

The far aggregate had a second bug: `appendTransformed` subtracted the cell centre (`origin_x`,
`origin_z`) from every vertex, but ADR 0042 had already collapsed the per-cell draws into one mesh
with an identity instance. The merged forest was therefore drawn around the world origin. At the
tree pose the merged bbox was `x -18..18, z -18..18` while the patch centre was `96,96` and the
trees were `0..224`; the far forest was missing from its real location and a phantom forest sat
near the origin. Measured before the fix: 836 merged trees, 74,404 verts, 210,672 indices, bbox
`-18..18`. After the fix the same merge reports bbox `-33.4..224.8, -32.6..224.8` and the far
forest is in the right place.

## What ships

1. **One imported mesh, selected per tier by triangle budget.** LOD0 always takes the import.
   LOD1/LOD2 take it only when `import_tris <= procedural_tris`; the aggregate takes it when
   `import_tris <= 84`. `TREE_PROC_TRIS = {84, 76, 70}` is asserted against `buildTree` in a test.
   For this asset 54 tris is under all four budgets, so all three tiers and the aggregate use the
   same geometry and no swap can change the silhouette. A heavy import still falls back to the
   procedural far proxy, which is the same near-detail/far-proxy rule as ADR 0052.
2. **Aggregate in world space.** The cell-centre subtraction is gone; the merged vertices are
   world positions and the single instance is the identity. The per-tree tint factor
   (`0.80 + 0.45 * tint`) is baked into the merged vertex colours, because the aggregate has one
   identity instance and would otherwise change shade at the cutoff.
3. **Wind.** Foliage vertices are identified by material name (`leaf*`, `canopy`, `foliage`, ...).
   The whole foliage band uses one pivot at its lowest vertex (`Vertex.pivot`), and rigidity rises
   from 0.30 at the base to 0.94 at the top, matching the procedural cone range. Bark/trunk
   vertices stay `rigid = 0`. An unnamed asset falls back to a geometric split at 25 % of its
   height rather than staying rigid.
4. **Tree wind fades at the aggregate cutoff.** Per-tree trees are the only animated ones, and the
   aggregate is static; `props.animation_cutoff` is now `min(global_cutoff, aggregate_distance)`
   with a 12 m fade, so the swap to the static merge cannot snap. (The global grass cutoff is
   unchanged.) `VOXEL_TREE_AGG_DIST=<m>` moves the boundary for the acceptance A/B.

No decimation is used or needed. `fast_simplification` stays out of the tree path (ADR 0052
measured 0.02 ms for the same decision on rock).

## Measurements (4K, tree pose, matched GPU clock state)

Triangle counts:

| | LOD0 | LOD1 | LOD2 | aggregate (836 trees) |
|---|---|---|---|---|
| procedural | 84 | 76 | 70 | 73,416 tris / 220,248 idx |
| imported | **54** | **54** | **54** | **45,144 tris / 135,432 idx** |

Draw split at the tree pose: 214 per-tree instances (L0 127, L1 83, L2 4) + 1 aggregate instance
(836 trees). The imported chain is *cheaper* than the procedural one, not merely equal:

| | props pass | frame worst | fps |
|---|---|---|---|
| procedural tree chain | 1.50-1.55 ms (median **1.50**) | 16.80-16.87 ms | 60.6 |
| imported tree chain | **0.82-0.86 ms (median 0.83)** | 16.74-16.81 ms | 60.6 |

Both arms were run back to back; the untouched passes agreed (sky 5.24-5.42, terrain 1.31-1.44,
grass 2.01-2.28). The imported chain saves **0.67 ms** on the props pass. The aggregate fix itself
raises the procedural props cost versus the old (misplaced) aggregate — the old 0.25-0.29 ms was a
forest that was not where it belonged; the corrected procedural baseline is 1.50 ms and the
imported chain halves it.

Boundary acceptance (image diff outside the HUD, same pose, `VOXEL_ANIM=0`):

| transition | mean abs diff | max level | pixels > 8 levels |
|---|---|---|---|
| 44 m, imported LOD0 -> imported LOD1 (new) | 0.015 | 2 | **0.0000 %** |
| 44 m, imported LOD0 -> procedural LOD1 (old pop) | 6.222 | 156 | **22.79 %** |
| 55 m, imported per-tree -> imported aggregate (new) | 0.053 | 7 | **0.0000 %** |
| 55 m, imported per-tree -> procedural aggregate (old pop) | 4.518 | 151 | **16.41 %** |

Wind proof uses `VOXEL_DC_BG=magenta` so the sky/cloud motion cannot mask it: two frames 1 s apart
with `VOXEL_ANIM=0` are **pixel-identical** (mean 0.000, max 0); with `VOXEL_ANIM=1` 10.55 % of the
frame (5.70 % of a canopy crop) changes by >8 levels.

## Caveats

- The aggregate is static for all tree kinds. Tree wind therefore ends at the 55 m boundary; the
  12 m fade makes that invisible rather than an abrupt freeze.
- A tree import heavier than 76 triangles will still fall back to procedural LOD1 at 44 m. That is
  the budget rule working, not a defect; a heavy asset needs a watertight simplifier or a far
  proxy of its own before it can keep the imported silhouette at that distance.
- The imported aggregate has more vertices per triangle than the procedural mesh (176 vs 89 per
  tree: the source reuses one POSITION accessor from two primitives, so the loader duplicates the
  shared vertices), but fewer triangles and indices overall.

## Files

- `src/gfx/prop_renderer.zig` — per-tier import selection, CPU import mesh, world-space aggregate,
  tint bake, `windForVertex`, tree wind fade
- `src/gfx/glb.zig` — material names + per-vertex material index
- `src/dc_main.zig` — `VOXEL_TREE_AGG_DIST`, tree wind cutoff
- `assets/tree_pine_small_c.glb` — Kenney Nature Kit 2.1, CC0 (5.4 KB)
- `docs/adr/img/0054-44m-after.png`, `0054-44m-before-pop.png`, `0054-55m-after.png`,
  `0054-55m-before-pop.png`, `0054-wind-off.png`, `0054-wind-on.png`
