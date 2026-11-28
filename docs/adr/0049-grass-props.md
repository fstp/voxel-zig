# 0049 — Grass stops at props: blade rejection against the scatter's own prop lists

- Status: **shipped** (2026-11-28)
- Problem: blades are placed from terrain height alone, so grass grows through rocks, tree trunks and bushes
- Approach: reuse `buildProps`' prop lists as the blocker source — never a second placement path

## Why it looked wrong

Depth testing already hides blades *inside* a rock. What it cannot hide is a blade that starts
underneath a rock and pokes out of its **top surface or silhouette**, and a blade rooted in a tree
trunk that waves in the wind while the trunk does not. The meadow also visually "eats" low rocks,
because blades are 0.3-0.6 m and a scatter rock is ~0.3 m.

## Design

`scatter.buildProps` already computes the patch's exact trees, rocks and bushes deterministically.
Those arrays are the blockers:

1. **`BlockerIndex`** — a uniform hash grid (~4 m cells) over prop positions, built once per patch,
   queryable as "is there a prop within pad of (x, z) whose top is above this height".
2. **Per-kind footprints, not one radius.** A tree's *spacing* radius is 3 m but its trunk is a few
   tenths of a metre; using the spacing radius would delete the meadow around every tree. Radii are
   shared constants with the builders, multiplied by the instance's `scale`, and a blade is only
   rejected when its base is below the prop's top.
3. **`buildBladesCell` takes an optional `?*const BlockerIndex`** and rejects a *clump* whose centre
   is inside a footprint (per-blade tests would be noise at 1-2 m clump scale). Optional so tests and
   prop-less call sites keep their current behaviour exactly.
4. **`blade_stream` owns the index** for the patch and passes it to every cell build, including the
   worker-job path; null before the first props exist, which behaves as today.

The important property is that both sides read the **same** prop lists. Re-deriving placements inside
the blade builder would eventually disagree with the renderer's props and put holes where nothing is
drawn — or leave blades inside a rock that has moved.

## Measurements

| | before | tuft-centre test | + per-blade test |
|---|---|---|---|
| Blades, tree.sav | 2,978,891 | 2,952,178 (-0.90 %) | **2,927,447 (-1.73 %)** |
| Blade build (off-frame, worker) | 254.7 ms | 277.2 ms | **328.9 ms** |
| `VOXEL_BLADE_CHECK=1` | **broken** (2,978,891 vs 2,250,493, `equal false`) | — | `equal true`, 2,927,447 |
| Props | 1129 trees / 55 bushes / 6131 rocks | unchanged | unchanged |
| Frame, tree pose | 60.6 fps, worst 16.8 ms | — | **60.6 fps, worst 16.96 ms**, grass 2.89 ms |

Two things the numbers make clear:

1. **The tuft-centre test alone leaves blades in the rock.** A 1-2 m tuft whose centre is outside a
   0.5 m boulder still throws individual blades across its surface, which is what the eye catches.
   Adding an exact per-blade test inside the tuft loops removes a further 24,731 blades (0.83 %) and
   is what actually clears the rock.
2. **`VOXEL_BLADE_CHECK=1` had been silently failing since ADR 0045**: that ADR changed the stream's
   cell gate to "any part of the cell inside `ACTIVE_RADIUS`" but `build()` kept the centre test, so
   the check compared 2,978,891 streamed blades against 2,250,493 from a full build. Extracting
   `cellHasBlades()` and using it in both paths fixes it; `build()` now covers ~32 cells instead of
   ~22. The check is the only thing that proves streaming is lossless, so it had to be repaired
   before its `equal true` could mean anything for this change.

## Verification

- New tests: `blocker footprint is the prop mesh's size`, `a blocker rejects the clump it covers and
  leaves its neighbour` (349 of 119,359 blades removed around the blocked clump, neighbour kept),
  `stream builds cells against the blocker index it holds`, and the worker-vs-serial test now runs
  with blockers (`stream: worker job matches serial build with blockers`). 81 tests pass.
- The world-anchoring test and the stream-vs-full-build hash must still match: rejection has to be a
  pure function of world position.
- Screenshots at the boulder pose: before/after in `scratch/clip/` (the before crop has blades
  crossing the rock face; after, the face is clear with blades only in front of it).

## Cost

The rebuild cost is real but off-frame: +74 ms on a 254 ms worker build (29 %), against a frame that
does not move. That is the right side of the budget to spend, but it does mean a patch swap now
carries ~329 ms of blade generation, which matters for the streaming latency measured in ADR 0041.
