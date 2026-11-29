# ADR 0063 — A skipped blade cell is retried when room frees

Status: accepted, 2026-11-29
Supersedes nothing; extends ADR 0062.

## Context

ADR 0062 made a full instance buffer degrade instead of exiting: the cell is skipped, the blades stay
alive, and a warning is printed once. The gap was that a skipped cell was never looked at again, so a
transient full buffer (a patch swap that lands several cells in the same few frames) left a bald cell
for the rest of the session even after slots came back.

Trying to close that gap exposed two latent bugs in the allocator, both of which had to be fixed
first:

1. **`compact` was not atomic.** It cleared the free list and reset `used` before checking that the
   live set fits. When a part did not fit, the function returned mid-way with `used` reset and the
   free list gone, while the remaining parts still held their old ranges. Every allocation after that
   could overlap a live cell, and `used` drifted upward.
2. **The skip path rebuilt the same cell forever.** `step` did not exclude skipped parts, so with a
   small cap the startup loop re-entered the same cell on every pass and `buildBladesCell` appended
   another set of blades to it. Measured: 16 GB RSS in 60 s, 100 % CPU, no output.

## Decision

- A skipped cell keeps its blades. **Recovery is an `allocSlot` + upload**, never a rebuild.
- `retrySkipped(alloc, uploads, max)` runs at the top of `takeJob`, so it is evaluated every frame,
  and at most **two cells per frame** land — a backlog must not become a multi-megabyte upload spike.
- `compact` computes the total live size first and returns `error.BufferFull` before touching any
  state; it is a no-op when a slotted part is not `live` yet (initial build, pre-commit swap), because
  resetting `used` there would orphan the ranges those parts hold.
- `step` and `nextMissing` both skip parts with `skipped` set; `step` clears the part's blade list
  before rebuilding it (buildBladesCell appends by contract).
- The per-second stream line carries `holes N  maxhole N` so a stuck field is visible.

## Verification

- Unit test `a cell skipped for lack of room is recovered when a slot frees`: 1000-slot buffer, a live
  cell holding 900, a skipped cell wanting 800. The retry does nothing while the buffer is full; after
  the occupant is dropped the skipped cell lands in the freed range, `skipped_cells` goes to 0 and one
  upload is produced.
- In game, `VOXEL_BLADES_CAP=3000000` (tight: live set is ~2.95 M): walking 40 s gives
  `skipped 0 → 5 → 3 → 0` with 5 recovery events and `holes 8  maxhole 259698`; fps 57.2-60.9, worst
  frame 48.05 ms, no panic.
- Default cap: `skipped 0` throughout a 30 s walk, 59.9-60.9 fps, worst frame 42.19 ms (startup).
- `zig build` and `zig build test` green (84 tests).
