# 0051 — Scatter rocks use the downloaded mesh, decimated, with its own maps

- Status: **shipped, off by default** (2026-11-28)
- Task: Vikunja #107 (15.1), rock half. The tree LOD chain is still open.
- Source: Poly Haven `moon_rock_02` (CC0), 3,304 triangles, UVs + diffuse + normal
- Decimation: `fast_simplification` (quadric edge collapse, MIT) + UV transfer

## Why

ADR 0050 proved the point by failing at it: a tiling normal map projected triplanar onto a
48-triangle procedural boulder buys mottled grey, not rock. The constraint is the mesh and the UV-free
projection. The downloaded mesh has real UVs, a real silhouette and a normal map authored for that
surface — it just needed to fit the scatter's budget.

## Pipeline

1. **Decimate** `moon_rock_02` with `fast_simplification` to **600** and **199** triangles
   (`scratch/decimate_rock.py`).
2. **Transfer UVs** by nearest original vertex. `fast_simplification` carries positions only, so
   without this the textured rock would sample garbage. Brute-force nearest neighbour is fine at this
   size (363 x 1,847 comparisons).
3. **Repack** as GLB with the original diffuse + normal JPEGs embedded (`scratch/pack_rock_glb.py`),
   so one file is the whole rock.
4. **Load** with the existing GLB reader; `replaceRockMeshFromGlb` swaps the scatter rock mesh and
   switches the rock draw from the triplanar albedo path to the UV-sampled albedo + normal path that
   already existed for hero props.

## Measurements (boulder pose, matched GPU clock state)

| | procedural rock | decimated GLB rock (600 tris) |
|---|---|---|
| props pass | **1.49 ms** | **1.82 ms** (+0.33 ms, +22 %) |
| frame | 60.6 fps | 60.6 fps |
| image | mottled grey lump | photographic stone with real cracks, facets and normal detail |

Frame-to-frame difference in the same pose: **mean 0.43, 2.14 % of pixels over 8** — the change is
confined to the rock silhouettes, as it should be.

## Verdict

The decimated mesh at 600 triangles with its own maps looks like rock in a way the procedural mesh
never will, for +0.33 ms on the props pass. That is the right trade for anything the player gets close
to, and it is why "use the downloaded mesh" was the correct instinct.

## Why it is off by default

- 600 triangles x ~6,000 instances is 3.6 M triangles of rock, which only makes sense with a distance
  LOD — the 199-triangle variant exists for that and is not wired yet.
- The decimation is naive: UV seams are not preserved (nearest-vertex transfer), so a close look at a
  seam will show stretching. Invisible at scatter distance, wrong for a hero rock.
- `VOXEL_ROCK_GLB=<path>` turns it on; the procedural path stays the default until the LOD selection
  exists.

## Files

- `assets/rock_dec_600.glb`, `assets/rock_dec_200.glb` — decimated, textured, 1.4 MB each (textures
  dominate)
- `src/gfx/prop_renderer.zig` — `replaceRockMeshFromGlb`, UV-textured rock branch in `drawRocks`
- `src/dc_main.zig` — `VOXEL_ROCK_GLB`
- `scratch/decimate_rock.py`, `scratch/pack_rock_glb.py` — the pipeline, reproducible
