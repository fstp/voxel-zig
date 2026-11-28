# 0058 - Moss on rocks: prepared texture sets

## Decision
Three moss tiles supplied by the user become the rock's second material layer, each with a
derived normal and AO map. Derivation is reproducible (scripts/moss_prep.py):

- height = luminance ^ 0.85 — the gamma lift makes the clumps read as bumps rather than flat stain
- normal = Sobel of height, nz = 0.35 (soft, moss has no sharp edges)
- ao = clamp((blur(height, 9) - height) * 3 + 1) — a texel below its neighbourhood is a crevice

The third tile had a black border, so it is cropped to the interior 80 % before resizing.
All three are 1024², albedo JPEG, normal/AO PNG.

## Not yet wired
The shader still uses only the Poly Haven rock material. The blend target:

- triplanar sample of the moss albedo in world space, so it does not swim on the rounded mesh
- per-instance `age` from a hash of the instance translation — 0 = young bare stone, 1 = heavily
  overgrown. Deriving it in the shader avoids a new vertex attribute and keeps it world-anchored.
- moss mask = age * upward-facing factor * (1 - slope), so moss grows on the top of a boulder and
  disappears from its underside
- normal: blend rock and moss normals by the same mask, then multiply the light by the moss AO
- self-shadowing: the AO map is the cheap stand-in; real self-shadowing would need the shadow pass
  to sample it too.
