# 0077 - Frame pacing: glthread off, polled jobs, explicit swap targets, free-running default

Status: accepted (2026-11-30). Task 15.39.

## Context

The 15.39 flight test (fly -Z from z 124 to -308, 14 ring patches) showed 25-31 ms frames at every
256 m ring boundary and on frames where grass partitions landed. Instrumenting it showed that most
of those frames were not CPU or GPU cost at all:

1. **Mesa glthread.** radeonsi (Mesa 25.2.8) runs GL on a second thread by default. Any
   `glBufferData`/`glBufferSubData` carrying more than ~8 KB makes the app thread wait until the GL
   thread has drained, and the GL thread itself sits in the previous frame's vsync-blocked swap.
   The first such call in a frame (the hero-tree instance upload in cascade 0) blocked 16-22 ms.
   The same wait made the props-union rebuild "take" 16-22 ms and a 0.6 MB blade upload 16 ms.
   `VOXEL_SLOW_FRAMES=1` located it (`c0.trees 21.9 ms`); `mesa_glthread=false` removed it.
2. **Swap interval 2 at 120 Hz.** Mesa derives the target vblank from the last *completed* swap plus
   the queue depth. After one long frame the cadence can lock into frames shown for 3 then 1 vblanks
   (30x 3v + 30x 1v per second) and stay there until the next hitch. The fps counter still reads 60;
   the picture judders. Screenshot grabs in the carve test triggered it reliably.
3. **Blocking awaits.** `Stream.takeJob` awaited the blade job; a dense cell that took longer than a
   frame blocked the main thread 13-19 ms.
4. **A synchronous timer query.** `SkyRenderer.draw` began its own `GL_TIME_ELAPSED` inside the
   caller's `q_sky` and read `QUERY_RESULT` immediately: invalid nesting and a sync point.

CPU loop time alone was misleading throughout (work after the swap, or a wait moved to another GL
call, changes it without changing what is shown), so a presentation counter was added first.

## Decision

- `Window.init` sets `mesa_glthread=false` before SDL loads the driver, unless the variable is
  already set (A/B). The engine's CPU side is ~2 ms per frame; glthread has nothing to win here.
- **Free-running by default** (swap interval 0, no cap), by the user's call: the fps figure is the
  engine's real headroom. `VOXEL_DC_FPS=120` syncs to every vblank. `VOXEL_DC_FPS=60` shows each
  frame for exactly two vblanks via `glXSwapBuffersMscOML` with an explicit target
  (`Window.setPacing`: previous target + 2, or the next vblank when already late), which re-locks
  the cadence after a hitch; `VOXEL_DC_PACE=0` restores the driver's swap interval 2.
- `PresentClock` (GLX_OML_sync_control) logs `present: 1v .. 5v+` once per second: how many vblanks
  each completed swap stayed on screen. Meaningful whenever vsync is on.
- Blade jobs and the new ring props job are **polled** (an atomic `done` flag set by the worker) and
  picked up on a later frame; nothing on the frame path awaits a worker.
- The sky renderer has no timer query of its own; the HUD's sky time comes from `q_sky`.
- `VOXEL_SLOW_FRAMES=1` prints per-section CPU stamps for any frame over 20 ms.

## Measured (4K, burken, RX 9070 XT)

- glthread off: props-union rebuild 0.3-1.4 ms (was 16-22), blade uploads 0.9-1.9 ms (one was 16),
  no BufferData stall in the shadow pass.
- Paced 60, carve test with two screenshot hitches: back to 2v within the same second after each
  hitch, 3 of 3 runs; with the driver's interval 2 the 3v/1v lock persisted for the rest of the run.
  Flight paced at 60: 61 swaps per second at exactly 2v in every second, ring boundaries included.
- Free-running flight: 70-97 fps; worst frame 11.6-15.5 ms in ordinary seconds and 15.0 / 17.6 /
  16.4 ms in ring-boundary seconds (19-23 ms before the props worker and the meshing budget of 0076).

## Consequences

- Free-running tears on this monitor. It is VRR capable (`vrr_capable: 1` on DisplayPort-1) but the
  X server's `VariableRefresh` option is off; enabling it (Xorg restart) would make free-running
  tear-free below 120 fps.
- GL calls run on the main thread again. If a future CPU-heavy pass wants glthread back, the
  per-frame uploads must first move to persistent mapped buffers.

## Alternatives rejected

- **Keep glthread, upload through persistently mapped buffers.** Correct but a rewrite of every
  per-frame upload (instances, blades, ring slices) for no measured CPU gain.
- **`glFinish` after swap.** Waits for rendering, not for the flip; it does not fix the 3v/1v lock
  and costs the CPU/GPU overlap.
