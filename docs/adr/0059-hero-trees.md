# ADR 0059 — Hero trees: Modular Tree spruce tier with alpha-tested leaf cards

Status: accepted, 2026-11-29 (task 15.6)

## Context

ADR 0053 surveyed open-source tree generators and recommended Modular Tree 5.6.0 for a hero tier,
but shipped no geometry. Until now every tree in the world — 5 m away or 55 m away — was one of the
three procedural cone/trunk LODs (84 / 76 / 70 triangles). Rocks got a hero tier in ADR 0052; trees
did not.

This ADR records the pipeline that closes that gap: a generator that lives in the repo, a committed
asset, and the engine path that draws it.

## Decision

**Assets are generated, not hand-made.** `tools/tree_gen/gen_tree.py` drives Modular Tree 5.6.0
headless in Blender 4.5.9 and writes two GLBs plus a JSON manifest; `tools/tree_gen/make_leaf_atlas.py`
writes the leaf/needle card atlas with Pillow. Both are deterministic (same seed, same triangle
counts) and committed alongside the `pine_hero` pair they produce.

**Two files per tree, not one.** `pine_hero_bark.glb` and `pine_hero_leaves.glb` are split at the
source: the GLB reader returns one albedo/normal/ARM set per file (the first primitive naming a
`baseColorTexture`), so a two-material tree would only ever surface one texture. Splitting keeps the
reader dumb and lets bark and leaves take different draw paths.

**Alpha-tested leaf cards, not opaque geometry.** The leaf mesh is 19,690 triangles of cards with a
512² RGBA needle atlas. The prop fragment shader gained `u_alpha_test` / `u_alpha_cut` (off for every
other draw, set only by the leaf pass) and the depth pass runs the same discard, so a tree casts a
canopy shadow instead of a slab per card. Alpha *test* rather than blend: no sort order, no
transparent-pass bookkeeping, and card edges are hard enough that the 0.5 cutoff is invisible at the
distances the tier runs at.

**Tier rules.** `HERO_TREES = 20`, `HERO_TREE_DISTANCE = 32 m`, nearest first, distance only. The
selected scatter indices are skipped by the LOD partition and by the shadow pass, which keeps the
procedural meshes for everything else. Selection is cached on the eye position and re-split every
3 m, like the rock tier.

**Spruce, not oak.** The procedural tree is a stack of five cones, 3.9 m wide at 6.57 m tall (ratio
0.59). A first oak hero (broad, spreading crown) read as a species change at the cutoff. The
committed pine is steered to a narrow conical crown with `--branch-length 6.8`, `--branch-angle 45`
and a lowered branch start, giving 9.42 m wide at 15.44 m tall (0.61) before the engine scales it to
the 6.5 m procedural height — the same ratio, so the swap changes detail, not silhouette class.

## Wiring

- `PropRenderer.loadHeroTreeGlb` reads both GLBs, uses the bark bounding box for the single scale
  factor and base offset, and stamps the leaf mesh with the shared foliage wind pivot so cards and
  branches sway together.
- Bark keeps the palette's bark colour; leaves are white-vertex-coloured and take the atlas as
  albedo (a palette tint on top would double-count the material).
- `VOXEL_HERO_TREE=""` turns the tier off; `VOXEL_HERO_TREE_BARK` / `_LEAVES` point it at another
  pair; `VOXEL_HERO_TREE_DISTANCE` moves the cutoff so the swap can be put in the middle of one
  frame for inspection.

## Measurements

- Asset: 39,056 bark + 20,330 leaf triangles, generated in 0.4 s, exported in 2.7 s.
- Cost at the spawn pose (`tree.sav`, 20 heroes at 2.4-12.6 m): 59,386 triangles per tree,
  ~1.19 M in the tier; 60.4-60.7 fps, worst frame 16.86-16.94 ms against 16.75-16.79 ms with the
  tier off — inside one frame of noise.
- Cutoff inspection with `VOXEL_HERO_TREE_DISTANCE=6`: hero and procedural trees side by side at
  5-15 m, matching width and foot line, same green within a few levels.

## Not done / known limits

- The "no pop <= 1 px" acceptance was assessed visually at a forced 6 m cutoff, not measured to the
  pixel across the real 32 m boundary. What is guaranteed by construction: identical height (both
  scaled to 6.5 m), matched width ratio (0.61 vs 0.59), matched foliage tone. What is not: an exact
  silhouette-difference figure.
- One species. A second (broadleaf) asset needs its own atlas and a scatter rule for which trees get
  it; the generator already supports it (`--species oak --leaf-tex` a broadleaf atlas).
- The hero tier has no intermediate LOD: past 32 m a tree drops straight to the procedural mesh. At
  that distance the swap is a detail change, not a size change, which is why one tier was enough.
