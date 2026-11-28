# 0053 — Procedural tree generators: open-source shortlist and the pipeline for this renderer

- Status: **research complete** (2026-11-28); docs only, no engine changes
- Task: Vikunja #111
- Related: ADR 0024 (foliage), ADR 0034 (massive foliage), ADR 0046 (tree LOD budgets),
  ADR 0047 (GLB loader), ADR 0051/0052 (rock decimation), `docs/asset-sources.md`

## Question

What is the best **open-source** procedural tree generator that can produce **AAA-quality** trees,
and how would its output reach `src/gfx/glb.zig` without repeating the decimation mistake from
ADR 0052?

This ADR surveys the field, measures what can be measured, and recommends one tool and one pipeline.
It does not change the engine.

## The budget this has to be judged against

The constant in the current working tree (`src/gfx/prop_renderer.zig`) is:

```zig
pub const TREE_PROC_TRIS = [3]usize{ 84, 76, 70 };
pub const TREE_AGGREGATE_TRIS: usize = 84;
```

ADR 0046 explains why the three tiers are so close: the LODs differ **only in trunk tessellation**
(12 / 8 / 5 sides); cone sides and cone count are identical, so the canopy cannot move between LODs.
The older 84 / 40 / 20 numbers, including the budget this task started from, are stale; this ADR
uses the current 84 / 76 / 70 and corrects `docs/asset-sources.md` in the same change. ADR 0046's
12 / 8 / 5-side trunk description already implies 84 / 76 / 70 with its constant five 12-side cones.

Far trees are merged into **one aggregate mesh per patch at the 55 m cutoff**, built from the 12-side
trunk (84 tris). At 55 m a 6.5 m tree is still ~177 px tall, which is why LOD2 and the old impostor
tier were removed as unreachable (ADR 0046).

**No mesh-based generator can put an AAA tree inside 84 triangles.** That is not a tool failure; it
is the same situation as rocks in ADR 0052, where a 3,304-triangle photogrammetry rock is promoted
only within `HERO_DISTANCE = 32 m` and the procedural 48-tri rock covers everything else. Trees need
the same **hero near / procedural far** split. The question is which generator makes the hero mesh
and how many triangles it should have.

AAA reference: a hero tree is typically **20k-100k triangles**; a far impostor is **2 cards**. The
engine's 84-tri procedural tree is a far proxy, not a hero asset.

## Method

- Every URL in this ADR was opened on **2026-11-28**; licence text was read on the page or in the
  repository `LICENSE` file, not taken from a marketplace badge.
- Four tools were run:
  - **Modular Tree 5.6.0** in Blender 4.5.9 LTS, headless, on burken.
  - **Arbaro 1.9.9** Java CLI, on burken (OpenJDK 25).
  - **TreeForge** Python CLI in a clean venv.
  - **Sapling Tree Gen 0.3.7** was also run in the same Blender for a fourth comparison.
- Counts are triangles from the exported GLB index accessors, or from OBJ faces with quads counted
  as two triangles. The exact commands are at the end.
- MTree for Unity and the two Godot plugins were **not run**: no Unity or Godot install is present.
  They are judged from their documentation (and, where available, galleries), and that is stated in
  the relevant section.

## Open-source candidates

