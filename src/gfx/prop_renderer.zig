//! Instanced trees and rocks (ADR 0024, 10.5/10.7). Trees are three procedural cone/trunk LODs
//! drawn with one instanced call per LOD; rocks are a single low-poly mesh. Both use the same
//! vertex-colour program with vertex-rigidity wind for foliage and none for rocks.

const std = @import("std");
const glb = @import("glb.zig");
pub const palette = @import("palette.zig");

/// Tiling rock detail normal, ambientCG Rock030 (CC0, no attribution), downscaled to 512 and
/// re-encoded so the binary carries 176 KB instead of 2.5 MB. ADR 0050.
const rock_nrm_jpeg = @embedFile("rock030_nrm_512.jpg");
var size_tmp: [2]u32 = .{ 0, 0 };

const gl = @import("gl");
const Shader = @import("shader.zig").Shader;
const Mat4 = @import("../math/mat4.zig").Mat4;
const Vec3 = @import("../math/vec.zig").Vec3;
const scatter = @import("../world/scatter.zig");
const Prop = scatter.Prop;
const ShadowRenderer = @import("shadow_renderer.zig").ShadowRenderer;
const stb = @import("stb.zig");
const rock_rough_png = @embedFile("../assets/textures/rock_rough.png");
const rock_granite_png = @embedFile("../assets/textures/rock_granite.png");
const rock_stone_png = @embedFile("../assets/textures/rock_stone.png");
const animation = @import("../world/foliage_animation.zig");

pub const Vertex = extern struct {
    pos: [3]f32,
    nrm: [3]f32,
    col: [3]f32,
    rigid: f32,
    /// Local Y pivot for a rigid foliage part, in unscaled plant space. 0 for the trunk and props.
    pivot: f32,
    /// UV for the imported-albedo/normal path. Procedural meshes carry a planar box projection;
    /// only a GLB-imported hero mesh has real UVs, and only it samples them (u_albedo_on).
    uv: [2]f32,
};

/// Planar box projection on the plane the normal points at, in metres-ish (0.5 cycle/metre).
/// Procedural props never sample it; it exists so every vertex has a finite, non-degenerate UV.
fn planarUv(p: [3]f32, n: [3]f32) [2]f32 {
    const ax = @abs(n[0]);
    const ay = @abs(n[1]);
    const az = @abs(n[2]);
    if (ay >= ax and ay >= az) return .{ p[0] * 0.5 + 0.5, p[2] * 0.5 + 0.5 };
    if (ax >= az) return .{ p[2] * 0.5 + 0.5, p[1] * 0.5 + 0.5 };
    return .{ p[0] * 0.5 + 0.5, p[1] * 0.5 + 0.5 };
}


const MeshData = struct {
    verts: std.ArrayList(Vertex) = .empty,
    idx: std.ArrayList(u32) = .empty,
    fn deinit(self: *MeshData, alloc: std.mem.Allocator) void {
        self.verts.deinit(alloc);
        self.idx.deinit(alloc);
    }
};

const Mesh = struct {
    vao: u32 = 0,
    vbo: u32 = 0,
    ebo: u32 = 0,
    index_count: usize = 0,
    vertex_count: usize = 0,
};

fn addVertex(md: *MeshData, alloc: std.mem.Allocator, p: [3]f32, n: [3]f32, c: [3]f32, rigid: f32) !u32 {
    return addVertexPart(md, alloc, p, n, c, rigid, 0.0);
}

fn addVertexPart(md: *MeshData, alloc: std.mem.Allocator, p: [3]f32, n: [3]f32, c: [3]f32, rigid: f32, pivot: f32) !u32 {
    const i: u32 = @intCast(md.verts.items.len);
    try md.verts.append(alloc, .{ .pos = p, .nrm = n, .col = c, .rigid = rigid, .pivot = pivot, .uv = planarUv(p, n) });
    return i;
}

fn addTri(md: *MeshData, alloc: std.mem.Allocator, a: u32, b: u32, c: u32) !void {
    try md.idx.append(alloc, a);
    try md.idx.append(alloc, b);
    try md.idx.append(alloc, c);
}

/// A stylised conifer: a trunk cylinder plus overlapping foliage cones. The trunk and foliage
/// side counts are separate because only the trunk can be coarsened inside the 1 px budget.
/// World height is about 6.5 m at scale 1.
fn buildTree(alloc: std.mem.Allocator, trunk_sides: usize, cone_sides: usize, cones: usize) !MeshData {
    var md = MeshData{};
    errdefer md.deinit(alloc);
    const two_pi = std.math.tau;

    // Trunk: two rings, open ends. Its silhouette is small, so coarsening the trunk is the only
    // safe way to make a cheaper LOD without moving the canopy silhouette at a useful distance.
    const trunk_h: f32 = scatter.TREE_TRUNK_TOP;
    const r0: f32 = scatter.TREE_TRUNK_RADIUS;
    const r1: f32 = 0.13; // taper only; the footprint at the ground is r0
    var ring0: [24]u32 = undefined;
    var ring1: [24]u32 = undefined;
    for (0..trunk_sides) |i| {
        const a = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(trunk_sides)) * two_pi;
        const cx = @cos(a);
        const sz = @sin(a);
        ring0[i] = try addVertex(&md, alloc, .{ cx * r0, 0, sz * r0 }, .{ cx, 0, sz }, .{ 0.20, 0.14, 0.09 }, 0.0);
        ring1[i] = try addVertex(&md, alloc, .{ cx * r1, trunk_h, sz * r1 }, .{ cx, 0, sz }, .{ 0.22, 0.16, 0.11 }, 0.02);
    }
    for (0..trunk_sides) |i| {
        const j = (i + 1) % trunk_sides;
        try addTri(&md, alloc, ring0[i], ring1[i], ring0[j]);
        try addTri(&md, alloc, ring0[j], ring1[i], ring1[j]);
    }

    // Foliage cones. Keep the cone count and sides identical across LODs: dropping tiers or
    // sides changes the silhouette by far more than 1 px at the near threshold.
    for (0..cones) |ci| {
        const f = @as(f32, @floatFromInt(ci));
        const base_y: f32 = 1.35 + f * 0.85;
        const radius: f32 = 1.95 - f * 0.26;
        const height: f32 = 2.30 - f * 0.12;
        const shade = 0.82 + 0.18 * (f / @as(f32, @floatFromInt(@max(cones, 1))));
        const col = [3]f32{ 0.075 * shade, 0.20 * shade, 0.065 * shade };
        const rigid = 0.30 + 0.16 * f;
        var ring: [24]u32 = undefined;
        for (0..cone_sides) |i| {
            const a = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(cone_sides)) * two_pi;
            const cx = @cos(a);
            const sz = @sin(a);
            const n = Vec3.init(cx * height, radius, sz * height).normalized();
            ring[i] = try addVertexPart(&md, alloc, .{ cx * radius, base_y, sz * radius }, .{ n.x, n.y, n.z }, col, rigid, base_y);
        }
        const tip = try addVertexPart(&md, alloc, .{ 0, base_y + height, 0 }, .{ 0, 1, 0 }, col, rigid + 0.2, base_y);
        for (0..cone_sides) |i| {
            const j = (i + 1) % cone_sides;
            try addTri(&md, alloc, ring[i], tip, ring[j]);
        }
    }
    return md;
}

/// A flattened low-poly boulder.
const WindProfile = struct { rigid: f32, pivot: f32 };

/// The imported-tree counterpart of the procedural canopy's per-cone rigid/pivot pair: the whole
/// foliage band bends from one pivot at its base, with rigidity rising toward the top. Trunk and
/// branch vertices stay rigid (rigid = 0) just like the procedural trunk.
fn windForVertex(is_foliage: bool, y: f32, foliage_lo: f32, foliage_hi: f32, pivot_y: f32) WindProfile {
    if (!is_foliage) return .{ .rigid = 0.0, .pivot = 0.0 };
    const t = if (foliage_hi > foliage_lo)
        std.math.clamp((y - foliage_lo) / (foliage_hi - foliage_lo), 0.0, 1.0)
    else
        0.0;
    return .{ .rigid = 0.30 + 0.64 * t, .pivot = pivot_y };
}

fn appendTransformed(dst: *MeshData, src: *const MeshData, alloc: std.mem.Allocator, t: Prop) !void {
    const c = @cos(t.yaw);
    const s = @sin(t.yaw);
    // The per-tree vertex shader multiplies a_col by this tint factor. The aggregate is one
    // identity instance, so bake the same factor here or every far tree changes shade at the
    // 55 m cutoff.
    const tint = 0.80 + 0.45 * t.tint;
    const base: u32 = @intCast(dst.verts.items.len);
    for (src.verts.items) |v| {
        const p = [3]f32{ v.pos[0] * t.scale, v.pos[1] * t.scale, v.pos[2] * t.scale };
        const n = [3]f32{ v.nrm[0] * c - v.nrm[2] * s, v.nrm[1], v.nrm[0] * s + v.nrm[2] * c };
        try dst.verts.append(alloc, .{
            .pos = .{
                t.pos[0] + p[0] * c - p[2] * s,
                t.pos[1] + p[1],
                t.pos[2] + p[0] * s + p[2] * c,
            },
            .nrm = n,
            .col = .{ v.col[0] * tint, v.col[1] * tint, v.col[2] * tint },
            .rigid = 0.0,
            .pivot = 0.0,
            .uv = v.uv,
        });
    }
    for (src.idx.items) |i| try dst.idx.append(alloc, base + i);
}

fn buildRock(alloc: std.mem.Allocator) !MeshData {
    var md = MeshData{};
    errdefer md.deinit(alloc);
    const segs: usize = 8;
    const rings: usize = 3;
    var grid: [3][12]u32 = undefined;
    for (0..rings) |ri| {
        const v = @as(f32, @floatFromInt(ri)) / @as(f32, @floatFromInt(rings - 1));
        // Base-anchored like the imported rock (`loadHeroGlb` rewrites Y to 0..height): the two
        // meshes swap at the hero cutoff, so they must share a pivot or near stones jump in height.
        const y = v * scatter.ROCK_HEIGHT;
        // Wide at the foot, tapering to a small flat top. The old profile was a centred rugby ball
        // with open ends, which read as a hexagonal ring from any raised camera and had almost no
        // up-facing geometry, so the moss mask could never land on it.
        const rad = scatter.ROCK_RADIUS * (1.0 - 0.55 * v * v);
        // Normal from the profile slope: horizontal at the foot, tilting up towards the top so the
        // upper band of the stone is what the moss layer sees as "up".
        const slope = 1.1 * v * scatter.ROCK_RADIUS / scatter.ROCK_HEIGHT;
        for (0..segs) |si| {
            const a = @as(f32, @floatFromInt(si)) / @as(f32, @floatFromInt(segs)) * std.math.tau;
            const cx = @cos(a);
            const sz = @sin(a);
            const n = Vec3.init(cx, slope, sz).normalized();
            const shade = 0.85 + 0.15 * @sin(@as(f32, @floatFromInt(si)) * 1.7 + @as(f32, @floatFromInt(ri)));
            grid[ri][si] = try addVertex(&md, alloc, .{ cx * rad, y, sz * rad }, .{ n.x, n.y, n.z }, .{ 0.30 * shade, 0.29 * shade, 0.27 * shade }, 0.0);
        }
    }
    for (0..rings - 1) |ri| {
        for (0..segs) |si| {
            const sj = (si + 1) % segs;
            try addTri(&md, alloc, grid[ri][si], grid[ri + 1][si], grid[ri][sj]);
            try addTri(&md, alloc, grid[ri][sj], grid[ri + 1][si], grid[ri + 1][sj]);
        }
    }
    // Top cap. Without it the mesh is a tube: the hole is visible from above and the rim's normals
    // are vertical, which is the other half of why boulders never showed moss.
    const cap = try addVertex(&md, alloc, .{ 0.0, scatter.ROCK_HEIGHT, 0.0 }, .{ 0, 1, 0 }, .{ 0.30, 0.29, 0.27 }, 0.0);
    for (0..segs) |si| {
        const sj = (si + 1) % segs;
        try addTri(&md, alloc, grid[rings - 1][si], cap, grid[rings - 1][sj]);
    }
    return md;
}

fn buildBush(alloc: std.mem.Allocator) !MeshData {
    var md = MeshData{};
    errdefer md.deinit(alloc);
    const segs: usize = 9;
    const rings: usize = 3;
    var grid: [3][12]u32 = undefined;
    for (0..rings) |ri| {
        const v = @as(f32, @floatFromInt(ri)) / @as(f32, @floatFromInt(rings - 1));
        const y = v * 0.85;
        const rad = scatter.BUSH_RADIUS * 0.5 * (1.0 + @sin(v * std.math.pi));
        for (0..segs) |si| {
            const a = @as(f32, @floatFromInt(si)) / @as(f32, @floatFromInt(segs)) * std.math.tau;
            const cx = @cos(a);
            const sz = @sin(a);
            const wobble = 0.82 + 0.30 * @sin(@as(f32, @floatFromInt(si)) * 2.1 + v * 4.0);
            const n = Vec3.init(cx, 0.35 + y, sz).normalized();
            const shade = 0.72 + 0.28 * @sin(@as(f32, @floatFromInt(si)) * 1.7 + v * 3.0);
            const col = [3]f32{ 0.035 * shade, 0.105 * shade, 0.025 * shade };
            grid[ri][si] = try addVertex(&md, alloc, .{ cx * rad * wobble, y, sz * rad * wobble }, .{ n.x, n.y, n.z }, col, 0.0);
        }
    }
    for (0..rings - 1) |ri| {
        for (0..segs) |si| {
            const sj = (si + 1) % segs;
            try addTri(&md, alloc, grid[ri][si], grid[ri + 1][si], grid[ri][sj]);
            try addTri(&md, alloc, grid[ri][sj], grid[ri + 1][si], grid[ri + 1][sj]);
        }
    }
    // A darker, slightly open crown so the bush silhouette is not a smooth boulder.
    const top = try addVertex(&md, alloc, .{ 0.03, scatter.BUSH_TOP, -0.02 }, .{ 0, 1, 0 }, .{ 0.075, 0.16, 0.04 }, 0.0);
    for (0..segs) |si| {
        try addTri(&md, alloc, grid[rings - 1][si], top, grid[rings - 1][(si + 1) % segs]);
    }
    return md;
}

/// A low, irregular snow clump / ice shard: a seven-sided mound with a jagged top ring.
/// Deliberately small (0.6 m across at scale 1) so it reads as surface detail, not a rock.
fn buildSnowClump(alloc: std.mem.Allocator) !MeshData {
    var md = MeshData{};
    errdefer md.deinit(alloc);
    const segs: usize = 7;
    var bottom: [segs]u32 = undefined;
    var top: [segs]u32 = undefined;
    for (0..segs) |i| {
        const a = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segs)) * std.math.tau;
        const cx = @cos(a);
        const sz = @sin(a);
        const r = 0.26 + 0.05 * @sin(@as(f32, @floatFromInt(i)) * 2.3);
        bottom[i] = try addVertex(&md, alloc, .{ cx * r, 0.0, sz * r }, .{ cx, 0.2, sz }, .{ 0.80, 0.86, 0.92 }, 0.0);
        const rt = r * (0.45 + 0.18 * @sin(@as(f32, @floatFromInt(i)) * 1.7 + 1.0));
        top[i] = try addVertex(&md, alloc, .{ cx * rt, 0.22 + 0.13 * @sin(@as(f32, @floatFromInt(i)) * 2.9 + 0.4), sz * rt }, .{ cx * 0.4, 0.9, sz * 0.4 }, .{ 0.90, 0.94, 0.98 }, 0.0);
    }
    for (0..segs) |i| {
        const j = (i + 1) % segs;
        try addTri(&md, alloc, bottom[i], top[i], bottom[j]);
        try addTri(&md, alloc, bottom[j], top[i], top[j]);
    }
    // A bright, slightly raised centre cap so the clump is not a hole when seen from above.
    const c = try addVertex(&md, alloc, .{ 0.02, 0.36, -0.01 }, .{ 0, 1, 0 }, .{ 0.94, 0.97, 1.0 }, 0.0);
    for (0..segs) |i| {
        try addTri(&md, alloc, top[i], c, top[(i + 1) % segs]);
    }
    return md;
}

