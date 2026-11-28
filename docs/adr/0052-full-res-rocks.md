# 0052 — Full-resolution imported rocks near the camera; decimation was the wrong lever

- Status: **shipped** (2026-11-28)
- Supersedes the decimation approach in ADR 0051
- Trigger: the user saw holes in the decimated rock, and was right

## What was wrong

ADR 0051 decimated `moon_rock_02` (3,304 tris) to 600 with `fast_simplification` and nearest-vertex
UV transfer. The result renders **holes and a thin flap on the top-left of the boulder** — the
decimator opened the surface, and the source has open boundary patches that a quadric collapse
exaggerates. Nearest-vertex UV transfer also smears at seams.

The cost argument for decimating was wrong as well. Measured at the boulder pose, same clock state:

| | props pass |
|---|---|
| procedural rock | **1.49 ms** |
| decimated 600-tri imported rock | **1.82 ms** (+0.33) |
| **full-resolution 3,304-tri imported rock** | **1.80 ms** (+0.31) |

Decimating saved **0.02 ms** over the full mesh — the props cost is texture fetches and overdraw, not
vertex transformations at these instance counts. So the decimation bought nothing and cost geometry
quality.

## What ships instead

The hero-rock rule is now explicit rather than "the nearest 16":

- `HERO_ROCKS = 96`, and a new `HERO_DISTANCE = 32 m` gate in `updateHeroSelection`: every rock
  within 32 m that is in front of the camera uses the **imported full-resolution mesh** with its own
  diffuse and normal maps; everything further uses the procedural rock with the triplanar detail
  normals from ADR 0050.
- 96 x 3,304 triangles is ~317k triangles of near rock, which is what the +0.31 ms buys.

Screenshot at the boulder pose: three rocks, all solid, no holes, no flaps, photographic stone detail
with real cracks. That is the shape of rock the procedural mesh could never reach.

## What happens to the decimated assets

`assets/rock_dec_600.glb` and `rock_dec_200.glb` stay in the tree as evidence, but
**`VOXEL_ROCK_GLB` is not the path forward**: it swaps *all* scatter rocks for one mesh, so it needs
either decimation (holes) or 20 M triangles. The hero rule is the correct structure — near detail,
far proxy — and it is the same rule trees already use.

If decimation is wanted later (for a *far* LOD between 32 m and the aggregate), it needs a
watertight-preserving simplifier or a manual pass, plus seam-aware UV transfer. Not worth it while
the full mesh costs 0.02 ms more.

## Files

- `src/gfx/prop_renderer.zig` — `HERO_ROCKS 96`, `HERO_DISTANCE 32`, distance gate in `updateHeroSelection`
- `assets/moon_rock_02.glb` — full-resolution CC0 rock (Poly Haven), textures embedded
- ADR 0051 — the decimation experiment this replaces
