# 0036 — Hardware ray-traced foliage: spike result and no-go for a second backend

- Status: **decided — NO-GO on a second backend; spike kept as the baseline** (2026-11-28)
- Task: Vikunja #98, 12.9 (stretch), answers the question ADR 0034 scoped out
- Spike: `~/voxel-spikes/foliage-rt` on burken — **outside `src/`, zero engine changes**
- Hardware: AMD Radeon RX 9070 XT (gfx1201), Mesa RADV, Vulkan 1.3.275

## The question

ADR 0034 rejected the paper's hardware path (DXR/Vulkan RT, OMM, CLAS, PTLAS, DLSS) *for this
engine*, because the renderer is OpenGL 4.6 with no RT API. That rejection is about the API surface,
not the GPU: `vulkaninfo` on this card reports `VK_KHR_acceleration_structure` rev 13,
`VK_KHR_ray_query` rev 1, `VK_KHR_ray_tracing_pipeline` rev 1, `VK_KHR_deferred_host_operations`
rev 4 and `VK_EXT_descriptor_indexing` rev 2. The hardware runs it today, so 12.9 asks the real
question: **what would hardware RT buy for foliage here, and is it worth a second backend?**

## The spike

One compute shader (`trace.comp`, GLSL 460 with `GL_EXT_ray_query`), one dispatch per frame, one
primary ray per pixel plus one shadow ray per hit. No denoiser, no bounces, no textures — the
measurement is acceleration-structure cost and rays/s, not image quality. Assets are the same ones
the rasterizer uses: `tree_pineSmallC` from Kenney (54 triangles, measured in ADR 0047) and a
2-triangle grass card.

Scene: 1,000 tree instances over 120x120 m (yaw-rotated, scaled to 6.5 m) plus 20,000 grass cards,
so **21,000 instances / 94,000 triangles**, 1920x1080, eye 14 m up pitched 26 degrees down.

## Measurements (ReleaseFast, run twice on burken)

| Quantity | Value |
|---|---|
| BLAS, tree (54 tris) | **0.30 ms** build, **14,528 B** AS memory |
| BLAS, grass card (2 tris) | **0.16-0.21 ms** build, **576 B** AS memory |
| TLAS, 21,000 instances | **1.47-1.49 ms** build, **8,400,000 B** (8.4 MB) |
| Mean frame, 10 frames, one primary + one shadow ray per pixel | **1.30-1.34 ms** |
| Primary hits | 1,454,286 of 2,073,600 rays (70 %) |
| **Rays/s** | **2.64-2.72 G/s** |

The capture (`docs/adr/img/0036-rt-spike.png`) is a legible conifer canopy with exact per-pixel sun
visibility and no shadow-map acne, bias tuning or cascades. BLAS build time is submit-overhead bound
(0.13-0.32 ms warm, ~9.5 ms on the first call after a cold cache); TLAS build is 1.5 ms steady but
9-10 ms on a cold run.

## Honest comparison with the rasterizer

These are not the same scene, and pretending otherwise would be the easy mistake here.

- **RT**: 21,000 instances / 94,000 triangles, exact shadows, **1.3 ms at 1080p**. At 4K (4x pixels)
  that is roughly **5.2 ms** for the same instance count — inside a 16.7 ms budget with room to spare.
- **Raster (ADR 0046)**: 2,978,891 grass blades plus 1,129 trees at **4K in 16.8 ms**, using LOD
  tiers, one merged aggregate beyond 55 m, and two 2048 shadow cascades at 0.17 ms combined.

The raster path is fast because it *does not draw* what it cannot resolve: 2.98 M blades is ~20.9 M
triangles, 220x the geometry the spike traced. The RT path is fast because 94 k triangles and a
21 k-instance TLAS fit an 8.4 MB structure. Feeding the current blade scene to RT would need ~3 M
instances (192 MB of instance descriptors alone) plus a streaming BLAS per partition — the PTLAS
problem the paper solves, not a detail.

## Go/no-go: **NO-GO for a second backend**

1. **The raster path meets the target.** 4K/60 with 2.98 M blades and 1,129 trees on the same GPU.
   A Vulkan backend would have to beat that, not match it, to justify existing.
2. **The cost is the backend, not the rays.** The rays are 1.3 ms; a second backend is a scene-graph
   bridge, GL/Vulkan interop for the GL-only passes (sky, terrain, water, HUD, AO), acceleration-
   structure streaming tied to the 256 m patch, a denoiser for anything beyond hard sun shadows, and
   a fallback for non-RT hardware — for a benefit the current art style does not visibly need.
3. **The interesting axis is content, not API.** RT becomes attractive when foliage is *masked
   cards* (2 triangles, as in the spike) rather than 3 M individual blades. That is a content
   change the raster path can make too, and 12.5's software opacity masks already point that way.

**What would change the decision:** foliage shadows or single-bounce GI becoming an explicit art
requirement; grass moving to masked cards; or a second Vulkan workspace appearing for another
reason, which would drop the marginal cost of RT shadows. The spike is kept as that day's baseline:
self-contained, 8.5 s clean build, one command to re-measure.

## What a full integration would require (recorded, not attempted)

- **Backend**: Vulkan 1.3 instance/device alongside SDL3's GL context, or a full Vulkan renderer;
  GL/Vulkan external-memory interop if both stay.
- **Scene graph**: TLAS instances driven by the existing scatter partition/slot model, so an
  instance's AS slot is as persistent as its blade slot.
- **Streaming**: per-partition BLAS builds on the same worker pool as the blade jobs (ADR 0041),
  rebuilding only changed partitions — the PTLAS analogue.
- **Shading**: denoiser (or accept 1-spp noise), alpha handling equivalent to the Perlin dissolve,
  and a raster fallback for non-RT hardware.

## Spike implementation notes worth keeping

- **Zig 0.17.1 has no `@cImport`**, and no `std.heap.GeneralPurposeAllocator`, `std.time.Timer`,
  `std.process.argsWithAllocator` or `b.pathFromRoot`. Bindings came from a build-time
  `b.addTranslateC` module; the host uses `std.process.Init`, `std.Io.Clock`, `Args.iterateAllocator`.
- **`rayQueryGetIntersectionWorldSpaceEXT` does not exist** in `GL_EXT_ray_query` — glslc rejects it.
  Use `origin + rayQueryGetIntersectionTEXT(rq, true) * dir` instead (exact for a normalised ray).
- **KHR acceleration-structure entry points are not exported by `libvulkan.so.1`** here, so
  `vkCreateAccelerationStructureKHR`, `vkGetAccelerationStructureBuildSizesKHR` and
  `vkCmdBuildAccelerationStructuresKHR` must be fetched with `vkGetDeviceProcAddr`.
- **`VkAccelerationStructureInstanceKHR` translates to `opaque`** (C bitfields); mirror it as a
  hand-written 64-byte extern struct with compile-time size/align asserts.

## Files

- `~/voxel-spikes/foliage-rt/` — `src/main.zig`, `src/vk.h`, `trace.comp`, `build.zig`, `assets/*.bin`
- `docs/adr/img/0036-rt-spike.png` — the capture
