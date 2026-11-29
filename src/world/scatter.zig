//! Deterministic scatter for foliage and props (ADR 0024). One build per patch: a 2 m height
//! grid feeds jittered candidate cells for grass/flowers, trees and rocks. Every candidate is a
//! pure function of its integer cell and a salt, so a rebuild reproduces the same field, and any
//! sphere edit removes the candidates inside its footprint.

const std = @import("std");
const dcw = @import("dc_world.zig");
const noise = @import("noise.zig");
const microdetail = @import("microdetail.zig");

/// Grass and flower blades: one instance per blade.
pub const Blade = extern struct {
    pos: [3]f32,
    yaw: f32,
    scale: f32,
    tint: f32,
    kind: f32, // 0 grass, 1 flower
};

/// Trees and rocks: one instance per mesh.
pub const Prop = extern struct {
    pos: [3]f32,
    yaw: f32,
    scale: f32,
    tint: f32,
};

// Visual footprints of the props that can swallow a grass clump: the radius of the mesh that
// actually sits on the ground, in metres at scale 1, and the height of the mesh's top above
// `Prop.pos[1]`. `prop_renderer.zig` builds the trunk, bush and boulder from these same numbers,
// so the blocker footprint is the silhouette the player sees and cannot drift from the art. A
// tree's 3 m scatter spacing is deliberately NOT used as a blocker: that would delete a 3 m
// circle of meadow around every trunk.
pub const TREE_TRUNK_RADIUS: f32 = 0.19;
pub const TREE_TRUNK_TOP: f32 = 2.20;
pub const BUSH_RADIUS: f32 = 0.60;
pub const BUSH_TOP: f32 = 0.92;
pub const ROCK_RADIUS: f32 = 0.50;
/// Visual height of the rock mesh at instance scale 1, base-anchored: the procedural rock is built
/// 0..ROCK_HEIGHT and `loadHeroGlb` rewrites Y to 0..height, so both meshes share a pivot. Placement
/// sinks a *fraction* of this instead of a fixed depth; a fixed 0.35 m buried the small stones
/// completely and left the boulders as rims in the grass.
pub const ROCK_HEIGHT: f32 = 0.90;
/// Fraction of a stone's height that sits below the ground. A quarter reads as bedded in; half
/// buries it. Do not go back to a fixed depth per layer.
pub const ROCK_SINK: f32 = 0.25;
/// Collision top above the instance origin (grass rejection). The visible stone reaches
/// ROCK_HEIGHT above its foot, so the blocker has to use the same number.
pub const ROCK_TOP: f32 = ROCK_HEIGHT;

/// Props that can swallow a grass clump, tagged by kind and reduced to the footprint that matters.
pub const BlockerKind = enum(u8) { tree, bush, rock };

pub const Blocker = struct {
    pos: [3]f32,
    /// Footprint radius in metres, already multiplied by the instance's scale.
    radius: f32,
    /// World Y of the prop's top; a blade rooted above it cannot be inside the prop.
    top: f32,
    kind: BlockerKind,
};

/// Uniform hash grid over a patch's blockers, cell `CELL` metres. Built once per props build:
/// `buildProps` runs per 256 m patch while `buildBladesCell` runs per 32 m cell, so one index
/// serves every partition of the patch and is never rebuilt per cell. The entries are copies of
/// the prop footprints, so the index stays valid after the `Scatter` it was built from is replaced
/// (a worker job may still be reading it across a patch swap).
pub const BlockerIndex = struct {
    pub const CELL: f32 = 4.0;

    const Bucket = struct { start: u32, len: u32 };

    items: []Blocker = &.{},
    cells: std.AutoHashMapUnmanaged(u64, Bucket) = .empty,
    max_radius: f32 = 0.0,

    /// One entry per tree, bush and rock (boulders and the small pebbles included: a pebble's
    /// footprint is a few centimetres, so it only rejects a clump centred on top of it).
    pub fn init(
        alloc: std.mem.Allocator,
        trees: []const Prop,
        bushes: []const Prop,
        rocks: []const Prop,
    ) !BlockerIndex {
        var self = BlockerIndex{};
        errdefer self.deinit(alloc);
        const total = trees.len + bushes.len + rocks.len;
        if (total == 0) return self;
        self.items = try alloc.alloc(Blocker, total);
        var i: usize = 0;
        for (trees) |p| self.add(&i, p, .tree, TREE_TRUNK_RADIUS, TREE_TRUNK_TOP);
        for (bushes) |p| self.add(&i, p, .bush, BUSH_RADIUS, BUSH_TOP);
        for (rocks) |p| self.add(&i, p, .rock, ROCK_RADIUS, ROCK_TOP);

        // Group by cell, then one bucket per cell. Sorting keeps the buckets contiguous and makes
        // the build a single pass instead of a per-cell allocation.
        std.mem.sortUnstable(Blocker, self.items, {}, struct {
            fn lt(_: void, a: Blocker, b: Blocker) bool {
                return cellKey(a.pos[0], a.pos[2]) < cellKey(b.pos[0], b.pos[2]);
            }
        }.lt);
        try self.cells.ensureTotalCapacity(alloc, @intCast(@min(total, 4096)));
        var idx: usize = 0;
        while (idx < self.items.len) {
            const key = cellKey(self.items[idx].pos[0], self.items[idx].pos[2]);
            var end = idx + 1;
            while (end < self.items.len and cellKey(self.items[end].pos[0], self.items[end].pos[2]) == key) : (end += 1) {}
            try self.cells.put(alloc, key, .{ .start = @intCast(idx), .len = @intCast(end - idx) });
            idx = end;
        }
        return self;
    }

    pub fn deinit(self: *BlockerIndex, alloc: std.mem.Allocator) void {
        if (self.items.len != 0) alloc.free(self.items);
        self.cells.deinit(alloc);
        self.* = .{};
    }

    pub fn count(self: *const BlockerIndex) usize {
        return self.items.len;
    }

    fn add(self: *BlockerIndex, i: *usize, p: Prop, kind: BlockerKind, radius: f32, top: f32) void {
        self.items[i.*] = .{
            .pos = p.pos,
            .radius = radius * p.scale,
            .top = p.pos[1] + top * p.scale,
            .kind = kind,
        };
        self.max_radius = @max(self.max_radius, self.items[i.*].radius);
        i.* += 1;
    }

    fn cellCoord(v: f32) i32 {
        return @intFromFloat(@floor(v / CELL));
    }

    fn cellKey(x: f32, z: f32) u64 {
        return packKey(cellCoord(x), cellCoord(z));
    }

    fn packKey(cx: i32, cz: i32) u64 {
        return (@as(u64, @bitCast(@as(i64, cx))) << 32) ^ @as(u64, @bitCast(@as(i64, cz)));
    }

    /// First blocker whose footprint contains (x, z), when the blade base at `y` is below the
    /// prop's top. `pad` widens the footprint (0 = the mesh itself). Read-only and allocation-free
    /// so the blade worker can call it off the main thread.
    pub fn anyWithin(self: *const BlockerIndex, x: f32, z: f32, y: f32, pad: f32) ?*const Blocker {
        if (self.items.len == 0) return null;
        const reach = self.max_radius + @max(pad, 0.0);
        const lo_x = cellCoord(x - reach);
        const hi_x = cellCoord(x + reach);
        const lo_z = cellCoord(z - reach);
        const hi_z = cellCoord(z + reach);
        var cz = lo_z;
        while (cz <= hi_z) : (cz += 1) {
            var cx = lo_x;
            while (cx <= hi_x) : (cx += 1) {
                const bucket = self.cells.get(packKey(cx, cz)) orelse continue;
                const slice = self.items[bucket.start .. bucket.start + bucket.len];
                for (slice) |*b| {
                    if (y >= b.top) continue; // blade base above the prop: nothing to intersect
                    const dx = x - b.pos[0];
                    const dz = z - b.pos[2];
                    const r = b.radius + pad;
                    if (dx * dx + dz * dz <= r * r) return b;
                }
            }
        }
        return null;
    }
};

/// True when a blade rooted at (x, z, y) sits inside a prop footprint. Null blockers (tests, the
/// first build before any props exist) accept everything, exactly as before the index existed.
fn insideProp(blockers: ?*const BlockerIndex, x: f32, z: f32, y: f32) bool {
    const index = blockers orelse return false;
    return index.anyWithin(x, z, y, 0.0) != null;
}

