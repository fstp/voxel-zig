"""Generate a hero tree with Modular Tree and export bark + leaves as separate GLBs.

Why two files: the engine's GLB reader returns one albedo/normal/arm set per file
(the first primitive that names a baseColorTexture), so a two-material tree would
only ever bring one texture through. Splitting at the source keeps the reader
dumb and lets each half be drawn with its own pipeline: bark through the palette,
leaf cards through an alpha-tested texture.

Both files come out of the same scene, so they share origin, scale and pivot.
The engine scales both by the bark bounding box (see loadHeroTreeGlb).

Run (headless), reproducing the committed pine_hero exactly:
  ~/tree_samples/blender-4.5.9-linux-x64/blender --background \
      --python tools/tree_gen/gen_tree.py -- \
      --species pine --seed 42 --radial 6 --smooth 1 --res 1 \
      --leaf-density 190 --leaf-scale 0.68 \
      --branch-angle 45 --branch-length 6.8 --branch-density 4.2 --branch-start 0.17 \
      --gravity 12 --sub-angle 38 --sub-length 2.0 --sub-density 5 --sub-start 0.13 \
      --leaf-tex assets/trees/needle_cluster.png \
      --out assets/trees/pine_hero

All of those are also the defaults, so a bare `--python tools/tree_gen/gen_tree.py` writes the
same pair (39,056 bark + 20,330 leaf triangles).

The shape overrides are not cosmetic: the procedural tree is 3.9 m wide at 6.57 m tall (ratio 0.59),
and the hero is scaled to the same 6.5 m height, so its width has to land near 3.9 m or the 32 m
swap reads as a tree changing species. The defaults give 9.42 m wide at 15.44 m tall (0.61).
"""

import argparse
import json
import os
import sys

import bmesh
import bpy

ADDON = "bl_ext.user_default.modular_tree"


def parse_args():
    argv = sys.argv
    argv = argv[argv.index("--") + 1 :] if "--" in argv else []
    p = argparse.ArgumentParser()
    p.add_argument("--species", default="pine", choices=["oak", "pine", "willow", "random"])
    p.add_argument("--seed", type=int, default=42)
    p.add_argument("--radial", type=int, default=6)
    p.add_argument("--smooth", type=int, default=1)
    p.add_argument("--res", type=int, default=1)
    p.add_argument("--leaf-density", type=float, default=190.0)
    p.add_argument("--leaf-scale", type=float, default=0.68)
    p.add_argument("--card-size", type=float, default=1.0)
    p.add_argument("--leaf-tex", default="assets/trees/needle_cluster.png")
    p.add_argument("--out", default="assets/trees/pine_hero")
    # Shape overrides, applied to the preset's branch dicts before they are handed to m_tree.
    # PINE's default is a broad, spreading crown; the engine's procedural trees are narrow cones,
    # so the hero has to be steered towards a spruce or the 32 m swap reads as a species change.
    p.add_argument("--branch-angle", type=float, default=45.0)
    p.add_argument("--branch-length", type=float, default=6.8)
    p.add_argument("--branch-density", type=float, default=4.2)
    p.add_argument("--gravity", type=float, default=12.0)
    p.add_argument("--sub-angle", type=float, default=38.0)
    p.add_argument("--sub-length", type=float, default=2.0)
    p.add_argument("--sub-density", type=float, default=5.0)
    p.add_argument("--branch-start", type=float, default=0.17)
    p.add_argument("--sub-start", type=float, default=0.13)
    # Collapse ratio for the bark only, for L1/L2 levels. The mesher's radial/resolution knobs
    # barely move the bark count (measured 37-39k at radial 3-6, res 0-2), so a cheaper level needs
    # decimation. Leaves must not be decimated: their cards are two triangles each.
    p.add_argument("--decimate", type=float, default=1.0)
    # Crown taper: x/z shrink linearly towards the top, so the silhouette is a cone rather than
    # a barrel. This is what makes a hero tree read as the same species as the low-poly tiers.
    p.add_argument("--taper", type=float, default=0.0)
    # Solid leaf clumps instead of alpha cards: no texture, no alpha test, and the geometry
    # can be merged into the far aggregate like any other opaque mesh. For L3 only.
    p.add_argument("--leaf-solid", action="store_true")
    return p.parse_args(argv)