| Tool | Licence (read today) | Latest release / commit | Runtime, dependency | Export formats | UVs | Normal-map bake | LODs | Verdict |
|---|---|---|---|---|---|---|---|---|
| **Modular Tree 5.6.0** (GoodPie fork of Mtree) | Addon **GPL-3.0-or-later**; C++ core **MIT** — `LICENSE.md`, `m_tree/LICENSE.md` | v5.6.0 **2026-10-20**; last commit **2026-11-04** | Blender 4.5 LTS+, C++ core + Python addon | Blender's exporters: **glTF/GLB, FBX, OBJ, USD** | **Yes**, `UVMap` on branches and leaves (measured) | **No built-in**; Blender Cycles bake is possible | **No native LOD chain**; regenerate at lower mesher settings | **Recommended.** Best quality per triangle; active; headless; MIT core. |
| **MTree 1.2.0** (Warwlock, Unity) | **MIT** — `LICENSE` | v1.2.0 **2026-03-18**; last commit **2026-03-19** | Unity 2021.3+ / Unity 6, C# + HLSL | Unity **Mesh** asset; FBX via Unity FBX Exporter; no direct glTF | Yes; ships bark/leaf textures with UVs | No bake; ships tiling normal maps | **Yes** — MeshLOD with dithered cross-fade | Best game-ready Unity option. Same MTree lineage, but Unity-only; not usable in a headless pipeline. |
| **Sapling Tree Gen 1.2.0** | **GPL-3.0-or-later** (1.x); measured 0.3.7 is **GPL-2.0-or-later** | v1.2.0 current; v1.1.0 published **2026-11-20**; 1.x requires Blender 5.2 | Blender; 0.3.7 works on 4.4 | Blender's exporters: **glTF/GLB, FBX, OBJ** | **Yes**, `UVMap` (measured) | No | No | Clean botanical shapes, 29 presets, **31,680 tris** branch-only. Good AA, not AAA hero. |
| **tree-gen** (friggog) | **GPL-3.0** — `LICENSE`; generated models free except direct sale | v0.0.4 **2021-12-19**; last code commit **2021-12-19** | Blender 2.8-era Python addon | Via Blender | Leaf UVs fixed in 2021; branch UVs not verified | No | Leaf-LOD utility only | **Abandoned.** Not viable on Blender 4.5/5.x. |
| **Arbaro 1.9.9** | **GPL-2.0** — `COPYING` | **2015-12-24**; repo commits 2025-03-24 are file-mode fixes | Java, standalone CLI + GUI | **OBJ, DXF, POV-Ray, RIB** | **No** — 0 `vt` lines (measured) | No | No | 2003-era filler trees. Its own README says realistic only **beyond 50 m**; measured 152k-583k tris with no UVs/normals. |
| **ngPlant 0.9.13** | Apps **GPL-2.0**, libraries **BSD** — `COPYING`, `COPYING.BSD` | 0.9.13 **2014**; last commit **2016-07-12** | C++ / wxWidgets **GUI**; no CLI exporter documented | **OBJ (+MTL), COLLADA (.dae)**; `.ngp/.nga` | **Yes** — exporter writes `vt` and `vn` (source read) | No | No | Dead since 2016. Nice for its era; GUI-only and not AAA. |
| **TreeForge** | **MIT** — `LICENSE` | Single initial commit **2026-07-07**; no releases | Python 3.11+ CLI + PySide6 GUI | **glTF/GLB, OBJ+MTL, PLY, STL**, JSON, point clouds | **Yes**, `TEXCOORD_0` + embedded maps | Procedural bark normal maps, **not** a high-poly bake | "low/medium/high/ultra", but measured low is only **6.7 %** under high | Unproven single-commit project; 677k tris for a mid-quality oak. Not AAA. |
| **Cosmo Tree Gen** | **MIT** — `LICENSE.md` | v1.1.0 **2026-11-16**; last commit **2026-11-22** | **Godot 4.6+** only | **glTF/GLB with LOD0/1/2 + impostor + collisions** | Yes (textured leaves/bark) | Bakes an impostor, not normal maps | **Yes** — LOD0/1/2, 2-triangle impostor | Excellent pipeline shape, stylised low/mid-poly trees. Best *design reference*, not an AAA hero source. |
| **gdTree3D** | **MIT** — `LICENSE.md` | v1.1 **2026-09-13** | Godot 4.5+, C++ GDExtension | Godot scene; no direct GLB export | Not verified | No | **No** — "automatic LOD" is still on the roadmap | Mid-poly Godot tool; not AAA, not glTF-native. |
| **dsforza96/tree-gen** | **MIT** — `LICENSE` | **2018-06-07** | C++ CLI, space colonisation (Yocto/GL + Voro++) | Model files with leaf textures | Not verified | No | No | Research code, abandoned. Useful algorithm reference only. |

Attribution note: the task text says "Sapling/tree-gen by Maxime Herpin"; that conflates three
projects. **Sapling** is Andrew Hale, Aaron Buchler and contributors; **tree-gen** is Charlie Hewitt
(friggog); **Maxime Herpin** made **MTree / Modular Tree**. All three are surveyed above.

Licence URLs are in the References section; every licence name in the table was read at that URL on
2026-11-28.

### Space-colonisation / L-system projects

- **dsforza96/tree-gen** (MIT, 2018): parallel C++ space colonisation, textures, crown-shape input.
  Research code; no maintenance, no LOD, UV status unverified.