pub const Scatter = struct {
    blades: std.ArrayList(Blade) = .empty,
    trees: std.ArrayList(Prop) = .empty,
    bushes: std.ArrayList(Prop) = .empty,
    rocks: std.ArrayList(Prop) = .empty,
    snow: std.ArrayList(Prop) = .empty,
    shore: std.ArrayList(Prop) = .empty,

    pub fn deinit(self: *Scatter, alloc: std.mem.Allocator) void {
        self.blades.deinit(alloc);
        self.trees.deinit(alloc);
        self.bushes.deinit(alloc);
        self.rocks.deinit(alloc);
        self.snow.deinit(alloc);
        self.shore.deinit(alloc);
    }
};

/// Partition edge. One DC chunk, so patch streaming moves one strip of these at a time.
pub const CELL_M: f32 = 32.0;
/// Cells whose centre is within this distance of the patch centre carry blades. The shader fades
/// blades out across the last ACTIVE_FADE metres so the quantised edge is not a hard line.
pub const ACTIVE_RADIUS: f32 = 84.0;
/// Metres of fade before ACTIVE_RADIUS: blades sink away over this span instead of vanishing.
pub const ACTIVE_FADE: f32 = 24.0;
const GRID_STEP: f32 = 2.0;
const GRID_N: usize = 129; // 256 m patch / 2 m + 1

/// A 2 m sample lattice over a rectangle. Slice-backed because a patch build needs 129x129
/// while a single 32 m partition needs only 25x25 around its cell.
const HeightGrid = struct {
    h: []f32,
    dens: []f32,
    n: usize,
    min_x: f32,
    min_z: f32,

    fn sample(self: *const HeightGrid, slice: []const f32, x: f32, z: f32) f32 {
        const limit = @as(f32, @floatFromInt(self.n - 1)) - 0.001;
        const fx = std.math.clamp((x - self.min_x) / GRID_STEP, 0, limit);
        const fz = std.math.clamp((z - self.min_z) / GRID_STEP, 0, limit);
        const ix: usize = @intFromFloat(fx);
        const iz: usize = @intFromFloat(fz);
        const tx = fx - @as(f32, @floatFromInt(ix));
        const tz = fz - @as(f32, @floatFromInt(iz));
        const base = iz * self.n + ix;
        const h00 = slice[base];
        const h10 = slice[base + 1];
        const h01 = slice[base + self.n];
        const h11 = slice[base + self.n + 1];
        return (h00 * (1 - tx) + h10 * tx) * (1 - tz) + (h01 * (1 - tx) + h11 * tx) * tz;
    }

    fn at(self: *const HeightGrid, x: f32, z: f32) f32 {
        return self.sample(self.h, x, z);
    }

    fn density(self: *const HeightGrid, x: f32, z: f32) f32 {
        return self.sample(self.dens, x, z);
    }

    /// Upward component of the normal (1 flat, 0 vertical) from central differences.
    fn normalY(self: *const HeightGrid, x: f32, z: f32) f32 {
        const d = 1.5;
        const gx = (self.at(x + d, z) - self.at(x - d, z)) / (2 * d);
        const gz = (self.at(x, z + d) - self.at(x, z - d)) / (2 * d);
        return 1.0 / @sqrt(1.0 + gx * gx + gz * gz);
    }
};

fn rand01(x: i32, z: i32, salt: u32) f32 {
    var hasher = std.hash.Wyhash.init(salt);
    hasher.update(std.mem.asBytes(&x));
    hasher.update(std.mem.asBytes(&z));
    const v = hasher.final();
    return @as(f32, @floatFromInt(v & 0xFFFFFF)) / 16777216.0;
}

fn blocked(edits: []const dcw.Edit, x: f32, z: f32) bool {
    for (edits) |e| {
        const dx = x - e.x;
        const dz = z - e.z;
        const r = e.r + 1.0;
        if (dx * dx + dz * dz < r * r) return true;
    }
    return false;
}

/// Dense-clump lattice: 1.3 m cells, jittered centres, radius 1.0-2.1 m. The builder and its
/// tests share these so "a clump centre" means one thing everywhere.
pub const CLUMP_STEP: f32 = 1.30;
pub const CLUMP_RADIUS_MIN: f32 = 1.00;
pub const CLUMP_RADIUS_MAX: f32 = 2.10;

/// World-anchored centre of the candidate clump in lattice cell (ix, iz). The acceptance gates
/// (density, slope, pebbles) are applied by the builder, not here.
pub fn clumpCentre(ix: i32, iz: i32) [2]f32 {
    const xc = (@as(f32, @floatFromInt(ix)) + 0.5) * CLUMP_STEP;
    const zc = (@as(f32, @floatFromInt(iz)) + 0.5) * CLUMP_STEP;
    return .{
        xc + (rand01(ix, iz, 0xC102) - 0.5) * CLUMP_STEP * 0.55,
        zc + (rand01(ix, iz, 0xC103) - 0.5) * CLUMP_STEP * 0.55,
    };
}


