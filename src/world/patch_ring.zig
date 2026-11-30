//! 3x3 resident terrain patch ring state machine and bounds helpers (ADR 0076).
//!
//! Pure CPU logic extracted from `dc_main.zig` so every state transition (alignment, boundary
//! eviction, cancelling an in-flight build that leaves the ring, keeping stale cells visible
//! while rebuilding, slice upload completion, and per-slot frustum AABBs) is covered by `zig build test`.

const std = @import("std");
const Aabb = @import("../math/aabb.zig").Aabb;
const Vec3 = @import("../math/vec.zig").Vec3;
const Frustum = @import("../math/frustum.zig").Frustum;
const Mat4 = @import("../math/mat4.zig").Mat4;

pub const State = enum { empty, queued, building, stale, ready };

pub const Cell = struct {
    px: i32 = 0,
    pz: i32 = 0,
    state: State = .empty,
    min_y: f32 = 18.0,
    max_y: f32 = 140.0,
};

/// Aligned patch-grid coordinate (in chunks) of the cell containing world position `pos`.
/// Using `@floor(pos)` keeps negative coordinates consistent across zero (`-0.5 -> chunk -1`).
pub fn baseCoord(pos: f32, chunk: usize, patch: i32) i32 {
    const c: i32 = @divFloor(@as(i32, @intFromFloat(@floor(pos))), @as(i32, @intCast(chunk)));
    return @divFloor(c, patch) * patch;
}

/// True when cell `(px, pz)` lies inside the `(2*radius+1)^2` ring centred on `(base_x, base_z)`.
pub fn contains(px: i32, pz: i32, base_x: i32, base_z: i32, step: i32, radius: i32) bool {
    return px >= base_x - radius * step and px <= base_x + radius * step and
        pz >= base_z - radius * step and pz <= base_z + radius * step;
}

/// True when the slot holds a completed mesh that can be drawn (including `.stale`, which keeps
/// drawing the previous mesh while a rebuild runs in the staging slot).
pub fn isDrawable(c: Cell) bool {
    return c.state == .ready or c.state == .stale;
}

/// Slot holding `(px, pz)`, if any.
pub fn slotFor(ring: []const Cell, px: i32, pz: i32) ?usize {
    for (ring, 0..) |c, i| {
        if (c.state != .empty and c.px == px and c.pz == pz) return i;
    }
    return null;
}

pub fn isReady(ring: []const Cell, px: i32, pz: i32) bool {
    const s = slotFor(ring, px, pz) orelse return false;
    return isDrawable(ring[s]);
}

/// Cancels an active build if its cell has fallen outside the ring. A `.building` slot that leaves
/// the ring must be reset to `.empty` before `sync` runs, otherwise it stays `.building` forever
/// and permanently leaks one of the ring's nine slots.
pub fn cancelOutOfRange(
    ring: []Cell,
    active_build: *?usize,
    base_x: i32,
    base_z: i32,
    step: i32,
    radius: i32,
) void {
    const b = active_build.* orelse return;
    if (b >= ring.len or ring[b].state == .empty or !contains(ring[b].px, ring[b].pz, base_x, base_z, step, radius)) {
        if (b < ring.len and ring[b].state == .building) ring[b] = .{};
        active_build.* = null;
    }
}

/// Hands out a slot for an uncached cell (an empty slot first, else the non-building slot furthest
/// from the eye).
pub fn acquire(ring: []Cell, eye_x: f32, eye_z: f32, px: i32, pz: i32, chunk: usize) ?usize {
    for (ring, 0..) |c, i| {
        if (c.state == .empty) {
            ring[i] = .{ .px = px, .pz = pz, .state = .queued };
            return i;
        }
    }
    var far: ?usize = null;
    var far_d: f32 = -1;
    for (ring, 0..) |c, i| {
        if (c.state == .building) continue;
        const mx = @as(f32, @floatFromInt(c.px * @as(i32, @intCast(chunk)))) + 128.0;
        const mz = @as(f32, @floatFromInt(c.pz * @as(i32, @intCast(chunk)))) + 128.0;
        const d = (mx - eye_x) * (mx - eye_x) + (mz - eye_z) * (mz - eye_z);
        if (d > far_d) {
            far_d = d;
            far = i;
        }
    }
    if (far) |i| {
        ring[i] = .{ .px = px, .pz = pz, .state = .queued };
        return i;
    }
    return null;
}

