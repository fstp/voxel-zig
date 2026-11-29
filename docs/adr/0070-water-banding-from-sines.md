# ADR 0070 — Water banding: foam and chop come from noise, never sines

Status: accepted, 2026-11-29

## Symptom

Seen from a low camera over the bay at (96, 66, 150), the sea carried a set of parallel light
stripes, evenly spaced, running across the whole surface. They survived every load-time change that
looked like the obvious culprit.

## What it was not

Each of these was switched off on its own, in the real binary, and the stripes stayed:

- planar reflection (`VOXEL_WATER_REFLECT=0`),
- refraction (`VOXEL_WATER_REFRACT=0`),
- shadows (`VOXEL_SHADOW=0`),
- the near chop (`VOXEL_WATER_CHOP=0`) and the far ripple (`VOXEL_WATER_FAR=0`),
- and the wave spectrum itself, rebuilt from four fixed trains to six with non-harmonic
  wavelengths and two slow "weather" fields that bend direction and thin amplitude.

## What it was

The shore foam:

```glsl
float foam = 1.0 - smoothstep(0.0, 0.45, depth);
foam *= 0.55 + 0.45 * sin(v_world.x * 0.9 + v_world.z * 0.7 + u_time * 1.6);
```

Two mistakes stacked:

1. **Whiteness keyed on shallowness.** The grid covers the whole patch, including ground at or
   below sea level, so `depth` is ~0 over wide shelves and every one of those fragments was fully
   foamed. That is a sheet of white, not a shoreline.
2. **A sine of world position.** Multiplied into that sheet it produced exactly the stripes: one
   direction, one wavelength. Water with a periodic term in it is a corrugated sheet.

`VOXEL_WATER_TERM=2` (paint the foam term) showed the term covering the surface; `VOXEL_WATER_TERM=1`
(paint depth) showed it black, i.e. depth ~0 over the whole area.

## Decision

- Shore foam is a **ribbon**: `smoothstep(0.0, 0.06, depth) * (1 - smoothstep(0.09, 0.30, depth))`,
  peaking around 7 cm and zero both at the waterline and by 30 cm. Shallow water is teal, not white.
- Foam is broken up by `vnoise`, never a sine of world position.
- The near chop is the **gradient of value noise**, not three fixed sine trains. Sines at 2.9 and
  5.3 per metre read as a machined corrugation at any angle where the eye takes in the surface.
- The far ripple is three noise-phase-modulated trains rather than one sine — same reason.
- The Gerstner spectrum keeps six trains and the weather fields; they were not the bug, but four
  trains with two dominant made every crest parallel and are what made the pattern legible.

## Diagnostics kept

- `VOXEL_WATER_TERM=1|2|3` paints depth, foam, fresnel.
- `VOXEL_WATER_REFLECT=0`, `VOXEL_WATER_REFRACT=0`, `VOXEL_WATER_CHOP=0`, `VOXEL_WATER_FAR=0`,
  `VOXEL_WATER=0` skip one contribution each.
- `VOXEL_DEBUG_SNOW=1` still paints the snow mask.

Painting one term full-screen is what turned this from a guessing game into two builds. Same lesson
as the snow patchwork (ADR 0069).

## The "hole" under it

The water grid draws over ground the terrain does not show from every angle — but that is not a hole
in the mesh. The pose was 10 m inside a hill, so the culled back faces read as open sky; see ADR 0071.
The water now discards `v_depth < 0.02`, so it no longer paints a sheet under land.