/// Blades for one 32 m partition. Same world lattice, same hashes and the same 2 m height
/// lattice values as the whole-patch build, because the local grid is anchored on the global
/// 2 m grid; the 8 m halo covers the normal sampling and the blades a tuft spills outside.
///
/// `blockers` is the patch's prop index. When present, a tuft whose centre falls inside a prop
/// footprint is dropped whole: the tuft is 1-2 m wide, so testing each blade would cost a query
/// per blade and would only thin the tuft instead of removing the tuft the player sees growing out
/// of the rock. Null keeps the pre-index behaviour for tests and for call sites with no props yet.
pub fn buildBladesCell(
    alloc: std.mem.Allocator,
    edits: []const dcw.Edit,
    cell_cx: i32,
    cell_cz: i32,
    out: *std.ArrayList(Blade),
    blockers: ?*const BlockerIndex,
) !void {
    const HALO: f32 = 8.0;
    const N: usize = 25; // 48 m at 2 m: the 32 m cell plus an 8 m halo each side
    var h_store: [N * N]f32 = undefined;
    var d_store: [N * N]f32 = undefined;
    const min_x = @as(f32, @floatFromInt(cell_cx)) * CELL_M - HALO;
    const min_z = @as(f32, @floatFromInt(cell_cz)) * CELL_M - HALO;
    var grid = HeightGrid{ .h = &h_store, .dens = &d_store, .n = N, .min_x = min_x, .min_z = min_z };
    for (0..N) |iz| {
        for (0..N) |ix| {
            const x = min_x + @as(f32, @floatFromInt(ix)) * GRID_STEP;
            const z = min_z + @as(f32, @floatFromInt(iz)) * GRID_STEP;
            h_store[iz * N + ix] = dcw.heightAt(x, z);
            d_store[iz * N + ix] = noise.fbm2(9001, x * 0.03, z * 0.03, 3, 2.0, 0.5);
        }
    }

    // Grass and flowers: one world-anchored lattice. The step never changes with the patch
    // centre, so a given world cell always produces the same jitter; only the acceptance
    // probability fades with distance from the patch centre. This is what keeps blades static
    // while the streaming patch moves underneath them.
    {
        const step: f32 = 0.25;
        const cell_lo_x = @as(f32, @floatFromInt(cell_cx)) * CELL_M;
        const cell_hi_x = cell_lo_x + CELL_M;
        const cell_lo_z = @as(f32, @floatFromInt(cell_cz)) * CELL_M;
        const cell_hi_z = cell_lo_z + CELL_M;
        const ix0: i32 = @intFromFloat(@floor(cell_lo_x / step));
        const ix1: i32 = @intFromFloat(@ceil(cell_hi_x / step));
        const iz0: i32 = @intFromFloat(@floor(cell_lo_z / step));
        const iz1: i32 = @intFromFloat(@ceil(cell_hi_z / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            const z = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const x = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                if (x < cell_lo_x or x >= cell_hi_x or z < cell_lo_z or z >= cell_hi_z) continue;
                // Sparse base cover; the clump layer below supplies the dense patches. A little
                // more base cover keeps the meadow from showing bald ground between tufts.
                if (rand01(ix, iz, 0x6A55) > 0.12) continue;

                const jx = (rand01(ix, iz, 0x51ED) - 0.5) * step * 0.9;
                const jz = (rand01(ix, iz, 0x9E37) - 0.5) * step * 0.9;
                const px = x + jx;
                const pz = z + jz;
                if (blocked(edits, px, pz)) continue;
                const micro = microdetail.height(px, pz);
                const mg = microdetail.gradient(px, pz);
                if (@abs(mg[0]) + @abs(mg[1]) > 1.35) continue;
                if (microdetail.pebbleMask(px, pz) > 0.62) continue;
                const h_grid = grid.at(px, pz);
                if (h_grid < dcw.SEA_LEVEL + 0.35) continue;
                if (h_grid > 66.0) continue; // below the 10.8 snow line, so blades do not poke through snow
                const ny = grid.normalY(px, pz);
                if (ny < 0.70) continue;
                const density = grid.density(px, pz);
                if (density < -0.45) continue;

                const flower = rand01(ix, iz, 0xF10A) < 0.02 and ny > 0.82;
                const tint = rand01(ix, iz, 0x1234);
                const h = dcw.heightAt(px, pz) + micro;
                // A lone blade is its own clump: test the blade's own base, which is exact and
                // cheap (one query per accepted blade out of the 0.25 m lattice).
                if (insideProp(blockers, px, pz, h)) continue;
                try out.append(alloc, .{
                    .pos = .{ px, h - 0.02, pz },
                    .yaw = rand01(ix, iz, 0xA5A5) * std.math.tau,
                    .scale = 0.55 + 0.85 * tint,
                    .tint = tint,
                    .kind = if (flower) 1 else 0,
                });
            }
        }
    }

    // Dense grass clumps. The base lattice above is deliberately sparse; this layer places
    // overlapping tufts on a coarse world grid so the meadow reads as patches rather than a
    // uniform carpet. Every clump centre, its radius and every blade offset are hashed from the
    // world cell, so the patches stay put when the streaming patch moves.
    {
        const clump_step: f32 = CLUMP_STEP;
        const cell_lo_x = @as(f32, @floatFromInt(cell_cx)) * CELL_M;
        const cell_hi_x = cell_lo_x + CELL_M;
        const cell_lo_z = @as(f32, @floatFromInt(cell_cz)) * CELL_M;
        const cell_hi_z = cell_lo_z + CELL_M;
        const ix0: i32 = @intFromFloat(@floor(cell_lo_x / clump_step));
        const ix1: i32 = @intFromFloat(@ceil(cell_hi_x / clump_step));
        const iz0: i32 = @intFromFloat(@floor(cell_lo_z / clump_step));
        const iz1: i32 = @intFromFloat(@ceil(cell_hi_z / clump_step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            const zc = (@as(f32, @floatFromInt(iz)) + 0.5) * clump_step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const xc = (@as(f32, @floatFromInt(ix)) + 0.5) * clump_step;
                if (xc < cell_lo_x or xc >= cell_hi_x or zc < cell_lo_z or zc >= cell_hi_z) continue;

                // Broad density selects whole regions; the fine noise breaks their edges so the
                // patches do not look like stamped circles.
                const broad = grid.density(xc, zc) * 0.65 + noise.fbm2(9301, xc * 0.22, zc * 0.22, 2, 2.0, 0.5) * 0.35;
                const t = std.math.clamp((broad + 0.30) / 0.60, 0, 1);
                // Cover most cells; the density field still makes soft patches, but the meadow
                // should read as continuous grass rather than isolated tufts.
                const clump_prob = 0.55 + 0.40 * t;
                if (rand01(ix, iz, 0xC101) > clump_prob) continue;

                const c = clumpCentre(ix, iz);
                const cx = c[0];
                const cz = c[1];
                // Terrain gates once per tuft, not once per blade: all blades in a clump share
                // the same slope/density regime, and the exact Y is still sampled per blade.
                const ch = grid.at(cx, cz);
                if (ch < dcw.SEA_LEVEL + 0.35 or ch > 66.0) continue;
                const cny = grid.normalY(cx, cz);
                if (cny < 0.70) continue;
                if (grid.density(cx, cz) < -0.45) continue;
                const clump_radius = CLUMP_RADIUS_MIN + (CLUMP_RADIUS_MAX - CLUMP_RADIUS_MIN) * rand01(ix, iz, 0xC104);
                // Micro-height is sampled once per tuft: the 2.7M blade budget cannot afford four
                // trig evaluations per blade, and blades within a 1-2 m tuft share the same bump.
                const clump_micro = microdetail.height(cx, cz);
                if (microdetail.pebbleMask(cx, cz) > 0.55) continue;
                // Prop reject, once per tuft, at the tuft centre. The `ch` argument is the tuft's
                // ground: a blade whose base is above a low rock's top is beside it, not inside it.
                if (insideProp(blockers, cx, cz, ch)) continue;
                // More tufts, fewer blades per tuft: spreads the 10x budget across the meadow so
                // there are no large bald patches between clumps.
                const count: usize = 143 + @as(usize, @intFromFloat(rand01(ix, iz, 0xC105) * 230.0));

                var k: usize = 0;
                while (k < count) : (k += 1) {
                    const a = rand01(ix, iz, 0xC200 + @as(u32, @intCast(k))) * std.math.tau;
                    const rr = @sqrt(rand01(ix, iz, 0xC400 + @as(u32, @intCast(k)))) * clump_radius;
                    const px = cx + @cos(a) * rr;
                    const pz = cz + @sin(a) * rr;
                    if (blocked(edits, px, pz)) continue;
                    const h = dcw.heightAt(px, pz) + clump_micro;
                    if (h < dcw.SEA_LEVEL + 0.35 or h > 66.0) continue;
                    // Exact per-blade reject: a tuft straddling a rock has its centre outside the
                    // footprint, so the tuft test above lets it through and its blades cross the
                    // surface. One hash query per blade; the build is off-frame.
                    if (insideProp(blockers, px, pz, h)) continue;

                    const flower = rand01(ix, iz, 0xC600 + @as(u32, @intCast(k))) < 0.04 and cny > 0.82;
                    const tint = rand01(ix, iz, 0xC800 + @as(u32, @intCast(k)));
                    try out.append(alloc, .{
                        .pos = .{ px, h - 0.02, pz },
                        .yaw = rand01(ix, iz, 0xCA00 + @as(u32, @intCast(k))) * std.math.tau,
                        .scale = 0.55 + 0.85 * tint,
                        .tint = tint,
                        .kind = if (flower) 1 else 0,
                    });
                }
            }
        }
    }

    // Low woody plants: small bushes and ferns are represented as tight tufts of wider or
    // narrower blades. They share the grass instance stream and world-cell hashing, so they stay
    // put across streaming and need no extra draw call or asset.
    {
        const step: f32 = 7.0;
        const cell_lo_x = @as(f32, @floatFromInt(cell_cx)) * CELL_M;
        const cell_hi_x = cell_lo_x + CELL_M;
        const cell_lo_z = @as(f32, @floatFromInt(cell_cz)) * CELL_M;
        const cell_hi_z = cell_lo_z + CELL_M;
        const ix0: i32 = @intFromFloat(@floor(cell_lo_x / step));
        const ix1: i32 = @intFromFloat(@ceil(cell_hi_x / step));
        const iz0: i32 = @intFromFloat(@floor(cell_lo_z / step));
        const iz1: i32 = @intFromFloat(@ceil(cell_hi_z / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            const zc = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const xc = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                if (xc < cell_lo_x or xc >= cell_hi_x or zc < cell_lo_z or zc >= cell_hi_z) continue;
                if (rand01(ix, iz, 0xB001) > 0.22) continue;
                const cx = xc + (rand01(ix, iz, 0xB002) - 0.5) * step * 0.7;
                const cz = zc + (rand01(ix, iz, 0xB003) - 0.5) * step * 0.7;
                const ch = grid.at(cx, cz);
                if (ch < dcw.SEA_LEVEL + 0.6 or ch > 64.0) continue;
                if (grid.normalY(cx, cz) < 0.65) continue;
                if (grid.density(cx, cz) < -0.4) continue;
                if (insideProp(blockers, cx, cz, ch)) continue;
                const count: usize = 26 + @as(usize, @intFromFloat(rand01(ix, iz, 0xB004) * 14.0));
                var k: usize = 0;
                while (k < count) : (k += 1) {
                    const a = rand01(ix, iz, 0xB100 + @as(u32, @intCast(k))) * std.math.tau;
                    const rr = @sqrt(rand01(ix, iz, 0xB200 + @as(u32, @intCast(k)))) * 1.05;
                    const px = cx + @cos(a) * rr;
                    const pz = cz + @sin(a) * rr;
                    if (blocked(edits, px, pz)) continue;
                    const h = dcw.heightAt(px, pz);
                    if (h < dcw.SEA_LEVEL + 0.35 or h > 66.0) continue;
                    if (insideProp(blockers, px, pz, h)) continue; // exact per-blade reject
                    const tint = rand01(ix, iz, 0xB300 + @as(u32, @intCast(k)));
                    try out.append(alloc, .{
                        .pos = .{ px, h - 0.05, pz },
                        .yaw = rand01(ix, iz, 0xB400 + @as(u32, @intCast(k))) * std.math.tau,
                        .scale = 0.85 + 0.65 * tint,
                        .tint = tint,
                        .kind = 2,
                    });
                }
            }
        }
    }

    // Ferns and taller weeds: a second, smaller tuft family with narrow blades and a different
    // colour range. Same mechanism, different distribution and scale.
    {
        const step: f32 = 4.5;
        const cell_lo_x = @as(f32, @floatFromInt(cell_cx)) * CELL_M;
        const cell_hi_x = cell_lo_x + CELL_M;
        const cell_lo_z = @as(f32, @floatFromInt(cell_cz)) * CELL_M;
        const cell_hi_z = cell_lo_z + CELL_M;
        const ix0: i32 = @intFromFloat(@floor(cell_lo_x / step));
        const ix1: i32 = @intFromFloat(@ceil(cell_hi_x / step));
        const iz0: i32 = @intFromFloat(@floor(cell_lo_z / step));
        const iz1: i32 = @intFromFloat(@ceil(cell_hi_z / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            const zc = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const xc = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                if (xc < cell_lo_x or xc >= cell_hi_x or zc < cell_lo_z or zc >= cell_hi_z) continue;
                if (rand01(ix, iz, 0xF001) > 0.24) continue;
                const cx = xc + (rand01(ix, iz, 0xF002) - 0.5) * step * 0.7;
                const cz = zc + (rand01(ix, iz, 0xF003) - 0.5) * step * 0.7;
                const ch = grid.at(cx, cz);
                if (ch < dcw.SEA_LEVEL + 0.5 or ch > 64.0) continue;
                if (grid.normalY(cx, cz) < 0.68) continue;
                if (grid.density(cx, cz) < -0.35) continue;
                if (insideProp(blockers, cx, cz, ch)) continue;
                const count: usize = 8 + @as(usize, @intFromFloat(rand01(ix, iz, 0xF004) * 9.0));
                var k: usize = 0;
                while (k < count) : (k += 1) {
                    const a = rand01(ix, iz, 0xF100 + @as(u32, @intCast(k))) * std.math.tau;
                    const rr = @sqrt(rand01(ix, iz, 0xF200 + @as(u32, @intCast(k)))) * 0.85;
                    const px = cx + @cos(a) * rr;
                    const pz = cz + @sin(a) * rr;
                    if (blocked(edits, px, pz)) continue;
                    const h = dcw.heightAt(px, pz);
                    if (h < dcw.SEA_LEVEL + 0.35 or h > 66.0) continue;
                    if (insideProp(blockers, px, pz, h)) continue; // exact per-blade reject
                    const tint = rand01(ix, iz, 0xF300 + @as(u32, @intCast(k)));
                    try out.append(alloc, .{
                        .pos = .{ px, h - 0.05, pz },
                        .yaw = rand01(ix, iz, 0xF400 + @as(u32, @intCast(k))) * std.math.tau,
                        .scale = 0.70 + 0.55 * tint,
                        .tint = tint,
                        .kind = 3,
                    });
                }
            }
        }
    }

}