/// A small shore clump: five tapered reed blades plus a short driftwood twig.
fn buildShoreClump(alloc: std.mem.Allocator) !MeshData {
    var md = MeshData{};
    errdefer md.deinit(alloc);
    const blades = 5;
    for (0..blades) |i| {
        const a = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(blades)) * std.math.tau;
        const cx = @cos(a);
        const sz = @sin(a);
        const lean = 0.10 + 0.06 * @sin(@as(f32, @floatFromInt(i)) * 1.9);
        const h = 0.70 + 0.28 * @sin(@as(f32, @floatFromInt(i)) * 2.1 + 0.3);
        const w = 0.025;
        const col = [3]f32{ 0.14 + 0.05 * @sin(@as(f32, @floatFromInt(i))), 0.24 + 0.06 * @cos(a), 0.08 };
        const n = [3]f32{ -sz, 0.4, cx };
        const b0 = try addVertex(&md, alloc, .{ cx * 0.05 - sz * w, 0.0, sz * 0.05 + cx * w }, n, col, 0.12);
        const b1 = try addVertex(&md, alloc, .{ cx * 0.05 + sz * w, 0.0, sz * 0.05 - cx * w }, n, col, 0.12);
        const t0 = try addVertex(&md, alloc, .{ cx * (0.05 + lean), h, sz * (0.05 + lean) - sz * w * 0.2 }, n, col, 0.20);
        const t1 = try addVertex(&md, alloc, .{ cx * (0.05 + lean), h, sz * (0.05 + lean) + sz * w * 0.2 }, n, col, 0.20);
        try addTri(&md, alloc, b0, t0, b1);
        try addTri(&md, alloc, b1, t0, t1);
    }
    // A small dark pebble at the base, so the clump carries the mud/pebble cue as well as reeds.
    {
        const pseg: usize = 5;
        var pb: [pseg]u32 = undefined;
        var pt: [pseg]u32 = undefined;
        for (0..pseg) |i| {
            const a = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(pseg)) * std.math.tau;
            const cx = @cos(a);
            const sz = @sin(a);
            pb[i] = try addVertex(&md, alloc, .{ cx * 0.11, 0.0, sz * 0.09 }, .{ cx, 0.15, sz }, .{ 0.22, 0.21, 0.19 }, 0.0);
            pt[i] = try addVertex(&md, alloc, .{ cx * 0.07, 0.09, sz * 0.06 }, .{ cx * 0.5, 0.8, sz * 0.5 }, .{ 0.27, 0.26, 0.23 }, 0.0);
        }
        const top = try addVertex(&md, alloc, .{ 0.01, 0.12, 0.0 }, .{ 0, 1, 0 }, .{ 0.30, 0.29, 0.26 }, 0.0);
        for (0..pseg) |i| {
            const j = (i + 1) % pseg;
            try addTri(&md, alloc, pb[i], pt[i], pb[j]);
            try addTri(&md, alloc, pb[j], pt[i], pt[j]);
            try addTri(&md, alloc, pt[i], top, pt[j]);
        }
    }
    // Driftwood: a low triangular prism lying across the clump.
    const wood = [3]f32{ 0.24, 0.17, 0.10 };
    const w0 = try addVertex(&md, alloc, .{ -0.28, 0.04, -0.05 }, .{ 0, 1, 0 }, wood, 0.0);
    const w1 = try addVertex(&md, alloc, .{ 0.30, 0.04, 0.06 }, .{ 0, 1, 0 }, wood, 0.0);
    const w2 = try addVertex(&md, alloc, .{ -0.26, 0.12, -0.03 }, .{ 0, 1, 0 }, wood, 0.0);
    const w3 = try addVertex(&md, alloc, .{ 0.28, 0.10, 0.08 }, .{ 0, 1, 0 }, wood, 0.0);
    try addTri(&md, alloc, w0, w1, w2);
    try addTri(&md, alloc, w1, w3, w2);
    return md;
}

const vertex_src: [:0]const u8 =
    \\#version 330 core
    \\layout(location = 0) in vec3 a_pos;
    \\layout(location = 1) in vec3 a_nrm;
    \\layout(location = 2) in vec3 a_col;
    \\layout(location = 3) in float a_rigid;
    \\layout(location = 4) in vec3 a_ipos;
    \\layout(location = 5) in vec3 a_imisc; // yaw, scale, tint
    \\layout(location = 6) in float a_pivot;
    \\layout(location = 7) in vec2 a_uv;
    \\uniform mat4 u_view_proj;
    \\uniform vec3 u_eye;
    \\uniform float u_time;
    \\uniform float u_anim_cutoff;
    \\uniform float u_anim_fade;
    \\out vec3 v_col;
    \\out vec3 v_nrm;
    \\out vec3 v_world;
    \\out vec2 v_uv;
    \\void main() {
    \\    float yaw = a_imisc.x;
    \\    float scale = a_imisc.y;
    \\    float tint = a_imisc.z;
    \\    float c = cos(yaw);
    \\    float s = sin(yaw);
    \\    vec3 lp = a_pos * scale;
    \\    float phase = u_time * 1.1 + a_ipos.x * 0.13 + a_ipos.z * 0.11 + tint * 6.2831 + a_pivot * 0.90;
    \\    float sway = sin(phase) * 0.60 + sin(phase * 1.7 + 0.7) * 0.25;
    \\    float anim = 1.0 - smoothstep(u_anim_cutoff - u_anim_fade, u_anim_cutoff, length(a_ipos.xz - u_eye.xz));
    \\    float angle = a_rigid * sway * anim * 0.075;
    \\    float py = lp.y - a_pivot * scale;
    \\    vec3 dp = vec3(lp.x + angle * py, lp.y, lp.z + angle * 0.35 * py);
    \\    vec3 rp = vec3(dp.x * c - dp.z * s, dp.y, dp.x * s + dp.z * c);
    \\    vec3 world = a_ipos + rp;
    \\    v_world = world;
    \\    v_nrm = vec3(a_nrm.x * c - a_nrm.z * s, a_nrm.y, a_nrm.x * s + a_nrm.z * c);
    \\    v_col = a_col * (0.80 + 0.45 * tint);
    \\    v_uv = a_uv;
    \\    gl_Position = u_view_proj * vec4(world, 1.0);
    \\}
;

const fragment_src: [:0]const u8 =
    \\#version 330 core
    \\in vec3 v_col;
    \\in vec3 v_nrm;
    \\in vec3 v_world;
    \\in vec2 v_uv;
    \\uniform vec3 u_eye;
    \\uniform vec3 u_sun_dir;
    \\uniform vec3 u_sun_colour;
    \\uniform vec3 u_ambient_sky;
    \\uniform vec3 u_ambient_ground;
    \\uniform mat4 u_light_vp[2];
    \\uniform sampler2D u_shadow0;
    \\uniform sampler2D u_shadow1;
    \\uniform float u_shadow_enabled;
    \\uniform vec3 u_fog_colour;
    \\uniform vec3 u_fog_sun;
    \\uniform float u_fog_density;
    \\uniform float u_fog_height;
    \\uniform float u_fog_base;
    \\uniform sampler2D u_rock_tex0;
    \\uniform sampler2D u_rock_tex1;
    \\uniform sampler2D u_rock_tex2;
    \\uniform float u_rock_tex_enabled;
    \\uniform sampler2D u_rock_nrm;      // tiling CC0 rock normal map (ambientCG Rock030)
    \\uniform float u_rock_nrm_on;
    \\uniform float u_rock_nrm_strength;
    \\uniform sampler2D u_albedo_tex;
    \\uniform sampler2D u_normal_tex;
    \\uniform sampler2D u_arm_tex;
    \\uniform float u_albedo_on;
    \\uniform float u_normal_on;
    \\uniform sampler2D u_moss_a0;
    \\uniform sampler2D u_moss_a1;
    \\uniform sampler2D u_moss_a2;
    \\uniform sampler2D u_moss_ao;
    \\uniform sampler2D u_moss_n;
    \\uniform float u_moss_on;
    \\uniform float u_alpha_test;
    \\uniform float u_alpha_cut;
    \\uniform float u_dither;
    \\// LOD cross-fade (task 15.7): a tree drawn with u_dither < 1 keeps that fraction of
    \\// its pixels, so the finer and coarser level can be drawn with complementary coverage
    \\// and neither has to blend.
    \\float ditherHash(vec2 p) { return fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453); }
    \\// Moss layer (ADR 0058). Triplanar because rock UVs are either absent (procedural) or a
    \\// Atlas wrap from the GLB; world-space projection keeps the moss from stretching or swimming
    \\// as the player moves.
    \\vec3 mossTri(sampler2D t, vec3 p, vec3 w) {
    \\    return texture(t, p.zy).rgb * w.x + texture(t, p.xz).rgb * w.y + texture(t, p.xy).rgb * w.z;
    \\}
    \\float hash21(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
    \\// Bilinear value noise on the same hash. A bare hash cell gives square steps and a pure normal
    \\// test draws the moss boundary along one flat face; interpolating the hash is what lets the
    \\// edge wander across a stone instead of tracing its silhouette.
    \\float vnoise(vec2 p) {
    \\    vec2 i = floor(p);
    \\    vec2 f = fract(p);
    \\    f = f * f * (3.0 - 2.0 * f);
    \\    return mix(mix(hash21(i), hash21(i + vec2(1.0, 0.0)), f.x),
    \\               mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), f.x), f.y);
    \\}
    \\uniform float u_arm_on;
    \\uniform float u_arm_rough_scale;
    \\uniform float u_arm_rough_bias;
    \\uniform float u_spec_strength;
    \\out vec4 frag;
    \\mat2 rockRot(float a) { return mat2(cos(a), -sin(a), sin(a), cos(a)); }
    \\vec3 rockTexture(vec3 world, vec3 n, vec3 view) {
    \\    vec3 an = abs(n);
    \\    vec2 p = an.y > max(an.x, an.z) ? world.xz : (an.x > an.z ? world.zy : world.xy);
    \\    vec2 v2 = normalize(an.y > max(an.x, an.z) ? view.xz : (an.x > an.z ? view.zy : view.xy));
    \\    vec2 uv0 = rockRot(0.71) * (p * 1.10);
    \\    vec2 uv1 = rockRot(2.41) * (p * 1.83);
    \\    vec2 uv2 = rockRot(4.19) * (p * 3.07);
    \\    // Rock POM: alpha carries a height map; march the layer height along the projected view.
    \\    vec2 stepv = -normalize(v2) * 0.045;
    \\    for (int i = 1; i <= 5; ++i) {
    \\        float layer = float(i) / 5.0;
    \\        float h = texture(u_rock_tex0, uv0 + stepv * layer).a;
    \\        if (h > layer) { uv0 += stepv * layer; break; }
    \\    }
    \\    vec3 a = texture(u_rock_tex0, uv0).rgb;
    \\    vec3 b = texture(u_rock_tex1, uv1).rgb;
    \\    vec3 c = texture(u_rock_tex2, uv2).rgb;
    \\    float lichen = smoothstep(0.45, 0.80, fract(sin(dot(floor(world.xz * 0.8), vec2(12.9898, 78.233))) * 43758.5453));
    \\    vec3 mixed = mix(b, a, 0.35 + 0.35 * lichen);
    \\    mixed = mix(mixed, c, 0.25 + 0.25 * (1.0 - lichen));
    \\    return mixed * (0.80 + 0.25 * fract(sin(dot(world.xz, vec2(4.1, 7.7))) * 43758.5453));
    \\}
    \\// Triplanar detail normal from a tiling map, world-space, no UVs and no tangents. Each of the
    \\// three projections contributes its tangent-space normal mapped back into world space, weighted
    \\// by how much the base normal faces that axis. Cheap approximation to whiteout blending, which
    \\// is what the scatter can afford at 6k instances (ADR 0050).
    \\vec3 triplanarNormal(vec3 world, vec3 n, float scale, float strength) {
    \\    vec3 an = abs(normalize(n));
    \\    vec3 w = an / max(an.x + an.y + an.z, 1e-4);
    \\    vec3 nx = texture(u_rock_nrm, world.zy * scale).xyz * 2.0 - 1.0;
    \\    vec3 ny = texture(u_rock_nrm, world.xz * scale).xyz * 2.0 - 1.0;
    \\    vec3 nz = texture(u_rock_nrm, world.xy * scale).xyz * 2.0 - 1.0;
    \\    vec3 wx = vec3(nx.z, nx.y, nx.x);
    \\    vec3 wy = vec3(ny.x, ny.z, ny.y);
    \\    vec3 wz = vec3(nz.x, nz.y, nz.z);
    \\    vec3 perturbed = wx * w.x + wy * w.y + wz * w.z;
    \\    return normalize(n + perturbed * strength);
    \\}
    \\float shadowCascade(mat4 lvp, sampler2D map, vec3 world, vec3 n) {
    \\    vec4 lp = lvp * vec4(world + n * 0.10, 1.0);
    \\    vec3 p = lp.xyz / max(lp.w, 1e-5) * 0.5 + 0.5;
    \\    if (p.x < 0.0 || p.x > 1.0 || p.y < 0.0 || p.y > 1.0 || p.z > 1.0) return 1.0;
    \\    float bias = 0.0015;
    \\    float texel = 1.0 / 2048.0;
    \\    float blocker = 0.0;
    \\    int blocker_count = 0;
    \\    for (int i = 0; i < 8; ++i) {
    \\        float a = float(i) * 0.785398;
    \\        float d = texture(map, p.xy + vec2(cos(a), sin(a)) * texel * 4.0).r;
    \\        if (d < p.z - bias) {
    \\            blocker += d;
    \\            blocker_count += 1;
    \\        }
    \\    }
    \\    if (blocker_count == 0) return 1.0;
    \\    float avg = blocker / float(blocker_count);
    \\    float radius = clamp((p.z - avg) * 120.0, 0.75, 6.0);
    \\    float sum = 0.0;
    \\    for (int y = -2; y <= 2; ++y) {
    \\        for (int x = -2; x <= 2; ++x) {
    \\            float d = texture(map, p.xy + vec2(x, y) * texel * radius * 0.5).r;
    \\            sum += (p.z - bias <= d) ? 1.0 : 0.0;
    \\        }
    \\    }
    \\    return sum / 25.0;
    \\}
    \\float sunShadow(vec3 world, vec3 n) {
    \\    if (u_shadow_enabled < 0.5) return 1.0;
    \\    float d = length(world - u_eye);
    \\    float s0 = shadowCascade(u_light_vp[0], u_shadow0, world, n);
    \\    float s1 = shadowCascade(u_light_vp[1], u_shadow1, world, n);
    \\    return mix(s0, s1, smoothstep(55.0, 75.0, d));
    \\}
    \\// Tangent frame from screen-space derivatives of world position and UV: an imported mesh has
    \\// no tangent attribute, and the derivative cross products also carry the UV winding, so a
    \\// mirrored UV island flips B instead of shading inside-out.
    \\vec3 normalMapped(vec3 n) {
    \\    vec3 dpx = dFdx(v_world);
    \\    vec3 dpy = dFdy(v_world);
    \\    vec2 dux = dFdx(v_uv);
    \\    vec2 duy = dFdy(v_uv);
    \\    vec3 dp2perp = cross(dpy, n);
    \\    vec3 dp1perp = cross(n, dpx);
    \\    vec3 T = dp2perp * dux.x + dp1perp * dux.y;
    \\    vec3 B = dp2perp * duy.x + dp1perp * duy.y;
    \\    vec3 t = T;
    \\    if (dot(t, t) < 1e-12) {
    \\        t = cross(n, vec3(0.0, 0.0, 1.0));
    \\        if (dot(t, t) < 1e-12) t = cross(n, vec3(0.0, 1.0, 0.0));
    \\    }
    \\    t = normalize(t - n * dot(n, t)); // Gram-Schmidt against the interpolated normal
    \\    vec3 b = cross(n, t);
    \\    if (dot(b, B) < 0.0) b = -b;
    \\    vec3 tn = texture(u_normal_tex, v_uv).xyz * 2.0 - 1.0;
    \\    return normalize(t * tn.x + b * tn.y + n * tn.z);
    \\}
    \\// GGX specular from the packed ARM map. glTF puts roughness in G; this asset's map is a
    \\// uniformly rough moon rock, so `u_arm_rough_scale`/`bias` recentre the stored range onto a
    \\// lobe that is visible at grazing angles without turning the rock into plastic. The term is
    \\// gated by u_arm_on, so every non-ARM draw is byte-identical to the old shading.
    \\vec3 armSpecular(vec3 n, float shadow) {
    \\    float stored = texture(u_arm_tex, v_uv).g;
    \\    float rough = clamp(stored * u_arm_rough_scale + u_arm_rough_bias, 0.08, 1.0);
    \\    vec3 V = normalize(u_eye - v_world);
    \\    vec3 H = normalize(V + u_sun_dir);
    \\    float ndl_s = max(dot(n, u_sun_dir), 0.0);
    \\    float ndv = max(dot(n, V), 1e-4);
    \\    float ndh = max(dot(n, H), 0.0);
    \\    float vdh = max(dot(V, H), 0.0);
    \\    float a = max(rough * rough, 0.0025);
    \\    float a2 = a * a;
    \\    float denom = ndh * ndh * (a2 - 1.0) + 1.0;
    \\    float D = a2 / (3.14159265 * denom * denom);
    \\    float k = a * 0.5;
    \\    float G = (ndv / (ndv * (1.0 - k) + k)) * (ndl_s / (ndl_s * (1.0 - k) + k));
    \\    // A small F0 is kept because a Fresnel-only term vanishes on the camera-facing faces and
    \\    // the calibration target was "visible sheen on the sunlit faces, no shift on the default
    \\    // path". At normal incidence this adds only a few levels; the visible change is the
    \\    // grazing/highlight term.
    \\    float F = 0.04 + 0.96 * pow(1.0 - vdh, 5.0);
    \\    float spec = (D * G * F) / max(4.0 * ndv * ndl_s, 1e-4);
    \\    return u_sun_colour * (spec * u_spec_strength * shadow);
    \\}
    \\void main() {
    \\    if (u_dither < 0.999 && ditherHash(gl_FragCoord.xy) > u_dither) discard;
    \\    if (u_alpha_test > 0.5 && texture(u_albedo_tex, v_uv).a < u_alpha_cut) discard;
    \\    vec3 n = normalize(v_nrm);
    \\    if (!gl_FrontFacing) n = -n;
    \\    // Detail normals must be applied BEFORE ndl/amb/shadow are derived from n; putting this
    \\    // after the albedo mix perturbed a value nothing read any more (ADR 0050).
    \\    if (u_rock_nrm_on > 0.5) n = triplanarNormal(v_world, n, 3.4, u_rock_nrm_strength);
    \\    if (u_normal_on > 0.5) n = normalMapped(n);
    \\    // Moss: an "age" drawn from the world position (not per-instance state, so it costs no vertex
    \\    // attribute and never changes as the stream re-partitions) decides how overgrown a stone is.
    \\    // It only grows on up-facing surfaces, and a second hash breaks it into patches so the edge
    \\    // is ragged rather than a clean band.
    \\    float moss_mask = 0.0;
    \\    vec3 moss_w = vec3(0.0);
    \\    if (u_moss_on > 0.5) {
    \\        float age = hash21(floor(v_world.xz * 0.35));
    \\        float lv = vnoise(v_world.xz * 1.6) * 0.65 + vnoise(v_world.xz * 4.1 + 13.0) * 0.35;
    \\        float up = clamp(n.y, 0.0, 1.0);
    \\        float grow = 0.34 - 0.12 * age;
    \\        moss_mask = clamp(smoothstep(grow, grow + 0.30, up + (lv - 0.5) * 0.55) * (0.55 + 0.45 * age), 0.0, 1.0);
    \\        moss_w = abs(n);
    \\        moss_w /= (moss_w.x + moss_w.y + moss_w.z + 1e-4);
    \\        vec3 mn = normalize(texture(u_moss_n, v_world.xz * 0.45).xyz * 2.0 - 1.0);
    \\        n = normalize(mix(n, normalize(n + vec3(mn.x, 0.0, mn.y) * 0.45), moss_mask * 0.7));
    \\    }
    \\    float ndl = max(dot(n, u_sun_dir), 0.0);
    \\    vec3 amb = mix(u_ambient_ground, u_ambient_sky, n.y * 0.5 + 0.5);
    \\    float shadow = sunShadow(v_world, n);
    \\    amb *= mix(0.58, 1.0, shadow);
    \\    vec3 albedo = v_col;
    \\    if (u_rock_tex_enabled > 0.5) {
    \\        albedo = mix(albedo, rockTexture(v_world, n, v_world - u_eye), 0.80);
    \\    }
    \\    // Detail normals: rocks get the tiling map triplanar; trees keep smooth canopies for now
    \\    // (bark and leaves want different scales, see 15.0's follow-up).
    \\    // The GLB albedo is sRGB data in an SRGB8_ALPHA8 texture, so the sampler returns linear
    \\    // values and multiplying the (white) vertex colour keeps the linear pipeline intact.
    \\    if (u_albedo_on > 0.5) albedo = v_col * texture(u_albedo_tex, v_uv).rgb;
    \\    if (u_moss_on > 0.5 && moss_mask > 0.002) {
    \\        vec3 mp = v_world * 0.45;
    \\        float sel = hash21(floor(v_world.xz * 0.35) + 47.0);
    \\        vec3 m0 = mossTri(u_moss_a0, mp, moss_w);
    \\        vec3 m1 = mossTri(u_moss_a1, mp, moss_w);
    \\        vec3 m2 = mossTri(u_moss_a2, mp, moss_w);
    \\        vec3 moss_alb = mix(mix(m0, m1, fract(sel * 3.7)), m2, fract(sel * 11.3));
    \\        albedo = mix(albedo, moss_alb * 0.95, moss_mask * 0.97);
    \\        // The AO map is the cheap self-shadowing: crevices between clumps darken the ambient
    \\        // term where the moss sits, which reads as the fuzz occluding itself.
    \\        float mao = texture(u_moss_ao, mp.xz).r;
    \\        amb *= mix(1.0, mao, moss_mask * 0.75);
    \\    }
    \\    vec3 spec = u_arm_on > 0.5 ? armSpecular(n, shadow) : vec3(0.0);
    \\    vec3 c = albedo * (amb * 2.0 + u_sun_colour * ndl * 0.85 * shadow) * 0.20 + spec;
    \\    c = clamp((c * (2.51 * c + 0.03)) / (c * (2.43 * c + 0.59) + 0.14), 0.0, 1.0);
    \\    vec3 outc = pow(max(c, 0.0), vec3(0.4545));
    \\    vec3 ray = v_world - u_eye;
    \\    float dist = length(ray);
    \\    float H = max(u_fog_height, 1.0);
    \\    float k = ray.y / H;
    \\    float d0 = u_fog_density * exp(-(u_eye.y - u_fog_base) / H);
    \\    float tau = abs(k) > 1e-4 ? d0 * dist * (1.0 - exp(-k)) / k : d0 * dist;
    \\    float fog = 1.0 - exp(-max(tau, 0.0));
    \\    float sun_amt = pow(max(dot(normalize(ray), u_sun_dir), 0.0), 6.0);
    \\    vec3 fogc = mix(u_fog_colour, u_fog_sun, 0.15 + 0.55 * sun_amt);
    \\    outc = mix(outc, fogc, fog);
    \\    frag = vec4(outc, 1.0);
    \\}
