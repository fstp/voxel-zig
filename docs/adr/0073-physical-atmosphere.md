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

## Where it stands

Working: the sky LUT renders a Rayleigh blue zenith, a Mie horizon and a sun glow that follows the
sun; the aerial LUT gives distance haze on terrain, water, grass and props; 60.5 fps at 4K.

Not good enough to be the default yet, and this is the honest list:

1. **The horizon band is too bright/white.** The grazing path is optically thick (tau ~5), so the
   tonemap saturates. Earth has the same tau but a much brighter sun, so the relative contrast is
   lower. Needs either lower Mie/Rayleigh density or an exposure that tracks the sun.
2. **The far ranges are still tinted from the ramp** (`u_horizon`), not from the LUT, so they read
   grey against a white horizon. They should sample the sky-view LUT.
3. **Terrain lighting still uses the old ambient constants** (`sky_sh.c`), not irradiance from the
   model. Until that changes the physical sky lights the background but not the ground, and the two
   do not agree.
4. **No multiple-scattering LUT.** The paper's fourth pass (a 32x32 ping-pong iteration) is
   approximated by a constant fraction; it is the difference between a dark blue twilight and a
   believable one.

Kept as a switch rather than deleted: `VOXEL_ATMOS=1` enables the model, `0` (default) keeps the
ADR 0072 ramp + analytic aerial perspective. `VOXEL_AP_FAR` sets the LUT's far distance.

## Bugs this cost

- The LUT passes left the 32x32 viewport bound, so the next frame drew into a corner: the world
  looked like it had lost its geometry.
- Compositing the encoded in-scatter onto the display-space surface colour over-brightened small
  values badly (0.03 linear is 0.2 after an encode), which washed everything to white. The
  composite is linear now.
- The multiple-scattering term was path-independent, so the aerial LUT added a constant glow to
  every pixel, including at 10 m.