/// True when a partition carries blades. A cell is kept when any part of it is inside
/// `ACTIVE_RADIUS`, not only its centre: the centre test left a ragged gap of up to half a cell
/// diagonal inside the radius that the shader's fade could not hide (ADR 0045). The whole-patch
/// build and the stream must agree on this set or their blade sums differ.
pub fn cellHasBlades(cell_cx: i32, cell_cz: i32, center_x: f32, center_z: f32) bool {
    const cell_x = (@as(f32, @floatFromInt(cell_cx)) + 0.5) * CELL_M;
    const cell_z = (@as(f32, @floatFromInt(cell_cz)) + 0.5) * CELL_M;
    const dx = cell_x - center_x;
    const dz = cell_z - center_z;
    const reach = ACTIVE_RADIUS + CELL_M * 0.5 * std.math.sqrt2;
    return dx * dx + dz * dz <= reach * reach;
}

/// Full patch build: props plus every blade partition, concatenated in cell order. The startup
/// path and the scatter tests use this; the running app streams the partitions instead.
pub fn build(
    alloc: std.mem.Allocator,
    edits: []const dcw.Edit,
    min_x: f32,
    min_z: f32,
    size: f32,
) !Scatter {
    var out = try buildProps(alloc, edits, min_x, min_z, size);
    errdefer out.deinit(alloc);
    // One blocker index for the whole patch, built from the props that were just placed (never
    // re-derived): every partition below tests the same prop footprints the renderer draws.
    var blockers = try BlockerIndex.init(alloc, out.trees.items, out.bushes.items, out.rocks.items);
    defer blockers.deinit(alloc);
    const center_x = min_x + size * 0.5;
    const center_z = min_z + size * 0.5;
    // Blades come from 32 m partitions, concatenated in cell order. Each partition builds its own
    // local height lattice, so the whole-patch build and the streamed build produce the same
    // instances: the lattice points fall on the same absolute 2 m grid.
    {
        const cells: i32 = @intFromFloat(size / CELL_M);
        const base_cx: i32 = @intFromFloat(@floor(min_x / CELL_M));
        const base_cz: i32 = @intFromFloat(@floor(min_z / CELL_M));
        var cz: i32 = 0;
        while (cz < cells) : (cz += 1) {
            var cx: i32 = 0;
            while (cx < cells) : (cx += 1) {
                const wcx = base_cx + cx;
                const wcz = base_cz + cz;
                if (!cellHasBlades(wcx, wcz, center_x, center_z)) continue;
                try buildBladesCell(alloc, edits, wcx, wcz, &out.blades, &blockers);
            }
        }
    }

    return out;
}

/// Props only (trees, bushes, rocks, snow, shore) for the patch whose south-west corner is
/// `(min_x, min_z)` and whose side is `size` (normally 256 m). Blades come from `buildBladesCell`;
/// the app streams those per 32 m partition, this stays a whole-patch build because it is cheap.
/// Props must lie on the terrain that is actually drawn. The scatter loops run over world-anchored
/// lattices and radius gates, so the outermost accepted cell can sit metres outside the patch rect -
/// with no terrain under it, it floats against the sky (that is what a band of rocks above a ridge
/// turned out to be). Clip rather than trust the loops.
fn clipToRect(list: *std.ArrayList(Prop), min_x: f32, min_z: f32, max_x: f32, max_z: f32) void {
    var w: usize = 0;
    for (list.items) |p| {
        if (p.pos[0] < min_x or p.pos[0] > max_x or p.pos[2] < min_z or p.pos[2] > max_z) continue;
        list.items[w] = p;
        w += 1;
    }
    list.shrinkRetainingCapacity(w);
}

