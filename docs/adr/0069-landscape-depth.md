# ADR 0069 — Filling the landscape: sky decks, far ranges, treeline, talus, snow

Status: accepted, 2026-11-29

## Context

With the mountains finally meshed (ADR 0068) the view read empty: bare white slopes, a horizon
that stopped at the patch edge, a single fuzzy cloud layer, and nothing at ground level to give the
peaks any scale.

## Decision

**Sky.** Two more decks above the volumetric cumulus:
- *cirrus* — thin ice streaks, noise stretched 4:1 along the wind on a projected high plane;
- *altocumulus* — a broken band of small puffs at mid height, domain-warped.
Both are multiplied by the cumulus deck's transmittance, so a cumulus in front hides them.

**Far ranges.** Two fog-tinted ridge silhouettes beyond the draw distance, built from sums of sines
of the *azimuth* (not x/z noise, which seams at the ±π wrap), snow-capped near their crests by
mixing toward a bright colour with height. This is the cheapest depth in the renderer: no geometry,
no patches, a handful of noise samples per sky pixel.

**Treeline and talus.** Trees now run to 84 m rather than 66, thinning (up to 55 % rejection) and
shrinking (to 45 % scale) into wind-clipped krummholz. A second, denser rock pass covers the 62-96 m
steep ground with small clustered stones. Both are pure functions of height and slope, so the
world-anchored neighbour rule still holds.

**Snow mask.** The slope gate widened from `smoothstep(0.36, 0.66)` to `(0.30, 0.95)` and the drift
is capped at 7 %. The narrow gate crossed 0..1 within a couple of metres of a bumpy normal, so the
diffuse shading underneath printed through the mask as a field of dark scallops.

**Terrain detail.** The fine noise octave moves from 2.2/m to 5.8/m and fades sooner: at 2.2/m the
noise lattice is ~9 cells across the visible patch, which the eye reads as a patchwork on a uniform
surface like snow.

## What the debugging actually taught

Eleven A/B builds. Cleared, each by painting one term full-screen (`VOXEL_DEBUG_SNOW`) or switching
one input off: the snow photo textures, the baked AO map, the material IDs, the geometric normals,
and the noise fields themselves (all smooth when drawn alone). That left the mask — the product of
two smoothsteps — as the crossing term, and the fix was to widen the transition rather than to add
anything.

Rejected outright: a "wind scour" term built from a sine of world height. A sine of height tiles into
a checkerboard the moment the camera looks down a slope, and no amount of phase warping made it
anything but periodic.

## Diagnostics kept

`VOXEL_DEBUG_SNOW=1` paints the snow mask. It costs one uniform and one branch, and it is the reason
this took an afternoon rather than another week.
