# ADR 0067 — Higher ridged mountains and snow that behaves like snow

Status: accepted, 2026-11-29

## Context

The terrain was `56 + 22 * fbm(0.009) + 3 * detail`: about 49-73 m, so the 68 m snow line clipped a
thin band near the very top and the mountains read as bare grey rock. The snow rule itself was
altitude-only, gated on the *geometric* normal, which puts snow on flat ground at height and leaves
every steep face bare — the opposite of how snow behaves on a mountain.

## Research (what the field does)

The rule-based consensus (UE5 landscape materials, Unity URP terrain recipes, C4D/Blender terrain
masks, Houdini environment pipelines) is:

- `snow = smoothstep(altitude) * (1 - smoothstep(slope))` — altitude **and** slope, never altitude
  alone, or you get a bathtub ring.
- Evaluate the slope on the **normal-mapped/bumped** normal, not the geometric one: snow fills
  up-facing ledges and pits and slides off the faces. This is the difference between a painted line
  and deposited snow.
- Perturb both thresholds with low-frequency noise so neither follows a contour.
- Keep rock on the steep faces at any altitude; snow caps sit on the shoulders and saddles.

## Decision

**Terrain.** A ridged multifractal replaces the single fBm for the mountain term: fold each octave
(`1 - |n|`, squared) so every scale carries a crest, then domain-warp the sample position by ±26 m so
the crests are irregular instead of smooth domes. The mountain term is masked by the continent fBm so
the lowlands still hold the sea and the lakes.

- Before: min 49.1, mean ~61, max 73.1 (documented range)
- After: min 40.3, mean 62.5, **max 108.7**, sea 55 — deeper lakes (14.7 m) and peaks 54 m over the sea

Two intermediate attempts are worth recording because both looked wrong on screen and neither would
have been caught by reading the code: a single folded fBm (`1-|n|` of one smooth field) produces
**mesas** with vertical walls, because `1-|n|` sits near 1 over every broad region where n is near
zero; and the first ridged version without domain warp produced flat glacier-like caps.

**Snow.** `snow = alt * slope`, with

- `alt` = smoothstep over a ±4 m noise-warped snow line, plus a wide second band that makes the summits
  solid white,
- `slope` from the bumped normal, tolerated up to ~48° (slope 0.36-0.66),
- thin drift broken by noise on the ribs, but not on the summits,
- exposure raised from 0.34 to 0.40 for snow so caps read bright rather than grey.

## Also fixed

The crest foam was a product of two sine trains, which peaks on a lattice: over a wide lagoon that
read as a grid of white squares. It is now value noise (two octaves, scrolling) thresholded by the
crest height, so foam appears in irregular patches. The water detail normal also lost its sub-metre
chop beyond 75 m, which had been aliasing into a checkerboard on the specular.
