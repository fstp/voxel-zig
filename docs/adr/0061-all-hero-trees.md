# ADR 0061 — Every tree is hero geometry: crown taper, four levels, no procedural tier

Status: accepted, 2026-11-29 (task 15.8)

## Context

ADR 0060 gave the hero tier three levels and a dissolve, but the tree *species* problem stayed: the
procedural tree is a stack of clean cones while the Modular Tree crown was rounded, so the boundary
at 32 m swapped between silhouettes. At the same time the request was to drop the procedural tree
entirely: every tree should be hero geometry.

## Decision

**Taper the crown in the generator.** `--taper <f>` shrinks x/z linearly with height on both the
bark and the leaf mesh (`f = 1 - taper * y / height`, floored at 0.05). This is applied after the
split and before export, so both halves stay aligned. The committed assets use `--taper 0.55`, which
turns the barrel crown into a cone without touching the branch skeleton.

**Four levels, last one solid.** L0-L2 keep alpha-tested leaf cards. L3 is generated with
`--leaf-solid`: the leaf cards are 20-triangle ico clumps with a flat palette colour, no texture.
`loadHeroTreeLevel` detects that (no albedo in the leaf GLB) and folds the clumps into the bark mesh
with palette colours, so the level is one opaque mesh — cheap, and it does not need the atlas.

| level | generation | triangles | use |
|---|---|---|---|
| L0 | density 4.2, cards 190 @ 0.68 | 39,056 + 20,330 | < 12 m |
| L1 | density 3.0, cards 120 @ 0.75 | 27,874 + 9,038 | 12-22 m |
| L2 | density 1.6, cards 60 @ 0.85 | 17,518 + 2,762 | 22-34 m |
| L3 | density 0.45, solid clumps, radial 4 | 2,112 + 740 = 2,852 | 34 m + |

**No procedural tier, no aggregate.** `drawTrees` no longer partitions by projected pixel size and
no longer draws the merged far aggregate: `updateHeroTreeSelection` takes every tree within
`HERO_TREE_DISTANCE` (now 4096 m, i.e. all of them) and `drawHeroTrees` draws the bands with the
dissolve from ADR 0060. `uploadTrees` is no longer called from `dc_main`.

**Leaf node limit.** `HERO_TREES` is 2048 so the whole scatter (1129 trees at the spawn patch) fits;
the bucket array lives on `PropRenderer`, not the stack, because 4 x 8 x 2048 props is ~1.5 MB.

## Measurements

- Load: L0 59,386 / L1 36,912 / L2 20,280 / L3 2,852 triangles, each scaled to 6.50 m.
- Spawn patch: 1129 trees, **all** on the imported chain, 0 on procedural meshes.
- `tree.sav` spawn: **60.7 fps, worst frame 16.79-16.89 ms** — the same as the old 84-triangle forest,
  with the whole forest at hero geometry. The far field is 1000 instances of the 2,852-tri L3.
- Visual: the forest reads as one species at every distance; the crown is conical, and the L0/L1/L2/L3
  dissolve is in place. Some far trees thin out where the solid clumps are few — expected at 34 m+.

## Known gaps / follow-ups

1. `uploadTrees`, the `Aggregate` struct and its fields are now dead code (nothing calls them). They
   should be deleted, not left in the file.
2. The aggregate path being gone, `aggregate_distance` only survives as the old far-field knob and
   should go with it.
3. L3's solid clumps are visibly blockier than the cards at the 34 m boundary; the dissolve hides the
   switch but a slightly denser L3 (say 60 clumps) may be worth the triangles.
4. No frame-by-frame capture across every boundary yet; the dissolve was verified on stills and by the
   frame-rate numbers above.