pub fn buildProps(
    alloc: std.mem.Allocator,
    edits: []const dcw.Edit,
    min_x: f32,
    min_z: f32,
    size: f32,
) !Scatter {
    var h_store: [GRID_N * GRID_N]f32 = undefined;
    var d_store: [GRID_N * GRID_N]f32 = undefined;
    var grid = HeightGrid{ .h = &h_store, .dens = &d_store, .n = GRID_N, .min_x = min_x, .min_z = min_z };
    for (0..GRID_N) |iz| {
        for (0..GRID_N) |ix| {
            const x = min_x + @as(f32, @floatFromInt(ix)) * GRID_STEP;
            const z = min_z + @as(f32, @floatFromInt(iz)) * GRID_STEP;
            h_store[iz * GRID_N + ix] = dcw.heightAt(x, z);
            d_store[iz * GRID_N + ix] = noise.fbm2(9001, x * 0.03, z * 0.03, 3, 2.0, 0.5);
        }
    }

    var out = Scatter{};
    errdefer out.deinit(alloc);

    // The prop bush layer is radius-gated around the patch centre like the blades are.
    const center_x = min_x + size * 0.5;
    const center_z = min_z + size * 0.5;

    // Small bushes: a distinct rounded prop asset rather than another grass tuft. The cells are
    // coarse and sparse so they read as occasional shrubs, not a second ground cover.
    {
        const radius: f32 = 95.0;
        const step: f32 = 10.0;
        const ix0: i32 = @intFromFloat(@floor((center_x - radius) / step));
        const ix1: i32 = @intFromFloat(@ceil((center_x + radius) / step));
        const iz0: i32 = @intFromFloat(@floor((center_z - radius) / step));
        const iz1: i32 = @intFromFloat(@ceil((center_z + radius) / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            const z = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const x = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                const dx = x - center_x;
                const dz = z - center_z;
                if (dx * dx + dz * dz > radius * radius) continue;
                if (rand01(ix, iz, 0x5B01) > 0.28) continue;
                const px = x + (rand01(ix, iz, 0x5B02) - 0.5) * step * 0.7;
                const pz = z + (rand01(ix, iz, 0x5B03) - 0.5) * step * 0.7;
                if (blocked(edits, px, pz)) continue;
                const h = dcw.heightAt(px, pz);
                if (h < dcw.SEA_LEVEL + 0.8 or h > 64.0) continue;
                const ny = grid.normalY(px, pz);
                if (ny < 0.72) continue;
                if (grid.density(px, pz) < -0.35) continue;
                const tint = rand01(ix, iz, 0x5B04);
                try out.bushes.append(alloc, .{
                    .pos = .{ px, h - 0.10, pz },
                    .yaw = rand01(ix, iz, 0x5B05) * std.math.tau,
                    .scale = 0.55 + 0.75 * tint,
                    .tint = tint,
                });
            }
        }
    }

    // Trees: gentle slopes below the treeline, clustered, with a 4 m footprint.
    {
        // 4 m candidates with 3 m spacing (was 8 m / 4 m): the phase-12 milestone asks for 1,000
        // visible tree instances in one pose and the old grid topped out at 193 per patch (ADR 0046).
        const step: f32 = 4.0;
        const ix0: i32 = @intFromFloat(@floor(min_x / step));
        const ix1: i32 = @intFromFloat(@floor((min_x + size - 0.001) / step));
        const iz0: i32 = @intFromFloat(@floor(min_z / step));
        const iz1: i32 = @intFromFloat(@floor((min_z + size - 0.001) / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            const z = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const x = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                const px = x + (rand01(ix, iz, 0x7EE1) - 0.5) * step * 0.8;
                const pz = z + (rand01(ix, iz, 0x7EE2) - 0.5) * step * 0.8;
                if (blocked(edits, px, pz)) continue;
                const h_grid = grid.at(px, pz);
                if (h_grid < dcw.SEA_LEVEL + 1.0 or h_grid > 84.0) continue; // treeline, plus krummholz
                // Above the old 66 m treeline the trees thin out and shrink into wind-clipped
                // krummholz, which is what gives a mountain foot its scale. Purely a function of
                // height, so the usual neighbour rule keeps it world-anchored.
                const alpine = std.math.clamp((h_grid - 66.0) / 18.0, 0.0, 1.0);
                const ny = grid.normalY(px, pz);
                if (ny < 0.86) continue;
                const density = noise.fbm2(9101, px * 0.018, pz * 0.018, 3, 2.0, 0.5);
                if (density < 0.02 - alpine * 0.22) continue;
                if (rand01(ix, iz, 0x7EE6) < alpine * 0.55) continue;
                if (rand01(ix, iz, 0x7EE3) > 0.9) continue;
                // Spacing without patch-order dependence: compare against the eight neighbouring
                // CANDIDATES in absolute world space, each filtered by the same rules and ranked by
                // its own hash. Rejecting against `out.trees` instead made a tree's fate depend on
                // which patch happened to scan it first, which broke world anchoring (and the test
                // caught it once the grid got fine enough for the spacing rule to bite).
                const my_rank = rand01(ix, iz, 0x7EE9);
                var beaten = false;
                var nz_off: i32 = -1;
                while (nz_off <= 1 and !beaten) : (nz_off += 1) {
                    var nx_off: i32 = -1;
                    while (nx_off <= 1) : (nx_off += 1) {
                        if (nx_off == 0 and nz_off == 0) continue;
                        const nx = ix + nx_off;
                        const nzz = iz + nz_off;
                        const npx = (@as(f32, @floatFromInt(nx)) + 0.5) * step + (rand01(nx, nzz, 0x7EE1) - 0.5) * step * 0.8;
                        const npz = (@as(f32, @floatFromInt(nzz)) + 0.5) * step + (rand01(nx, nzz, 0x7EE2) - 0.5) * step * 0.8;
                        if (blocked(edits, npx, npz)) continue;
                        const nh = grid.at(npx, npz);
                        if (nh < dcw.SEA_LEVEL + 1.0 or nh > 84.0) continue;
                        if (grid.normalY(npx, npz) < 0.86) continue;
                        const n_alpine = std.math.clamp((nh - 66.0) / 18.0, 0.0, 1.0);
                        if (noise.fbm2(9101, npx * 0.018, npz * 0.018, 3, 2.0, 0.5) < 0.02 - n_alpine * 0.22) continue;
                        if (rand01(nx, nzz, 0x7EE3) > 0.9) continue;
                        if (rand01(nx, nzz, 0x7EE6) < n_alpine * 0.55) continue;
                        if (rand01(nx, nzz, 0x7EE9) <= my_rank) continue;
                        const ndx = npx - px;
                        const ndz = npz - pz;
                        if (ndx * ndx + ndz * ndz < 6.25) {
                            beaten = true;
                            break;
                        }
                    }
                }
                if (beaten) continue;
                const tint = rand01(ix, iz, 0x7EE4);
                const h = dcw.heightAt(px, pz);
                try out.trees.append(alloc, .{
                    .pos = .{ px, h - 0.1, pz },
                    .yaw = rand01(ix, iz, 0x7EE5) * std.math.tau,
                    .scale = (0.75 + 0.55 * tint) * (1.0 - alpine * 0.55),
                    .tint = tint,
                });
            }
        }
    }

    // Talus: an extra, denser rock pass on the steep ground between the treeline and the snow, where
    // a mountain foot otherwise has nothing at all. Small stones, so they read as scree rather than
    // as landmarks, and gated on slope so they collect below the faces instead of on them.
    {
        const step: f32 = 3.5;
        const ix0: i32 = @intFromFloat(@floor(min_x / step));
        const ix1: i32 = @intFromFloat(@floor((min_x + size - 0.001) / step));
        const iz0: i32 = @intFromFloat(@floor(min_z / step));
        const iz1: i32 = @intFromFloat(@floor((min_z + size - 0.001) / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            const z = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const x = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                const px = x + (rand01(ix, iz, 0x7A01) - 0.5) * step * 0.9;
                const pz = z + (rand01(ix, iz, 0x7A02) - 0.5) * step * 0.9;
                if (blocked(edits, px, pz)) continue;
                const h_grid = grid.at(px, pz);
                if (h_grid < 62.0 or h_grid > 96.0) continue;
                const ny = grid.normalY(px, pz);
                // Only where the ground is steep enough to shed scree, and broken into fields.
                if (ny > 0.93) continue;
                if (!inRockCluster(px, pz, 0.22)) continue;
                if (rand01(ix, iz, 0x7A03) > 0.14) continue;
                const tint = rand01(ix, iz, 0x7A04);
                const scale = 0.18 + 0.42 * tint;
                const h = dcw.heightAt(px, pz) + microdetail.height(px, pz);
                try out.rocks.append(alloc, .{
                    .pos = .{ px, h - ROCK_SINK * ROCK_HEIGHT * scale, pz },
                    .yaw = rand01(ix, iz, 0x7A05) * std.math.tau,
                    .scale = scale,
                    .tint = tint,
                });
            }
        }
    }

    // Rocks: scree on steeper ground, a few boulders elsewhere.
    {
        const step: f32 = 6.0;
        const ix0: i32 = @intFromFloat(@floor(min_x / step));
        const ix1: i32 = @intFromFloat(@floor((min_x + size - 0.001) / step));
        const iz0: i32 = @intFromFloat(@floor(min_z / step));
        const iz1: i32 = @intFromFloat(@floor((min_z + size - 0.001) / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            const z = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const x = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                const px = x + (rand01(ix, iz, 0x0CC1) - 0.5) * step * 0.9;
                const pz = z + (rand01(ix, iz, 0x0CC2) - 0.5) * step * 0.9;
                if (blocked(edits, px, pz)) continue;
                const h_grid = grid.at(px, pz);
                if (h_grid < dcw.SEA_LEVEL - 0.2) continue;
                const ny = grid.normalY(px, pz);
                const steep = ny < 0.80;
                // Natural scatter: uniform random sprinkles clump and leaves gaps, so stones are
                // gated by a low-frequency cluster field instead - a sparse set of patch centres,
                // each with its own radius, and nothing between them (the "density map" pattern from
                // the scatter literature). Steep ground keeps more of them (scree).
                if (!inRockCluster(px, pz, 0.40)) continue;
                if (!steep and rand01(ix, iz, 0x0CC3) > 0.02) continue;
                if (rand01(ix, iz, 0x0CC4) > 0.20) continue;
                const tint = rand01(ix, iz, 0x0CC5);
                const scale = 0.35 + 1.1 * tint;
                const h = dcw.heightAt(px, pz) + microdetail.height(px, pz);
                try out.rocks.append(alloc, .{
                    .pos = .{ px, h - ROCK_SINK * ROCK_HEIGHT * scale, pz },
                    .yaw = rand01(ix, iz, 0x0CC6) * std.math.tau,
                    .scale = scale,
                    .tint = tint,
                });
            }
        }
    }


    // Lone boulders. Rare and deliberately far apart: at most one per 52 m cell, and a cell is
    // skipped entirely if any neighbour already carries one, so two of them are never closer than
    // roughly 20 m. They are 2-3.5 m across, i.e. big enough to walk around, which is why the
    // spacing matters - a pair of them reads as a wall, a single one reads as a landmark.
    {
        const step: f32 = 52.0;
        const ix0: i32 = @intFromFloat(@floor(min_x / step));
        const ix1: i32 = @intFromFloat(@floor((min_x + size - 0.001) / step));
        const iz0: i32 = @intFromFloat(@floor(min_z / step));
        const iz1: i32 = @intFromFloat(@floor((min_z + size - 0.001) / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const keep_p = 0.28;
                if (rand01(ix, iz, 0x0F01) > keep_p) continue;
                // Reject if a neighbouring cell keeps one too: this is what enforces the spacing.
                var nz: i32 = -1;
                var crowded = false;
                while (nz <= 1) : (nz += 1) {
                    var nx: i32 = -1;
                    while (nx <= 1) : (nx += 1) {
                        if (nx == 0 and nz == 0) continue;
                        const ax = ix + nx;
                        const az = iz + nz;
                        if (rand01(ax, az, 0x0F01) <= keep_p) {
                            // Tie-break on position so the choice is order-independent.
                            const a = rand01(ax, az, 0x0F02);
                            const b = rand01(ix, iz, 0x0F02);
                            if (a < b or (a == b and (az < iz or (az == iz and ax < ix)))) crowded = true;
                        }
                    }
                }
                if (crowded) continue;
                const x = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                const z = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
                const px = x + (rand01(ix, iz, 0x0F03) - 0.5) * step * 0.45;
                const pz = z + (rand01(ix, iz, 0x0F04) - 0.5) * step * 0.45;
                if (blocked(edits, px, pz)) continue;
                const h_grid = grid.at(px, pz);
                if (h_grid < dcw.SEA_LEVEL + 0.4) continue;
                const ny = grid.normalY(px, pz);
                if (ny < 0.72) continue;
                const tint = rand01(ix, iz, 0x0F05);
                const scale = 2.0 + 1.5 * tint;
                const h = dcw.heightAt(px, pz) + microdetail.height(px, pz);
                try out.rocks.append(alloc, .{
                    .pos = .{ px, h - ROCK_SINK * ROCK_HEIGHT * scale, pz },
                    .yaw = rand01(ix, iz, 0x0F06) * std.math.tau,
                    .scale = scale,
                    .tint = tint,
                });
            }
        }
    }

    // Loose pebbles: a fine layer of small stones that catches the light between grass tufts.
    // This is deliberately separate from the boulder pass: the stones are 5-15 cm and do not
    // affect the grass scatter or the terrain collider.
    {
        const step: f32 = 2.20;
        const ix0: i32 = @intFromFloat(@floor(min_x / step));
        const ix1: i32 = @intFromFloat(@floor((min_x + size - 0.001) / step));
        const iz0: i32 = @intFromFloat(@floor(min_z / step));
        const iz1: i32 = @intFromFloat(@floor((min_z + size - 0.001) / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            const z = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const x = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                const px = x + (rand01(ix, iz, 0x0DD1) - 0.5) * step * 0.85;
                const pz = z + (rand01(ix, iz, 0x0DD2) - 0.5) * step * 0.85;
                if (blocked(edits, px, pz)) continue;
                // Same cluster gate as the boulders: pebbles belong in patches, not spread evenly.
                if (!inRockCluster(px, pz, 0.0)) continue;
                if (rand01(ix, iz, 0x0DD3) > 0.12) continue;
                const h = dcw.heightAt(px, pz) + microdetail.height(px, pz);
                if (h < dcw.SEA_LEVEL + 0.10) continue;
                const ny = grid.normalY(px, pz);
                if (ny < 0.62) continue;
                const tint = rand01(ix, iz, 0x0DD4);
                const scale = 0.070 + 0.170 * tint;
                try out.rocks.append(alloc, .{
                    .pos = .{ px, h - ROCK_SINK * ROCK_HEIGHT * scale, pz },
                    .yaw = rand01(ix, iz, 0x0DD5) * std.math.tau,
                    .scale = scale,
                    .tint = tint,
                });
            }
        }
    }

    // Snow clumps and ice shards: only on the high, up-facing part of the snow cap. The local
    // snow line carries the same low-frequency warp as the shader, so the props start where the
    // white surface starts rather than on a hard altitude contour.
    {
        const step: f32 = 3.0;
        const ix0: i32 = @intFromFloat(@floor(min_x / step));
        const ix1: i32 = @intFromFloat(@floor((min_x + size - 0.001) / step));
        const iz0: i32 = @intFromFloat(@floor(min_z / step));
        const iz1: i32 = @intFromFloat(@floor((min_z + size - 0.001) / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            if (out.snow.items.len >= 1100) break;
            const z = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const x = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                const px = x + (rand01(ix, iz, 0x5A01) - 0.5) * step * 0.9;
                const pz = z + (rand01(ix, iz, 0x5A02) - 0.5) * step * 0.9;
                if (blocked(edits, px, pz)) continue;
                if (rand01(ix, iz, 0x5A03) > 0.55) continue;
                const h = dcw.heightAt(px, pz);
                const warp = noise.fbm2(9109, px * 0.055, pz * 0.055, 2, 2.0, 0.5);
                const snow_h = 68.0 + (warp - 0.5) * 2.0;
                if (h < snow_h + 0.4) continue;
                const ny = grid.normalY(px, pz);
                if (ny < 0.80) continue;
                const tint = rand01(ix, iz, 0x5A04);
                try out.snow.append(alloc, .{
                    .pos = .{ px, h - 0.05, pz },
                    .yaw = rand01(ix, iz, 0x5A05) * std.math.tau,
                    .scale = 0.35 + 0.65 * tint,
                    .tint = tint,
                });
            }
        }
    }

    // Shore detail: pebbles, reeds and driftwood in the mud band. The waterline itself gets the
    // densest reeds; the band tapers into the bare mud. Reusing the same deterministic cell hashes
    // keeps the band stable across rebuilds.
    {
        const step: f32 = 2.6;
        const ix0: i32 = @intFromFloat(@floor(min_x / step));
        const ix1: i32 = @intFromFloat(@floor((min_x + size - 0.001) / step));
        const iz0: i32 = @intFromFloat(@floor(min_z / step));
        const iz1: i32 = @intFromFloat(@floor((min_z + size - 0.001) / step));
        var iz = iz0;
        while (iz <= iz1) : (iz += 1) {
            if (out.shore.items.len >= 700) break;
            const z = (@as(f32, @floatFromInt(iz)) + 0.5) * step;
            var ix = ix0;
            while (ix <= ix1) : (ix += 1) {
                const x = (@as(f32, @floatFromInt(ix)) + 0.5) * step;
                const px = x + (rand01(ix, iz, 0x5B01) - 0.5) * step * 0.9;
                const pz = z + (rand01(ix, iz, 0x5B02) - 0.5) * step * 0.9;
                if (blocked(edits, px, pz)) continue;
                if (rand01(ix, iz, 0x5B03) > 0.42) continue;
                const h = dcw.heightAt(px, pz);
                const shore_dist = @abs(h - dcw.SEA_LEVEL);
                if (shore_dist > 1.4) continue;
                const ny = grid.normalY(px, pz);
                if (ny < 0.60) continue;
                // Bias the taller reeds to the waterline; the outer mud keeps pebbles/sparse reeds.
                if (shore_dist > 0.9 and rand01(ix, iz, 0x5B04) > 0.30) continue;
                const tint = rand01(ix, iz, 0x5B05);
                try out.shore.append(alloc, .{
                    .pos = .{ px, h - 0.08, pz },
                    .yaw = rand01(ix, iz, 0x5B06) * std.math.tau,
                    .scale = 0.55 + 0.85 * tint,
                    .tint = tint,
                });
            }
        }
    }

    const max_x = min_x + size;
    const max_z = min_z + size;
    clipToRect(&out.trees, min_x, min_z, max_x, max_z);
    clipToRect(&out.bushes, min_x, min_z, max_x, max_z);
    clipToRect(&out.rocks, min_x, min_z, max_x, max_z);
    clipToRect(&out.snow, min_x, min_z, max_x, max_z);
    clipToRect(&out.shore, min_x, min_z, max_x, max_z);
    return out;
}

