# ADR 0065 — Gerstner waves and a planar reflection for the sea

Status: accepted, 2026-11-29

## Context

The sea was a flat grid at `SEA_LEVEL` with three cosine normals in the fragment shader and a constant
sky colour mixed in by Fresnel. It read as a static sheet: no displacement, no reflection of anything
in the world.

## Research (what the field does in 2024-2026)

**Displacement.**
- *Gerstner sum* — 4-8 directional wave trains, each displacing vertically and horizontally (the Q
  term), which sharpens crests instead of leaving rolling sine hills. Pure vertex shader, no
  precomputation, every wave a named parameter. Ceiling: it cannot produce the fine chaotic spectrum.
- *FFT ocean (Tessendorf)* — a Phillips/JONSWAP spectrum inverted every frame into a displacement and
  slope map. Thousands of frequencies at once, the standard for film and AAA water, but it needs a
  compute/CPU FFT pass, tiles visibly (Ubisoft HPG 2024 presented tiling-and-blending specifically to
  hide the period), and is harder to art-direct.

**Reflection.**
- *Planar* — render the scene again from a camera mirrored across the plane, half or quarter res;
  accurate for anything in the world, the canonical choice for UE5 Water, ABZÛ, Sea of Thieves and
  three.js's `Water`. Costs a second pass over the scene.
- *Screen space (SSR)* — march the depth/colour already rendered. Cheap-ish, but it cannot reflect
  what is off-screen or occluded, and it needs a depth+G-buffer this renderer does not have.
- *Cubemap/probe* — cheap, but static and no local geometry.

## Decision

**Gerstner displacement + analytic normal + detail chop, and a half-resolution planar reflection.**
No FFT: this engine has no compute path, and four trains plus detail normals cover the visible range
at 2.67 m grid cells. No SSR: there is no depth buffer to march.

Details that matter:

- Four trains, 58/23/11/5.5 m, amplitudes fading with distance from the eye so the coarse grid cannot
  alias. Speed from the deep-water dispersion `w = sqrt(g k)`.
- The normal is analytic: the two surface tangents come from the same sum's derivatives, so lighting
  and reflection distortion follow the actual displaced surface.
- Detail chop is textureless (two scrolling trains plus a crossing term), faded beyond ~200 m.
- The reflection is sampled at the fragment's screen position. That is exact: a point on the water
  plane maps to itself under the mirror, so it projects to the same place through either view.
- **No oblique near-plane clipping.** Lengyel's clip was implemented and it removes the mirrored
  geometry the reflection exists for: the mirror image of everything above the water lies *below* the
  plane, which is the side the clip removes. The unclipped half of the target is the mirrored seabed,
  and it lands above the main camera's horizon, where water never samples. Verified with a debug blit.
- Grass is not drawn into the reflection: at half res it is noise, and it would double the instanced
  pass.

## Measurements (4K, tree.sav, 60 s)

| | before | after |
| --- | --- | --- |
| fps | 60.7 | 60.5-60.6 |
| worst frame | 16.76 ms | 16.86-17.04 ms |
| reflect pass | - | 0.72 ms |
| water pass | 0.05 ms | 0.11-0.22 ms |

Reflection A/B (`VOXEL_WATER_REFLECT=0`): mean absolute difference 4.74 in the lower half of the
frame, 46,688 pixels differ by more than 8 levels — the shoreline is visibly mirrored, not a tint.

## Debug switches

- `VOXEL_WATER_REFLECT=0` — analytic sky reflection only, no extra pass.
- `VOXEL_WATER_DEBUG=1` — blit the reflection target to the screen.
- `VOXEL_WATER_DEBUG=2` — make the water output the reflection it sampled.
- `VOXEL_DC_POS` — place the camera (`x y z yaw pitch`, or `x z yaw pitch` to stand just above the
  ground/sea); `VOXEL_DC_FIND_WATER=1` names the deepest water in the patch.
