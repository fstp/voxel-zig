# ADR 0062 — A full blade buffer degrades, it does not exit

Status: accepted, 2026-11-29

## Context

The blade stream owns a fixed instance buffer (4 M blades by default). `takeJob` and `step` returned
`error.BufferFull` when no range could be found, and `dc_main` propagates errors out of `main` — so a
patch dense enough to exceed the buffer killed the process with a Zig error trace instead of
degrading. Long walks put `used` at 3.73 M and 3.91 M of 4 M, which is close enough to matter.

## Decision

**Full buffer = drop the cell, keep running.** On `allocSlot` failure both paths compact the live
ranges once and retry; if it still does not fit, the cell is marked `built` (so it is not retried
every frame), its CPU blades are cleared, `skipped_cells` increments, and a single warning is printed:

```
blades: instance buffer full (N slots) - dropping cells instead of failing; raise VOXEL_BLADES_CAP
```

The result is a bald cell in the field, which is visible and recoverable, instead of a process exit
that is neither.

**Capacity is configurable.** `VOXEL_BLADES_CAP` overrides the 4 M default without a rebuild, and the
per-second stream line now carries `skipped N` so the condition is visible while it happens.

## Verification

- `VOXEL_BLADES_CAP=50000` (smaller than a single cell): the game starts, prints the warning once,
  reports `skipped 28` of 32 cells, `slots 0/50000`, and keeps running at ~60 fps with no panic.
  Before this change the same run would have exited with `error.BufferFull`.
- `VOXEL_BLADES_CAP=400000`: starts and holds 60.7 fps.
- Default cap: unchanged behaviour at `tree.sav` (60.7 fps, worst 16.8 ms).
- `zig build` and `zig build test` green.