- **Evergrove** (MIT, created 2026-11-06): browser/WebGPU space colonisation, **1k-10k triangle
  budget**, textured GLB/OBJ export. Its README credits Claude Code for the implementation; it is
  new and unproven for AAA. Interesting for the budget UI, not a hero source.
- **TreeForge** (above) also ships L-system, parametric, recursive and space-colonisation generators.
- **Modular Tree** itself includes an L-system growth node with apical dominance; that is the mature
  implementation of this family and the reason it wins.

## Measured geometry

All runs on burken, 2026-11-28. "Branch only" means leaves disabled; "cards" means a 2-triangle leaf
plane distributed by Modular Tree's geometry-nodes modifier at the stated density.

| Run | Tool / configuration | Triangles | UVs | Notes |
|---|---|---:|---|---|
| Modular Tree, default Quick Generate | OAK preset, seed 42, radial 32, smooth 4, default 846-tri 3D leaves at density 350 | **6,991,188** | `UVMap` | 3.89 M verts, **208.9 MB GLB**. AAA-density foliage, ~70x a 100k hero. |
| Modular Tree, branch only | radial 32, smooth 4, branch resolution 3 | **125,052** | `UVMap` | The full-quality skeleton. |
| Modular Tree, branch only | radial 12, smooth 2, resolution 2 | **39,536** | `UVMap` | **Fits a 40k hero LOD0.** |
| Modular Tree, branch only | radial 8, smooth 1, resolution 1 | **17,008** | `UVMap` | Clean 17k LOD, still 200x the 84-tri far tier. |
| Modular Tree, branch + cards | radial 12, smooth 2, resolution 2, 60-density 2-tri cards | **43,464** | `UVMap` | ~2k leaf cards add only ~4k tris. |
| Sapling Tree Gen 0.3.7 | default tree, bevel 0.25, bevel resolution 2 | **31,680** | `UVMap` | 17.95 m tall; branch-only, no leaves. 0.3.7's background default is bevel 0, so bevel was set explicitly. |
| Arbaro `quaking_aspen.xml` | default resolution, OBJ | **152,203** | **none** | 77,993 faces (74,210 quads + 3,783 tris); 0 `vt`, 0 `vn`. |
| Arbaro `ca_black_oak.xml` | default resolution, OBJ | **534,713** | **none** | 274,664 faces (260,049 quads + 14,615 tris). |
| Arbaro `weeping_willow.xml` | default resolution, OBJ | **583,026** | **none** | 328,887 faces (254,139 quads + 74,748 tris). |
| TreeForge `oak` high | default preset, seed 42 | **677,848** | `TEXCOORD_0` | 2 primitives, 2 materials, embedded images, COLOR_0. |
| TreeForge `oak` low | `--lod low` | **632,404** | `TEXCOORD_0` | Only **6.7 %** under high; the "LOD" is not a game LOD chain. |

The Modular Tree numbers show the useful lever: **regenerate at lower radial/resolution**, do not
decimate. 125k -> 39.5k -> 17k tris with clean, watertight branch tubes and intact UVs. That is the
direct answer to ADR 0052: the topology was rebuilt by the generator, not collapsed by a simplifier.

## Quality against "beautiful / AAA"

### Modular Tree — judged from a headless sample and its gallery

![Modular Tree branch-only sample, OAK preset](img/0053-modular-tree-branch.png)

- The 125k branch-only render is dense, with continuous taper and believable fine ramification. The
  OAK preset reads more like a fine-twigged birch/willow fan than a classic broad oak; presets need
  tuning, which is normal for this class of tool.
- With its default 3D leaves the output is unquestionably AAA-density (7 M tris), but the default
  leaf is **846 triangles**. At density 350 that leaf dominates the 7 M. For a game hero, replace it
  with a 2-triangle card and an authored leaf atlas; measured card runs are 43k tris, not 7 M.
- Official gallery (Blender Extensions page) shows a credible broadleaf canopy; the addon is
  **AAA-capable with authored bark/leaf materials**, not AAA-out-of-the-box.

### MTree for Unity — not run