/// Keeps the slot table in step with the ring around `(base_x, base_z)`: cancels any out-of-range
/// active build, evicts cells that left the ring, then queues entering cells.
pub fn sync(
    ring: []Cell,
    active_build: *?usize,
    base_x: i32,
    base_z: i32,
    step: i32,
    radius: i32,
    eye_x: f32,
    eye_z: f32,
    chunk: usize,
) void {
    cancelOutOfRange(ring, active_build, base_x, base_z, step, radius);
    // Evict first, acquire second so newly vacated slots are always free for entering cells.
    for (ring, 0..) |c, i| {
        if (c.state == .empty) continue;
        if (!contains(c.px, c.pz, base_x, base_z, step, radius)) {
            if (active_build.*) |b| {
                if (b == i) active_build.* = null;
            }
            ring[i] = .{};
        }
    }
    var dz: i32 = -radius;
    while (dz <= radius) : (dz += 1) {
        var dx: i32 = -radius;
        while (dx <= radius) : (dx += 1) {
            const px = base_x + dx * step;
            const pz = base_z + dz * step;
            if (slotFor(ring, px, pz) == null) _ = acquire(ring, eye_x, eye_z, px, pz, chunk);
        }
    }
}

/// Picks the next cell to mesh: nearest stale cell first (an edited cell the player is looking at),
/// then the nearest queued cell in the ring.
pub fn pick(
    ring: []const Cell,
    base_x: i32,
    base_z: i32,
    step: i32,
    eye_x: f32,
    eye_z: f32,
    radius: i32,
    chunk: usize,
) ?usize {
    var best_stale: ?usize = null;
    var best_stale_d: f32 = std.math.inf(f32);
    for (ring, 0..) |c, i| {
        if (c.state != .stale) continue;
        const mx = @as(f32, @floatFromInt(c.px * @as(i32, @intCast(chunk)))) + 128.0;
        const mz = @as(f32, @floatFromInt(c.pz * @as(i32, @intCast(chunk)))) + 128.0;
        const d = (mx - eye_x) * (mx - eye_x) + (mz - eye_z) * (mz - eye_z);
        if (d < best_stale_d) {
            best_stale_d = d;
            best_stale = i;
        }
    }
    if (best_stale != null) return best_stale;

    var best: ?usize = null;
    var best_d: f32 = std.math.inf(f32);
    var dz: i32 = -radius;
    while (dz <= radius) : (dz += 1) {
        var dx: i32 = -radius;
        while (dx <= radius) : (dx += 1) {
            const px = base_x + dx * step;
            const pz = base_z + dz * step;
            const slot = slotFor(ring, px, pz) orelse continue;
            if (ring[slot].state != .queued) continue;
            const mx = @as(f32, @floatFromInt(px * @as(i32, @intCast(chunk)))) + 128.0;
            const mz = @as(f32, @floatFromInt(pz * @as(i32, @intCast(chunk)))) + 128.0;
            const d = (mx - eye_x) * (mx - eye_x) + (mz - eye_z) * (mz - eye_z);
            if (d < best_d) {
                best_d = d;
                best = slot;
            }
        }
    }
    return best;
}

/// A ring patch is only ready to draw when every chunk has been meshed AND 100% of both its
/// vertex buffer and index buffer have been uploaded to the GPU. Marking a slot ready when only
/// `cursor >= total_chunks` left every neighbour EBO truncated at 288k of ~650k indices.
pub fn uploadComplete(
    cursor: i32,
    total_chunks: i32,
    up_v: usize,
    total_v: usize,
    up_i: usize,
    total_i: usize,
) bool {
    return cursor >= total_chunks and up_v >= total_v and up_i >= total_i;
}

pub fn nextSliceEnd(cur: usize, total: usize, step: usize) usize {
    return @min(total, cur + step);
}

/// Conservative world-space AABB for a terrain ring slot (2 m pad covers the DC skirt).
pub fn slotAabb(px: i32, pz: i32, min_y: f32, max_y: f32, chunk: usize, patch: i32) Aabb {
    const x0: f32 = @floatFromInt(px * @as(i32, @intCast(chunk)));
    const z0: f32 = @floatFromInt(pz * @as(i32, @intCast(chunk)));
    const span: f32 = @floatFromInt(patch * @as(i32, @intCast(chunk)));
    const pad: f32 = 2.0;
    return .{
        .min = Vec3.init(x0 - pad, min_y - pad, z0 - pad),
        .max = Vec3.init(x0 + span + pad, max_y + pad, z0 + span + pad),
    };
}

