# 0076 - A 3x3 ring of resident terrain patches

Status: accepted (2026-11-30). Task 15.36a.

## Context

The world was one terrain patch of 256 m (8 chunks of 32 m), re-centred on the player every
32 m. Two things follow from that, and both were reported as bugs:

- **The edge is always visible.** The ground ends 128 m from the camera in the worst direction,
  which is inside the fog but not inside the horizon. Walking toward the edge showed the seam
  where the mesh stops.
- **Every 32 m the ground under the player is rebuilt.** The patch is re-meshed, re-uploaded and
  flipped. Nothing about that is visible in a still frame, but the swap is where the LOD and the
  fade bands of everything living on the patch change, and it happens four times a second at
  sprint speed.

The water had the same shape of bug (ADR 0074, fixed in `cb8f856`): a single patch that is
rebuilt as the player moves, with a brief window where plane and depths disagree.

## Decision

Keep **nine patches resident** - the patch containing the player and its eight neighbours - and
never rebuild the one under him.

- **Cells are whole patches on a fixed grid.** `base = floor(patch_origin / PATCH) * PATCH`, cells
  at `base + i*PATCH`. Aligning to the chunk-sized `patch_origin` instead made three cells rebuild
  every 32 m: the ring moved as fast as the old single patch and bought nothing.
- **The ring is filled ahead of the player, nearest first.** One cell is meshed at a time, four
  chunks a frame - the same budget the single-patch stream used - so a 64-chunk patch lands in
  ~16 frames. A cell entering the ring is ~256 m away when its build starts.
- **The swap costs nothing.** `patch_origin` still advances a chunk at a time for the scatter, the
  blade field and the sea, but the terrain is already resident: the swap re-points `renderer.front`
  at the cell's slot and calls `water.commitPending()` in the same block. Measured 0.4 ms, against
  15-20 ms for the old mesh upload.
- **One AO bake per slot.** Each ring patch carries its own 64x64 heightfield-AO texture and the
  origin it covers; a neighbour lit by the centre's bake is a different picture.
- **Edits mark the touched cells `stale`.** The old mesh keeps drawing while the cell is re-meshed,
  so a carve appears without the ground vanishing for a third of a second.

## Consequences

- The ground now extends 768 m from the player (three patches across), and nothing is rebuilt where
  he stands: 0 mesh uploads across 528 m of flight, 14 patch builds (8 at startup, 3 per 256 m
  boundary), each cell built exactly once.
- Cost at 4K on the spawn panorama: 1.21 M vertices submitted instead of 138 k, 47.5 fps instead of
  50.8 (worst frame 21.8 ms). In flight over open ground it is 59-62 fps.
- The scatter, the blade field and the sea are still **centre-patch only**, so props and grass stop
  at 256 m and the hero-tree LOD (4096 m) is drawn where there is no ground at all - trees float
  above the fog line at the edge of the ring. That is 15.36b (sea tiles) and 15.36c (per-cell
  props), and it is the next visible artefact to fix.
- VRAM: nine slots of ~4.4 MB vertices plus 4 KB of AO each, ~40 MB.

## 15.36b - one sea tile per cell

The sea took the same treatment. It used to be a single 256 m grid, double-buffered through the
terrain swap: rebuilt every 32 m, dead reckoned against the terrain origin, and absent beyond
128 m from the camera. Now every resident cell carries its own tile in the water renderer slot with
the same index - `buildTile` does the depth walk when the cell is meshed, `drawTile` binds that
tile's own origin, and `ringSync` drops the tile of a cell that leaves the ring.

