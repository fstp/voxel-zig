# 0056 — Explicit palette mapping for imported materials

- Status: **shipped** (2026-11-28)
- Task: Vikunja #109 (15.3); depends on ADR 0048 and 0047
- Replaces: ADR 0048's single per-channel weight `{1.7, 1.0, 0.30}` as the default path

## Why

ADR 0048 mapped every imported `baseColorFactor` with `{1.7, 1.0, 0.30}` because Kenney's
`leafsGreen` leans cyan. It worked for foliage and failed for bark: the material's gamma-decoded
0.612 red was multiplied by 1.7 and clamped to 1.0, so `woodBarkDark` rendered orange. A single
weight set cannot serve two materials that need opposite corrections.

## What ships

`src/gfx/palette.zig` classifies a material by name (case-insensitive substring) and returns an
explicit engine entry:

| kind | tokens | linear target |
|---|---|---|
| foliage | leaf, leaves, foliage, canopy, needle, conifer, green | `{0.075, 0.200, 0.065}` |
| bush | bush, shrub | `{0.035, 0.105, 0.025}` |
| bark | bark, trunk, branch, wood, stem | `{0.200, 0.140, 0.090}` |
| rock | rock, stone, boulder, cliff, granite | `{0.300, 0.290, 0.270}` |
| snow / shore | snow, ice / shore, reed, mud | `{0.880, 0.920, 0.960}` / `{0.200, 0.260, 0.120}` |

- **Untextured part** (`mapLinear`): a known name returns its entry directly; an unknown name
  keeps the ADR 0048 weights. The imported tree's `leafsDark` and `woodBarkDark` therefore hit the
  procedural foliage and bark bases exactly.
- **Textured part** (`calibrateTexturedTint`): the albedo texture is the colour, so the vertex tint
  is chosen per channel as `palette / mean_linear(albedo)`, clamped to `0.25..2.0`. For
  `moon_rock_02` the measured mean is `0.239 / 0.216 / 0.176`, the tint is
  `1.253 / 1.342 / 1.533`, and the mapped mean is `0.300 / 0.290 / 0.270` — **delta 0.0000** from
  the procedural rock base. This replaces ADR 0051's hardcoded `{0.42, 0.40, 0.37}` tint, which
  made the imported rock roughly 3x darker than the procedural boulder.
- The GLB loader now keeps each primitive's material name and a per-vertex `mat` index, so the
  importer can map and classify each part of a multi-material asset.

"Keeping the weights only as a fallback" is literal: `LEGACY_WEIGHTS` is referenced only from the
unknown-material branch and a unit test asserts it still produces the old values.

## Tolerance

- Bark: imported mapped colour vs procedural trunk base = **0.000** in every channel.
- Foliage: imported mapped colour vs the procedural canopy *base* = **0.000**. The procedural
  cones shade from 0.82 to 0.96 of that base, so against the mean of the five tiers
  (`0.067 / 0.178 / 0.058`) the largest channel difference is **0.022 linear**. Stated tolerance:
  **≤ 0.022 linear per channel** for foliage, 0 for bark.
- Rock: mean linear albedo after tint vs procedural rock base = **0.0000** (logged at load:
  `mapped mean 0.300/0.290/0.270 (delta 0.0000)`).

## Evidence

- `docs/adr/img/0056-tree-import.png` vs `0056-tree-procedural.png`: same pose, imported tree and
  procedural forest; bark is dark brown, not orange, and the foliage matches.
- `docs/adr/img/0056-rock-import.png`: the hero rock at the rock pose with the new tint.

A direct rock-vs-procedural screenshot pair is not informative at the scatter scale: procedural
scatter rocks are 7-24 cm at `scale` 0.1-0.23 and are mostly hidden in the grass, while the hero
path deliberately renders the imported rock at 1.2 m. The acceptance metric for rock is therefore
the measured mean-albedo delta above, not a side-by-side of two different sizes.

## Files

- `src/gfx/palette.zig` — classification, entries, legacy fallback, textured tint, tests
- `src/gfx/glb.zig` — material names and per-vertex material index
- `src/gfx/prop_renderer.zig` — tree `mapLinear`, tree rock/hero `calibrateTexturedTint`,
  `encodedImageMeanLinear`
- `src/root.zig` — test import for `palette.zig`
