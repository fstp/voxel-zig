# ADR 0074: the water's screen-space distortion, in view space

Status: accepted (2026-11-29)

## The complaint

The sea "glitches when you move around near it". What follows is what could be established about
that, and what was changed because of it.

## What was found

Three defects, all in how the water builds its screen-space lookups. None of them is visible from a
frozen camera, which is why the earlier passes over this file did not catch them.

### 1. A world-space normal added to a screen-space coordinate

    vec2 uv = gl_FragCoord.xy / u_screen;
    uv += n.xz * 0.020;

`n.xz` is a world-space vector; `uv` is a screen-space coordinate. The two only agree when the
camera happens to face -Z. At any other heading the distortion points the wrong way, and the
magnitude changes with yaw, so turning the camera visibly drags the reflection sideways. Both the
reflection and the refraction offsets now use `mat3(u_view_rot) * n`, with the view matrix passed in
from the camera.

### 2. Clamping a UV to the screen edge smears the edge

    refl = texture(u_reflection, clamp(uv, vec2(0.001), vec2(0.999))).rgb;
    vec3 bed = pow(texture(u_scene, clamp(ruv, vec2(0.002), vec2(0.998))).rgb, vec3(2.2));

Once the distorted coordinate leaves [0,1] there is no pixel to read. Clamping reads the edge column,
and stretches that one column across the rest of the surface. That column is a different piece of
world every frame while the camera moves, so the smear crawls. Off-screen samples now fall back to
the sky radiance for the reflection and to the water's body colour for the refraction: both are what
lies beyond the screen edge, and both are continuous with the sampled region.

### 3. Chop octaves below the pixel size

The near chop is the gradient of two value-noise fields with wavelengths near 1.1 m and 0.43 m.
One pixel covers more than an octave as soon as the surface is a few metres away, and a normal field
sampled below its wavelength is white noise that crawls while the camera moves. Each octave is now
faded by screen footprint, `fwidth(p)` being the world size of a pixel, at about two pixels per
wavelength - the same bargain mipmapping makes.

### 4. Interpolated depth on a 2.67 m grid

`v_depth` (sea level minus terrain height) is a vertex attribute. At 2.67 m cells the shallow/deep
transition and the foam ribbon are visibly polygonal, and they MOVE when the patch is rebuilt at a
new origin, because the vertices land in new places. The grid is 2.0 m now: 96 -> 128 cells.

The rebuild is synchronous on the swap frame and costs one `heightAt` per vertex, so this is where
the cost stops being free (96 cells ~9 ms, 128 ~16 ms, 160 ~24 ms of hitch). Spreading the build
over frames, the way the terrain mesher already does, is the fix that would allow a finer grid.

## What was NOT established

A capture at a fixed pose, and a moving capture on the desktop, did not reproduce a specific
artefact beyond the four defects above: no tearing, no flicker between frames with the camera still
(the water clock is frozen by `VOXEL_DC_FREEZE`, so a still frame cannot show temporal aliasing).
The changes above are correctness fixes with a plausible bearing on the complaint; they are not a
reproduction. If it persists, the next step is a capture with the camera in motion plus
`VOXEL_WATER_DEBUG=2` (the shader outputs the reflection it sampled) so a wrong lookup is visible
rather than inferred.
