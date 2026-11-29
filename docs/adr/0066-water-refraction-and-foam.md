# ADR 0066 — Depth refraction and crest foam

Status: accepted, 2026-11-29. Extends ADR 0065.

## Context

With displacement and a planar reflection in place, shallow water still read as a pale sheet: the
surface was alpha-blended over the terrain, so the bed sat *behind* the water instead of being seen
*through* it, and nothing marked the wave crests.

## Decision

**Refraction.** Before the water pass the frame (terrain, grass, props — everything drawn so far) is
blitted into a half-resolution colour target. The water shader samples it with a UV bent by the
surface slope, converts the display-encoded sample back to linear, absorbs it per channel with depth
(`exp(-depth * vec3(1.60, 0.55, 0.40))` — red first, which is what makes a sandy bed read turquoise
instead of milky), adds the water body as `1 - exp(-depth * k)`, and **composites opaquely**
(`alpha = 1`). Compositing opaquely matters: blending would count the bed twice, once through the copy
and once through the framebuffer.

**Crest foam.** The vertex shader now carries the Gerstner height. Foam appears where the surface is
near the top of its swing (`smoothstep(0.35, 0.85, wave / 0.30)`), modulated by two crossing sine
trains so it does not look like a contour line, and only where the water is deeper than ~0.6 m — a
shallow lagoon has ripples, not whitecaps. The shoreline band stays as it was, narrowed to 0.45 m.

**Per-train fade.** The old single distance fade killed every train at the same rate, which erased the
swell long before the horizon and starved the crest foam. The 58 m and 23 m trains now survive to
520 m; the 11 m and 5.5 m ones fade by 200 m, where the 2.67 m grid can no longer resolve them.

## Measurements (4K, tree.sav)

- fps 60.7-60.9, worst frame 16.85-16.87 ms (ADR 0065 baseline: 60.5-60.6 / 16.86)
- passes: water 0.10-0.23 ms, reflect 0.72-1.00 ms; the refraction blit is folded into the water pass
- `VOXEL_WATER_REFRACT=0` vs on: mean absolute difference 5.57 in the lower half, 82,182 pixels over 8
  levels

## What this does and does not fix

The lagoon now reads turquoise over its sandy bed with a foam edge and ripple distortion. It does not
produce whitecaps in a 4-6 m lagoon: the trains that would break are 0.2-0.4 m tall, and the fade
keeps them subtle past 200 m. Deeper water or steeper wave parameters are the knob
(`amp[0..3]`, `q[0..3]` in the vertex shader), not more foam.

## Switches

`VOXEL_WATER_REFRACT=0` disables the copy and the refraction branch (falls back to alpha blending).
