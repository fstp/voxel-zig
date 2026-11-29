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

4. **The water reflects the LUT.** Its reflection fallback used the ramp gradient, so the sea was
   reflecting a sky nobody can see; it now samples the sky-view LUT through the same parameterisation
   the sky pass uses, tonemapped into the linear range the water composites in. That is what removed
   the pale film over the bay.
5. **The model is the default.** `VOXEL_ATMOS=0` returns to the ramp.

## The aerial-perspective LUT, and the bug it hid

It washed every distant surface to white, and the numbers said so before the eye did: the near
island read (82, 99, 75) through the analytic path and (103, 122, 133) through the LUT.

The ADR's next step was to compare one LUT texel against the CPU mirror over the same path length,
and `VOXEL_AP_DEBUG=1` now does exactly that, once per run:

```
aerial check @ 705.6 m: gpu inscatter (0.0626,0.1163,0.2213) T 0.927 | cpu (0.0552,0.1150,0.2515)
```

Green agrees to 1%, red and blue to ~12% (24 march steps against 32, and the GPU reads the
transmittance LUT at a slightly different radius). So the LUT was computing the right integral, and
the fault had to be in what it was asked to compute.

It was: `u_beta_scale` multiplied the **extinction** but not the **scattering**. The aerial pass
therefore scattered the full medium through 30% of the air, which is three times too much in-scatter
at every distance. Scaling both fixed it, and `aerial_density` came down to 0.10 for a clear day.

This is the kind of bug a screenshot cannot localise and a single number can. The CPU mirror cost an
afternoon and repaid it in one readback.

## Also in this pass

The below-horizon sky was `col * 0.80`, so a camera above the terrain saw a white wall where the
world should be. It is `col * vec3(0.52, 0.58, 0.60)` now: distant sea and haze, clearly darker than
the horizon, with a slight blue-green shift.

## Where it stands now

Default: physical sky, water reflecting the LUT, aerial-perspective LUT on surfaces, terrain lit by
the model's own irradiance. `VOXEL_ATMOS=0` returns to the ramp, `VOXEL_AP=0` returns to the analytic
aerial perspective, `VOXEL_AP_DEBUG=1` prints the LUT-vs-CPU check.

Remaining polish, none of it structural: the multiple-scattering term is still an isotropic
fraction rather than the paper's LUT, the cumulus read soft against the sharper sky, and the snow
line meets the water in a hard edge on the islands.

## Multiple scattering: the paper's LUT (ADR 0073, fourth pass)

The isotropic fraction is gone. `multiscatter_frag` builds the paper's 2D LUT (32x32, sun zenith
cosine on x, altitude on y): sixteen Fibonacci directions per texel, each integrating the
second-order scattered light and the unitless transfer, amplified by the geometric series
1/(1 - f_ms) and scaled by `multi_scatter`. It is built once, beside the transmittance table, since
it depends on the medium and the sun zenith rather than on the camera. The sky and aerial integrals
now accumulate `sigma_s * Psi_ms * E` per march step instead of adding a flat term afterwards,
which is Equation 11 of the paper.

Measured against the previous build at the same pose, the sky's mean brightness drops from 166 to
150 and the water stays within 3: multiple scattering redistributes light rather than adding it,
which is what the shadow side of a twilight sky needs.

## Cumulus

The density curve was `pow(d, 1.35)` and read as smudges against the much sharper physical sky. It is
`pow(d, 1.75)` with a fine octave on the rim (`vnoise(q * 14.0)` at 6 % inside the body).

## Still open

The snow line meets the water in a hard edge on the islands: the white surface runs to the
shoreline with no transition. That is the snow property band, not the atmosphere, and it wants its
own pass.
