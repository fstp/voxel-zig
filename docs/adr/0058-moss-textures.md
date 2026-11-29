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

## Placement: the layer had nothing to grow on

The moss was invisible on boulders for three reasons that are all in the stone pipeline, not the
shader. Fixing them is part of this ADR because a layer with no up-facing geometry cannot show:

- **The stone meshes did not share a pivot or a size.** The procedural rock was built as a centred
  rugby ball `-ROCK_TOP..+ROCK_TOP` and left open at top and bottom; from any raised camera it read
  as a hexagonal ring, and an open tube has almost no up-facing area. The imported rock is
  base-anchored (`loadHeroGlb` rewrites Y to 0..height). The procedural mesh is now base-anchored,
  capped with a top fan, and both are 1.0 m wide at instance scale 1 (`ROCK_RADIUS * 2`, and the
  hero GLB is loaded at 1.0 m instead of 0.6 m). `ROCK_HEIGHT = 0.90` describes both.
- **Placement sank a fixed distance.** `h - 0.15` for clustered stones and `h - 0.35` for boulders
  ignored the instance scale, so the small stones were buried and the boulders sat deep. Both layers
  now use `h - ROCK_SINK * ROCK_HEIGHT * scale` with `ROCK_SINK = 0.25`: a quarter of every stone is
  bedded in whatever its size. Rocks also add the micro-height field to their ground height, so they
  no longer float on the pebble domes.
- **The hero draw threw the scatter's scale away.** The ten nearest stones were drawn with a hashed
  `0.55-1.45` scale and a hashed yaw instead of the instance's own transform, so a 3.2-scale boulder
  shrank to a 0.6-0.9 m pebble the moment it came within range, and grew back when it left.
  `hero[k]` now carries `r.scale` and `r.yaw`.

`ROCK_TOP` (the grass blocker top) is now `ROCK_HEIGHT`, matching the visible silhouette.

## Acceptance (burken, 4K window 3840x2103, ReleaseFast)

- A/B `VOXEL_MOSS=0` vs on at one pose with animation frozen (`VOXEL_ANIM=0`), boulder 1.8 m from
  the eye: **32.99 %** of the frame changes by more than 8 levels, **68.86 %** inside the boulder's
  screen box, local max 195. Sky 0.63 % (tree silhouettes on the horizon), foreground grass 0.00 %,
  tree canopy 0.00 %.
- 60.3-60.6 fps at every pose checked (boulder close-up, meadow, tree.sav, peak.sav, boulder.sav),
  worst frame 16.76-16.99 ms. No measurable cost: five texture fetches on stone pixels only.
- Screenshot pair: moss on the upper band of the boulder with a ragged lower edge and bare grey
  flanks; with the layer off the same stone is uniform grey.
- The boulder at (79.5, 76.5) now stands 2.16 m proud and 1.9 m wide (scale 3.21), with the moss
  covering its cap and upper flank.
- Earlier single-stone A/B, before the placement fix, measured 0.395 % of the frame with sky, tree
  canopy and foreground grass all at 0.00 %, which is what proved the layer reaches stones only.

## Verification hooks

- `VOXEL_MOSS=0` removes the layer (the A/B above).
- `VOXEL_PROP_DUMP=1` prints the largest rocks of the starting patch and every rock within 3 m of
  the loaded pose, with the height each one stands above the ground. Aiming a "close-up of a
  boulder" by eye produced three captures of grass and forest before this existed.
- Paint the moss magenta (`albedo = mix(albedo, vec3(1,0,1), moss_mask)`) when the question is
  whether a surface *is* the layer at all: it settled that the big green mass at the old boulder
  pose was terrain, and that the two small stones were the only moss in frame.

## Known limitations

- Moss needs up-facing geometry. A stone seen only from the side carries little or none.
- The moss AO is sampled on the xz projection even where the albedo is triplanar.
- The hero GLB is 0.82 m tall at the 1.0 m width against the procedural 0.90 m, so near stones are
  about 9 % shorter than the ones just past the hero cutoff. Below the noise of a 0.6-3.5 m scale
  range, but it is a real difference.
