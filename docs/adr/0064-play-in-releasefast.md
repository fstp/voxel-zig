# ADR 0064 — Play in ReleaseFast; a Debug build stalls on streaming

Status: accepted, 2026-11-29

## Context

"The fps drops to 7 when a new area streams in" turned out to be the build mode, not the stream.
Same save (`tree.sav`), same 60 s walk, same machine:

| build | min fps | frames > 50 ms | frames > 100 ms | worst frame |
| --- | --- | --- | --- | --- |
| Debug (`zig build run`) | **7.8** | 21 | 21 | **245.86 ms** |
| ReleaseFast | 60.1 | 0 | 0 | 26.22 ms |

`zig build run` builds Debug by default and a full debug allocator, safety checks and unoptimised
mesh building make a patch swap cost ~200 ms instead of ~20 ms. The tell is in the log around a slow
frame: `scatter props … 55.8 ms`, `ao: 64x64 in 11.47 ms`, and the terrain mesh slices all at once.

A 200 s walk in ReleaseFast over 25 patch swaps produced no frame over 50 ms and no compaction, and
blade uploads never exceeded 3.85 ms for 3.6 MB, so the release path is not implicated either.

## Decision

- **ReleaseFast is the playable build.** `zig build run -Doptimize=ReleaseFast`.
- The exe prints its build mode on the first line (`dc spike dc-modules-1  fast`) and, when it is not
  fast, a one-time warning naming the cost and the fix. Silent degradation is the failure mode we hit.
- `build.zig`'s header says the same.
- Streaming instrumentation stays: the per-second stream line carries `skipped/holes/maxhole`, and any
  upload over 2 MB or 4 ms prints ranges, megabytes, milliseconds, compaction count and how many cells
  the last compaction moved. That is how the release path was cleared.

## Consequences

- Debug remains the right build for tests and for catching safety violations, just not for playing.
- If a streaming stall reappears in ReleaseFast, the upload/compaction line now names the suspect
  instead of leaving a single 130 ms frame with no attribution.
