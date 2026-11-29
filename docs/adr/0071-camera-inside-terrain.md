# ADR 0071 — "A hole in the terrain" was a camera inside the terrain

Status: accepted, 2026-11-29

## What was reported

With the water switched off, the view from (96, 66, 150) was empty sky below the shoreline: the
terrain simply ended. It looked like a hole in the mesh, and the water plane was covering it.

## What the numbers said

The mesh is not holed. At startup, for the 256 m patch:

```
DC viewer: 176156 verts, 138803 quads over 64 skirted chunks
kernel: emitted 138803, skipped_missing 0, skipped_bounds 0, ambiguous cells 0, degenerate quads 0
diag closure: 417255 edges, open 1710 (once 1704, more 6; outer 1704, interior 6), nan verts 0
```

1704 open edges are the patch perimeter (a height field is not a closed surface). The six "more"
edges are skirt duplicates at chunk seams; a probe at the first one, (142, 107), finds field 47.01
against mesh top 47.73 — mesh present, 0.7 m off the field, i.e. the normal mesher agreement.

Then the spot itself:

```
probe (96.0,150.0): field 77.65  sea depth -22.65  mesh top within 3 m 87.02
```

The field at that pose is **77.65 m** and the camera was placed at **66 m**. It was 10 m inside a
hill. Terrain is drawn with back-face culling, so from inside you see straight through it: water
plane and sky, exactly as if the ground had a hole in it. From 200 m above the same x,z the ground
fills the frame, which is the same fact seen from the other side.

## Decision

- `VOXEL_DC_PROBE="x z"` prints field height, sea depth and the mesh's top surface within 3 m. One
  line, no screenshot, and it separates "inside a hill" from "missing geometry".
- The renderer prints a one-time warning when the eye is below the field:
  `camera is 10.0 m INSIDE the terrain at (96,150) - back faces are culled, so the view reads as
  open sky`.
- The water pass discards fragments with `v_depth < 0.02`. The grid covers land too, and those
  fragments are under the terrain: seen only from inside a hill, where they painted a foam-white
  sheet. This was reverted once, when the discard appeared to "expose a hole" — the hole was the
  inside-the-hill view, and the discard was right the first time.

## Lesson

An empty sky where ground should be has three causes and only one of them is missing geometry:
the camera is under the field, the triangle is back-facing, or the mesh really has a gap. Check the
field height against the eye **first** — it costs one line and settles it. Two screenshots and a
closure diagnostic all pointed away from the truth until the height was printed.