;

const depth_fragment_src: [:0]const u8 =
    \\#version 330 core
    \\in vec2 v_uv;
    \\uniform sampler2D u_albedo_tex;
    \\uniform float u_alpha_test;
    \\uniform float u_alpha_cut;
    \\uniform float u_dither;
    \\float ditherHash(vec2 p) { return fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453); }
    \\void main() {
    \\    // Leaf cards must cut out in the shadow pass too, or every hero tree casts a solid slab.
    \\    if (u_dither < 0.999 && ditherHash(gl_FragCoord.xy) > u_dither) discard;
    \\    if (u_alpha_test > 0.5 && texture(u_albedo_tex, v_uv).a < u_alpha_cut) discard;
    \\}
;

const bake_vertex_src: [:0]const u8 =
    \\#version 330 core
    \\layout(location = 0) in vec3 a_pos;
    \\layout(location = 1) in vec3 a_nrm;
    \\layout(location = 2) in vec3 a_col;
    \\layout(location = 3) in float a_rigid;
    \\uniform mat4 u_mvp;
    \\out vec3 v_col;
    \\out vec3 v_nrm;
    \\void main() {
    \\    v_col = a_col;
    \\    v_nrm = a_nrm;
    \\    gl_Position = u_mvp * vec4(a_pos, 1.0);
    \\}
;

const bake_fragment_src: [:0]const u8 =
    \\#version 330 core
    \\in vec3 v_col;
    \\in vec3 v_nrm;
    \\uniform vec3 u_sun_dir;
    \\out vec4 frag;
    \\void main() {
    \\    float ndl = max(dot(normalize(v_nrm), u_sun_dir), 0.0);
    \\    frag = vec4(v_col * (0.9 + 0.5 * ndl), 1.0);
    \\}
;


const ATLAS_SIZE: usize = 1024;
const ATLAS_GRID: usize = 8;
const ATLAS_CELL: usize = ATLAS_SIZE / ATLAS_GRID;

const MAX_PER_LOD: usize = 256;
const MAX_TREE_STATE: usize = 512;
const MAX_AGGREGATES: usize = 64;
const MAX_AGG_TREES: usize = 32;

/// Hero tree LOD chain (task 15.7). Three levels is what the generator produces: full, mid, low.
pub const HERO_TREE_LEVELS: usize = 3;
/// Dither quantisation steps for the cross-fade. More steps is a smoother dissolve; each step that
/// has a tree in it costs one draw call per mesh, and only ~20 trees are ever in the tier.
pub const DITHER_STEPS: usize = 8;

pub const HeroTreeLevel = struct {
    bark: Mesh = .{},
    leaf: Mesh = .{},
    bark_tris: usize = 0,
    leaf_tris: usize = 0,
};

/// Triangle counts of `buildTree` at the three LOD settings in `init`, and of the mesh the
/// far-field aggregate merges. The import replaces a tier only when it is at or under that
/// tier's budget, so an imported tree can never make a far LOD more expensive.
pub const TREE_PROC_TRIS = [3]usize{ 84, 76, 70 };
pub const TREE_AGGREGATE_TRIS: usize = 84;

const Aggregate = struct {
    mesh: Mesh = .{},
    instance_vbo: u32 = 0,
    tree_count: usize = 0,
};

/// Shared foliage geometry handles. This is the GL equivalent of the paper's reusable clusters:
/// each mesh is uploaded once and all instances/LODs that use it reference the same VBO/EBO.
pub const AssetId = enum(u8) {
    tree_lod0,
    tree_lod1,
    tree_lod2,
    rock,
    snow,
    shore,
    bush,
};

pub const AssetStats = struct {
    assets: usize,
    vertices: usize,
    indices: usize,
    bytes: usize,
};

pub const AssetRegistry = struct {
    meshes: [7]Mesh = .{ .{}, .{}, .{}, .{}, .{}, .{}, .{} },

    fn add(self: *AssetRegistry, id: AssetId, mesh: Mesh) void {
        self.meshes[@intFromEnum(id)] = mesh;
    }

    fn get(self: *const AssetRegistry, id: AssetId) *const Mesh {
        return &self.meshes[@intFromEnum(id)];
    }

    fn stats(self: *const AssetRegistry) AssetStats {
        var vertices: usize = 0;
        var indices: usize = 0;
        var bytes: usize = 0;
        for (self.meshes) |m| {
            if (m.vao == 0) continue;
            vertices += m.vertex_count;
            indices += m.index_count;
            bytes += m.vertex_count * @sizeOf(Vertex) + m.index_count * @sizeOf(u32);
        }
        return .{ .assets = self.meshes.len, .vertices = vertices, .indices = indices, .bytes = bytes };
    }

    fn deinit(self: *AssetRegistry) void {
        for (&self.meshes) |*m| destroyMesh(m);
    }
};