test "world-anchored scatter keeps overlapping foliage fixed" {
    const alloc = std.testing.allocator;
    var a = try build(alloc, &.{}, 0.0, 0.0, 256.0);
    defer a.deinit(alloc);
    var b = try build(alloc, &.{}, 32.0, 0.0, 256.0);
    defer b.deinit(alloc);

    const Props = struct {
        fn key(p: [3]f32) u64 {
            const x: u32 = @bitCast(p[0]);
            const z: u32 = @bitCast(p[2]);
            return (@as(u64, x) << 32) | @as(u64, z);
        }
        fn check(list_a: []const Prop, list_b: []const Prop, label: []const u8) !void {
            var seen = std.AutoHashMap(u64, void).init(std.testing.allocator);
            defer seen.deinit();
            for (list_a) |p| {
                if (p.pos[0] >= 64.0 and p.pos[0] < 224.0 and p.pos[2] >= 64.0 and p.pos[2] < 224.0) {
                    try seen.put(key(p.pos), {});
                }
            }
            var matched: usize = 0;
            for (list_b) |p| {
                if (p.pos[0] >= 64.0 and p.pos[0] < 224.0 and p.pos[2] >= 64.0 and p.pos[2] < 224.0) {
                    if (seen.contains(key(p.pos))) matched += 1 else return error.TestExpectedEqual;
                }
            }
            // The overlap window is fixed; the terrain change can leave a prop type with nothing
            // inside it. Determinism is only testable where there is content, so say so and move on.
            if (matched == 0) {
                var inside: usize = 0;
                for (list_b) |p| {
                    if (p.pos[0] >= 64.0 and p.pos[0] < 224.0 and p.pos[2] >= 64.0 and p.pos[2] < 224.0) inside += 1;
                }
                if (inside > 0) return error.TestExpectedEqual;
                std.debug.print("scatter {s}: no instances in the overlap, determinism not exercised\n", .{label});
                return;
            }
            std.debug.print("scatter {s}: {d} overlapping instances exact\n", .{ label, matched });
        }
        fn checkRange(list_a: []const Prop, list_b: []const Prop, label: []const u8, lo: f32, hi: f32) !void {
            var seen = std.AutoHashMap(u64, void).init(std.testing.allocator);
            defer seen.deinit();
            for (list_a) |p| {
                if (p.pos[0] >= lo and p.pos[0] < hi and p.pos[2] >= lo and p.pos[2] < hi) {
                    try seen.put(key(p.pos), {});
                }
            }
            var matched: usize = 0;
            for (list_b) |p| {
                if (p.pos[0] >= lo and p.pos[0] < hi and p.pos[2] >= lo and p.pos[2] < hi) {
                    if (seen.contains(key(p.pos))) matched += 1 else return error.TestExpectedEqual;
                }
            }
            if (matched == 0) return error.TestExpectedEqual;
            std.debug.print("scatter {s}: {d} overlapping instances exact\n", .{ label, matched });
        }
        /// The window must sit inside the active-cell set of both patches. Cells are quantised, so
        /// a cell that is active for one centre can be outside the other's 80 m radius; with the
        /// cell half-diagonal (22.6 m) and the blade spill (2.5 m), anything within 55 m of both
        /// centres is guaranteed to come from cells both builds contain.
        fn checkBlades(list_a: []const Blade, list_b: []const Blade) !void {
            var seen = std.AutoHashMap(u64, void).init(std.testing.allocator);
            defer seen.deinit();
            for (list_a) |p| {
                if (p.pos[0] >= 112.0 and p.pos[0] < 176.0 and p.pos[2] >= 112.0 and p.pos[2] < 176.0) {
                    try seen.put(key(p.pos), {});
                }
            }
            var matched: usize = 0;
            for (list_b) |p| {
                if (p.pos[0] >= 112.0 and p.pos[0] < 176.0 and p.pos[2] >= 112.0 and p.pos[2] < 176.0) {
                    if (seen.contains(key(p.pos))) {
                        matched += 1;
                    } else {
                        std.debug.print("blade B not in A at ({d:.3},{d:.3})\n", .{ p.pos[0], p.pos[2] });
                        return error.TestExpectedEqual;
                    }
                }
            }
            if (matched == 0) return error.TestExpectedEqual;
            std.debug.print("scatter blades: {d} overlapping instances exact\n", .{matched});
        }
    };

    try Props.check(a.trees.items, b.trees.items, "trees");
    try Props.checkRange(a.bushes.items, b.bushes.items, "bushes", 64.0, 192.0);
    try Props.check(a.rocks.items, b.rocks.items, "rocks");
    try Props.check(a.snow.items, b.snow.items, "snow");
    try Props.check(a.shore.items, b.shore.items, "shore");
    try Props.checkBlades(a.blades.items, b.blades.items);
}

