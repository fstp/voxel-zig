# ADR 0073 — Physically based sky and aerial perspective (Hillaire LUTs)

Status: accepted, 2026-11-29. **Behind `VOXEL_ATMOS=0` by default**; see "Where it stands".

## Why

ADR 0072 made the fog colour the sky's own radiance, but both were the hand-authored ramp: a
gradient with two constants and a `pow(dot, 6)` sun term. It cannot produce a sunset, and the
in-scatter never changes hue with the sun's elevation.

## The model

Hillaire, "A Scalable and Production Ready Sky and Atmosphere Rendering Technique" (EGSR 2020), the
method behind Unreal's SkyAtmosphere. Three LUTs, all built with full-screen fragment passes:

- **transmittance** 128x64, `(radius, view zenith cos)` to the top of the atmosphere. Built once.
- **sky view** 128x64, radiance per direction for the current sun and eye altitude. Rebuilt when the
  sun moves more than ~0.06 degrees or the eye by 2 blocks.
- **aerial perspective** 32x32x32 over the camera frustum, in-scatter (rgb) and transmittance (a)
  from the eye to a distance, slices spaced quadratically so the near field gets the resolution.
  Rebuilt every frame, the same structure and cost the paper reports.

Single scattering with Rayleigh and Mie phase functions, a transmittance lookup per march step, and
a multiple-scattering term approximated as an isotropic fraction of the scattered light, scaled by
the path transmittance. Surfaces composite with the aerial LUT in **linear** space.

## Scale

The paper's Earth constants are unusable here: an 8 km scale height and 5.8e-3/km Rayleigh over a
256 m patch is an optical depth of 1e-4, i.e. no atmosphere. The spectral ratios and phase functions
are kept; the medium is compressed into the first few hundred metres (`Rg` 200 km so the horizon
stays flat over a 2 km view, `Hr` 300, `Hm` 110 blocks) with coefficients that give an Earth-like
vertical optical depth. That is what makes the sky respond to the sun at this world's scale.

## Where it stands (second pass)

Done since the first commit:

1. **Terrain is lit by the model.** A CPU mirror of the same single-scattering integral (`SkyModel.radiance`)
   evaluates the zenith and four horizon azimuths once per frame, and those colours drive
   `lighting.ambient_sky`, `ambient_ground` and the sky SH (`sun.skyShFromColours`), so the ground is
   lit by the sky that is actually drawn. No readback: a GPU sync to fetch 3 floats would cost more
   than the integral.
2. **The far ranges take their tint from the model's horizon colour** (`u_range_colour`) instead of
   the ramp, so they no longer read grey against a white horizon.
3. **The horizon is calmer**: Rayleigh 0.00013/0.00030/0.00072, Mie 0.00016 with g 0.72, scale
   heights 300/110. It still saturates near the horizon, which is what a bright sky does, but it no
   longer blows out the top of the frame.

Still open, and the reason this is not the default:

- **The water still reflects the ramp sky**, not the LUT. The sea is the brightest surface in the
  frame and it is reflecting a sky that is no longer the one being drawn, so it reads too pale.
  Fix is the same trick as the ranges: sample the sky-view LUT in `water_renderer`'s reflection
  fallback.
- **No multiple-scattering LUT.** The isotropic fraction scaled by path transmittance remains; it is
  the difference between a believable twilight and a flat one.
- Cloud shapes read soft and large against the sharper physical sky.

Kept behind `VOXEL_ATMOS=1`; `0` (default) is the ADR 0072 ramp plus analytic aerial perspective.
`VOXEL_AP_FAR` sets the LUT's far distance.