/// World-space AABB for a sea tile over a ring slot (vertical pad covers Gerstner waves).
pub fn waterAabb(px: i32, pz: i32, sea_level: f32, chunk: usize, patch: i32) Aabb {
    const x0: f32 = @floatFromInt(px * @as(i32, @intCast(chunk)));
    const z0: f32 = @floatFromInt(pz * @as(i32, @intCast(chunk)));
    const span: f32 = @floatFromInt(patch * @as(i32, @intCast(chunk)));
    return .{
        .min = Vec3.init(x0, sea_level - 2.5, z0),
        .max = Vec3.init(x0 + span, sea_level + 2.5, z0 + span),
    };
}

// ------------------------------------------------------------------ tests

test "baseCoord always encloses the player position across positive and negative coordinates" {
    const cases = [_]struct { pos: f32, expected: i32 }{
        .{ .pos = 117.0, .expected = 0 },
        .{ .pos = 1284.132, .expected = 40 },
        .{ .pos = 0.0, .expected = 0 },
        .{ .pos = -0.5, .expected = -8 },
        .{ .pos = -43.392, .expected = -8 },
        .{ .pos = -256.0, .expected = -8 },
        .{ .pos = -256.1, .expected = -16 },
        .{ .pos = 255.99, .expected = 0 },
        .{ .pos = 256.0, .expected = 8 },
    };
    for (cases) |tc| {
        const b = baseCoord(tc.pos, 32, 8);
        try std.testing.expectEqual(tc.expected, b);
        const lo: f32 = @floatFromInt(b * 32);
        const hi: f32 = @floatFromInt((b + 8) * 32);
        try std.testing.expect(tc.pos >= lo and tc.pos < hi);
    }
}

test "sync frees an out-of-range building slot instead of leaking it permanently" {
    var ring: [9]Cell = @splat(.{});
    var active: ?usize = null;

    sync(&ring, &active, 0, 0, 8, 1, 128.0, 128.0, 32);
    // Mark the far western cell (-8, 0) as currently building.
    const west = slotFor(&ring, -8, 0).?;
    ring[west].state = .building;
    active = west;

    // Step the ring east by one patch: (-8, *) leaves, (+16, *) enters.
    sync(&ring, &active, 8, 0, 8, 1, 384.0, 128.0, 32);
    try std.testing.expect(active == null);
    for (ring) |c| {
        try std.testing.expect(c.state != .building);
        try std.testing.expect(c.state != .empty);
        try std.testing.expect(contains(c.px, c.pz, 8, 0, 8, 1));
    }
    try std.testing.expect(slotFor(&ring, 16, 0) != null);
    try std.testing.expect(slotFor(&ring, -8, 0) == null);
}

test "crossing a 256 m boundary queues exactly 3 entering cells and preserves the 6 resident ones" {
    var ring: [9]Cell = @splat(.{});
    var active: ?usize = null;
    sync(&ring, &active, 0, 0, 8, 1, 128.0, 128.0, 32);
    for (&ring) |*c| c.state = .ready;

    sync(&ring, &active, 8, 0, 8, 1, 260.0, 128.0, 32);
    var ready_n: usize = 0;
    var queued_n: usize = 0;
    for (ring) |c| {
        if (c.state == .ready) ready_n += 1;
        if (c.state == .queued) queued_n += 1;
    }
    try std.testing.expectEqual(@as(usize, 6), ready_n);
    try std.testing.expectEqual(@as(usize, 3), queued_n);
    // The cell under the player (8, 0) is already ready - never rebuilt under foot.
    try std.testing.expect(isReady(&ring, 8, 0));
}

test "uploadComplete rejects truncated EBO even when all 64 chunks are meshed" {
    // Regression for the 288k / 671k truncated-index bug caught in RenderDoc.
    try std.testing.expect(!uploadComplete(64, 64, 141_660, 141_660, 288_000, 671_220));
    try std.testing.expect(!uploadComplete(64, 64, 100_000, 141_660, 671_220, 671_220));
    try std.testing.expect(!uploadComplete(63, 64, 141_660, 141_660, 671_220, 671_220));
    try std.testing.expect(uploadComplete(64, 64, 141_660, 141_660, 671_220, 671_220));
}

test "slotAabb culls cells behind camera and keeps cells in front" {
    const view = Mat4.lookAt(Vec3.init(128, 70, 128), Vec3.init(128, 70, 0), Vec3.up);
    const proj = Mat4.perspective(std.math.degreesToRadians(70), 16.0 / 9.0, 0.1, 1000.0);
    const f = Frustum.fromViewProjection(proj.mul(view));

    // Cell (0, -8) is straight ahead (-Z); cell (0, +8) is completely behind (+Z: 256..512).
    try std.testing.expect(f.containsAabb(slotAabb(0, -8, 40, 110, 32, 8)));
    try std.testing.expect(!f.containsAabb(slotAabb(0, 8, 40, 110, 32, 8)));
}