pub const PropRenderer = struct {
    shader: Shader,
    depth_shader: Shader,
    assets: AssetRegistry = .{},
    tree_instances: [3]u32 = .{ 0, 0, 0 },
    rock_instances: u32 = 0,
    rock_count: usize = 0,
    bush_instances: u32 = 0,
    bush_count: usize = 0,
    snow_instances: u32 = 0,
    snow_count: usize = 0,
    shore_instances: u32 = 0,
    shore_count: usize = 0,
    rock_tex: [3]u32 = .{ 0, 0, 0 },
    /// Tiling rock detail normal (CC0 ambientCG Rock030), sampled triplanar from world space on
    /// unit 7 for every rock. ADR 0050.
    rock_nrm_tex: u32 = 0,
    rock_nrm_on: bool = true,
    rock_nrm_strength: f32 = 1.45,
    /// VOXEL_ROCK_GLB: an imported, UV-mapped rock replaces the procedural rock mesh and switches the
    /// rock draw to the textured path (albedo unit 3, normal unit 4) instead of triplanar projection.
    rock_glb_on: bool = false,
    rock_glb_albedo: u32 = 0,
    rock_glb_normal: u32 = 0,
    rock_glb_arm: u32 = 0,
    rock_use_arm: bool = true,
    nrm_diag_done: bool = false,
    /// Imported tree geometry (VOXEL_TREE_GLB), kept in CPU form so the far aggregate merges the
    /// same mesh the near trees draw. `imported_tree_lods[lod]` is true when the import is at or
    /// under that procedural LOD's triangle budget; the aggregate uses it when it is at or under
    /// the 84-triangle aggregate source budget.
    imported_tree: MeshData = .{},
    imported_tree_valid: bool = false,
    imported_tree_lods: [3]bool = .{ false, false, false },
    imported_tree_aggregate: bool = false,
    imported_tree_tris: usize = 0,
    imported_tree_foliage: usize = 0,
    /// Imported hero prop (VOXEL_HERO_GLB): albedo on texture unit 3, tangent normal on unit 4.
    hero_mesh: Mesh = .{},
    hero_instances: u32 = 0,
    hero_ready: bool = false,
    hero_rock_count: usize = 0,
    hero_sel_valid: bool = false,
    hero_sel_eye: Vec3 = Vec3.init(0, 0, 0),
    /// Hero trees (task 15.6/15.7): up to three levels generated from the same Modular Tree seed,
    /// each a bark mesh plus its leaf cards. Level 0 is the committed 59k-triangle spruce; L1/L2 cut
    /// branch density and leaf count, and the bands cross-fade them with a dithered dissolve.
    hero_tree: [HERO_TREE_LEVELS]HeroTreeLevel = .{ .{}, .{}, .{} },
    hero_tree_levels: usize = 0,
    /// Metres at which each level ends. Set from the level count when the last level loads.
    hero_tree_bands: [HERO_TREE_LEVELS]f32 = .{ HERO_TREE_DISTANCE, HERO_TREE_DISTANCE, HERO_TREE_DISTANCE },
    /// Half-width of the dissolve window either side of a band boundary.
    hero_tree_fade: f32 = 2.0,
    hero_tree_leaf_tex: u32 = 0,
    hero_tree_leaf_size: [2]u32 = .{ 0, 0 },
    hero_tree_instances: [HERO_TREE_LEVELS]u32 = .{ 0, 0, 0 },
    hero_tree_ready: bool = false,
    hero_tree_count: usize = 0,
    hero_tree_idx: [HERO_TREES]usize = undefined,
    hero_tree_props: [HERO_TREES]Prop = undefined,
    hero_tree_dist: [HERO_TREES]f32 = undefined,
    hero_tree_sel_valid: bool = false,
    hero_tree_sel_eye: Vec3 = Vec3.init(0, 0, 0),
    /// Metres. `HERO_TREE_DISTANCE` unless VOXEL_HERO_TREE_DISTANCE moves it, which is how the
    /// cutoff can be put in the middle of one frame (hero trees at 11 m next to procedural ones at
    /// 13 m) instead of relying on a walk-through to show the swap.
    hero_tree_distance: f32 = HERO_TREE_DISTANCE,
    albedo_tex: u32 = 0,
    normal_tex: u32 = 0,
    /// Packed ARM map of the hero GLB on texture unit 8. Roughness in G; only sampled when
    /// u_arm_on is set, so every other draw stays on the old shading path.
    arm_tex: u32 = 0,
    /// Moss layer (ADR 0058): three user-supplied albedo sets, their AO maps, and one shared normal
    /// map. Loaded here so the blend can pick a set per rock from a world-position hash.
    moss_albedo: [3]u32 = .{ 0, 0, 0 },
    moss_ao: [3]u32 = .{ 0, 0, 0 },
    moss_nrm: u32 = 0,
    /// VOXEL_MOSS=0 removes the layer entirely: the A/B that proves a change in a stone's colour
    /// comes from moss and not from texture order or lighting (ADR 0058).
    moss_on: bool = true,
    moss_sizes: [3][2]u32 = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } },
    moss_ao_sizes: [3][2]u32 = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } },
    moss_nrm_size: [2]u32 = .{ 0, 0 },
    /// Verification aid: VOXEL_HERO_NORMAL=0 renders the same rock with the normal map off, so a
    /// screenshot pair isolates the tangent-space relief from the albedo and the geometry.
    hero_use_normal: bool = true,
    /// VOXEL_HERO_ARM=0 renders the hero rock without the ARM specular term.
    hero_use_arm: bool = true,
    spec_strength: f32 = 1.5,
    arm_rough_scale: f32 = 0.45,
    arm_rough_bias: f32 = 0.0,
    albedo_size: [2]u32 = .{ 0, 0 },
    normal_size: [2]u32 = .{ 0, 0 },
    arm_size: [2]u32 = .{ 0, 0 },
    /// Owner copy of the scatter's rock list: hero selection indexes it without the caller
    /// having to hand the slice in every frame, and a patch swap replaces it wholesale.
    rocks: std.ArrayList(Prop) = .empty,
    /// Scratch list of rocks that stay on the procedural mesh while the hero path is on.
    hero_rest: std.ArrayList(Prop) = .empty,
    /// World-unit distance at which per-part wind fades out; set by the app from its screen error.
    animation_cutoff: f32 = 95.0,
    animation_fade: f32 = 15.0,
    aggregates: [MAX_AGGREGATES]Aggregate = std.mem.zeroes([MAX_AGGREGATES]Aggregate),
    aggregate_count: usize = 0,
    aggregate_tree_count: usize = 0,
    aggregate_center_x: f32 = 0.0,
    aggregate_center_z: f32 = 0.0,
    aggregate_distance: f32 = 55.0,
    lod_focal: f32 = 1519.0,
    force_lod: ?u8 = null,
    last_lod: [MAX_TREE_STATE]u8 = @splat(255),
    last_tree_instances: usize = 0,
    last_aggregate_instances: usize = 0,
    last_lod_counts: [4]usize = .{ 0, 0, 0, 0 },

    pub fn init(alloc: std.mem.Allocator) !PropRenderer {
        var shader = try Shader.init(vertex_src, fragment_src);
        errdefer shader.deinit();
        var depth_shader = try Shader.init(vertex_src, depth_fragment_src);
        errdefer depth_shader.deinit();
        var self = PropRenderer{ .shader = shader, .depth_shader = depth_shader };
        errdefer self.deinit(alloc);

        // Moss maps (ADR 0058). Missing files are not fatal: the rock keeps its Poly Haven
        // material and the log says why, rather than silently rendering bare stone forever.
        const moss_paths = [_][:0]const u8{ "assets/moss/moss0.jpg", "assets/moss/moss1.jpg", "assets/moss/moss2.jpg" };
        const moss_ao_paths = [_][:0]const u8{ "assets/moss/moss0_ao.png", "assets/moss/moss1_ao.png", "assets/moss/moss2_ao.png" };
        var moss_loaded: usize = 0;
        for (0..3) |i| {
            self.moss_albedo[i] = uploadFileTexture(gl.SRGB8_ALPHA8, moss_paths[i], &self.moss_sizes[i]) catch 0;
            self.moss_ao[i] = uploadFileTexture(gl.RGBA8, moss_ao_paths[i], &self.moss_ao_sizes[i]) catch 0;
            if (self.moss_albedo[i] != 0) moss_loaded += 1;
            // Bind here, not in the draw path: a forced-mask test showed the blend was inert because
            // the samplers fell back to unit 0 (the rock albedo), i.e. the draw-path binding never
            // ran for this mesh. Units 9-13 are unused by the rock/GLB/arm/LOD set (0-8).
            gl.ActiveTexture(gl.TEXTURE0 + @as(u32, @intCast(9 + i)));
            gl.BindTexture(gl.TEXTURE_2D, self.moss_albedo[i]);
        }
        self.moss_nrm = uploadFileTexture(gl.RGBA8, "assets/moss/moss1_n.png", &self.moss_nrm_size) catch 0;
        gl.ActiveTexture(gl.TEXTURE0 + 12);
        gl.BindTexture(gl.TEXTURE_2D, self.moss_ao[1]);
        gl.ActiveTexture(gl.TEXTURE0 + 13);
        gl.BindTexture(gl.TEXTURE_2D, self.moss_nrm);
        gl.ActiveTexture(gl.TEXTURE0);
        if (moss_loaded > 0) {
            self.shader.setInt("u_moss_a0", 9);
            self.shader.setInt("u_moss_a1", 10);
            self.shader.setInt("u_moss_a2", 11);
            self.shader.setInt("u_moss_ao", 12);
            self.shader.setInt("u_moss_n", 13);
        }
        std.debug.print("moss: {d}/3 albedo sets loaded, normal {s}, ao {s}, {d}x{d}\n", .{
            moss_loaded,
            if (self.moss_nrm != 0) "yes" else "no",
            if (self.moss_ao[1] != 0) "yes" else "no",
            self.moss_sizes[0][0], self.moss_sizes[0][1],
        });

        const lods = [_]struct { trunk_sides: usize, cone_sides: usize, cones: usize }{
            .{ .trunk_sides = 12, .cone_sides = 12, .cones = 5 },
            .{ .trunk_sides = 8, .cone_sides = 12, .cones = 5 },
            .{ .trunk_sides = 5, .cone_sides = 12, .cones = 5 },
        };
        const tree_assets = [_]AssetId{ .tree_lod0, .tree_lod1, .tree_lod2 };
        for (0..3) |i| {
            var md = try buildTree(alloc, lods[i].trunk_sides, lods[i].cone_sides, lods[i].cones);
            defer md.deinit(alloc);
            gl.GenBuffers(1, @ptrCast(&self.tree_instances[i]));
            const mesh = try uploadMesh(alloc, &md, self.tree_instances[i]);
            self.assets.add(tree_assets[i], mesh);
        }

        var rock = try buildRock(alloc);
        defer rock.deinit(alloc);
        gl.GenBuffers(1, @ptrCast(&self.rock_instances));
        self.assets.add(.rock, try uploadMesh(alloc, &rock, self.rock_instances));

        var snow = try buildSnowClump(alloc);
        defer snow.deinit(alloc);
        gl.GenBuffers(1, @ptrCast(&self.snow_instances));
        self.assets.add(.snow, try uploadMesh(alloc, &snow, self.snow_instances));

        var shore = try buildShoreClump(alloc);
        defer shore.deinit(alloc);
        gl.GenBuffers(1, @ptrCast(&self.shore_instances));
        self.assets.add(.shore, try uploadMesh(alloc, &shore, self.shore_instances));

        var bush = try buildBush(alloc);
        defer bush.deinit(alloc);
        gl.GenBuffers(1, @ptrCast(&self.bush_instances));
        self.assets.add(.bush, try uploadMesh(alloc, &bush, self.bush_instances));

        stb.stbi_set_flip_vertically_on_load(0);
        const rock_pngs = [_][]const u8{ rock_rough_png, rock_granite_png, rock_stone_png };
        for (rock_pngs, 0..) |jpg, i| {
            var rw: c_int = 0;
            var rh: c_int = 0;
            var rch: c_int = 0;
            const pixels = stb.stbi_load_from_memory(jpg.ptr, @intCast(jpg.len), &rw, &rh, &rch, 4) orelse
                return error.RockTextureLoad;
            defer stb.stbi_image_free(pixels);
            gl.GenTextures(1, @ptrCast(&self.rock_tex[i]));
            gl.BindTexture(gl.TEXTURE_2D, self.rock_tex[i]);
            gl.TexImage2D(gl.TEXTURE_2D, 0, gl.SRGB8_ALPHA8, rw, rh, 0, gl.RGBA, gl.UNSIGNED_BYTE, pixels);
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT);
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.REPEAT);
            gl.GenerateMipmap(gl.TEXTURE_2D);
        }
        gl.BindTexture(gl.TEXTURE_2D, 0);
        self.rock_nrm_tex = uploadEncodedTexture(rock_nrm_jpeg, gl.RGBA8, &size_tmp) catch 0;
        std.debug.print("rock detail normal: tex {d} ({d}x{d})\n", .{ self.rock_nrm_tex, size_tmp[0], size_tmp[1] });
        if (self.rock_nrm_tex != 0) {
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT);
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.REPEAT);
        }


        return self;
    }

    pub fn deinit(self: *PropRenderer, alloc: std.mem.Allocator) void {
        self.rocks.deinit(alloc);
        self.hero_rest.deinit(alloc);
        self.imported_tree.deinit(alloc);
        self.clearAggregates();
        if (self.hero_mesh.vao != 0) destroyMesh(&self.hero_mesh);
        if (self.hero_instances != 0) gl.DeleteBuffers(1, @ptrCast(&self.hero_instances));
        for (&self.hero_tree) |*lvl| {
            if (lvl.bark.vao != 0) destroyMesh(&lvl.bark);
            if (lvl.leaf.vao != 0) destroyMesh(&lvl.leaf);
        }
        for (&self.hero_tree_instances) |*buf| {
            if (buf.* != 0) gl.DeleteBuffers(1, @ptrCast(buf));
        }
        if (self.hero_tree_leaf_tex != 0) gl.DeleteTextures(1, @ptrCast(&self.hero_tree_leaf_tex));
        if (self.albedo_tex != 0) gl.DeleteTextures(1, @ptrCast(&self.albedo_tex));
        if (self.normal_tex != 0) gl.DeleteTextures(1, @ptrCast(&self.normal_tex));
        if (self.arm_tex != 0) gl.DeleteTextures(1, @ptrCast(&self.arm_tex));
        self.assets.deinit();
        for (0..3) |i| {
            if (self.tree_instances[i] != 0) gl.DeleteBuffers(1, @ptrCast(&self.tree_instances[i]));
        }
        if (self.rock_instances != 0) gl.DeleteBuffers(1, @ptrCast(&self.rock_instances));
        if (self.bush_instances != 0) gl.DeleteBuffers(1, @ptrCast(&self.bush_instances));
        if (self.snow_instances != 0) gl.DeleteBuffers(1, @ptrCast(&self.snow_instances));
        if (self.shore_instances != 0) gl.DeleteBuffers(1, @ptrCast(&self.shore_instances));
        for (0..3) |i| {
            if (self.rock_tex[i] != 0) gl.DeleteTextures(1, @ptrCast(&self.rock_tex[i]));
        }
        self.depth_shader.deinit();
        self.shader.deinit();
    }

    /// Logs the shared-geometry budget. Vertex/index bytes are one copy per asset, not per instance.
    pub fn logAssetStats(self: *const PropRenderer) void {
        const s = self.assets.stats();
        std.debug.print(
            "assets: {d} shared meshes, {d} vertices, {d} indices, {d} geometry bytes\n",
            .{ s.assets, s.vertices, s.indices, s.bytes },
        );
    }

    /// The mesh/instance handles are one per asset and reused by every instance of that asset.
    pub fn assetIdForLod(lod: usize) AssetId {
        const ids = [_]AssetId{ .tree_lod0, .tree_lod1, .tree_lod2 };
        return ids[lod];
    }

    /// Uploads the rock list once per scatter build.
    /// Replaces the tree mesh with an imported GLB (task 13.1 / 15.1). `target_height` scales the
    /// asset so its bounding box matches the procedural tree, which is what the LOD chooser and the
    /// aggregate merge assume. LOD0 always takes the import; LOD1/LOD2 and the far aggregate take
    /// it only when it is no more triangles than the procedural mesh they replace, so a light
    /// import cannot pop back to a cone at 44 m or 55 m while a heavy one still has a proxy.
    /// Returns the triangle count that was uploaded.
    pub fn replaceTreeMeshFromGlb(
        self: *PropRenderer,
        alloc: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        target_height: f32,
        lin: f32,
    ) !usize {
        var glb_mesh = try glb.loadFile(alloc, io, path, lin);
        defer glb_mesh.deinit(alloc);
        if (glb_mesh.verts.items.len == 0) return error.EmptyGlb;

        var lo: f32 = std.math.floatMax(f32);
        var hi: f32 = -std.math.floatMax(f32);
        for (glb_mesh.verts.items) |v| {
            lo = @min(lo, v.pos[1]);
            hi = @max(hi, v.pos[1]);
        }
        const scale = if (hi - lo > 1e-4) target_height / (hi - lo) else 1.0;

        // The wind pivot is the base of the canopy. A tree may have several foliage materials;
        // use the lowest and highest foliage vertex so the whole canopy bends from one line.
        var foliage_lo: f32 = std.math.floatMax(f32);
        var foliage_hi: f32 = -std.math.floatMax(f32);
        var foliage_count: usize = 0;
        for (glb_mesh.verts.items) |v| {
            if (palette.classify(glb_mesh.materialName(v.mat)) == .foliage) {
                foliage_lo = @min(foliage_lo, v.pos[1]);
                foliage_hi = @max(foliage_hi, v.pos[1]);
                foliage_count += 1;
            }
        }
        // No named foliage: fall back to a geometric canopy split rather than leaving an unnamed
        // tree completely rigid. Everything above 25 % of the height pivots at that line.
        const unnamed_foliage = foliage_count == 0;
        if (unnamed_foliage) {
            foliage_lo = lo + (hi - lo) * 0.25;
            foliage_hi = hi;
        }
        const pivot_y = (foliage_lo - lo) * scale;

        var md = MeshData{};
        errdefer md.deinit(alloc);
        try md.verts.ensureTotalCapacity(alloc, glb_mesh.verts.items.len);
        for (glb_mesh.verts.items) |v| {
            const name = glb_mesh.materialName(v.mat);
            const kind = palette.classify(name);
            const is_foliage = kind == .foliage or (unnamed_foliage and v.pos[1] >= foliage_lo);
            const wind = windForVertex(is_foliage, v.pos[1], foliage_lo, foliage_hi, pivot_y);
            md.verts.appendAssumeCapacity(.{
                .pos = .{ v.pos[0] * scale, (v.pos[1] - lo) * scale, v.pos[2] * scale },
                .nrm = v.nrm,
                .col = palette.mapLinear(name, v.col),
                .rigid = wind.rigid,
                .pivot = wind.pivot,
                .uv = v.uv,
            });
        }
        try md.idx.appendSlice(alloc, glb_mesh.idx.items);
        const tris = md.idx.items.len / 3;

        // LOD0 always takes the import. LOD1/LOD2 only when they stay inside their triangle
        // budget; otherwise the procedural tier remains the far proxy.
        self.imported_tree_lods = .{ true, tris <= TREE_PROC_TRIS[1], tris <= TREE_PROC_TRIS[2] };
        self.imported_tree_aggregate = tris <= TREE_AGGREGATE_TRIS;
        for (0..3) |lod| {
            if (!self.imported_tree_lods[lod]) continue;
            const slot = &self.assets.meshes[@intFromEnum(assetIdForLod(lod))];
            const mesh = try uploadMesh(alloc, &md, self.tree_instances[lod]);
            if (slot.vao != 0) destroyMesh(slot);
            slot.* = mesh;
        }

        self.imported_tree.deinit(alloc);
        self.imported_tree = md;
        self.imported_tree_valid = true;
        self.imported_tree_tris = tris;
        self.imported_tree_foliage = foliage_count;
        for (glb_mesh.material_names.items) |name| {
            const k = palette.classify(name);
            if (palette.target(k)) |t| {
                std.debug.print("tree palette: {s} -> {d:.3}/{d:.3}/{d:.3} (explicit entry, delta 0)\n", .{
                    name, t[0], t[1], t[2],
                });
            } else {
                std.debug.print("tree palette: {s} -> legacy weights (no palette entry)\n", .{name});
            }
        }
        std.debug.print(
            "tree glb: {s}: {d} tris, {d} foliage verts, {d:.2} m; imported LOD {d}{d}{d}, aggregate {} (budgets {d}/{d}/{d})\n",
            .{
                path, tris, foliage_count, target_height,
                @intFromBool(self.imported_tree_lods[0]),
                @intFromBool(self.imported_tree_lods[1]),
                @intFromBool(self.imported_tree_lods[2]),
                self.imported_tree_aggregate,
                TREE_PROC_TRIS[0], TREE_PROC_TRIS[1], TREE_PROC_TRIS[2],
            },
        );
        return tris;
    }

    /// Imports a GLB as the rock layer's "hero" prop (VOXEL_HERO_GLB): scaled so its widest
    /// horizontal extent is `target_width` metres, centred on the instance position and standing
    /// on it (the scatter's Prop only carries a yaw), with the material's albedo and tangent-space
    /// normal map decoded out of the GLB itself.
    pub fn loadHeroGlb(self: *PropRenderer, alloc: std.mem.Allocator, io: std.Io, path: []const u8, target_width: f32) !usize {
        var glb_mesh = try glb.loadFile(alloc, io, path, 2.2);
        defer glb_mesh.deinit(alloc);
        if (glb_mesh.verts.items.len == 0) return error.EmptyGlb;

        var lo = [3]f32{ std.math.floatMax(f32), std.math.floatMax(f32), std.math.floatMax(f32) };
        var hi = [3]f32{ -std.math.floatMax(f32), -std.math.floatMax(f32), -std.math.floatMax(f32) };
        for (glb_mesh.verts.items) |v| {
            for (0..3) |c| {
                lo[c] = @min(lo[c], v.pos[c]);
                hi[c] = @max(hi[c], v.pos[c]);
            }
        }
        const width = @max(hi[0] - lo[0], hi[2] - lo[2]);
        const scale = if (width > 1e-6) target_width / width else 1.0;
        const cx = (lo[0] + hi[0]) * 0.5;
        const cz = (lo[2] + hi[2]) * 0.5;

        // Task 15.3: map the texture's mean albedo onto the procedural rock palette instead of
        // leaving it at white (too dark) or a hardcoded grey. The tint is per-channel because the
        // photographic diffuse is warmer than the engine's neutral boulder.
        var albedo_tint = [3]f32{ 1.0, 1.0, 1.0 };
        if (glb_mesh.albedo) |img| {
            if (encodedImageMeanLinear(img.bytes)) |mean| {
                albedo_tint = palette.calibrateTexturedTint(glb_mesh.materialName(0), mean);
                std.debug.print("hero palette: {s} mean linear {d:.3}/{d:.3}/{d:.3} -> tint {d:.3}/{d:.3}/{d:.3}, mapped mean {d:.3}/{d:.3}/{d:.3} (delta {d:.4})\n", .{
                    glb_mesh.materialName(0), mean[0], mean[1], mean[2], albedo_tint[0], albedo_tint[1], albedo_tint[2],
                    mean[0] * albedo_tint[0], mean[1] * albedo_tint[1], mean[2] * albedo_tint[2],
                    palette.maxChannelDelta(.{ mean[0] * albedo_tint[0], mean[1] * albedo_tint[1], mean[2] * albedo_tint[2] }, palette.ROCK),
                });
            }
        }

        var md = MeshData{};
        errdefer md.deinit(alloc);
        try md.verts.ensureTotalCapacity(alloc, glb_mesh.verts.items.len);
        for (glb_mesh.verts.items) |v| {
            md.verts.appendAssumeCapacity(.{
                .pos = .{ (v.pos[0] - cx) * scale, (v.pos[1] - lo[1]) * scale, (v.pos[2] - cz) * scale },
                .nrm = v.nrm,
                .col = .{ v.col[0] * albedo_tint[0], v.col[1] * albedo_tint[1], v.col[2] * albedo_tint[2] },
                .rigid = 0,
                .pivot = 0,
                .uv = v.uv,
            });
        }
        try md.idx.appendSlice(alloc, glb_mesh.idx.items);
        const tris = md.idx.items.len / 3;

        if (self.hero_mesh.vao != 0) destroyMesh(&self.hero_mesh);
        if (self.hero_instances == 0) gl.GenBuffers(1, @ptrCast(&self.hero_instances));
        self.hero_mesh = try uploadMesh(alloc, &md, self.hero_instances);

        stb.stbi_set_flip_vertically_on_load(0);
        if (glb_mesh.albedo) |img| {
            self.albedo_tex = try uploadEncodedTexture(img.bytes, gl.SRGB8_ALPHA8, &self.albedo_size);
        }
        if (glb_mesh.normal) |img| {
            self.normal_tex = try uploadEncodedTexture(img.bytes, gl.RGBA8, &self.normal_size);
        }
        if (glb_mesh.arm) |img| {
            self.arm_tex = try uploadEncodedTexture(img.bytes, gl.RGBA8, &self.arm_size);
        }
        gl.BindTexture(gl.TEXTURE_2D, 0);
        self.hero_ready = true;
        self.hero_sel_valid = false;
        std.debug.print(
            "hero glb: {s}: {d} triangles, source {d:.3} x {d:.3} x {d:.3} m, scale {d:.3} -> {d:.2} m wide; albedo {s} {d}x{d}, normal {s} {d}x{d}, arm {s} {d}x{d}\n",
            .{
                path,                                                  tris,
                hi[0] - lo[0],                                         hi[1] - lo[1],
                hi[2] - lo[2],                                         scale,
                target_width,                                          if (self.albedo_tex != 0) "yes" else "no",
                self.albedo_size[0],                                   self.albedo_size[1],
                if (self.normal_tex != 0) "yes" else "no",             self.normal_size[0],
                self.normal_size[1],                                   if (self.arm_tex != 0) "yes" else "no",
                self.arm_size[0],                                      self.arm_size[1],
            },
        );
        return tris;
    }

    /// Hero trees (task 15.6): bark and leaf cards generated from one Modular Tree scene by
    /// `tools/tree_gen/gen_tree.py`, exported as two GLBs because the importer carries one texture
    /// set per file. Both come out of the same scene, so one scale factor (from the bark bounding
    /// box) and one base offset put them back together, and the leaves stay on their branches.
    ///
    /// Bark keeps the palette's bark colour: its polygons are far too small for a tiling bark map
    /// to read at 5-30 m and the procedural trees next to it are flat-coloured too. Leaves carry
    /// their own RGBA atlas on unit 3 and are drawn with `u_alpha_test`, which is what makes a card
    /// read as foliage rather than a quad. Returns bark + leaf triangles.
    pub fn loadHeroTreeLevel(
        self: *PropRenderer,
        alloc: std.mem.Allocator,
        io: std.Io,
        level: usize,
        bark_path: []const u8,
        leaf_path: []const u8,
        target_height: f32,
    ) !usize {
        if (level >= HERO_TREE_LEVELS) return error.TooManyLevels;
        var bark_glb = try glb.loadFile(alloc, io, bark_path, 2.2);
        defer bark_glb.deinit(alloc);
        if (bark_glb.verts.items.len == 0) return error.EmptyGlb;
        var leaf_glb = try glb.loadFile(alloc, io, leaf_path, 2.2);
        defer leaf_glb.deinit(alloc);
        if (leaf_glb.verts.items.len == 0) return error.EmptyGlb;

        var lo_y: f32 = std.math.floatMax(f32);
        var hi_y: f32 = -std.math.floatMax(f32);
        for (bark_glb.verts.items) |v| {
            lo_y = @min(lo_y, v.pos[1]);
            hi_y = @max(hi_y, v.pos[1]);
        }
        const scale = if (hi_y - lo_y > 1e-4) target_height / (hi_y - lo_y) else 1.0;

        // Foliage starts at the lowest leaf vertex: bark above that line sways with the cards, so a
        // branch and the leaves on it never separate.
        var foliage_lo: f32 = std.math.floatMax(f32);
        for (leaf_glb.verts.items) |v| foliage_lo = @min(foliage_lo, v.pos[1]);
        if (foliage_lo == std.math.floatMax(f32)) foliage_lo = lo_y + (hi_y - lo_y) * 0.25;
        const pivot_y = (foliage_lo - lo_y) * scale;

        var bark_md = MeshData{};
        errdefer bark_md.deinit(alloc);
        try bark_md.verts.ensureTotalCapacity(alloc, bark_glb.verts.items.len);
        for (bark_glb.verts.items) |v| {
            const name = bark_glb.materialName(v.mat);
            const wind = windForVertex(v.pos[1] >= foliage_lo, v.pos[1], foliage_lo, hi_y, pivot_y);
            bark_md.verts.appendAssumeCapacity(.{
                .pos = .{ v.pos[0] * scale, (v.pos[1] - lo_y) * scale, v.pos[2] * scale },
                .nrm = v.nrm,
                .col = palette.mapLinear(name, v.col),
                .rigid = wind.rigid,
                .pivot = wind.pivot,
                .uv = v.uv,
            });
        }
        try bark_md.idx.appendSlice(alloc, bark_glb.idx.items);

        var leaf_md = MeshData{};
        errdefer leaf_md.deinit(alloc);
        try leaf_md.verts.ensureTotalCapacity(alloc, leaf_glb.verts.items.len);
        for (leaf_glb.verts.items) |v| {
            const wind = windForVertex(true, v.pos[1], foliage_lo, hi_y, pivot_y);
            leaf_md.verts.appendAssumeCapacity(.{
                .pos = .{ v.pos[0] * scale, (v.pos[1] - lo_y) * scale, v.pos[2] * scale },
                .nrm = v.nrm,
                // White: the atlas is the albedo. A palette colour here would tint the leaves twice.
                .col = .{ 1.0, 1.0, 1.0 },
                .rigid = 1.0,
                .pivot = wind.pivot,
                .uv = v.uv,
            });
        }
        try leaf_md.idx.appendSlice(alloc, leaf_glb.idx.items);

        if (self.hero_tree_instances[level] == 0) gl.GenBuffers(1, @ptrCast(&self.hero_tree_instances[level]));
        if (self.hero_tree[level].bark.vao != 0) destroyMesh(&self.hero_tree[level].bark);
        if (self.hero_tree[level].leaf.vao != 0) destroyMesh(&self.hero_tree[level].leaf);
        self.hero_tree[level].bark = try uploadMesh(alloc, &bark_md, self.hero_tree_instances[level]);
        self.hero_tree[level].leaf = try uploadMesh(alloc, &leaf_md, self.hero_tree_instances[level]);

        stb.stbi_set_flip_vertically_on_load(0);
        // One atlas for the whole chain: every level embeds the same image, so the first level that
        // has one wins and the rest reuse it.
        if (self.hero_tree_leaf_tex == 0) {
            if (leaf_glb.albedo) |img| {
                self.hero_tree_leaf_tex = try uploadEncodedTexture(img.bytes, gl.SRGB8_ALPHA8, &self.hero_tree_leaf_size);
            }
        }
        gl.BindTexture(gl.TEXTURE_2D, 0);
        self.hero_tree[level].bark_tris = bark_md.idx.items.len / 3;
        self.hero_tree[level].leaf_tris = leaf_md.idx.items.len / 3;
        self.hero_tree_levels = @max(self.hero_tree_levels, level + 1);
        self.hero_tree_ready = true;
        self.hero_tree_sel_valid = false;
        std.debug.print(
            "hero trees L{d}: {s} + {s}: {d} bark tris, {d} leaf tris, {d:.2} m tall (scale {d:.3}), sway above {d:.2} m\n",
            .{
                level, bark_path, leaf_path,
                self.hero_tree[level].bark_tris, self.hero_tree[level].leaf_tris,
                target_height, scale, pivot_y,
            },
        );
        return self.hero_tree[level].bark_tris + self.hero_tree[level].leaf_tris;
    }

    /// Bands for the levels that actually loaded. One level keeps the old single-cutoff behaviour,
    /// two split at 16 m, three at 14 m / 24 m; a tree past the last band is procedural.
    pub fn updateHeroTreeBands(self: *PropRenderer) void {
        switch (self.hero_tree_levels) {
            0 => {},
            1 => {
                self.hero_tree_bands[0] = self.hero_tree_distance;
            },
            2 => {
                self.hero_tree_bands[0] = @min(16.0, self.hero_tree_distance);
                self.hero_tree_bands[1] = self.hero_tree_distance;
            },
            else => {
                self.hero_tree_bands[0] = @min(14.0, self.hero_tree_distance);
                self.hero_tree_bands[1] = @min(24.0, self.hero_tree_distance);
                self.hero_tree_bands[2] = self.hero_tree_distance;
            },
        }
        if (self.hero_tree_levels > 0) {
            std.debug.print("hero tree bands: {d} level(s), L0 < {d:.0} m, L1 < {d:.0} m, L2 < {d:.0} m, fade +/-{d:.1} m\n", .{
                self.hero_tree_levels,
                self.hero_tree_bands[0],
                self.hero_tree_bands[1],
                self.hero_tree_bands[2],
                self.hero_tree_fade,
            });
        }
    }

    /// True when this scatter index is currently drawn from the imported hero mesh, so the LOD
    /// partition and the shadow pass must skip it.
    fn isHeroTree(self: *const PropRenderer, index: usize) bool {
        for (self.hero_tree_idx[0..self.hero_tree_count]) |h| {
            if (h == index) return true;
        }
        return false;
    }

    /// Promotes the nearest HERO_TREES scatter trees inside HERO_TREE_DISTANCE to the imported
    /// bark+leaf meshes. Distance only, no "in front of the eye" test: a tree behind the camera is
    /// frustum-culled anyway and 20 slots are cheap to waste. Cached on the eye position so a static
    /// pose uploads once and a moving camera re-splits every 3 m.
    fn updateHeroTreeSelection(self: *PropRenderer, trees: []const Prop, eye: Vec3) void {
        if (!self.hero_tree_ready) return;
        if (self.hero_tree_sel_valid) {
            const dx = eye.x - self.hero_tree_sel_eye.x;
            const dz = eye.z - self.hero_tree_sel_eye.z;
            if (dx * dx + dz * dz < 9.0) return;
        }
        const max_d2 = self.hero_tree_distance * self.hero_tree_distance;
        var chosen: [HERO_TREES]usize = undefined;
        var dist2: [HERO_TREES]f32 = undefined;
        var n: usize = 0;
        for (trees, 0..) |t, i| {
            const dx = t.pos[0] - eye.x;
            const dz = t.pos[2] - eye.z;
            const d2 = dx * dx + dz * dz;
            if (d2 > max_d2) continue;
            if (n == HERO_TREES and d2 >= dist2[HERO_TREES - 1]) continue;
            var slot: usize = if (n < HERO_TREES) n else HERO_TREES - 1;
            while (slot > 0 and dist2[slot - 1] > d2) : (slot -= 1) {
                chosen[slot] = chosen[slot - 1];
                dist2[slot] = dist2[slot - 1];
            }
            chosen[slot] = i;
            dist2[slot] = d2;
            if (n < HERO_TREES) n += 1;
        }

        for (chosen[0..n], 0..) |ti, k| {
            const t = trees[ti];
            // Same scale and yaw the scatter gave the procedural tree, or the hero would change
            // size as it crossed the cutoff (the rock tier's lesson, ADR 0058). tint 0.4444 is the
            // vertex shader's neutral (0.80 + 0.45 * tint == 1.0).
            self.hero_tree_props[k] = .{ .pos = t.pos, .yaw = t.yaw, .scale = t.scale, .tint = 0.4444 };
            self.hero_tree_idx[k] = ti;
            self.hero_tree_dist[k] = @sqrt(dist2[k]);
        }
        self.hero_tree_count = n;
        self.hero_tree_sel_eye = eye;
        self.hero_tree_sel_valid = true;
        if (n > 0) {
            std.debug.print("hero trees: {d} nearest within {d:.0} m ({d:.1}..{d:.1} m) on the imported mesh, {d} trees keep the procedural LODs\n", .{
                n,             self.hero_tree_distance,
                @sqrt(dist2[0]), @sqrt(dist2[n - 1]),
                trees.len - n,
            });
        }
    }

    /// Where a tree at `d` metres sits in the chain, and how far through a dissolve it is. `u` 0
    /// means "all finer level", 1 means "all coarser level". The window straddles the boundary, so a
    /// tree at exactly `bands[i]` draws both levels at 50 % coverage.
    const HeroFade = struct { fine: usize, coarse: usize, u: f32 };

    fn heroFadeFor(self: *const PropRenderer, d: f32) HeroFade {
        var level: usize = 0;
        while (level + 1 < self.hero_tree_levels and d >= self.hero_tree_bands[level]) : (level += 1) {}
        const w = self.hero_tree_fade;
        if (level + 1 < self.hero_tree_levels and d > self.hero_tree_bands[level] - w) {
            const b = self.hero_tree_bands[level];
            const u = 0.5 * (d - (b - w)) / w;
            return .{ .fine = level, .coarse = level + 1, .u = std.math.clamp(u, 0.0, 0.5) };
        }
        if (level > 0 and d < self.hero_tree_bands[level - 1] + w) {
            const b = self.hero_tree_bands[level - 1];
            const u = 0.5 + 0.5 * (d - b) / w;
            return .{ .fine = level - 1, .coarse = level, .u = std.math.clamp(u, 0.5, 1.0) };
        }
        return .{ .fine = level, .coarse = level, .u = 0.0 };
    }

    /// Selected hero trees bucketed by (level, dither step). A tree inside a dissolve window
    /// contributes to two levels with complementary coverage, so one level's pixels replace the
    /// other's instead of both drawing over each other.
    const HeroBuckets = struct {
        props: [HERO_TREE_LEVELS][DITHER_STEPS][HERO_TREES]Prop = undefined,
        counts: [HERO_TREE_LEVELS][DITHER_STEPS]usize = std.mem.zeroes([HERO_TREE_LEVELS][DITHER_STEPS]usize),

        fn add(self: *HeroBuckets, level: usize, dither: f32, p: Prop) void {
            const scaled = dither * @as(f32, DITHER_STEPS);
            const step = std.math.clamp(@as(usize, @intFromFloat(scaled)), 0, DITHER_STEPS - 1);
            const n = self.counts[level][step];
            if (n >= HERO_TREES) return;
            self.props[level][step][n] = p;
            self.counts[level][step] = n + 1;
        }
    };

    fn fillHeroBuckets(self: *const PropRenderer, buckets: *HeroBuckets) void {
        for (0..self.hero_tree_count) |k| {
            const p = self.hero_tree_props[k];
            const f = self.heroFadeFor(self.hero_tree_dist[k]);
            if (f.u <= 0.0) {
                buckets.add(f.fine, 1.0, p);
            } else {
                buckets.add(f.fine, 1.0 - f.u, p);
                buckets.add(f.coarse, f.u, p);
            }
        }
    }

    /// Draws the hero tier with the prop shader `begin()` already bound. Bark goes through the
    /// palette; leaves sample the atlas with the alpha test on. Each (level, dither step) bucket is
    /// one instanced draw, and the dither makes the boundary a dissolve rather than a switch.
    fn drawHeroTrees(self: *PropRenderer) void {
        if (!self.hero_tree_ready or self.hero_tree_count == 0) return;
        var buckets = HeroBuckets{};
        self.fillHeroBuckets(&buckets);
        const leaf_ready = self.hero_tree_leaf_tex != 0;
        if (leaf_ready) {
            self.shader.setInt("u_albedo_tex", 3);
            gl.ActiveTexture(gl.TEXTURE3);
            gl.BindTexture(gl.TEXTURE_2D, self.hero_tree_leaf_tex);
        }
        for (0..self.hero_tree_levels) |lvl| {
            const meshes = &self.hero_tree[lvl];
            if (meshes.bark.vao == 0) continue;
            for (0..DITHER_STEPS) |step| {
                const n = buckets.counts[lvl][step];
                if (n == 0) continue;
                const dither = @as(f32, @floatFromInt(step + 1)) / @as(f32, DITHER_STEPS);
                gl.BindBuffer(gl.ARRAY_BUFFER, self.hero_tree_instances[lvl]);
                gl.BufferData(gl.ARRAY_BUFFER, @intCast(n * @sizeOf(Prop)), &buckets.props[lvl][step], gl.STATIC_DRAW);
                self.shader.setFloat("u_dither", dither);
                self.shader.setFloat("u_albedo_on", 0.0);
                gl.BindVertexArray(meshes.bark.vao);
                gl.DrawElementsInstanced(gl.TRIANGLES, @intCast(meshes.bark.index_count), gl.UNSIGNED_INT, 0, @intCast(n));
                if (leaf_ready and meshes.leaf.vao != 0) {
                    self.shader.setFloat("u_albedo_on", 1.0);
                    self.shader.setFloat("u_alpha_test", 1.0);
                    self.shader.setFloat("u_alpha_cut", 0.5);
                    gl.BindVertexArray(meshes.leaf.vao);
                    gl.DrawElementsInstanced(gl.TRIANGLES, @intCast(meshes.leaf.index_count), gl.UNSIGNED_INT, 0, @intCast(n));
                    self.shader.setFloat("u_albedo_on", 0.0);
                    self.shader.setFloat("u_alpha_test", 0.0);
                }
            }
        }
        self.shader.setFloat("u_dither", 1.0);
    }

    /// Shadow pass for the hero tier, same buckets and the same dissolve. The depth fragment shader
    /// runs the alpha test and the dither discard, so the cards cast a canopy shadow and a fading
    /// tree does not cast a solid one.
    fn drawHeroTreesDepth(self: *PropRenderer, view_projection: Mat4, time: f32, eye: Vec3) void {
        if (!self.hero_tree_ready or self.hero_tree_count == 0) return;
        var buckets = HeroBuckets{};
        self.fillHeroBuckets(&buckets);
        self.depth_shader.use();
        self.depth_shader.setMat4("u_view_proj", view_projection.m);
        self.depth_shader.setFloat("u_time", time);
        self.depth_shader.setVec3("u_eye", .{ eye.x, eye.y, eye.z });
        self.depth_shader.setFloat("u_anim_cutoff", self.animation_cutoff);
        self.depth_shader.setFloat("u_anim_fade", self.animation_fade);
        gl.Enable(gl.DEPTH_TEST);
        gl.DepthMask(gl.TRUE);
        gl.Disable(gl.BLEND);
        gl.Disable(gl.CULL_FACE);
        const leaf_ready = self.hero_tree_leaf_tex != 0;
        if (leaf_ready) {
            self.depth_shader.setInt("u_albedo_tex", 3);
            gl.ActiveTexture(gl.TEXTURE3);
            gl.BindTexture(gl.TEXTURE_2D, self.hero_tree_leaf_tex);
        }
        for (0..self.hero_tree_levels) |lvl| {
            const meshes = &self.hero_tree[lvl];
            if (meshes.bark.vao == 0) continue;
            for (0..DITHER_STEPS) |step| {
                const n = buckets.counts[lvl][step];
                if (n == 0) continue;
                const dither = @as(f32, @floatFromInt(step + 1)) / @as(f32, DITHER_STEPS);
                gl.BindBuffer(gl.ARRAY_BUFFER, self.hero_tree_instances[lvl]);
                gl.BufferData(gl.ARRAY_BUFFER, @intCast(n * @sizeOf(Prop)), &buckets.props[lvl][step], gl.STATIC_DRAW);
                self.depth_shader.setFloat("u_dither", dither);
                self.depth_shader.setFloat("u_alpha_test", 0.0);
                gl.BindVertexArray(meshes.bark.vao);
                gl.DrawElementsInstanced(gl.TRIANGLES, @intCast(meshes.bark.index_count), gl.UNSIGNED_INT, 0, @intCast(n));
                if (leaf_ready and meshes.leaf.vao != 0) {
                    self.depth_shader.setFloat("u_alpha_test", 1.0);
                    self.depth_shader.setFloat("u_alpha_cut", 0.5);
                    gl.BindVertexArray(meshes.leaf.vao);
                    gl.DrawElementsInstanced(gl.TRIANGLES, @intCast(meshes.leaf.index_count), gl.UNSIGNED_INT, 0, @intCast(n));
                    self.depth_shader.setFloat("u_alpha_test", 0.0);
                }
            }
        }
        self.depth_shader.setFloat("u_dither", 1.0);
    }

    /// Imported near-rocks. The full-resolution Poly Haven rock is 3,304 triangles, so the budget is
    /// a distance rule rather than "the nearest N": 96 of them is ~317k triangles, which the props
    /// pass only pays for in the ring that is close enough to tell the difference (ADR 0052).
    pub const HERO_ROCKS: usize = 34;
    /// Metres. Rocks beyond this keep the procedural mesh regardless of how many slots are free.
    pub const HERO_DISTANCE: f32 = 22.0;

    /// Hero trees (task 15.6). The imported bark is ~42k triangles, so unlike the rocks this is a
    /// slot count first: 20 trees is ~840k bark plus ~190k leaf triangles, which the props pass
    /// pays only for the ring where a leaf card is wider than a few pixels.
    pub const HERO_TREES: usize = 20;
    /// Metres. Beyond this a tree keeps the procedural mesh even if slots are free.
    pub const HERO_TREE_DISTANCE: f32 = 32.0;

    /// Promotes the HERO_ROCKS scatter rocks nearest the eye (and in front of it) to the imported
    /// mesh and leaves every other rock on the procedural path, reusing the rock instance buffer
    /// so the rock VAO keeps its own instance binding. Cached on the eye position: a static pose
    /// uploads once, a moving camera re-splits every 3 m.
    fn updateHeroSelection(self: *PropRenderer, alloc: std.mem.Allocator, eye: Vec3, forward: Vec3) void {
        if (!self.hero_ready) return;
        if (self.hero_sel_valid) {
            const dx = eye.x - self.hero_sel_eye.x;
            const dz = eye.z - self.hero_sel_eye.z;
            if (dx * dx + dz * dz < 9.0) return;
        }
        const rocks = self.rocks.items;

        var chosen: [HERO_ROCKS]usize = undefined;
        var dist2: [HERO_ROCKS]f32 = undefined;
        var n: usize = 0;
        for (rocks, 0..) |r, i| {
            const dx = r.pos[0] - eye.x;
            const dz = r.pos[2] - eye.z;
            const d2 = dx * dx + dz * dz;
            if (d2 < 1.0) continue; // the camera is standing in it: a hero there fills the screen
            const len = @sqrt(d2);
            if ((dx * forward.x + dz * forward.z) / @max(len, 1e-4) < 0.10) continue; // behind the eye
            if (d2 > HERO_DISTANCE * HERO_DISTANCE) continue; // too far to tell the mesh from the proxy
            if (n == HERO_ROCKS and d2 >= dist2[HERO_ROCKS - 1]) continue;
            var slot: usize = if (n < HERO_ROCKS) n else HERO_ROCKS - 1;
            while (slot > 0 and dist2[slot - 1] > d2) : (slot -= 1) {
                chosen[slot] = chosen[slot - 1];
                dist2[slot] = dist2[slot - 1];
            }
            chosen[slot] = i;
            dist2[slot] = d2;
            if (n < HERO_ROCKS) n += 1;
        }

        var hero: [HERO_ROCKS]Prop = undefined;
        for (chosen[0..n], 0..) |ri, k| {
            const r = rocks[ri];
            // The scatter's own scale and yaw are the stone's size and orientation. Re-rolling them
            // here (0.55-1.45 x with a hash yaw) made the ten nearest stones a different size from
            // the ones just past the hero cutoff, so a boulder shrank to a pebble as it came close.
            // tint 0.4444 is the vertex shader's neutral (0.80 + 0.45 * tint == 1.0); the GLB's
            // colour already carries the palette calibration.
            hero[k] = .{ .pos = r.pos, .yaw = r.yaw, .scale = r.scale, .tint = 0.4444 };
        }
        gl.BindBuffer(gl.ARRAY_BUFFER, self.hero_instances);
        gl.BufferData(gl.ARRAY_BUFFER, @intCast(n * @sizeOf(Prop)), &hero, gl.STATIC_DRAW);
        self.hero_rock_count = n;

        self.hero_rest.clearRetainingCapacity();
        self.hero_rest.ensureTotalCapacity(alloc, rocks.len) catch {
            self.hero_rock_count = 0;
            self.hero_sel_valid = false;
            return;
        };
        self.hero_rest.appendSliceAssumeCapacity(rocks);
        var w: usize = 0;
        for (self.hero_rest.items, 0..) |r, i| {
            var promoted = false;
            for (chosen[0..n]) |ri| {
                if (ri == i) {
                    promoted = true;
                    break;
                }
            }
            if (!promoted) {
                self.hero_rest.items[w] = r;
                w += 1;
            }
        }
        self.hero_rest.items.len = w;
        self.rock_count = w;
        if (w > 0) {
            gl.BindBuffer(gl.ARRAY_BUFFER, self.rock_instances);
            gl.BufferData(gl.ARRAY_BUFFER, @intCast(w * @sizeOf(Prop)), self.hero_rest.items.ptr, gl.STATIC_DRAW);
        }
        self.hero_sel_eye = eye;
        self.hero_sel_valid = true;
        std.debug.print("hero rocks: {d} nearest in front of the eye ({d:.1}..{d:.1} m) on the imported mesh, {d} procedural rocks kept\n", .{
            n,
            if (n > 0) @sqrt(dist2[0]) else 0.0,
            if (n > 0) @sqrt(dist2[n - 1]) else 0.0,
            w,
        });
    }

    /// The rock layer for one frame: the imported hero mesh at the nearest scatter positions when
    /// VOXEL_HERO_GLB loaded, then every remaining rock procedurally. With no hero this is exactly
    /// drawRocks, so the procedural path is untouched.
    pub fn drawRocksWithHero(
        self: *PropRenderer,
        alloc: std.mem.Allocator,
        view_projection: Mat4,
        eye: Vec3,
        forward: Vec3,
        sun_dir: Vec3,
        sun_colour: Vec3,
        ambient_sky: Vec3,
        ambient_ground: Vec3,
        fog_colour: Vec3,
        fog_sun: Vec3,
        fog_density: f32,
        fog_height: f32,
        fog_base: f32,
        time: f32,
        shadow: *ShadowRenderer,
    ) void {
        if (!self.hero_ready) {
            self.drawRocks(view_projection, eye, sun_dir, sun_colour, ambient_sky, ambient_ground, fog_colour, fog_sun, fog_density, fog_height, fog_base, time, shadow);
            return;
        }
        self.updateHeroSelection(alloc, eye, forward);
        if (self.hero_rock_count > 0) {
            self.begin(view_projection, eye, sun_dir, sun_colour, ambient_sky, ambient_ground, fog_colour, fog_sun, fog_density, fog_height, fog_base, time, shadow);
            const names = [_][:0]const u8{ "u_albedo_tex", "u_normal_tex", "u_arm_tex" };
            const units = [_]u32{ 3, 4, 8 };
            const tex = [_]u32{ self.albedo_tex, self.normal_tex, self.arm_tex };
            for (names, 0..) |name, i| {
                self.shader.setInt(name, @intCast(units[i]));
                gl.ActiveTexture(gl.TEXTURE0 + units[i]);
                gl.BindTexture(gl.TEXTURE_2D, tex[i]);
            }
            self.shader.setFloat("u_albedo_on", if (self.albedo_tex != 0) 1.0 else 0.0);
            self.shader.setFloat("u_normal_on", if (self.normal_tex != 0 and self.hero_use_normal) 1.0 else 0.0);
            self.shader.setFloat("u_arm_on", if (self.arm_tex != 0 and self.hero_use_arm) 1.0 else 0.0);
            self.shader.setFloat("u_arm_rough_scale", self.arm_rough_scale);
            self.shader.setFloat("u_arm_rough_bias", self.arm_rough_bias);
            self.shader.setFloat("u_spec_strength", self.spec_strength);
            self.shader.setFloat("u_rock_tex_enabled", 0.0);
            self.bindMoss(); // the hero boulders are stone like any other
            gl.BindVertexArray(self.hero_mesh.vao);
            gl.DrawElementsInstanced(gl.TRIANGLES, @intCast(self.hero_mesh.index_count), gl.UNSIGNED_INT, 0, @intCast(self.hero_rock_count));
        }
        // The remainder (all rocks when the hero draw was skipped) via the procedural path, which
        // also resets u_albedo_on/u_normal_on in begin().
        self.drawRocks(view_projection, eye, sun_dir, sun_colour, ambient_sky, ambient_ground, fog_colour, fog_sun, fog_density, fog_height, fog_base, time, shadow);
    }

    pub fn uploadRocks(self: *PropRenderer, alloc: std.mem.Allocator, rocks: []const Prop) void {
        self.rock_count = rocks.len;
        self.hero_sel_valid = false;
        self.rocks.clearRetainingCapacity();
        self.rocks.appendSlice(alloc, rocks) catch {};
        if (rocks.len == 0) return;
        gl.BindBuffer(gl.ARRAY_BUFFER, self.rock_instances);
        gl.BufferData(gl.ARRAY_BUFFER, @intCast(rocks.len * @sizeOf(Prop)), rocks.ptr, gl.STATIC_DRAW);
    }

    pub fn uploadBushes(self: *PropRenderer, bushes: []const Prop) void {
        self.bush_count = bushes.len;
        if (bushes.len == 0) return;
        gl.BindBuffer(gl.ARRAY_BUFFER, self.bush_instances);
        gl.BufferData(gl.ARRAY_BUFFER, @intCast(bushes.len * @sizeOf(Prop)), bushes.ptr, gl.STATIC_DRAW);
    }

    pub fn uploadSnow(self: *PropRenderer, clumps: []const Prop) void {
        self.snow_count = clumps.len;
        if (clumps.len == 0) return;
        gl.BindBuffer(gl.ARRAY_BUFFER, self.snow_instances);
        gl.BufferData(gl.ARRAY_BUFFER, @intCast(clumps.len * @sizeOf(Prop)), clumps.ptr, gl.STATIC_DRAW);
    }

    pub fn uploadShore(self: *PropRenderer, props: []const Prop) void {
        self.shore_count = props.len;
        if (props.len == 0) return;
        gl.BindBuffer(gl.ARRAY_BUFFER, self.shore_instances);
        gl.BufferData(gl.ARRAY_BUFFER, @intCast(props.len * @sizeOf(Prop)), props.ptr, gl.STATIC_DRAW);
    }

    fn clearAggregates(self: *PropRenderer) void {
        for (self.aggregates[0..self.aggregate_count]) |*a| {
            destroyMesh(&a.mesh);
            if (a.instance_vbo != 0) gl.DeleteBuffers(1, @ptrCast(&a.instance_vbo));
        }
        self.aggregate_count = 0;
        self.aggregate_tree_count = 0;
    }

    /// Merge trees beyond `aggregate_distance` from the patch centre into one static mesh per
    /// 32 m cell. Near trees keep their per-tree screen-space LODs; far trees collapse to one
    /// instance per cell. This is the practical GL equivalent of merging distant plant parts.
    pub fn uploadTrees(self: *PropRenderer, alloc: std.mem.Allocator, trees: []const Prop, min_x: f32, min_z: f32, size: f32) !void {
        self.clearAggregates();
        self.aggregate_center_x = min_x + size * 0.5;
        self.aggregate_center_z = min_z + size * 0.5;
        self.last_lod = @splat(255);

        const Cell = struct {
            ix: i32,
            iz: i32,
            count: usize = 0,
            trees: [MAX_AGG_TREES]usize = undefined,
        };
        var cells: [MAX_AGGREGATES]Cell = undefined;
        var cell_count: usize = 0;
        const cutoff2 = self.aggregate_distance * self.aggregate_distance;
        for (trees, 0..) |t, i| {
            const dx = t.pos[0] - self.aggregate_center_x;
            const dz = t.pos[2] - self.aggregate_center_z;
            if (dx * dx + dz * dz <= cutoff2) continue;
            const ix: i32 = @intFromFloat(@floor(t.pos[0] / 32.0));
            const iz: i32 = @intFromFloat(@floor(t.pos[2] / 32.0));
            var ci: usize = 0;
            while (ci < cell_count) : (ci += 1) {
                if (cells[ci].ix == ix and cells[ci].iz == iz) break;
            }
            if (ci == cell_count) {
                if (cell_count >= MAX_AGGREGATES) continue;
                cells[cell_count] = .{ .ix = ix, .iz = iz };
                cell_count += 1;
            }
            if (cells[ci].count < MAX_AGG_TREES) {
                cells[ci].trees[cells[ci].count] = i;
                cells[ci].count += 1;
            }
        }
        if (cell_count == 0) return;

        var procedural_src: MeshData = undefined;
        const use_import = self.imported_tree_valid and self.imported_tree_aggregate;
        if (!use_import) procedural_src = try buildTree(alloc, 12, 12, 5);
        defer if (!use_import) procedural_src.deinit(alloc);
        const src: *const MeshData = if (use_import) &self.imported_tree else &procedural_src;
        // One mesh and one instance buffer for every far cell (ADR 0042): 45 cells used to be 45
        // draw calls in the main pass and 45 more in each shadow cascade. The cells are static for
        // the life of a patch, so nothing is lost by concatenating them; the merged vertices are
        // written in WORLD space and the single instance is the identity. (The first version
        // subtracted the cell centre here, from a per-cell instancing design that no longer
        // existed, and drew the whole far forest around the world origin.)
        var merged = MeshData{};
        defer merged.deinit(alloc);
        var cells_used: usize = 0;
        var merged_trees: usize = 0;
        for (cells[0..cell_count]) |cell| {
            if (cell.count == 0) continue;
            for (cell.trees[0..cell.count]) |ti| {
                try appendTransformed(&merged, src, alloc, trees[ti]);
            }
            cells_used += 1;
            merged_trees += cell.count;
        }
        if (merged.verts.items.len == 0) return;
        {
            var lo = [3]f32{ std.math.floatMax(f32), std.math.floatMax(f32), std.math.floatMax(f32) };
            var hi = [3]f32{ -std.math.floatMax(f32), -std.math.floatMax(f32), -std.math.floatMax(f32) };
            for (merged.verts.items) |v| for (0..3) |c| {
                lo[c] = @min(lo[c], v.pos[c]);
                hi[c] = @max(hi[c], v.pos[c]);
            };
            std.debug.print("aggregate bbox: x {d:.1}..{d:.1}, z {d:.1}..{d:.1} (patch centre {d:.1},{d:.1})\n", .{ lo[0], hi[0], lo[2], hi[2], self.aggregate_center_x, self.aggregate_center_z });
        }
        var instance_vbo: u32 = 0;
        gl.GenBuffers(1, @ptrCast(&instance_vbo));
        // The instance record is the identity: everything is already in world space.
        const identity = Prop{ .pos = .{ 0.0, 0.0, 0.0 }, .yaw = 0, .scale = 1, .tint = 0.444 };
        gl.BindBuffer(gl.ARRAY_BUFFER, instance_vbo);
        gl.BufferData(gl.ARRAY_BUFFER, @sizeOf(Prop), &identity, gl.STATIC_DRAW);
        const mesh = try uploadMesh(alloc, &merged, instance_vbo);
        self.aggregates[self.aggregate_count] = .{ .mesh = mesh, .instance_vbo = instance_vbo, .tree_count = merged_trees };
        self.aggregate_count += 1;
        self.aggregate_tree_count = merged_trees;
        std.debug.print("aggregate: {d} cells merged into 1 draw, {d} trees, {d} verts, {d} indices ({s} source)\n", .{
            cells_used, merged_trees, merged.verts.items.len, merged.idx.items.len,
            if (use_import) "imported" else "procedural",
        });
        std.debug.print(
            "trees: {d} total, {d} merged into {d} aggregate instances (cutoff {d:.0} m)\n",
            .{ trees.len, self.aggregate_tree_count, self.aggregate_count, self.aggregate_distance },
        );
    }

    pub fn logTreeStats(self: *const PropRenderer) void {
        std.debug.print(
            "tree draw: {d} per-tree instances (L0 {d} L1 {d} L2 {d} L3 {d}) + {d} aggregate instances ({d} trees merged)\n",
            .{ self.last_tree_instances, self.last_lod_counts[0], self.last_lod_counts[1], self.last_lod_counts[2], self.last_lod_counts[3], self.last_aggregate_instances, self.aggregate_tree_count },
        );
    }

    /// Shadow pass: cast the highest-detail tree mesh. Using the mid LOD here while the camera
    /// draws LOD0 made every near tree shadow itself against a different canopy silhouette, which
    /// showed up as hard dark wedges on the lower cones. The extra triangles are trivial next to
    /// a wrong self-shadow.
    pub fn drawTreesDepth(self: *PropRenderer, view_projection: Mat4, time: f32, trees: []const Prop, eye: Vec3) void {
        if (trees.len == 0) return;
        const cutoff2 = self.aggregate_distance * self.aggregate_distance;
        var near: [MAX_TREE_STATE]Prop = undefined;
        var near_count: usize = 0;
        for (trees, 0..) |t, i| {
            if (self.isHeroTree(i)) continue; // drawn by drawHeroTreesDepth with its alpha test
            const dx = t.pos[0] - self.aggregate_center_x;
            const dz = t.pos[2] - self.aggregate_center_z;
            if (dx * dx + dz * dz > cutoff2) continue;
            if (near_count >= MAX_TREE_STATE) break;
            near[near_count] = t;
            near_count += 1;
        }
        if (near_count > 0) {
            gl.BindBuffer(gl.ARRAY_BUFFER, self.tree_instances[0]);
            gl.BufferData(gl.ARRAY_BUFFER, @intCast(near_count * @sizeOf(Prop)), &near, gl.STATIC_DRAW);
            self.drawDepthMesh(self.assets.get(.tree_lod0), self.tree_instances[0], near_count, view_projection, time, eye);
        }
        self.drawHeroTreesDepth(view_projection, time, eye);
        for (self.aggregates[0..self.aggregate_count]) |*a| {
            self.drawDepthMesh(&a.mesh, a.instance_vbo, 1, view_projection, time, eye);
        }
    }

    pub fn drawRocksDepth(self: *PropRenderer, view_projection: Mat4, time: f32, eye: Vec3) void {
        // Selection from the previous colour pass; one frame stale at worst, invisible for a shadow.
        if (self.hero_ready and self.hero_rock_count > 0) {
            self.drawDepthMesh(&self.hero_mesh, self.hero_instances, self.hero_rock_count, view_projection, time, eye);
        }
        self.drawDepthMesh(self.assets.get(.rock), self.rock_instances, self.rock_count, view_projection, time, eye);
    }

    pub fn drawBushesDepth(self: *PropRenderer, view_projection: Mat4, time: f32, eye: Vec3) void {
        self.drawDepthMesh(self.assets.get(.bush), self.bush_instances, self.bush_count, view_projection, time, eye);
    }

    pub fn drawSnowDepth(self: *PropRenderer, view_projection: Mat4, time: f32, eye: Vec3) void {
        self.drawDepthMesh(self.assets.get(.snow), self.snow_instances, self.snow_count, view_projection, time, eye);
    }

    pub fn drawShoreDepth(self: *PropRenderer, view_projection: Mat4, time: f32, eye: Vec3) void {
        self.drawDepthMesh(self.assets.get(.shore), self.shore_instances, self.shore_count, view_projection, time, eye);
    }

    fn drawDepthMesh(self: *PropRenderer, mesh: *const Mesh, instance_vbo: u32, count: usize, view_projection: Mat4, time: f32, eye: Vec3) void {
        if (count == 0) return;
        self.depth_shader.use();
        self.depth_shader.setMat4("u_view_proj", view_projection.m);
        self.depth_shader.setFloat("u_time", time);
        self.depth_shader.setVec3("u_eye", .{ eye.x, eye.y, eye.z });
        self.depth_shader.setFloat("u_anim_cutoff", self.animation_cutoff);
        self.depth_shader.setFloat("u_anim_fade", self.animation_fade);
        gl.Enable(gl.DEPTH_TEST);
        gl.DepthMask(gl.TRUE);
        gl.Disable(gl.BLEND);
        gl.Disable(gl.CULL_FACE);
        gl.BindVertexArray(mesh.vao);
        gl.BindBuffer(gl.ARRAY_BUFFER, instance_vbo);
        gl.DrawElementsInstanced(gl.TRIANGLES, @intCast(mesh.index_count), gl.UNSIGNED_INT, 0, @intCast(count));
    }

    /// Partitions near trees by projected screen size with hysteresis and draws each LOD with one
    /// instanced call; far trees are already merged into one static aggregate per 32 m cell.
    pub fn drawTrees(
        self: *PropRenderer,
        view_projection: Mat4,
        eye: Vec3,
        sun_dir: Vec3,
        sun_colour: Vec3,
        ambient_sky: Vec3,
        ambient_ground: Vec3,
        fog_colour: Vec3,
        fog_sun: Vec3,
        fog_density: f32,
        fog_height: f32,
        fog_base: f32,
        time: f32,
        shadow: *ShadowRenderer,
        trees: []const Prop,
    ) void {
        if (trees.len == 0) return;
        self.updateHeroTreeSelection(trees, eye);
        var l0: [MAX_PER_LOD]Prop = undefined;
        var l1: [MAX_PER_LOD]Prop = undefined;
        var l2: [MAX_PER_LOD]Prop = undefined;
        var n0: usize = 0;
        var n1: usize = 0;
        var n2: usize = 0;
        const cutoff2 = self.aggregate_distance * self.aggregate_distance;
        for (trees, 0..) |t, i| {
            if (self.isHeroTree(i)) continue; // drawn from the imported bark+leaf meshes below
            const adx = t.pos[0] - self.aggregate_center_x;
            const adz = t.pos[2] - self.aggregate_center_z;
            if (adx * adx + adz * adz > cutoff2) continue; // represented by an aggregate cell
            const dx = t.pos[0] - eye.x;
            const dz = t.pos[2] - eye.z;
            const distance = @sqrt(dx * dx + dz * dz);
            const pixels = 6.5 * t.scale * self.lod_focal / @max(distance, 0.1);
            const prev: u8 = if (i < MAX_TREE_STATE) self.last_lod[i] else 255;
            const lod = self.force_lod orelse animation.lodForPixels(pixels, prev);
            if (i < MAX_TREE_STATE) self.last_lod[i] = lod;
            switch (lod) {
                0 => if (n0 < MAX_PER_LOD) {
                    l0[n0] = t;
                    n0 += 1;
                },
                1 => if (n1 < MAX_PER_LOD) {
                    l1[n1] = t;
                    n1 += 1;
                },
                2 => if (n2 < MAX_PER_LOD) {
                    l2[n2] = t;
                    n2 += 1;
                },
                // No tier beyond LOD2: aggregation at 55 m (where a tree is still ~177 px) takes
                // over first, so the old impostor tier was unreachable (ADR 0046, task 14.5).
                else => if (n2 < MAX_PER_LOD) {
                    l2[n2] = t;
                    n2 += 1;
                },
            }
        }

        self.begin(view_projection, eye, sun_dir, sun_colour, ambient_sky, ambient_ground, fog_colour, fog_sun, fog_density, fog_height, fog_base, time, shadow);
        self.drawLod(0, l0[0..n0], time);
        self.drawLod(1, l1[0..n1], time);
        self.drawLod(2, l2[0..n2], time);
        self.drawHeroTrees();

        self.last_tree_instances = n0 + n1 + n2 + self.hero_tree_count;
        self.last_lod_counts = .{ n0, n1, n2, 0 };
        self.last_aggregate_instances = 0;
        // One merged aggregate now; the loop stays so a future split needs no call-site change.
        for (self.aggregates[0..self.aggregate_count]) |*a| {
            gl.BindVertexArray(a.mesh.vao);
            gl.DrawElementsInstanced(gl.TRIANGLES, @intCast(a.mesh.index_count), gl.UNSIGNED_INT, 0, 1);
            self.last_aggregate_instances += 1;
        }
    }


    /// Loads a GLB rock and swaps it in for the scatter rock mesh (ADR 0051). Unlike the tree variant
    /// this keeps the file's textures: the rock draw samples them by UV, so the decimated mesh carries
    /// the original diffuse and normal maps instead of the tiling triplanar projection.
    pub fn replaceRockMeshFromGlb(
        self: *PropRenderer,
        alloc: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        target_size: f32,
        lin: f32,
    ) !usize {
        var glb_mesh = try glb.loadFile(alloc, io, path, lin);
        defer glb_mesh.deinit(alloc);
        if (glb_mesh.verts.items.len == 0) return error.EmptyGlb;

        // Uniform scale on the largest horizontal extent, so a rock lands at the scatter's size.
        var lo = [3]f32{ std.math.floatMax(f32), std.math.floatMax(f32), std.math.floatMax(f32) };
        var hi = [3]f32{ -std.math.floatMax(f32), -std.math.floatMax(f32), -std.math.floatMax(f32) };
        for (glb_mesh.verts.items) |v| {
            for (0..3) |c| {
                lo[c] = @min(lo[c], v.pos[c]);
                hi[c] = @max(hi[c], v.pos[c]);
            }
        }
        const extent = @max(hi[0] - lo[0], hi[2] - lo[2]);
        const scale = if (extent > 1e-4) target_size / extent else 1.0;

        // Palette calibration for the textured scatter rock: tint so the map's mean albedo lands
        // on the procedural rock base, instead of the ADR 0051 hardcoded 0.42 grey.
        var albedo_tint = [3]f32{ 0.42, 0.40, 0.37 };
        if (glb_mesh.albedo) |img| {
            if (encodedImageMeanLinear(img.bytes)) |mean| {
                albedo_tint = palette.calibrateTexturedTint(glb_mesh.materialName(0), mean);
                std.debug.print("rock palette: {s} mean linear {d:.3}/{d:.3}/{d:.3} -> tint {d:.3}/{d:.3}/{d:.3}\n", .{
                    glb_mesh.materialName(0), mean[0], mean[1], mean[2], albedo_tint[0], albedo_tint[1], albedo_tint[2],
                });
            }
        }

        var md = MeshData{};
        errdefer md.deinit(alloc);
        try md.verts.ensureTotalCapacity(alloc, glb_mesh.verts.items.len);
        for (glb_mesh.verts.items) |v| {
            md.verts.appendAssumeCapacity(.{
                .pos = .{ v.pos[0] * scale, (v.pos[1] - lo[1]) * scale, v.pos[2] * scale },
                .nrm = v.nrm,
                .col = albedo_tint,
                .rigid = 0,
                .pivot = 0,
                .uv = v.uv,
            });
        }
        try md.idx.appendSlice(alloc, glb_mesh.idx.items);

        const slot = &self.assets.meshes[@intFromEnum(AssetId.rock)];
        if (slot.vao != 0) gl.DeleteVertexArrays(1, @ptrCast(&slot.vao));
        if (slot.vbo != 0) gl.DeleteBuffers(1, @ptrCast(&slot.vbo));
        if (slot.ebo != 0) gl.DeleteBuffers(1, @ptrCast(&slot.ebo));
        slot.* = try uploadMesh(alloc, &md, self.rock_instances);

        if (glb_mesh.albedo) |img| {
            var sz: [2]u32 = .{ 0, 0 };
            self.rock_glb_albedo = uploadEncodedTexture(img.bytes, gl.SRGB8_ALPHA8, &sz) catch 0;
        }
        if (glb_mesh.normal) |img| {
            var sz: [2]u32 = .{ 0, 0 };
            self.rock_glb_normal = uploadEncodedTexture(img.bytes, gl.RGBA8, &sz) catch 0;
        }
        if (glb_mesh.arm) |img| {
            var sz: [2]u32 = .{ 0, 0 };
            self.rock_glb_arm = uploadEncodedTexture(img.bytes, gl.RGBA8, &sz) catch 0;
        }
        self.rock_glb_on = self.rock_glb_albedo != 0;
        return md.idx.items.len / 3;
    }

    pub fn drawRocks(
        self: *PropRenderer,
        view_projection: Mat4,
        eye: Vec3,
        sun_dir: Vec3,
        sun_colour: Vec3,
        ambient_sky: Vec3,
        ambient_ground: Vec3,
        fog_colour: Vec3,
        fog_sun: Vec3,
        fog_density: f32,
        fog_height: f32,
        fog_base: f32,
        time: f32,
        shadow: *ShadowRenderer,
    ) void {
        self.drawDetailMesh(self.assets.get(.rock), self.rock_instances, self.rock_count, view_projection, eye, sun_dir, sun_colour, ambient_sky, ambient_ground, fog_colour, fog_sun, fog_density, fog_height, fog_base, time, shadow, true);
    }

    pub fn drawBushes(
        self: *PropRenderer,
        view_projection: Mat4,
        eye: Vec3,
        sun_dir: Vec3,
        sun_colour: Vec3,
        ambient_sky: Vec3,
        ambient_ground: Vec3,
        fog_colour: Vec3,
        fog_sun: Vec3,
        fog_density: f32,
        fog_height: f32,
        fog_base: f32,
        time: f32,
        shadow: *ShadowRenderer,
    ) void {
        self.drawDetailMesh(self.assets.get(.bush), self.bush_instances, self.bush_count, view_projection, eye, sun_dir, sun_colour, ambient_sky, ambient_ground, fog_colour, fog_sun, fog_density, fog_height, fog_base, time, shadow, false);
    }

    pub fn drawSnow(
        self: *PropRenderer,
        view_projection: Mat4,
        eye: Vec3,
        sun_dir: Vec3,
        sun_colour: Vec3,
        ambient_sky: Vec3,
        ambient_ground: Vec3,
        fog_colour: Vec3,
        fog_sun: Vec3,
        fog_density: f32,
        fog_height: f32,
        fog_base: f32,
        time: f32,
        shadow: *ShadowRenderer,
    ) void {
        self.drawDetailMesh(self.assets.get(.snow), self.snow_instances, self.snow_count, view_projection, eye, sun_dir, sun_colour, ambient_sky, ambient_ground, fog_colour, fog_sun, fog_density, fog_height, fog_base, time, shadow, false);
    }

    pub fn drawShore(
        self: *PropRenderer,
        view_projection: Mat4,
        eye: Vec3,
        sun_dir: Vec3,
        sun_colour: Vec3,
        ambient_sky: Vec3,
        ambient_ground: Vec3,
        fog_colour: Vec3,
        fog_sun: Vec3,
        fog_density: f32,
        fog_height: f32,
        fog_base: f32,
        time: f32,
        shadow: *ShadowRenderer,
    ) void {
        self.drawDetailMesh(self.assets.get(.shore), self.shore_instances, self.shore_count, view_projection, eye, sun_dir, sun_colour, ambient_sky, ambient_ground, fog_colour, fog_sun, fog_density, fog_height, fog_base, time, shadow, false);
    }

    fn drawDetailMesh(
        self: *PropRenderer,
        mesh: *const Mesh,
        instance_vbo: u32,
        count: usize,
        view_projection: Mat4,
        eye: Vec3,
        sun_dir: Vec3,
        sun_colour: Vec3,
        ambient_sky: Vec3,
        ambient_ground: Vec3,
        fog_colour: Vec3,
        fog_sun: Vec3,
        fog_density: f32,
        fog_height: f32,
        fog_base: f32,
        time: f32,
        shadow: *ShadowRenderer,
        use_rock_texture: bool,
    ) void {
        if (count == 0) return;
        self.begin(view_projection, eye, sun_dir, sun_colour, ambient_sky, ambient_ground, fog_colour, fog_sun, fog_density, fog_height, fog_base, time, shadow);
        // `use_rock_texture` is what makes a draw a *stone* draw. Gating only on `rock_glb_on` here
        // sent trees and bushes down the imported-rock branch as soon as a rock GLB was loaded,
        // which is the second way the moss layer leaked onto foliage (ADR 0058).
        if (use_rock_texture and self.rock_glb_on) {
            // Imported rock: sample its own diffuse + normal by UV (the shader already supports this
            // for any mesh with UVs), and leave the triplanar projection off.
            self.shader.setInt("u_albedo_tex", 3);
            gl.ActiveTexture(gl.TEXTURE3);
            gl.BindTexture(gl.TEXTURE_2D, self.rock_glb_albedo);
            self.shader.setFloat("u_albedo_on", 1.0);
            if (self.rock_glb_normal != 0) {
                self.shader.setInt("u_normal_tex", 4);
                gl.ActiveTexture(gl.TEXTURE4);
                gl.BindTexture(gl.TEXTURE_2D, self.rock_glb_normal);
                self.shader.setFloat("u_normal_on", 1.0);
            }
            if (self.rock_glb_arm != 0 and self.rock_use_arm) {
                self.shader.setInt("u_arm_tex", 8);
                gl.ActiveTexture(gl.TEXTURE8);
                gl.BindTexture(gl.TEXTURE_2D, self.rock_glb_arm);
                self.shader.setFloat("u_arm_on", 1.0);
            } else {
                self.shader.setFloat("u_arm_on", 0.0);
            }
            self.shader.setFloat("u_arm_rough_scale", self.arm_rough_scale);
            self.shader.setFloat("u_arm_rough_bias", self.arm_rough_bias);
            self.shader.setFloat("u_spec_strength", self.spec_strength);
            self.shader.setFloat("u_rock_tex_enabled", 0.0);
            self.shader.setFloat("u_rock_nrm_on", 0.0);
            self.bindMoss(); // imported stones get moss too, not just the procedural ones
        } else if (use_rock_texture) {
            const names: [3][:0]const u8 = .{ "u_rock_tex0", "u_rock_tex1", "u_rock_tex2" };
            for (names, 0..) |name, i| {
                self.shader.setInt(name, 4 + @as(c_int, @intCast(i)));
                gl.ActiveTexture(gl.TEXTURE4 + @as(u32, @intCast(i)));
                gl.BindTexture(gl.TEXTURE_2D, self.rock_tex[i]);
            }
            self.shader.setFloat("u_rock_tex_enabled", 1.0);
            // Detail normals only where the rock albedo is on: the same triplanar projection, so
            // the bump follows the same surface features the colour does (ADR 0050).
            if (!self.nrm_diag_done) {
                self.nrm_diag_done = true;
                std.debug.print("rock nrm diag: on={} tex={d} rocks_textured={}\n", .{ self.rock_nrm_on, self.rock_nrm_tex, use_rock_texture });
            }
            if (self.rock_nrm_on and self.rock_nrm_tex != 0) {
                self.shader.setInt("u_rock_nrm", 7);
                gl.ActiveTexture(gl.TEXTURE7);
                gl.BindTexture(gl.TEXTURE_2D, self.rock_nrm_tex);
                self.shader.setFloat("u_rock_nrm_on", 1.0);
                self.shader.setFloat("u_rock_nrm_strength", self.rock_nrm_strength);
            } else {
                self.shader.setFloat("u_rock_nrm_on", 0.0);
            }
            self.bindMoss(); // procedural rock draw
        } else {
            self.shader.setFloat("u_rock_tex_enabled", 0.0);
            self.shader.setFloat("u_rock_nrm_on", 0.0);
            self.shader.setFloat("u_moss_on", 0.0);
        }
        gl.BindVertexArray(mesh.vao);
        gl.BindBuffer(gl.ARRAY_BUFFER, instance_vbo);
        gl.DrawElementsInstanced(gl.TRIANGLES, @intCast(mesh.index_count), gl.UNSIGNED_INT, 0, @intCast(count));
    }

    fn begin(
        self: *PropRenderer,
        view_projection: Mat4,
        eye: Vec3,
        sun_dir: Vec3,
        sun_colour: Vec3,
        ambient_sky: Vec3,
        ambient_ground: Vec3,
        fog_colour: Vec3,
        fog_sun: Vec3,
        fog_density: f32,
        fog_height: f32,
        fog_base: f32,
        time: f32,
        shadow: *ShadowRenderer,
    ) void {
        gl.Enable(gl.DEPTH_TEST);
        gl.DepthMask(gl.TRUE);
        gl.Disable(gl.BLEND);
        gl.Disable(gl.CULL_FACE);
        self.shader.use();
        self.shader.setMat4("u_view_proj", view_projection.m);
        self.shader.setVec3("u_eye", .{ eye.x, eye.y, eye.z });
        self.shader.setVec3("u_sun_dir", .{ sun_dir.x, sun_dir.y, sun_dir.z });
        self.shader.setVec3("u_sun_colour", .{ sun_colour.x, sun_colour.y, sun_colour.z });
        self.shader.setVec3("u_ambient_sky", .{ ambient_sky.x, ambient_sky.y, ambient_sky.z });
        self.shader.setVec3("u_ambient_ground", .{ ambient_ground.x, ambient_ground.y, ambient_ground.z });
        shadow.setUniforms(&self.shader);
        self.shader.setVec3("u_fog_colour", .{ fog_colour.x, fog_colour.y, fog_colour.z });
        self.shader.setVec3("u_fog_sun", .{ fog_sun.x, fog_sun.y, fog_sun.z });
        self.shader.setFloat("u_fog_density", fog_density);
        self.shader.setFloat("u_fog_height", fog_height);
        self.shader.setFloat("u_fog_base", fog_base);
        self.shader.setFloat("u_time", time);
        self.shader.setFloat("u_anim_cutoff", self.animation_cutoff);
        self.shader.setFloat("u_anim_fade", self.animation_fade);
        // Imported albedo/normal sampling is opt-in per draw; every other draw starts clean.
        self.shader.setFloat("u_albedo_on", 0.0);
        self.shader.setFloat("u_normal_on", 0.0);
        self.shader.setFloat("u_arm_on", 0.0);
        // Alpha test belongs to the hero-tree leaf draw only; every other draw starts without it.
        self.shader.setFloat("u_alpha_test", 0.0);
        self.shader.setFloat("u_alpha_cut", 0.5);
        self.shader.setFloat("u_dither", 1.0);
        self.shader.setFloat("u_arm_rough_scale", self.arm_rough_scale);
        self.shader.setFloat("u_arm_rough_bias", self.arm_rough_bias);
        self.shader.setFloat("u_spec_strength", self.spec_strength);
        self.shader.setFloat("u_rock_nrm_on", 0.0);
        // The moss layer is opt-in per stone draw (bindMoss); every other prop starts without it,
        // because a stale 1.0 here is what once painted moss onto the trees (ADR 0058).
        self.shader.setFloat("u_moss_on", 0.0);
    }

    /// Bind the three moss albedo sets plus the shared AO and normal maps on units 9-13 and turn the
    /// layer on. Both stone paths call this (imported GLB and procedural); it is the only place that
    /// may set `u_moss_on` to 1, so a draw that is not stone can never inherit the layer.
    fn bindMoss(self: *PropRenderer) void {
        if (!self.moss_on or self.moss_albedo[0] == 0) return;
        const names = [_][:0]const u8{ "u_moss_a0", "u_moss_a1", "u_moss_a2" };
        for (names, 0..) |name, i| {
            self.shader.setInt(name, 9 + @as(c_int, @intCast(i)));
            gl.ActiveTexture(gl.TEXTURE0 + @as(u32, @intCast(9 + i)));
            gl.BindTexture(gl.TEXTURE_2D, self.moss_albedo[i]);
        }
        self.shader.setInt("u_moss_ao", 12);
        gl.ActiveTexture(gl.TEXTURE0 + 12);
        gl.BindTexture(gl.TEXTURE_2D, self.moss_ao[1]);
        self.shader.setInt("u_moss_n", 13);
        gl.ActiveTexture(gl.TEXTURE0 + 13);
        gl.BindTexture(gl.TEXTURE_2D, self.moss_nrm);
        self.shader.setFloat("u_moss_on", 1.0);
    }

    fn drawLod(self: *PropRenderer, lod: usize, props: []const Prop, time: f32) void {
        _ = time;
        if (props.len == 0) return;
        gl.BindBuffer(gl.ARRAY_BUFFER, self.tree_instances[lod]);
        gl.BufferData(gl.ARRAY_BUFFER, @intCast(props.len * @sizeOf(Prop)), props.ptr, gl.STATIC_DRAW);
        const mesh = self.assets.get(PropRenderer.assetIdForLod(lod));
        gl.BindVertexArray(mesh.vao);
        gl.DrawElementsInstanced(gl.TRIANGLES, @intCast(mesh.index_count), gl.UNSIGNED_INT, 0, @intCast(props.len));
    }
};


    fn hemiDecode(u: f32, v: f32) Vec3 {
        const a = u * 2.0 - 1.0;
        const b = v * 2.0 - 1.0;
        const tx = (a - b) * 0.5;
        const tz = (a + b) * 0.5;
        const ty = 1.0 - @abs(tx) - @abs(tz);
        const y = @max(ty, 0.0);
        const len = @sqrt(tx * tx + y * y + tz * tz);
        return Vec3.init(tx / len, y / len, tz / len);
    }