test "blocker footprint is the prop mesh's size, and only below its top" {
    const alloc = std.testing.allocator;
    const trees = [_]Prop{.{ .pos = .{ 10.0, 20.0, 10.0 }, .yaw = 0.0, .scale = 1.0, .tint = 0.5 }};
    const bushes = [_]Prop{.{ .pos = .{ 30.0, 20.0, 10.0 }, .yaw = 0.0, .scale = 0.5, .tint = 0.5 }};
    const rocks = [_]Prop{.{ .pos = .{ 50.0, 20.0, 10.0 }, .yaw = 0.0, .scale = 1.2, .tint = 0.5 }};
    var index = try BlockerIndex.init(alloc, &trees, &bushes, &rocks);
    defer index.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), index.count());

    // Tree: the trunk silhouette (0.19 m), never the 3 m scatter spacing.
    const tree_hit = index.anyWithin(10.0, 10.0, 21.0, 0.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(BlockerKind.tree, tree_hit.kind);
    try std.testing.expectApproxEqAbs(TREE_TRUNK_RADIUS, tree_hit.radius, 1e-6);
    try std.testing.expect(index.anyWithin(10.0 + TREE_TRUNK_RADIUS + 0.02, 10.0, 21.0, 0.0) == null);
    try std.testing.expect(index.anyWithin(10.0 + 2.0, 10.0, 21.0, 0.0) == null);
    // A blade rooted above the trunk top cannot be inside it; `pad` widens the footprint.
    try std.testing.expect(index.anyWithin(10.0, 10.0, 20.0 + TREE_TRUNK_TOP + 0.01, 0.0) == null);
    try std.testing.expect(index.anyWithin(10.0 + 0.5, 10.0, 21.0, 0.5) != null);

    // Bush and rock radii scale with the instance.
    const bush_hit = index.anyWithin(30.0 + 0.2, 10.0, 20.1, 0.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(BlockerKind.bush, bush_hit.kind);
    try std.testing.expectApproxEqAbs(BUSH_RADIUS * 0.5, bush_hit.radius, 1e-6);
    try std.testing.expect(index.anyWithin(30.0 + BUSH_RADIUS * 0.5 + 0.02, 10.0, 20.1, 0.0) == null);
    try std.testing.expect(index.anyWithin(30.0, 10.0, 20.0 + BUSH_TOP * 0.5 + 0.01, 0.0) == null);

    const rock_hit = index.anyWithin(50.0, 10.0, 20.4, 0.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(BlockerKind.rock, rock_hit.kind);
    try std.testing.expectApproxEqAbs(ROCK_RADIUS * 1.2, rock_hit.radius, 1e-6);
    // A blade base above a low rock's top is beside it, not inside it.
    try std.testing.expect(index.anyWithin(50.0, 10.0, 20.0 + ROCK_TOP * 1.2 + 0.01, 0.0) == null);
}

test "a blocker rejects the clump it covers and leaves its neighbour" {
    const alloc = std.testing.allocator;
    const cell: i32 = 4;
    const lo: f32 = @as(f32, @floatFromInt(cell)) * CELL_M;

    const H = struct {
        fn key(b: Blade) u64 {
            const x: u32 = @bitCast(b.pos[0]);
            const z: u32 = @bitCast(b.pos[2]);
            return (@as(u64, x) << 32) | @as(u64, z);
        }

        fn buildCell(alloc_: std.mem.Allocator, out: *std.ArrayList(Blade), blockers: ?*const BlockerIndex) !void {
            try buildBladesCell(alloc_, &.{}, cell, cell, out, blockers);
        }

        /// Blades in `before` that `after` no longer has. Positions are bit-exact because the
        /// builder is a pure function of the world cell, so set membership is exact.
        fn countRemoved(alloc_: std.mem.Allocator, before: []const Blade, after: []const Blade) !usize {
            var seen = std.AutoHashMap(u64, void).init(alloc_);
            defer seen.deinit();
            for (after) |b| try seen.put(key(b), {});
            var n: usize = 0;
            for (before) |b| {
                if (!seen.contains(key(b))) n += 1;
            }
            return n;
        }

        /// How many blades `ref` loses when a zero-radius prop is planted exactly on (x, z). The
        /// entry has a top far above the meadow, so only the distance test can reject: a hit means
        /// a clump centre really is there. This is how the test finds a clump without duplicating
        /// the placement rules it is meant to check.
        fn probe(alloc_: std.mem.Allocator, ref: []const Blade, x: f32, z: f32) !usize {
            const prop = [_]Prop{.{ .pos = .{ x, 1.0e4, z }, .yaw = 0.0, .scale = 0.0, .tint = 0.0 }};
            var idx = try BlockerIndex.init(alloc_, &prop, &.{}, &.{});
            defer idx.deinit(alloc_);
            var out: std.ArrayList(Blade) = .empty;
            defer out.deinit(alloc_);
            try buildCell(alloc_, &out, &idx);
            return countRemoved(alloc_, ref, out.items);
        }
    };

    // Baseline: the cell with no props at all, i.e. the pre-index behaviour.
    var base: std.ArrayList(Blade) = .empty;
    defer base.deinit(alloc);
    try H.buildCell(alloc, &base, null);
    try std.testing.expect(base.items.len > 1000);

    // Find a clump centre inside the cell (the terrain gates reject some lattice cells).
    const first: i32 = @intFromFloat(@floor(lo / CLUMP_STEP));
    var target: ?[2]f32 = null;
    var tried: usize = 0;
    outer: for (0..48) |ax| {
        for (0..48) |az| {
            const c = clumpCentre(first + @as(i32, @intCast(ax)), first + @as(i32, @intCast(az)));
            // Well inside the cell, so the neighbour search below cannot walk off the edge: a
            // clump 2 m from the boundary has no clump-mate inside it, whatever the terrain.
            const margin: f32 = 6.0;
            if (c[0] < lo + margin or c[0] >= lo + CELL_M - margin or c[1] < lo + margin or c[1] >= lo + CELL_M - margin) continue;
            tried += 1;
            if (try H.probe(alloc, base.items, c[0], c[1]) >= 12) {
                target = c;
                break :outer;
            }
        }
    }
    const t = target orelse return error.TestUnexpectedResult;
    std.debug.print("scatter blocker: clump centre ({d:.2},{d:.2}) after {d} candidate(s)\n", .{ t[0], t[1], tried });

    // A clump just outside the rock footprint: the first accepted candidate past its radius.
    const rock_scale: f32 = 1.4; // a real boulder size (scatter emits 0.35..1.45)
    const rock_r: f32 = ROCK_RADIUS * rock_scale;
    var neighbour: ?[2]f32 = null;
    tried = 0;
    outer2: for (0..48) |ax| {
        for (0..48) |az| {
            const c = clumpCentre(first + @as(i32, @intCast(ax)), first + @as(i32, @intCast(az)));
            const dx = c[0] - t[0];
            const dz = c[1] - t[1];
            const d2 = dx * dx + dz * dz;
            if (d2 < (rock_r + 0.05) * (rock_r + 0.05) or d2 > 9.0) continue;
            if (c[0] < lo or c[0] >= lo + CELL_M or c[1] < lo or c[1] >= lo + CELL_M) continue;
            tried += 1;
            if (try H.probe(alloc, base.items, c[0], c[1]) >= 40) {
                neighbour = c;
                break :outer2;
            }
            if (tried >= 12) break :outer2;
        }
    }
    const n = neighbour orelse return error.TestUnexpectedResult;

    // One synthetic boulder at the clump centre: the tuft there must be gone, the neighbour kept.
    const ground = dcw.heightAt(t[0], t[1]);
    const rock = [_]Prop{.{ .pos = .{ t[0], ground - 0.15, t[1] }, .yaw = 0.0, .scale = rock_scale, .tint = 0.5 }};
    var blockers = try BlockerIndex.init(alloc, &.{}, &.{}, &rock);
    defer blockers.deinit(alloc);
    var shot: std.ArrayList(Blade) = .empty;
    defer shot.deinit(alloc);
    try H.buildCell(alloc, &shot, &blockers);

    try std.testing.expect(shot.items.len < base.items.len);
    // The clump under the boulder is rejected: no blade left where its centre was.
    try std.testing.expectEqual(@as(usize, 0), try H.probe(alloc, shot.items, t[0], t[1]));
    // A clump centre just outside the footprint still has its blades.
    try std.testing.expect(try H.probe(alloc, shot.items, n[0], n[1]) >= 100);

    // Only the tufts around the boulder moved: nothing beyond one clump radius of its edge is gone.
    var seen = std.AutoHashMap(u64, void).init(alloc);
    defer seen.deinit();
    for (shot.items) |b| try seen.put(H.key(b), {});
    const reach = rock_r + CLUMP_RADIUS_MAX;
    var removed: usize = 0;
    for (base.items) |b| {
        if (seen.contains(H.key(b))) continue;
        removed += 1;
        const dx = b.pos[0] - t[0];
        const dz = b.pos[2] - t[1];
        try std.testing.expect(dx * dx + dz * dz <= reach * reach);
    }
    try std.testing.expect(removed >= 100);
    std.debug.print("scatter blocker: {d} of {d} blades removed around ({d:.2},{d:.2}), neighbour ({d:.2},{d:.2}) kept\n", .{
        removed, base.items.len, t[0], t[1], n[0], n[1],
    });
}

/// True when (x, z) falls inside one of the world-anchored rock patches. See the comment at the
/// boulder pass: this is the "density map" half of natural scatter, the Poisson-ish half being the
/// jittered candidate grid plus the existing min-spacing rule.
fn inRockCluster(x: f32, z: f32, bias: f32) bool {
    const cs: f32 = 28.0;
    const cix: i32 = @intFromFloat(@floor(x / cs));
    const ciz: i32 = @intFromFloat(@floor(z / cs));
    // Only the patch centre in the cell (and its immediate neighbours) can contain us.
    var dz: i32 = -1;
    while (dz <= 1) : (dz += 1) {
        var dx: i32 = -1;
        while (dx <= 1) : (dx += 1) {
            const ax = cix + dx;
            const az = ciz + dz;
            const cx = (@as(f32, @floatFromInt(ax)) + 0.5 + (rand01(ax, az, 0x0E01) - 0.5) * 0.8) * cs;
            const cz = (@as(f32, @floatFromInt(az)) + 0.5 + (rand01(ax, az, 0x0E02) - 0.5) * 0.8) * cs;
            const r = 4.0 + 9.0 * rand01(ax, az, 0x0E03) + bias * 6.0;
            // Soft edge: a hard disc reads as a stamped circle.
            const ox = x - cx;
            const oz = z - cz;
            const d2 = ox * ox + oz * oz;
            const rr = r * r;
            if (d2 <= rr) {
                const t = 1.0 - d2 / rr;
                if (rand01(cix, ciz, 0x0E04) < 0.55 + 0.45 * t) return true;
            }
        }
    }
    return false;
}