No Unity install, and the Asset Store listing is now **delisted** ("no longer available for purchase
and the publisher will no longer support it"), so there is no current official gallery to inspect.
It is the same MTree lineage as the Blender fork, with game-ready LODs, wind, and a large sample
texture set. Treat its visual quality as **unverified here**; its feature set is the best of the
Unity options.

### Sapling — judged from its preset gallery and a measured sample

The gallery shows clean botanical silhouettes (cypress, willow, broadleaf) with sparse, card-like
foliage and visible branch structure. It is a good **AA** tree for a stylised game, not an AAA hero.
It is also the easiest tool to drive: one operator, 29 presets, no custom build.

### Arbaro — judged from its own documentation and measured output

The README's own claim is the verdict: "creates very realistic trees, when seen from a distance
> 50 m". Measured OBJ output has **no UVs and no normals**, and 152k-583k triangles of quad strips.
It is a 2003-era background generator, not a hero source.

### TreeForge — judged from a rendered sample

![TreeForge oak preview](img/0053-treeforge-oak.png)

The preview has a visible gap in the canopy, chunky leaves and a smooth, untextured-looking trunk.
At 677,848 triangles it is far heavier than Modular Tree's 39.5k hero candidate while looking
less natural. The single initial commit and placeholder `YOUR-USERNAME` in the README are additional
risk signals.

### Cosmo Tree Gen — judged from its gallery

The showcase render is a pleasant **stylised** meadow: low/mid-poly canopies, card foliage, strong
colour. It is not photoreal AAA, but its LOD0/1/2 + 2-triangle impostor export is the best pipeline
design in the survey and is worth copying conceptually.

## Explicitly NOT open source — do not spend time on these

| Product | Status | URL opened 2026-11-28 |
|---|---|---|
| **SpeedTree** | Commercial subscription; the industry-standard AAA tree tool. Proprietary modeler and runtime SDK. | <https://www.speedtree.com/licensing/> |
| **The Grove** | Commercial lifetime licence; Blender/Houdini addon. Arguably the best-looking trees in this list, but closed source and its licence forbids selling/distributing the grown models. | <https://www.thegrove3d.com/buy/> |
| **PlantFactory** (e-on / Bentley) | Now **free perpetual** after e-on's retirement, but still **closed source**. Free is not open. | <https://www.bentley.com/software/e-on-software-free-downloads/> |
| **Houdini** (SideFX) | Commercial; L-system SOPs and procedural tree tools are built in, but the application is proprietary. | <https://www.sidefx.com/products/houdini/> |
| **Tree It** | Freeware, closed source; the official `treeit.net` domain is a parked GoDaddy page as of today. Do not chase it. | <http://treeit.net/> |

Also commercial and out of scope: **Xfrog**, **GrowFX**, **Laubwerk**. None have source available.

## Recommendation: Modular Tree 5.6.0, run headless in Blender 4.5 LTS

**Modular Tree (GoodPie fork of Mtree)** is the strongest fit among the surveyed open-source tools:

- genuinely high-quality branch geometry (125k tris at full setting, 39.5k at a hero setting);
- UVs on both branches and leaves, deterministic seeds, and a C++ core under **MIT**;
- active maintenance (v5.6.0, October 2026) and a Linux x64 wheel that runs headless;
- a mesher with exposed resolution controls, so LODs can be **regenerated**, not decimated;
- procedural leaves, L-system growth, crown shapes, and Pivot Painter 2.0 for wind if needed.

The runner-up is **MTree for Unity** if the project ever moves to Unity: same lineage, automatic
LODs, wind and textures, but Unity-only and no direct glTF.

**Licence consequence:** the GPL-3.0-or-later covers the Blender **addon**, not the trees it emits.
Blender's own licence page states that artworks created with Blender are not covered by the GPL
(<https://www.blender.org/about/license/>), and the GLB is data consumed by this engine. No GPL code
enters the Zig build; Blender stays an offline asset tool. The C++ core being MIT is a bonus, not a
requirement for the output.

### Pipeline

```
Blender 4.5.9 LTS (headless)
  Modular Tree 5.6.0
    seed + OAK/PINE preset
    mesher.radial_n_points = 12, smooth_iterations = 2, branch resolution = 2
    leaf object = 2-triangle card + authored leaf atlas (not the 846-tri 3D leaf)
        |
        +-- LOD0 GLB  ~39.5k tris  (hero only)
        +-- LOD1 GLB  ~17k tris    (optional near band; > 84/76/70, so not a drop-in far tier)
        +-- LOD2      ~5-8k target (only if a future tree budget rises; not today)
        |
  glTF 2.0 exporter: GLB, apply modifiers, TEXCOORD_0, materials named "bark" and "leaf"
        |
  src/gfx/glb.zig  (POSITION, NORMAL, TEXCOORD_0, per-primitive material names)
        |
  src/gfx/prop_renderer.zig
        +-- tree_lod0 = LOD0 GLB, gated to the nearest HERO_TREES within HERO_TREE_DISTANCE
        +-- tree_lod1/lod2 = existing procedural 76/70-tri tiers (unchanged)
        +-- > 55 m = existing 84-tri merged aggregate (unchanged)
```

### Why this shape

1. **Hero / near / far, exactly like rocks.** ADR 0052 spends ~317k triangles on 96 rocks at 3,304
   tris each. At 39,536 tris per tree, **8 hero trees** cost the same ~316k triangles. Ninety-six
   hero trees would be 3.8 M triangles. Start at 8, measure, then raise only with a frame-time
   number. Do not reuse `HERO_ROCKS = 96` blindly.
2. **Do not decimate.** ADR 0052 measured that `fast_simplification` opened holes in the rock and
   that the full-resolution mesh cost only 0.02 ms more at 96 instances. Regenerating the tree at
   radial 12/resolution 2 costs nothing in quality and keeps watertight tubes and UVs. Decimation is
   only justified with a measured frame-time win and a watertight-preserving simplifier.
3. **Cards, not 846-tri leaves.** The default 3D leaf is beautiful but 846 triangles each. A 2-tri
   card with an alpha atlas is the game-standard trade: measured 60-density cards add ~4k triangles
   to a 39.5k skeleton, producing a ~43k hero. Alpha is hard cutout (no MSAA/TAA in this renderer),
   so the atlas needs a clean mask, consistent with ADR 0034's opacity-micromap direction.
4. **Keep the procedural far tiers.** A 17k LOD1 is 200x the 76-tri procedural LOD1, and a 40k mesh
   can never join the 84-tri aggregate. The existing `replaceTreeMeshFromGlb` already refuses to
   replace LOD1/LOD2 unless the import is at or under 84/76/70, and refuses the aggregate above 84.
   That behaviour is correct; only LOD0 should take the import.
5. **Name the materials.** `glb.zig` preserves per-primitive material names and `palette.classify`
   already maps "bark" / "leaf" to the engine palette and to the foliage wind band. Name them in
   Blender; do not leave them as "Material.001".
6. **Textures are a follow-up, not a blocker.** `glb.zig` parses the first albedo and normal image,
   but `replaceTreeMeshFromGlb` does not upload or bind them; the tree draw is vertex-colour only
   today (the rock hero path is the one that binds textures). A one-atlas bark+leaf material or a
   per-primitive binding change is needed before AAA bark/leaf detail reaches the screen. That is an
   engine change and therefore **out of scope for this task**.

### Concrete integration steps (follow-ups, not done here)

1. Add `HERO_TREES` / `HERO_TREE_DISTANCE` to `prop_renderer.zig`, mirroring `HERO_ROCKS` and
   `HERO_DISTANCE`, and apply the GLB only to the nearest N trees in front of the eye. Measure at
   N = 8, 16, 32 at the `tree.sav` pose.
2. Bind the tree GLB's albedo/normal maps in the tree draw path, with alpha-test for leaf cards; or
   ship a single atlas and accept one material.
3. Generate three silhouettes (broadleaf, conifer, willow) at radial 12/resolution 2, plus an
   optional 17k near tier; keep the seeds and scripts in `tools/` so assets are reproducible.
4. **Already done in this change:** `docs/asset-sources.md` now records 84/76/70, notes that the
   loader exists (ADR 0047), and points hero trees at this ADR; Kenney trees remain the far/proxy set.
5. If the frame budget allows a 17k LOD1 between 32 m and 44 m, raise the LOD1 budget explicitly in
   an ADR; do not smuggle it in by decimating LOD0.

## Decision

- **Adopt Modular Tree 5.6.0 as the offline hero-tree generator.**
- **Keep the procedural 84/76/70 trees and the 55 m aggregate as the far representation.**
- **Do not decimate tree meshes.** Regenerate at lower mesher settings instead.
- **Do not import a tree GLB without a per-tree hero gate.** The current `VOXEL_TREE_GLB` path
  replaces LOD0 for every near tree; a 40k-triangle tree on every LOD0 instance is not affordable.
- **No engine changes in this task.** The integration items above are separate work.

## Reproduction

```sh
# Blender 4.5.9 LTS + Modular Tree 5.6.0 extension
blender --command extension install-file -r user_default -e add-on-modular-tree-v5.6.0-linux-x64.zip
blender --background --python <probe>.py        # bpy.ops.mtree.quick_generate(preset='OAK', seed=42)
blender --background --python <variants>.py     # m_tree.ManifoldMesher(); radial/resolution/card variants
blender --background --python <sapling>.py      # Sapling 0.3.7 default, bevel 0.25/res 2
java -jar arbaro_cmd.jar -qq -f OBJ -o out/quaking_aspen.obj trees/quaking_aspen.xml
treeforge generate --preset oak --seed 42 --out oak.glb --preview oak.png
```

The Blender probe scripts were scratch files for this survey and are **not committed**; the
configurations in the measured table are the reproducibility contract. Counts were read from the GLB
`accessors[indices].count / 3`, and from OBJ `f` lines with quads counted as two triangles.

## References (all opened 2026-11-28)

Open source:

- Modular Tree — <https://github.com/GoodPie/modular_tree>, licence <https://raw.githubusercontent.com/GoodPie/modular_tree/main/LICENSE.md>, core <https://raw.githubusercontent.com/GoodPie/modular_tree/main/m_tree/LICENSE.md>, listing <https://extensions.blender.org/add-ons/modular-tree/>
- MTree (Unity) — <https://github.com/Warwlock/MTree>, licence <https://raw.githubusercontent.com/Warwlock/MTree/main/LICENSE>
- Sapling Tree Gen — <https://projects.blender.org/extensions/add_curve_sapling>, listing and versions <https://extensions.blender.org/add-ons/sapling-tree-gen/>, <https://extensions.blender.org/add-ons/sapling-tree-gen/versions/>
- tree-gen (friggog) — <https://github.com/friggog/tree-gen>, licence <https://raw.githubusercontent.com/friggog/tree-gen/master/LICENSE>
- Arbaro — <https://arbaro.sourceforge.net/>, <https://sourceforge.net/projects/arbaro>, source <https://github.com/wdiestel/arbaro>, licence <https://raw.githubusercontent.com/wdiestel/arbaro/master/COPYING>
- ngPlant — <https://ngplant.org/> (TLS certificate error today; read via <https://github.com/stager13/ngplant>), licences <https://raw.githubusercontent.com/stager13/ngplant/master/COPYING> and <https://raw.githubusercontent.com/stager13/ngplant/master/COPYING.BSD>, OBJ exporter <https://raw.githubusercontent.com/stager13/ngplant/master/plugins/export_obj.lua>
- TreeForge — <https://github.com/Kapilthakur1520/treeforge>, licence <https://raw.githubusercontent.com/Kapilthakur1520/treeforge/main/LICENSE>
- Cosmo Tree Gen — <https://github.com/frogcosmonaut/cosmo_tree_gen>, licence <https://raw.githubusercontent.com/frogcosmonaut/cosmo_tree_gen/main/LICENSE.md>, export docs <https://github.com/frogcosmonaut/cosmo_tree_gen/blob/main/docs/exporting.md>
- gdTree3D — <https://github.com/JekSun97/gdTree3D>, licence <https://github.com/JekSun97/gdTree3D/blob/main/LICENSE.md>
- dsforza96/tree-gen — <https://github.com/dsforza96/tree-gen>, licence <https://raw.githubusercontent.com/dsforza96/tree-gen/master/LICENSE>
- Evergrove — <https://github.com/Elykdez/Evergrove>

Proprietary (surveyed only to rule out):

- SpeedTree — <https://www.speedtree.com/licensing/>
- The Grove — <https://www.thegrove3d.com/buy/>
- PlantFactory — <https://www.bentley.com/software/e-on-software-free-downloads/>
- Houdini — <https://www.sidefx.com/products/houdini/>
- Tree It — <http://treeit.net/> (parked domain)

## URL verification note

- `https://ngplant.org/` answered with `ERR_CERT_AUTHORITY_INVALID` (expired/invalid certificate) in
  the browser extraction today. Its licence and README were read from the GitHub mirror instead;
  the site content itself was retrievable through search results but not through a verified HTTPS
  page. This is the only URL in the survey that could not be read cleanly.
- The Unity Asset Store listing for MTree is delisted; the repository and Unity Discussions thread
  were read instead.
- `treeit.net` is a parked domain; Tree It is listed only as a warning, not as a candidate.