fn srgbChannelToLinear(c: u8) f32 {
    const v = @as(f32, @floatFromInt(c)) / 255.0;
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

/// Mean linear RGB of an encoded albedo image. Used to choose the constant tint that maps a
/// photographic material's average albedo onto this engine's procedural palette (task 15.3).
fn encodedImageMeanLinear(bytes: []const u8) ?[3]f32 {
    var w: c_int = 0;
    var h: c_int = 0;
    var channels: c_int = 0;
    const pixels = stb.stbi_load_from_memory(bytes.ptr, @intCast(bytes.len), &w, &h, &channels, 4) orelse
        return null;
    defer stb.stbi_image_free(pixels);
    const count: usize = @intCast(w * h);
    if (count == 0) return null;
    var sums = [3]f64{ 0, 0, 0 };
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const base = i * 4;
        sums[0] += srgbChannelToLinear(pixels[base + 0]);
        sums[1] += srgbChannelToLinear(pixels[base + 1]);
        sums[2] += srgbChannelToLinear(pixels[base + 2]);
    }
    const inv: f64 = 1.0 / @as(f64, @floatFromInt(count));
    return .{ @floatCast(sums[0] * inv), @floatCast(sums[1] * inv), @floatCast(sums[2] * inv) };
}

/// Decodes one encoded image (JPEG/PNG) with stb and uploads it with mipmaps. `internal` is
/// SRGB8_ALPHA8 for colour data and RGBA8 for anything that is not a colour (normal maps).
/// Load a texture straight from a file path (`stbi_load` wants a C string, same call the HUD font
/// loader uses). Kept separate from `uploadEncodedTexture` because the moss maps live on disk
/// rather than inside a GLB.
fn uploadFileTexture(comptime internal: gl.int, path: [:0]const u8, size_out: *[2]u32) !u32 {
    var w: c_int = 0;
    var h: c_int = 0;
    var channels: c_int = 0;
    const pixels = stb.stbi_load(path.ptr, &w, &h, &channels, 4) orelse return error.TextureDecode;
    defer stb.stbi_image_free(pixels);
    var tex: u32 = 0;
    gl.GenTextures(1, @ptrCast(&tex));
    gl.BindTexture(gl.TEXTURE_2D, tex);
    gl.TexImage2D(gl.TEXTURE_2D, 0, internal, w, h, 0, gl.RGBA, gl.UNSIGNED_BYTE, pixels);
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT);
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.REPEAT);
    gl.GenerateMipmap(gl.TEXTURE_2D);
    size_out.* = .{ @intCast(w), @intCast(h) };
    return tex;
}