Nothing about the sea is rebuilt while the player is on it any more, so the 15.35 class of bug (a
plane drawn at one origin with another origin's depths) is now structurally impossible: there is no
swap to keep in step. 12 tiles built over a 480 m coastal flight, all with clean depth ranges.

## 15.36c - props across the ring

Props were rebuilt for the pending patch and uploaded at the swap, so they stopped at 128 m while
the ground ran to 768 m. Each cell now keeps its own prop set and the drawn set is their union.

- `ring_props[slot]` is built in the ring build loop, after the mesh, the AO bake and the sea tile
  (5.2 ms per cell), and freed when the cell leaves the ring.
- The union is rebuilt only when a cell lands or is evicted: one instance upload for the whole
  ring (~3600 instances, 8 cells at the spawn).
- The centre patch's scatter still builds the blade field's blocker index; it no longer owns what
  is drawn.
- Grass stays centre-bound and already fades to nothing at 72-96 m (`ACTIVE_RADIUS` 96, fade 24),
  far inside the 256 m cell, so there was no meadow edge to fix.

Cost: 46.0 fps / worst 22.6 ms at the 4K spawn panorama, against 47.5 / 21.8 before. A 200 m tree
cut measured identical (46.0 either way) and was dropped.

## Alternatives rejected

- **A larger single patch** (512 m): the same rebuild-every-32-m pop, four times the vertices
  submitted for the whole patch, and the edge just moves.
- **Rebuild the centre patch in place instead of double buffering**: shows a half-built mesh.
- **5x5 ring**: 25 patches, ~3.3 M vertices, and the outer ring is beyond the fog where nothing can
  be seen; 3x3 already reaches past the fog distance at ground level.

## 15.39 - follow-ups: missing ground, hitches, edits

**Missing ground.** RenderDoc (`ground_glitch_frame772.rdc`) showed the neighbour slots' index
buffers ending at 288,000 indices, zeros after that, so whole areas of ground were never drawn. The
causes, all fixed:

- The per-frame slice budget assumed one index per vertex; a quad mesh has ~4.75. Slices are now
  12,000 vertices and 60,000 indices per frame (~720 KB), with `slotFits` growing the buffer before
  slicing a dense patch, and a cell is published only once every chunk is meshed *and* 100 % of both
  buffers is uploaded (`patch_ring.uploadComplete`).
- `uploadSlotSlice` bound `ELEMENT_ARRAY_BUFFER` with whatever VAO was current, which rebinds that
  VAO's index buffer; it now unbinds the VAO first.
- The blade pipeline cleared `next_verts`/`next_idx` while a ring build was using them.
- Ring bookkeeping moved to `src/world/patch_ring.zig` with tests: base alignment, no zombie
  `.building` cells after an eviction, `.stale` cells keep drawing until their rebuild lands.

**Edits.** An edited cell rebuilds into `DcRenderer.STAGING_SLOT` (a tenth slot) while its old mesh
stays drawn, then swaps in on the same frame as its sea tile (edit-aware `dc_world.waterDepthAt`),
AO and props. The grass cells under the sphere regenerate through the blade job pipeline
(`Stream.invalidateNear`) and keep their old blades until the new ones land, so a carved shoreline
floods with no blades left standing in the pit. `edits` reserves headroom so a blade job reading
`edits.items` never sees a reallocation; the props job takes its own copy.

**Hitches at the boundary.** The finish work that used to land on the publish frame (sea tile, AO,
props 5.2-6.0 ms, union) is spread over separate frames, the props scatter runs on the Io pool and
is polled, the chunk meshing has a wall-clock budget per frame (`VOXEL_RING_MESH_MS`, default 3)
and runs after the swap. Blade blockers come from the props union. ADR 0077 covers the driver-side
stalls found on the way.

**Per-slot frustum culling** (`VOXEL_RING_CULL=0` to disable): 9/9 -> 6/9 slots at the spawn
panorama; terrain 1.38 -> 1.24 ms, water 0.58 -> 0.39 ms GPU.

**Result** at the 4K spawn panorama, free-running, with ADR 0078's tree chain: 62.6 fps / 15.97 ms
(46.0 fps / 22.6 ms when this ADR was accepted). Flight across two boundaries: worst frame
15.0-17.6 ms in boundary seconds against 11.6-15.5 ms elsewhere; exactly 3 `ring: patch` per
256 m; no `swap breakdown` line.

**Still open:** water tiles have no LOD; an edit on a cell border re-meshes up to four patches;
`VOXEL_RING=0` (the single-patch path) was removed rather than kept as a fallback.
