# 0048 — Textured props with tangent-space normal maps

- Status: **shipped, hero props only** (2026-11-28)
- Task: direct request ("we need meshes with textures and normal/bump maps for extra detail and shading")
- Depends on: ADR 0047 (GLB loader), ADR 0035 (software opacity masks), 12.5
- Asset: `assets/moon_rock_02.glb`, Poly Haven CC0 rock, embedded JPEG diffuse + normal + ARM maps

## What changed

1. **`glb.zig` reads UVs and images.** `TEXCOORD_0` lands in the parsed vertices, and the material's
   `baseColorTexture` / `normalTexture` are resolved through texture -> image -> bufferView and
   returned as encoded bytes with their mime type. Two tests: the embedded Kenney tree (UVs present,
   textures null) and a hand-assembled 700-byte GLB with two embedded JPEG blobs, so the texture path
   is exercised without a 1.5 MB fixture in the repo.
2. **`Vertex` gained `uv: [2]f32`.** The struct was 44 bytes, not the 48 I assumed in the brief
   (`pos 12 + nrm 12 + col 12 + rigid 4 + pivot 4`), so the attribute is bound at
   `@offsetOf(Vertex, "uv")` = 44, stride 52. Every constructor supplies UVs: procedural meshes get
   box/planar ones, the importer uses the file's.
3. **Textures.** Both JPEGs are decoded with `stbi_load_from_memory` and uploaded with mipmaps —
   albedo as `SRGB8_ALPHA8`, normal as linear `RGBA8` — on units 3 and 4, behind `u_albedo_on` /
   `u_normal_on` so the procedural path is bit-identical when off.
4. **Normal mapping without tangents.** The fragment shader builds a TBN from `dFdx/dFdy` of world
   position and UV, Gram-Schmidts it against the interpolated normal, and reconstructs the perturbed
   normal before the sun, shadow and ambient terms.
5. **Hero props.** `VOXEL_HERO_GLB=<path>` replaces the 16 scatter rocks nearest the camera (skipping
   ones behind it or closer than 1 m) with the imported mesh, scaled so it is ~1.2 m across — the
   source models 247 **mm**, not metres. `VOXEL_HERO_NORMAL=0` is an A/B switch for the normal map.

## Measurements (4K, tree pose, matched GPU clock state)

| | props pass | fps / worst |
|---|---|---|
| Hero GLB off | **1.54 ms** (median of 9) | 60.6 fps, worst 16.85 ms |
| Hero GLB on, 16 rocks | **1.65 ms** (+0.11 ms, **+7 %**) | 60.7 fps, worst 16.82 ms |

Texture and normal sampling on 16 textured rocks costs 0.11 ms. With the flag unset the frame is
**pixel-identical** to the previous build (max diff 0 outside the HUD), so the procedural path is
untouched.

The A/B against `VOXEL_HERO_NORMAL=0` is unambiguous: with the normal map the rock shows crisp
cracks, pits and ridge lines catching the sun; without it the same texture reads as flat-shaded
colour.

## Caveats

- This is a **hero-prop** path. The 6,131 scattered rocks and 1,129 trees are still low-poly and
  vertex-coloured; they will never carry UVs worth sampling.
- The 16 hero rocks are 3,304 triangles each (the file says 6,194; the loaded primitive is 3,304),
  9,912 indices — fine for 16 instances, far too heavy for the scatter.
- Roughness (`moon_rock_02_arm`) is embedded but not used yet; the shading model has no roughness
  term to feed.

## The follow-up that actually scales

For the scatter itself the win is the **same normal map applied triplanar from world space**, exactly
as `rockTexture()` already does for albedo. That puts detail on all 6,131 rocks and (with a foliage
texture) 1,129 trees for one extra texture fetch, no UVs and no geometry. That is the next step, not
another imported asset.

## Files

- `src/gfx/glb.zig` — UV + image/texture resolution, two tests
- `src/gfx/prop_renderer.zig` — `Vertex.uv`, attribute 7, stb decode, texture units, TBN shading, hero path
- `src/dc_main.zig` — `VOXEL_HERO_GLB`, `VOXEL_HERO_NORMAL`
- `assets/moon_rock_02.glb` — CC0 (polyhaven.com/a/moon_rock_02), repacked from the 1k glTF so the
  images live in the BIN chunk
- `docs/adr/img/0048-hero-rock-on.png`, `0048-hero-rock-off.png`, `0048-hero-nonormal.png`