fn uploadEncodedTexture(bytes: []const u8, comptime internal: gl.int, size_out: *[2]u32) !u32 {
    var w: c_int = 0;
    var h: c_int = 0;
    var channels: c_int = 0;
    const pixels = stb.stbi_load_from_memory(bytes.ptr, @intCast(bytes.len), &w, &h, &channels, 4) orelse
        return error.TextureDecode;
    defer stb.stbi_image_free(pixels);
    var tex: u32 = 0;
    gl.GenTextures(1, @ptrCast(&tex));
    gl.BindTexture(gl.TEXTURE_2D, tex);
    gl.TexImage2D(gl.TEXTURE_2D, 0, internal, w, h, 0, gl.RGBA, gl.UNSIGNED_BYTE, pixels);
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT);
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.REPEAT);
    gl.GenerateMipmap(gl.TEXTURE_2D);
    size_out.* = .{ @intCast(w), @intCast(h) };
    return tex;
}

fn uploadMesh(alloc: std.mem.Allocator, md: *MeshData, instance_vbo: u32) !Mesh {
    var m = Mesh{};
    m.index_count = md.idx.items.len;
    m.vertex_count = md.verts.items.len;
    gl.GenVertexArrays(1, @ptrCast(&m.vao));
    gl.GenBuffers(1, @ptrCast(&m.vbo));
    gl.GenBuffers(1, @ptrCast(&m.ebo));
    gl.BindVertexArray(m.vao);
    gl.BindBuffer(gl.ARRAY_BUFFER, m.vbo);
    gl.BufferData(gl.ARRAY_BUFFER, @intCast(md.verts.items.len * @sizeOf(Vertex)), md.verts.items.ptr, gl.STATIC_DRAW);
    gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, m.ebo);
    gl.BufferData(gl.ELEMENT_ARRAY_BUFFER, @intCast(md.idx.items.len * @sizeOf(u32)), md.idx.items.ptr, gl.STATIC_DRAW);
    gl.EnableVertexAttribArray(0);
    gl.VertexAttribPointer(0, 3, gl.FLOAT, gl.FALSE, @sizeOf(Vertex), 0);
    gl.EnableVertexAttribArray(1);
    gl.VertexAttribPointer(1, 3, gl.FLOAT, gl.FALSE, @sizeOf(Vertex), @sizeOf([3]f32));
    gl.EnableVertexAttribArray(2);
    gl.VertexAttribPointer(2, 3, gl.FLOAT, gl.FALSE, @sizeOf(Vertex), @sizeOf([3]f32) * 2);
    gl.EnableVertexAttribArray(3);
    gl.VertexAttribPointer(3, 1, gl.FLOAT, gl.FALSE, @sizeOf(Vertex), @sizeOf([3]f32) * 3);
    gl.EnableVertexAttribArray(6);
    gl.VertexAttribPointer(6, 1, gl.FLOAT, gl.FALSE, @sizeOf(Vertex), @sizeOf([3]f32) * 3 + @sizeOf(f32));
    // UVs sit after pos/nrm/col/rigid/pivot (44 bytes on this ABI), not at a padded 48: the
    // offset comes from @offsetOf so a Vertex layout change cannot silently shift the sampler.
    gl.EnableVertexAttribArray(7);
    gl.VertexAttribPointer(7, 2, gl.FLOAT, gl.FALSE, @sizeOf(Vertex), @offsetOf(Vertex, "uv"));

    gl.BindBuffer(gl.ARRAY_BUFFER, instance_vbo);
    gl.EnableVertexAttribArray(4);
    gl.VertexAttribPointer(4, 3, gl.FLOAT, gl.FALSE, @sizeOf(Prop), 0);
    gl.VertexAttribDivisor(4, 1);
    gl.EnableVertexAttribArray(5);
    gl.VertexAttribPointer(5, 3, gl.FLOAT, gl.FALSE, @sizeOf(Prop), @sizeOf([3]f32));
    gl.VertexAttribDivisor(5, 1);
    gl.BindVertexArray(0);
    _ = alloc;
    return m;
}

