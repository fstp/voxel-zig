# ADR 0068 — The mesher's vertical slab must cover the height field

Status: accepted, 2026-11-29. Fixes the flat tops and the floating props from ADR 0067.

## Context

After the mountains were raised to a 108 m peak, two symptoms appeared: summits that looked like
flat-topped mesas, and rocks and snow patches apparently floating in the air above the ridges.

Both were one bug. `meshChunkInto` samples a **fixed vertical slab**:

```zig
const ny_cells: usize = 71; // y 20..92: covers the terrain's peak near 87 with room below
```

Everything above y = 92 was never meshed. The summit was cut off (the "mesa"), and every prop placed
on the real surface above 92 m had no terrain under it (the floaters). The placement code was always
correct — which is why the earlier checks came back clean:

- mesh vs field: within ±2.3 m (comparing *existing* vertices, none of which were above 92)
- prop vs field: 0.01 m (props were exactly on `heightAt`)

The measurement that found it was the **nearest terrain vertex to the highest props**:

| before | after |
| --- | --- |
| rock at (-95,77) y 112.2, nearest mesh y 92.2 (12.20 m away) | y 112.2 vs 112.1 (0.16 m away) |
| rock at (-149,115) y 111.0, nearest mesh y 92.8 (10.20 m away) | y 111.0 vs 111.0 (0.53 m away) |

A nearest vertex 6-12 m away in a 1 m-cell mesh is the tell: there was nothing there to be near.

## Decision

- `ny_cells` goes to 116 (y 20..136) with a comment tying it to the height field's range. The peak is
  ~120, the field's floor is 40, and the sea is 55.
- The slab is **not** a tuning knob: any future change to `heightAt`'s amplitude has to move it.
- `scatter.buildProps` clips every prop list to the patch rect before returning, so a prop can never
  be drawn where no terrain exists (the lattices can accept a cell up to half a step outside).
- Diagnostics kept behind `VOXEL_DC_MESH_CHECK=1` (mesh vs field, prop vs field, prop rect vs patch,
  and the nearest-vertex probe) and `VOXEL_PROP_HIDE=rocks,snow,...` (skip one prop class at a time).
  These are what narrowed the bug; the pixel hunt through a RenderDoc capture did not.

## Measurements

- Mesh: 182,241 verts / 143,669 quads (was 156,479 / 120,712 with the cut)
- Synchronous rebuild: 120.1 ms (was 73.9 ms) — that path only runs on the V key; the streamed swap
  still slices it across frames
- 30 s flight: 22 patch swaps, 59.7-61.3 fps, worst frame 41.71 ms (swap frames)
- `zig build test`: green (83/83)
