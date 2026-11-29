# 0058 - Moss on rocks

## Decision

Three moss tiles supplied by the user become the rock's second material layer, each with a
derived normal and AO map. Derivation is reproducible (scripts/moss_prep.py):

- height = luminance ^ 0.85 - the gamma lift makes the clumps read as bumps rather than flat stain
- normal = Sobel of height, nz = 0.35 (soft, moss has no sharp edges)
- ao = clamp((blur(height, 9) - height) * 3 + 1) - a texel below its neighbourhood is a crevice

The third tile had a black border, so it is cropped to the interior 80 % before resizing.
All three are 1024², albedo JPEG, normal/AO PNG.

## Wiring

The layer is a **per-draw flag**, never a global:

- `bindMoss()` binds the three albedo sets and the shared AO/normal on texture units 9-13 and sets
  `u_moss_on = 1`. It is the only place that turns the layer on. Both stone paths call it: the hero
  GLB draw (the nearest stones) and the procedural draw (the rest).
- `begin()` resets `u_moss_on` to 0 for every prop draw, so a draw that is not stone cannot inherit
  the layer from whatever ran before it.
- `drawDetailMesh` takes the imported-rock branch only when `use_rock_texture` says the draw is a
  stone. Testing `rock_glb_on` alone sent trees and bushes down the rock branch, and the moss with
  them.

Two earlier failures were both this class of bug: samplers set inside a draw path that never ran
(moss sampled unit 0, the rock albedo, so the blend was invisible), then a global flag that painted
the trees. A flag that is only ever set in one place, and cleared in `begin()`, is the fix that
stays fixed.

## Mask

- `age = hash21(floor(world.xz * 0.35))` - a ~2.9 m cell, so one stone is one age and a boulder is
  either bare or overgrown. World-anchored, so it does not re-roll when the stream re-partitions.
- `up = clamp(n.y, 0, 1)`, thresholded by `smoothstep(grow, grow + 0.30, up + (lv - 0.5) * 0.55)`
  with `grow = 0.34 - 0.12 * age`: older stones carry moss further up the sides.
- `lv` is interpolated value noise at 1.6 and 4.1 m⁻¹. A pure normal test draws the moss edge along
  whichever flat low-poly face happens to point up; the noise is what makes the boundary wander
  across the stone and trickle down shaded faces.
- The moss normal is blended into the lighting normal by the mask; the moss AO multiplies ambient
  where the moss sits (cheap self-shadowing).

## Acceptance (burken, 4K window 3840x2103, ReleaseFast)

- A/B `VOXEL_MOSS=0` vs on at one pose with animation frozen (`VOXEL_ANIM=0`): **0.395 %** of pixels
  change by more than 8 levels, local max 197. Sky **0.00 %**, tree canopy **0.00 %** (max 1 level),
  foreground grass **0.00 %**. The stone under test is ~0.1 % of the frame, so the frame-wide number
  is small by construction while the local change is large.
- 60.4 fps, worst frame 16.78 ms. The layer adds five texture fetches on stone pixels only.
- Screenshot pair at ~2.5 m: the up-facing half is moss green with a ragged lower edge and bare grey
  stone below.

## Verification hooks

- `VOXEL_MOSS=0` removes the layer (the A/B above).
- `VOXEL_PROP_DUMP=1` prints the largest rocks of the starting patch and every rock within 3 m of
  the loaded pose. Aiming a "close-up of a boulder" by eye produced three captures of grass and
  forest before this existed, and a frame with no stone in it proves nothing about the shader.

## Known limitations

- Placement, not shading: the imported moon rock is base-anchored and placed at `h - 0.35`, and the
  scatter's big "boulders" are 1.9-2.1 m wide but only ~0.6-1.5 m tall. The largest ones read as
  low rings, and their visible faces are near-vertical, so they carry almost no moss. Lifting the
  rock instances so a boulder stands proud is a placement change and belongs to its own task; the
  moss itself is proven on the small and mid stones, which is where it is visible in play.
- Moss needs up-facing geometry. A stone seen only from the side carries little or none.
- The moss AO is sampled on the xz projection even where the albedo is triplanar.