fn destroyMesh(m: *Mesh) void {
    if (m.vao != 0) {
        gl.DeleteVertexArrays(1, @ptrCast(&m.vao));
        gl.DeleteBuffers(1, @ptrCast(&m.vbo));
        gl.DeleteBuffers(1, @ptrCast(&m.ebo));
    }
}

test "procedural tree triangle counts match the LOD budget table" {
    const alloc = std.testing.allocator;
    const lods = [_]struct { trunk_sides: usize, cone_sides: usize, cones: usize }{
        .{ .trunk_sides = 12, .cone_sides = 12, .cones = 5 },
        .{ .trunk_sides = 8, .cone_sides = 12, .cones = 5 },
        .{ .trunk_sides = 5, .cone_sides = 12, .cones = 5 },
    };
    for (0..3) |i| {
        var md = try buildTree(alloc, lods[i].trunk_sides, lods[i].cone_sides, lods[i].cones);
        defer md.deinit(alloc);
        try std.testing.expectEqual(TREE_PROC_TRIS[i], md.idx.items.len / 3);
    }
    var agg = try buildTree(alloc, 12, 12, 5);
    defer agg.deinit(alloc);
    try std.testing.expectEqual(TREE_AGGREGATE_TRIS, agg.idx.items.len / 3);
}