def build_tree(args):
    import m_tree
    from bl_ext.user_default.modular_tree.python_classes.presets.tree_presets import (
        TREE_PRESETS,
        apply_preset,
        apply_sub_branch_preset,
        apply_trunk_preset,
    )
    from bl_ext.user_default.modular_tree.python_classes.mesh_utils import (
        create_mesh_from_cpp,
    )

    preset = args.species.upper()
    spec = TREE_PRESETS[preset]
    spec.branches["resolution"] = args.res
    if spec.sub_branches:
        spec.sub_branches["resolution"] = args.res
    if args.branch_angle is not None:
        spec.branches["start_angle"] = args.branch_angle
    if args.branch_length is not None:
        spec.branches["length"] = args.branch_length
    if args.branch_density is not None:
        spec.branches["branches_density"] = args.branch_density
    if args.gravity is not None:
        spec.branches["gravity_strength"] = args.gravity
    if args.branch_start is not None:
        spec.branches["start"] = args.branch_start
    if spec.sub_branches:
        if args.sub_start is not None:
            spec.sub_branches["start"] = args.sub_start
        if args.sub_angle is not None:
            spec.sub_branches["start_angle"] = args.sub_angle
        if args.sub_length is not None:
            spec.sub_branches["length"] = args.sub_length
        if args.sub_density is not None:
            spec.sub_branches["branches_density"] = args.sub_density

    trunk = m_tree.TrunkFunction()
    trunk.seed = args.seed
    apply_trunk_preset(trunk, preset)

    branches = m_tree.BranchFunction()
    branches.seed = args.seed + 1
    apply_preset(branches, preset)
    if spec.sub_branches:
        sub = m_tree.BranchFunction()
        sub.seed = args.seed + 2
        apply_sub_branch_preset(sub, preset)
        branches.add_child(sub)
    trunk.add_child(branches)

    tree = m_tree.Tree()
    tree.set_trunk_function(trunk)
    tree.execute_functions()

    mesher = m_tree.ManifoldMesher()
    mesher.radial_n_points = args.radial
    mesher.smooth_iterations = args.smooth
    cpp = mesher.mesh_tree(tree)

    me = bpy.data.meshes.new("tree_base")
    ob = bpy.data.objects.new("tree_base", me)
    bpy.context.scene.collection.objects.link(ob)
    create_mesh_from_cpp(me, cpp)
    return ob


def bark_material():
    mat = bpy.data.materials.new("bark")
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes["Principled BSDF"]
    bsdf.inputs["Base Color"].default_value = (0.20, 0.14, 0.09, 1.0)
    bsdf.inputs["Roughness"].default_value = 0.85
    bsdf.inputs["Metallic"].default_value = 0.0
    return mat


def leaf_material(tex_path):
    mat = bpy.data.materials.new("leaf")
    mat.use_nodes = True
    nt = mat.node_tree
    bsdf = nt.nodes["Principled BSDF"]
    bsdf.inputs["Roughness"].default_value = 0.7
    bsdf.inputs["Metallic"].default_value = 0.0
    img = bpy.data.images.load(os.path.abspath(tex_path))
    img.alpha_mode = "CHANNEL_PACKED"
    tex = nt.nodes.new("ShaderNodeTexImage")
    tex.image = img
    tex.interpolation = "Linear"
    nt.links.new(tex.outputs["Color"], bsdf.inputs["Base Color"])
    nt.links.new(tex.outputs["Alpha"], bsdf.inputs["Alpha"])
    return mat


def leaf_material_solid():
    mat = bpy.data.materials.new("leaf")
    mat.use_nodes = True
    bsdf = mat.node_tree.nodes["Principled BSDF"]
    # Approximate the atlas green, so a solid LOD matches the carded levels tonally.
    bsdf.inputs["Base Color"].default_value = (0.085, 0.235, 0.075, 1.0)
    bsdf.inputs["Roughness"].default_value = 0.85
    bsdf.inputs["Metallic"].default_value = 0.0
    return mat


def leaf_card(size, mat, solid=False):
    if solid:
        # Ico clump: 20 opaque triangles that read as a canopy blob at 32-55 m.
        bpy.ops.mesh.primitive_ico_sphere_add(subdivisions=1, radius=0.5 * size, location=(0, 0, 0))
        ob = bpy.context.object
        ob.name = "leaf_clump"
        ob.data.materials.clear()
        ob.data.materials.append(mat)
        ob.hide_render = True
        return ob
    me = bpy.data.meshes.new("leaf_card")
    h = size * 0.5
    me.from_pydata(
        [(-h, 0, 0), (h, 0, 0), (h, 0, size), (-h, 0, size)], [], [(0, 1, 2, 3)]
    )
    me.update()
    uv = me.uv_layers.new(name="UVMap")
    for i, co in enumerate([(0, 0), (1, 0), (1, 1), (0, 1)]):
        uv.data[i].uv = co
    me.materials.append(mat)
    ob = bpy.data.objects.new("leaf_card", me)
    bpy.context.scene.collection.objects.link(ob)
    ob.hide_render = True
    return ob


def evaluated_mesh(ob):
    dg = bpy.context.evaluated_depsgraph_get()
    oe = ob.evaluated_get(dg)
    me = oe.to_mesh()
    me.calc_loop_triangles()
    return oe, me


