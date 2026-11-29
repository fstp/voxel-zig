# ADR 0072 — Aerial perspective: the fog colour is the sky

Status: accepted, 2026-11-29

## Problem

The world ended at the 256 m patch edge, in a line. The fog that was supposed to hide it was a
constant colour added with a fixed sun tint, and it was far too thin: at eye height 56 m the
analytic height layer (density 0.0045, H = 20) leaves **T = 0.73 at 256 m**, 0.83 from 66 m up, and
0.97 at 100 m. So the last terrain was 75-97 % visible against a sky it could never match.

## What the state of the art actually says

Hillaire's production-ready atmosphere (EGSR 2020) stores in-scatter and transmittance per (view
direction, distance) in a 32x32x32 frustum LUT and composites `scene * T + inScatter`. Its cost is
real but tiny (a published OpenGL port measures 0.036 ms for a 64x64 sky-view LUT and 0.03 ms for a
64x64x32 aerial LUT on a GTX 1060). The property that matters is not the LUT: it is that the far
field converges to **the sky in that direction**, so no silhouette ever meets a colour it does not
match.

The cheaper version of the same rule is older than the paper and appears in every practical
discussion of this problem: render the sky, sample it as the fog colour. Any flat colour leaves a
visible clip in every direction except the one it was picked for, and it cannot brighten toward the
sun.

## Decision

**One shared snippet, `src/gfx/atmosphere.zig`, spliced into every surface shader after `#version`.**
It provides `skyRadiance`, `hgPhase`, `fogTau` and `applyAerial`, so terrain, water, grass and props
all fade to the same sky the sky pass draws.

- In-scatter is `skyRadiance(view direction)` scaled by `0.82 + 0.35 * HG(cos, 0.76)`. The phase term
  replaces `pow(dot, 6)`, which cannot tell a twenty-degree glance from a five-degree one.
- The height layer stays as it was (Decima's closed form).
- **A distance veil** sits on top of it: `veil * (1 - exp(-max(dist - start, 0) / 170))`, thinned by
  `exp(-(eye.y - base) / 130)`. It saturates, so the far field converges to one haze value instead of
  fading to white, and the near field stays clear because it starts at 70 m. `veil` is a maximum
  optical depth (2.6), not an extinction. A linear veil was tried first: from 150 m it turned the
  whole frame into a white-out, because a camera above the layer looks through the same medium for a
  long way.
- **Below the horizon the sky draws ground haze**, continuing the gradient's own value at dir.y = 0
  and darkening downward, so a high camera never sees the world floating in a hole.
- **The far ranges are blended, not added.** They used to be added to the sky, which made the
  horizon band brighter than the haze just below it and drew the hard line the whole change was
  meant to remove. They now return (colour, coverage) and main mixes toward them, darker than the
  sky, with their bases continuing below the horizon.

## Also fixed

`src/gfx/sky_frag.frag` was a dead copy of the sky shader; the one that compiles is
`src/shaders/sky_frag.frag`. The cirrus, altocumulus and far-range work in ADR 0069 went into the
dead file and had never rendered. That content now lives in the real shader, in the right order:
high decks composited first, the volumetric cumulus in front of them, ranges behind everything. The
dead file is deleted.

## Measured

- Open sea, 60.6 fps, worst frame 16.80 ms, sky pass 4.94 -> 5.44 ms (it now actually draws the
  high decks and ranges).
- Same pose with `VOXEL_FOG_VEIL=1.8` and `=3.2`: the visible difference at 150 m is small, because
  the veil has not saturated there; the parameter matters at the patch edge, not in the near field.

## Not done

No aerial-perspective LUT. It buys correct per-pixel sky in-scatter when the sky itself is expensive
to evaluate; ours is a seven-constant gradient, and the pass costs 0.1 ms. If a real atmosphere model
lands later (sky LUT, multiple scattering), `applyAerial` is the single place to swap in the LUT
lookup.