test "imported foliage bends from the canopy base and the trunk stays rigid" {
    const base = windForVertex(true, 0.4, 0.4, 5.0, 0.4);
    const top = windForVertex(true, 5.0, 0.4, 5.0, 0.4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.30), base.rigid, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.94), top.rigid, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), top.pivot, 1e-6);
    try std.testing.expect(top.rigid > base.rigid);
    const trunk = windForVertex(false, 1.0, 0.4, 5.0, 0.4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), trunk.rigid, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), trunk.pivot, 1e-6);
    // A zero-height band must not divide by zero.
    const flat = windForVertex(true, 1.0, 1.0, 1.0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.30), flat.rigid, 1e-6);
}

test "tree LOD transition error stays under one pixel at the switch distance" {
    const alloc = std.testing.allocator;

    // The three LODs differ only in trunk tessellation; cone sides and cone count are identical, so
    // the canopy must be bit-identical and the only transition error is the trunk silhouette.
    // LOD thresholds are 220 px (0->1) and 110 px (1->2) for a 6.5 m tree, so the projected scale is
    // threshold / 6.5 pixels per metre.
    const lods = [_]struct { trunk_sides: usize, cone_sides: usize, cones: usize }{
        .{ .trunk_sides = 12, .cone_sides = 12, .cones = 5 },
        .{ .trunk_sides = 8, .cone_sides = 12, .cones = 5 },
        .{ .trunk_sides = 5, .cone_sides = 12, .cones = 5 },
    };
    const thresholds = [_]f32{ 220.0, 110.0 };

    var meshes: [3]MeshData = undefined;
    for (0..3) |i| meshes[i] = try buildTree(alloc, lods[i].trunk_sides, lods[i].cone_sides, lods[i].cones);
    defer for (0..3) |i| meshes[i].deinit(alloc);

    // Canopy: every vertex of the coarse mesh must exist exactly in the finer one.
    for (0..2) |i| {
        for (meshes[i + 1].verts.items) |c| {
            if (c.pos[1] <= 2.21) continue; // trunk rings are at y = 0 and y = 2.2
            var found = false;
            for (meshes[i].verts.items) |f| {
                if (f.pos[1] <= 2.21) continue;
                if (f.pos[0] == c.pos[0] and f.pos[1] == c.pos[1] and f.pos[2] == c.pos[2]) {
                    found = true;
                    break;
                }
            }
            try std.testing.expect(found);
        }
    }

    // Trunk: distance from each coarse vertex to the finer ring POLYLINE (surface deviation, not
    // vertex distance - vertex-to-vertex roughly quadruples the error a viewer can see).
    for (0..2) |i| {
        const coarse = meshes[i + 1].verts.items;
        const fine = meshes[i].verts.items;
        var worst: f32 = 0.0;
        for (coarse) |c| {
            if (c.pos[1] > 2.21 or !(c.col[0] > c.col[1])) continue;
            var best: f32 = std.math.floatMax(f32);
            // ring edges: consecutive fine trunk vertices at the same height, cyclic
            const n = lods[i].trunk_sides;
            var k: usize = 0;
            while (k < n) : (k += 1) {
                const a = ringVertex(fine, c.pos[1], k);
                const b = ringVertex(fine, c.pos[1], (k + 1) % n);
                if (a == null or b == null) continue;
                const d = segDist2(c.pos, a.?, b.?);
                if (d < best) best = d;
            }
            if (best != std.math.floatMax(f32) and best > worst) worst = best;
        }
        const px_per_m = thresholds[i] / 6.5;
        std.debug.print("lod {d}->{d}: worst trunk surface delta {d:.4} m = {d:.2} px at the switch distance\n", .{ i, i + 1, worst, worst * px_per_m });
        try std.testing.expect(worst * px_per_m <= 1.0);
    }
}

/// The k-th trunk vertex at the given ring height, or null if this mesh has no vertex there.
fn ringVertex(verts: []const Vertex, y: f32, k: usize) ?[3]f32 {
    var seen: usize = 0;
    for (verts) |v| {
        if (@abs(v.pos[1] - y) > 0.001 or !(v.col[0] > v.col[1])) continue; // trunk is brown: R > G
        if (seen == k) return v.pos;
        seen += 1;
    }
    return null;
}

fn segDist2(p: [3]f32, a: [3]f32, b: [3]f32) f32 {
    const abx = b[0] - a[0];
    const abz = b[2] - a[2];
    const apx = p[0] - a[0];
    const apz = p[2] - a[2];
    const len2 = abx * abx + abz * abz;
    var t: f32 = 0;
    if (len2 > 0) t = @max(0, @min(1, (apx * abx + apz * abz) / len2));
    const dx = apx - abx * t;
    const dz = apz - abz * t;
    return @sqrt(dx * dx + dz * dz);
}