def split_by_material(ev_me, wanted):
    """Copy the faces whose material name is `wanted` into a fresh mesh."""
    slots = [m.name if m else "" for m in ev_me.materials]
    if wanted not in slots:
        return None
    want_idx = slots.index(wanted)

    bm = bmesh.new()
    bm.from_mesh(ev_me)
    bm.faces.ensure_lookup_table()
    drop = [f for f in bm.faces if f.material_index != want_idx]
    bmesh.ops.delete(bm, geom=drop, context="FACES")
    out = bpy.data.meshes.new(wanted + "_mesh")
    bm.to_mesh(out)
    bm.free()
    out.update()
    return out


def export_single(ob, path):
    for o in bpy.context.scene.objects:
        o.select_set(False)
    ob.select_set(True)
    bpy.context.view_layer.objects.active = ob
    bpy.ops.export_scene.gltf(
        filepath=os.path.abspath(path),
        export_format="GLB",
        use_selection=True,
        export_apply=True,
        export_yup=True,
        export_materials="EXPORT",
        export_image_format="AUTO",
    )


def main():
    args = parse_args()
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.preferences.addon_enable(module=ADDON)

    from bl_ext.user_default.modular_tree.python_classes.resources.node_groups import (
        distribute_leaves,
    )

    ob = build_tree(args)
    bark = bark_material()
    leaf = leaf_material_solid() if args.leaf_solid else leaf_material(args.leaf_tex)
    ob.data.materials.append(bark)

    card = leaf_card(args.card_size, leaf, solid=args.leaf_solid)
    distribute_leaves(
        ob,
        leaf_object=card,
        density=args.leaf_density,
        scale=args.leaf_scale,
        max_radius=0.03,
    )

    oe, ev = evaluated_mesh(ob)
    slots = [m.name if m else "" for m in ev.materials]
    tris_bark = sum(
        1 for p in ev.polygons if p.material_index == slots.index("bark")
    )
    print("SLOTS", slots)
    print("FACES", {s: sum(1 for p in ev.polygons if p.material_index == i) for i, s in enumerate(slots)})

    dims = tuple(round(v, 3) for v in ob.dimensions)
    tris_total = len(ev.loop_triangles)

    bark_me = split_by_material(ev, "bark")
    leaf_me = split_by_material(ev, "leaf")
    oe.to_mesh_clear()

    if bark_me is None or leaf_me is None:
        raise SystemExit("expected both 'bark' and 'leaf' material slots on the evaluated mesh")

    bark_me.materials.clear()
    bark_me.materials.append(bark)
    leaves_me = leaf_me
    leaves_me.materials.clear()
    leaves_me.materials.append(leaf)

    bark_ob = bpy.data.objects.new("bark", bark_me)
    leaf_ob = bpy.data.objects.new("leaves", leaves_me)
    bpy.context.scene.collection.objects.link(bark_ob)
    bpy.context.scene.collection.objects.link(leaf_ob)
    # exports must not carry the leaf card template or the source tree
    ob.hide_set(True)
    card.hide_set(True)

    bark_tris = len(bark_me.loop_triangles) if bark_me.loop_triangles else len(bark_me.polygons)
    leaf_tris = len(leaves_me.loop_triangles) if leaves_me.loop_triangles else len(leaves_me.polygons)
    bark_me.calc_loop_triangles()
    leaves_me.calc_loop_triangles()
    bark_tris = len(bark_me.loop_triangles)
    leaf_tris = len(leaves_me.loop_triangles)

    out = args.out
    if args.taper > 0.0:
        hi = max(v.co.y for v in bark_me.vertices) or 1.0
        for me in (bark_me, leaves_me):
            for v in me.vertices:
                f = max(0.05, 1.0 - args.taper * (v.co.y / hi))
                v.co.x *= f
                v.co.z *= f
        bark_me.update()
        leaves_me.update()
        bark_me.calc_loop_triangles()
        leaves_me.calc_loop_triangles()
        bark_tris = len(bark_me.loop_triangles)
        leaf_tris = len(leaves_me.loop_triangles)
    if args.decimate < 1.0:
        mod = bark_ob.modifiers.new("lod_decimate", "DECIMATE")
        mod.decimate_type = "COLLAPSE"
        mod.ratio = args.decimate
        bpy.context.view_layer.objects.active = bark_ob
        bpy.ops.object.modifier_apply(modifier=mod.name)
        bark_me.calc_loop_triangles()
        bark_tris = len(bark_me.loop_triangles)
    export_single(bark_ob, out + "_bark.glb")
    export_single(leaf_ob, out + "_leaves.glb")

    manifest = {
        "species": args.species,
        "seed": args.seed,
        "radial": args.radial,
        "smooth": args.smooth,
        "res": args.res,
        "leaf_density": args.leaf_density,
        "leaf_scale": args.leaf_scale,
        "dims": dims,
        "bark_tris": bark_tris,
        "leaf_tris": leaf_tris,
        "total_tris": bark_tris + leaf_tris,
    }
    with open(out + ".json", "w") as fh:
        json.dump(manifest, fh, indent=2)
    print("RESULT", json.dumps(manifest))


if __name__ == "__main__":
    main()
