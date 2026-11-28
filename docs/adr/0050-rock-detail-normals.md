# 0050 — Triplanar detail normals on every rock

- Status: **shipped** (2026-11-28), tuned conservatively
- Task: Vikunja #106, 15.0
- Follows: ADR 0048 (albedo + normal maps on *imported* props only)
- Asset: `src/gfx/rock030_nrm_512.jpg` — ambientCG **Rock030** normal map, CC0, no attribution

## The gap this fills

ADR 0048 gave textures and normal maps to the 16 imported hero rocks. The 6,131 scatter rocks (and
1,129 trees) are low-poly and vertex-coloured: they have no UVs worth sampling and never will. Their
albedo already comes from `rockTexture()`, a **world-space triplanar** blend of three tiling maps —
so the same projection is the natural place to put a detail normal.

## What was added

- A tiling CC0 normal map, downscaled 1024 -> **512** and re-encoded (176 KB, embedded in the binary).
- `triplanarNormal(world, n, scale, strength)`: samples the map on the three world-aligned planes,
  maps each tangent-space normal back into world space, weights them by how much the base normal
  faces that axis, and perturbs. No UVs, no tangents, no extra geometry — this is the cheap
  approximation rather than whiteout blending, because it runs for 6,131 instances.
- Applied inside the rock draw path only, next to the triplanar albedo, so colour and bump follow the
  same surface features. `u_rock_nrm_on` defaults off in `begin()` and is set per draw, so the hero
  path and every procedural draw that is not a rock are untouched.
- Switches: `VOXEL_ROCK_NORMAL=0` restores the flat-shaded look, `VOXEL_ROCK_NORMAL_STRENGTH=<f>`
  tunes it (default 0.85, scale 2.2).

## Measurements

| | detail normals off | on |
|---|---|---|
| props pass, boulder pose | 1.52 ms | 1.47 ms |
| screenshot pair | smooth facets, lighting varies only with geometry | mottled fine-scale shading across the same facets |

The props difference is inside the run-to-run noise and inside burken's two DPM clock states
(`sky 2.85` vs `1.08` in the two arms), so the honest statement is: **no measurable cost**, not
"0.05 ms faster".

## Evidence

`docs/adr/img/0050-rock-normals-{on,off}.png` — the same boulder crop. The on frame shows grainy,
mottled shading across faces that the off frame renders as smooth gradients; the albedo is identical
in both, so the difference is the perturbation.

## Honest limits

- **It is subtle at the default strength.** At 0.85/scale 2.2 the detail reads as surface grain
  rather than relief. A stronger pass (1.45 at scale 3.4) was built and looked visibly better in a
  frame where the rock had drifted out of shot, so it is *not* shipped: I only ship settings I have
  an A/B for. The knobs are there for the next session to tune with a fixed pose.
- **Rocks only.** Trees keep smooth canopies; bark and leaves want different scales, which is 15.0's
  remaining scope.
- A 512 map is a compromise: at close range the tiling period is visible on large boulders.

## Files

- `src/gfx/prop_renderer.zig` — `triplanarNormal`, `u_rock_nrm*`, upload + bind on unit 7
- `src/dc_main.zig` — `VOXEL_ROCK_NORMAL`, `VOXEL_ROCK_NORMAL_STRENGTH`
- `src/gfx/rock030_nrm_512.jpg` — CC0 (ambientcg.com/view?id=Rock030)
