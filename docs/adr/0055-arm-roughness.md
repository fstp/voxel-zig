# 0055 — Roughness from the imported ARM map, and a calibrated GGX specular term

- Status: **shipped** (2026-11-28)
- Task: Vikunja #108 (15.2); depends on ADR 0048 (textured props) and 0047 (GLB loader)
- Asset: Poly Haven `moon_rock_02` (CC0), embedded 1024x1024 `moon_rock_02_rough` JPEG

## What was missing

ADR 0048 embedded the asset's packed metallic/roughness image but the loader dropped it and the
shader had no roughness or specular term. The loader now returns it as `Mesh.arm`; the renderer
uploads it as linear `RGBA8` on texture unit 8. glTF packing is used: **G = roughness, B =
metallic**; Poly Haven's ARM also puts **R = occlusion**.

## Shading

A GGX term is added before the tonemap, with the same perturbed normal the diffuse uses and the
already-computed sun shadow (no second PCSS lookup):

```
roughness = clamp(ARM.G * 0.45, 0.08, 1.0)
D = a^2 / (pi * (ndh^2 (a^2 - 1) + 1)^2),  a = roughness^2
G = Smith-Schlick,  F = 0.04 + 0.96 (1 - vdh)^5
spec = sun_colour * D G F / (4 ndv ndl) * strength * shadow
c = albedo * (amb*2 + sun*ndl*0.85*shadow) * 0.20 + spec
```

`u_arm_on` is set only by the hero-rock and `VOXEL_ROCK_GLB` draws; `begin()` resets it to 0, so
every procedural draw (terrain, grass, trees, snow, shore, procedural rocks) is unchanged.

## Calibration and why 0.45

The shipped map is a **uniformly rough** moon rock: the G channel is 228-255 (5th percentile 243),
i.e. 0.89-1.0 roughness. A physically faithful roughness of 0.95 produces a lobe so broad it is
invisible on a 1.2 m rock. The 0.45 scale is the calibration that recentres the stored range onto
0.40-0.45, where the lobe is visible on the sunlit faces while the term stays modest (`strength
1.5`). It is still driven by the map: a future asset with genuinely smooth patches will produce
locally stronger highlights with the same code; set `VOXEL_ARM_ROUGH=1.0` to use the stored value
unchanged. `VOXEL_SPEC_STRENGTH`, `VOXEL_ARM_ROUGH` and `VOXEL_ARM_BIAS` are runtime knobs;
`VOXEL_HERO_ARM=0` is the A/B switch.

## Measurements (4K, rock pose, matched GPU clock state)

A/B on the same pose, same tint (palette task 15.3 applied to both arms), rock crop 700x700 px:

| | mean abs diff | max level | pixels > 8 |
|---|---|---|---|
| ARM off -> on | **1.586 levels** (base 115.7) | 62 | 3.09 % |

The change is concentrated on the normal-mapped sunlit faces; shadowed sides and silhouettes are
unchanged. That is a visible but plausible wet/weathered sheen, not a plastic highlight.

Frame cost, back-to-back arms:

| | props pass |
|---|---|
| ARM off | 0.67-0.70 ms |
| ARM on | 0.67-0.70 ms |

The difference is ≤0.02 ms, inside run-to-run noise; sky/terrain/grass were identical between
arms (sky 0.09 because this pose looks down, terrain ~2.01, grass ~1.76). The default scene (no
`VOXEL_HERO_GLB`) was diffed before/after the shader change: mean 0.014, **max 2 levels, 0.00 % >
8** — the gate leaves the old path byte-identical within GPU noise.

## Caveats

- The term is tied to the sun, not the sky probe: a rock in shadow gets no specular, which is the
  intended "only sunlit wet faces" look. A future ambient specular would need the SH9 probe.
- `moon_rock_02` has no meaningful roughness variation, so the screenshot pair demonstrates the
  calibrated lobe rather than a range of wet/dry patches. This is an asset fact, not a shader
  defect.
- The ARM texture is sampled with the same UVs as the albedo. A mesh with a broken UV layout will
  show the same stretching in roughness that it already shows in colour.

## Files

- `src/gfx/glb.zig` — `Mesh.arm`, `metallicRoughnessTexture` resolution, test in the mini GLB
- `src/gfx/prop_renderer.zig` — `arm_tex`, `armSpecular`, `u_arm_*` uniforms, hero and rock-GLB
  bindings
- `src/dc_main.zig` — `VOXEL_HERO_ARM`, `VOXEL_SPEC_STRENGTH`, `VOXEL_ARM_ROUGH`,
  `VOXEL_ARM_BIAS`
- `docs/adr/img/0055-arm-off.png`, `0055-arm-on.png`, `0055-arm-diff.png`
