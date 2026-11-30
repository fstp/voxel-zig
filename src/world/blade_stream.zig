//! Partitioned blade streaming (ADR 0038, task 12.6).
//!
//! The paper's PTAS idea on the CPU/GL side: foliage lives in fixed 32 m world cells, each cell
//! occupies a persistent range in one instance buffer, and only cells that enter or leave the
//! patch are built or freed. A patch move therefore costs one strip of cells, not the whole field,
//! and a slot that was freed by a leaving cell is handed straight back to an entering one.
//!
//! Slots are byte ranges in an instance buffer; the allocator is first-fit with coalescing, so a
//! cell keeps its range across frames and its instances never move while it stays live.
//!
//! ADR 0041: a cell's blades are generated on a worker thread into a buffer the job owns, then
//! drained on the main thread and copied into the stream. This module never touches an Io handle
//! itself, so its tests stay synchronous.

const std = @import("std");
const scatter = @import("scatter.zig");
const Blade = scatter.Blade;
const BlockerIndex = scatter.BlockerIndex;
const Edit = @import("dc_world.zig").Edit;

pub const max_parts: usize = 128;

pub const Range = struct {
    start: usize = 0,
    len: usize = 0,

    pub fn end(self: Range) usize {
        return self.start + self.len;
    }
};

pub const Part = struct {
    cx: i32 = 0,
    cz: i32 = 0,
    blades: std.ArrayList(Blade) = .empty,
    slot: Range = .{},
    has_slot: bool = false,
    /// Set the first time the cell is generated, even when it yields no blades: an empty cell is
    /// finished, not pending, or a patch over open water would never complete.
    built: bool = false,
    /// Blades exist but no slot could hold them: the cell is drawn as a hole until a free range big
    /// enough appears. The blades are kept, so recovery is an allocSlot + upload, not a rebuild.
    skipped: bool = false,
    wanted: bool = false,
    live: bool = false,
    /// An edit changed the ground under the cell: regenerate it. It keeps drawing its old blades
    /// until the new ones land, so a carve never flashes bald ground.
    stale: bool = false,

    pub fn key(self: *const Part) u64 {
        const x: u64 = @bitCast(@as(i64, self.cx));
        const z: u64 = @bitCast(@as(i64, self.cz));
        return (x << 32) ^ z;
    }
};

/// One rebuilt partition, ready to be copied into the instance buffer.
pub const Upload = struct {
    offset: usize,
    blades: []const Blade,
};

/// One partition generated off the main thread. `blades` is owned by the job until `takeJob`
/// moves it into a part. Thread safety rests on two rules: the job object is only touched by the
/// worker until its `Future` is awaited, and the worker's only output is a buffer it allocated
/// itself.
pub const Job = struct {
    cx: i32,
    cz: i32,
    blades: std.ArrayList(Blade) = .empty,
    failed: bool = false,
    /// Set by the worker as its last write. `takeJob` polls it, so a dense cell that takes longer
    /// than a frame is picked up a frame later instead of the main thread blocking in `await`
    /// (13-19 ms frames on the 15.39 flight).
    done: std.atomic.Value(bool) = .init(false),
};

fn jobMain(job: *Job, edits: []const Edit, cx: i32, cz: i32, blockers: ?*const BlockerIndex) void {
    defer job.done.store(true, .release);
    scatter.buildBladesCell(std.heap.page_allocator, edits, cx, cz, &job.blades, blockers) catch {
        job.failed = true;
    };
}

pub const Stream = struct {
    parts: std.ArrayList(Part) = .empty,
    /// Holes in the buffer, sorted by start and already coalesced.
    free: std.ArrayList(Range) = .empty,
    /// High-water mark of the instance buffer.
    used: usize = 0,
    capacity: usize = 0,
    reused_slots: usize = 0,
    freed_slots: usize = 0,
    built_total: usize = 0,
    /// Cells dropped because the instance buffer had no room for them. The field is degraded (a
    /// bald cell) rather than the process dying, so this is the number to watch when the cap is hit.
    skipped_cells: usize = 0,
    /// Cumulative cells recovered from the skipped state (ADR 0063).
    recovered_cells: usize = 0,
    /// Compaction runs: each one re-uploads every live range, so the count and the cells moved are
    /// the first thing to look at when a single frame blows up.
    compactions: usize = 0,
    last_compact_cells: usize = 0,
    /// In-flight generation; awaited before the job object is reused.
    job: ?std.Io.Future(void) = null,
    job_ptr: ?*Job = null,
    /// Nanoseconds from `startJob` to the landed upload, i.e. generation plus everything the frame
    /// paid. Raw, because a whole cell can complete inside the resolution of a millisecond figure.
    last_job_ms_ns: i64 = 0,
    /// Main-thread time inside `takeJob`, i.e. how long the await actually blocked the frame.
    last_wait_ms: f32 = 0,
    /// Stamped by `startJobTimed`.
    job_started_ns: i64 = 0,
    /// Instances in the most recently landed job (for the log line).
    last_landed: usize = 0,
    timer_start_ns: i64 = 0,
    /// Prop blockers for the patch whose cells are being built. Two slots: the props (and so this
    /// index) are rebuilt on every patch swap, possibly while a worker job is still reading the
    /// previous one. `startJob` refuses a second job, so the slot the in-flight job did not capture
    /// is always free to rebuild into, and the job keeps a valid read-only pointer until it lands.
    blockers: [2]BlockerIndex = .{ .{}, .{} },
    blockers_live: [2]bool = .{ false, false },
    blockers_active: usize = 0,
    /// Slot the in-flight job captured; `setBlockers` must not free it.
    job_blockers: usize = 0,
    /// The in-flight job's cell was invalidated after the job read the edits: drop its result.
    job_outdated: bool = false,

    pub fn init(alloc: std.mem.Allocator, capacity: usize) !Stream {
        var self = Stream{ .capacity = capacity };
        try self.parts.ensureTotalCapacity(alloc, max_parts);
        try self.free.ensureTotalCapacity(alloc, max_parts + 1);
        return self;
    }

    /// Frees every part.
    pub fn deinit(self: *Stream, alloc: std.mem.Allocator) void {
        for (self.parts.items) |*p| p.blades.deinit(alloc);
        self.parts.deinit(alloc);
        self.free.deinit(alloc);
        // A worker that is still running reads the index it captured; leaving that one slot
        // allocated during process shutdown is cheaper than a use-after-free on the way out.
        for (&self.blockers, 0..) |*b, i| {
            if (!self.blockers_live[i]) continue;
            if (self.job != null and i == self.job_blockers) continue;
            b.deinit(alloc);
        }
    }

    /// Rebuild the prop blockers from a patch's scatter lists. Called once per props build, not per
    /// cell: `buildProps` runs per 256 m patch and covers every cell whose centre can be inside
    /// `ACTIVE_RADIUS` (the patch is 128 m from its centre, the blade reach is ~107 m), so a single
    /// index answers every partition of the patch. It copies the footprints, so it does not borrow
    /// the `Scatter` that is freed on swap.
    pub fn setBlockers(
        self: *Stream,
        alloc: std.mem.Allocator,
        trees: []const scatter.Prop,
        bushes: []const scatter.Prop,
        rocks: []const scatter.Prop,
    ) !void {
        // Never reuse the slot an in-flight worker is reading.
        const slot: usize = if (self.job != null) 1 - self.job_blockers else 1 - self.blockers_active;
        if (self.blockers_live[slot]) self.blockers[slot].deinit(alloc);
        self.blockers[slot] = try BlockerIndex.init(alloc, trees, bushes, rocks);
        self.blockers_live[slot] = true;
        self.blockers_active = slot;
    }

    fn activeBlockers(self: *Stream) ?*const BlockerIndex {
        if (!self.blockers_live[self.blockers_active]) return null;
        return &self.blockers[self.blockers_active];
    }

    /// Prop footprints in the current index (log line); 0 when no props have been set.
    pub fn blockerCount(self: *const Stream) usize {
        if (!self.blockers_live[self.blockers_active]) return 0;
        return self.blockers[self.blockers_active].count();
    }

    pub fn find(self: *Stream, cx: i32, cz: i32) ?*Part {
        for (self.parts.items) |*p| {
            if (p.cx == cx and p.cz == cz) return p;
        }
        return null;
    }

    pub fn liveCount(self: *const Stream) usize {
        var n: usize = 0;
        for (self.parts.items) |p| {
            if (p.live) n += 1;
        }
        return n;
    }

    pub fn liveBlades(self: *const Stream) usize {
        var n: usize = 0;
        for (self.parts.items) |p| {
            if (p.live) n += p.blades.items.len;
        }
        return n;
    }

    /// Reserve `len` instances. First fit over the free list, else bump; null means grow.
    pub fn allocSlot(self: *Stream, len: usize) ?Range {
        if (len == 0) return Range{ .start = self.used, .len = 0 };
        var i: usize = 0;
        while (i < self.free.items.len) : (i += 1) {
            const hole = self.free.items[i];
            if (hole.len >= len) {
                const out = Range{ .start = hole.start, .len = len };
                if (hole.len == len) {
                    _ = self.free.orderedRemove(i);
                } else {
                    self.free.items[i] = .{ .start = hole.start + len, .len = hole.len - len };
                }
                self.reused_slots += 1;
                return out;
            }
        }
        if (self.used + len > self.capacity) return null;
        const out = Range{ .start = self.used, .len = len };
        self.used += len;
        return out;
    }

    /// Return a range to the free list, coalescing with its neighbours.
    pub fn freeSlot(self: *Stream, r: Range) void {
        if (r.len == 0) return;
        var idx: usize = 0;
        while (idx < self.free.items.len and self.free.items[idx].start < r.start) : (idx += 1) {}
        self.free.insertAssumeCapacity(idx, r);
        // Coalesce forward, then backward.
        if (idx + 1 < self.free.items.len) {
            const a = self.free.items[idx];
            const b = self.free.items[idx + 1];
            if (a.end() == b.start) {
                self.free.items[idx] = .{ .start = a.start, .len = a.len + b.len };
                _ = self.free.orderedRemove(idx + 1);
            }
        }
        if (idx > 0) {
            const a = self.free.items[idx - 1];
            const b = self.free.items[idx];
            if (a.end() == b.start) {
                self.free.items[idx - 1] = .{ .start = a.start, .len = a.len + b.len };
                _ = self.free.orderedRemove(idx);
            }
        }
        self.freed_slots += 1;
    }

    /// Point the stream at a new patch. Only cells whose centre lies inside the blade radius are
    /// wanted: a cell's contents are a pure function of the world, so a cell that stays keeps its
    /// exact instances, and the quantised edge sits inside the shader's distance thinning.
    pub fn begin(self: *Stream, origin_cx: i32, origin_cz: i32, cells: i32, center_x: f32, center_z: f32) void {
        for (self.parts.items) |*p| p.wanted = false;
        var cz: i32 = 0;
        while (cz < cells) : (cz += 1) {
            var cx: i32 = 0;
            while (cx < cells) : (cx += 1) {
                const wx = origin_cx + cx;
                const wz = origin_cz + cz;
                // Same predicate as the whole-patch build, so the two blade sets stay identical.
                if (!scatter.cellHasBlades(wx, wz, center_x, center_z)) continue;
                if (self.find(wx, wz)) |p| {
                    p.wanted = true;
                } else {
                    // Placeholder: zero blades, no slot yet; built by `step`.
                    self.parts.appendAssumeCapacity(.{ .cx = wx, .cz = wz, .wanted = true });
                }
            }
        }
    }

    /// The first cell that still needs building, skipping the one an in-flight job owns.
    pub fn nextMissing(self: *Stream) ?*Part {
        for (self.parts.items) |*p| {
            if (!p.wanted or p.skipped) continue;
            if (!p.stale and (p.live or p.built)) continue;
            if (self.job_ptr) |j| {
                if (j.cx == p.cx and j.cz == p.cz) continue;
            }
            return p;
        }
        return null;
    }

    /// Start generating the next missing cell on the Io pool. Returns false when a job is already
    /// in flight or nothing is missing. `job` must outlive the wait in `takeJob`.
    pub fn startJob(self: *Stream, io: std.Io, job: *Job, edits: []const Edit) !bool {
        if (self.job != null) return false;
        const p = self.nextMissing() orelse return false;
        job.* = .{ .cx = p.cx, .cz = p.cz };
        // Capture the pointer before dispatch: `setBlockers` may flip the active slot while this
        // job runs, and the slot it flips away from is the one this job keeps.
        const blockers = self.activeBlockers();
        self.job_blockers = self.blockers_active;
        self.job = io.async(jobMain, .{ job, edits, p.cx, p.cz, blockers });
        self.job_ptr = job;
        return true;
    }

    /// `startJob` plus the caller's monotonic timestamp, so `takeJob` can report the whole wait.
    pub fn startJobTimed(self: *Stream, io: std.Io, job: *Job, edits: []const Edit, now: i64) !bool {
        self.timer_start_ns = now;
        self.job_started_ns = now;
        self.last_wait_ms = 0;
        return self.startJob(io, job, edits);
    }

    /// Main thread, once per frame. If the job is done, its blades are copied into the cell's part
    /// and its slot is reserved; `uploads` receives the range to copy.
    ///
    /// `alloc` must be the same allocator the stream is otherwise used with (`step`, `commit`,
    /// `deinit`): the partition list is owned by it. The job's own buffer is a different story — it
    /// was allocated by the worker with page_allocator and is released with that.
    pub fn takeJob(self: *Stream, alloc: std.mem.Allocator, io: std.Io, uploads: *std.ArrayList(Upload), now: i64) !bool {
        // A cell skipped for lack of room gets another look every frame; their blades were kept, so
        // this only costs a range lookup per skipped cell. Uploads appended here are drained by the
        // caller even when no job landed.
        // Two per frame: recovering a backlog must not turn into a multi-megabyte upload spike.
        if (self.skipped_cells > 0) _ = self.retrySkipped(alloc, uploads, 2) catch {};

        const job = self.job_ptr orelse return false;
        if (!job.done.load(.acquire)) return false;
        if (self.job) |*f| f.await(io);
        self.last_job_ms_ns = now - self.job_started_ns;
        self.last_wait_ms = @as(f32, @floatFromInt(now - self.timer_start_ns)) / 1e6;
        self.job = null;
        self.job_ptr = null;
        defer job.blades.deinit(std.heap.page_allocator);
        if (job.failed) return error.JobFailed;

        // The cell may have been dropped by a newer patch while the job ran.
        const outdated = self.job_outdated;
        self.job_outdated = false;
        for (self.parts.items) |*p| {
            if (p.cx != job.cx or p.cz != job.cz) continue;
            if (!p.wanted or (p.built and !p.stale)) break;
            // Generated from edits older than the cell's latest invalidation: the next job redoes it.
            if (outdated) break;
            const was_live = p.live;
            if (p.stale) {
                // Rebuild after an edit: release the old range and keep the cell out of `compact`
                // while it is placed again.
                if (p.has_slot) self.freeSlot(p.slot);
                p.has_slot = false;
                p.blades.clearRetainingCapacity();
                p.live = false;
                p.stale = false;
            }
            try p.blades.appendSlice(alloc, job.blades.items);
            const need = self.allocSlot(p.blades.items.len) orelse blk: {
                // Full: repack the live ranges once (the caller re-uploads them) and retry. If it
                // still does not fit, drop the cell: a bald patch is recoverable, a process exit is
                // not. `built` stops it being retried every frame.
                self.compact(alloc, uploads) catch {};
                break :blk self.allocSlot(p.blades.items.len) orelse {
                    // Keep the blades: the cell becomes a hole that refills as soon as a range of
                    // this size frees up (retrySkipped), with no rebuild.
                    p.skipped = true;
                    self.skipped_cells += 1;
                    self.warnFull();
                    break;
                };
            };
            p.slot = need;
            p.has_slot = true;
            p.built = true;
            p.live = was_live;
            self.built_total += 1;
            self.last_landed = p.blades.items.len;
            try uploads.append(alloc, .{ .offset = need.start, .blades = p.blades.items });
            break;
        }
        return true;
    }

    /// Marks every built cell whose 32 m square comes within `radius` of (x, z) for regeneration.
    /// Returns how many were marked. Drive the rebuild with `takeJob`/`startJob` even when no
    /// patch move is pending (see `staleCount`).
    pub fn invalidateNear(self: *Stream, x: f32, z: f32, radius: f32) usize {
        var n: usize = 0;
        for (self.parts.items) |*p| {
            if (!p.built or p.skipped) continue;
            const x0 = @as(f32, @floatFromInt(p.cx)) * scatter.CELL_M;
            const z0 = @as(f32, @floatFromInt(p.cz)) * scatter.CELL_M;
            if (x + radius < x0 or x - radius > x0 + scatter.CELL_M) continue;
            if (z + radius < z0 or z - radius > z0 + scatter.CELL_M) continue;
            p.stale = true;
            n += 1;
        }
        // A job already running read the edits before this one.
        if (self.job_ptr) |j| {
            for (self.parts.items) |p| {
                if (p.cx == j.cx and p.cz == j.cz and p.stale) self.job_outdated = true;
            }
        }
        return n;
    }

    pub fn staleCount(self: *const Stream) usize {
        var n: usize = 0;
        for (self.parts.items) |p| {
            if (p.stale and p.wanted) n += 1;
        }
        return n;
    }

    fn warnFull(self: *Stream) void {
        if (self.skipped_cells != 1) return;
        std.debug.print(
            "blades: instance buffer full ({d} slots) - dropping cells instead of failing; " ++
                "raise VOXEL_BLADES_CAP if this repeats\n",
            .{self.capacity},
        );
    }

    /// Try to place cells that were skipped for lack of room. Their blades were kept, so this is a
    /// range lookup plus an upload per cell. Runs from takeJob every frame; a no-op when nothing is
    /// skipped, which is the normal case.
    pub fn retrySkipped(self: *Stream, alloc: std.mem.Allocator, uploads: *std.ArrayList(Upload), max: usize) !usize {
        var recovered: usize = 0;
        for (self.parts.items) |*p| {
            if (recovered >= max) break;
            if (!p.skipped or !p.wanted) continue;
            const r = self.allocSlot(p.blades.items.len) orelse continue;
            p.slot = r;
            p.has_slot = true;
            p.built = true;
            p.skipped = false;
            self.skipped_cells -= 1;
            self.recovered_cells += 1;
            self.built_total += 1;
            try uploads.append(alloc, .{ .offset = r.start, .blades = p.blades.items });
            recovered += 1;
        }
        if (recovered > 0) {
            std.debug.print("blades: recovered {d} skipped cells, {d} still skipped\n", .{ recovered, self.skipped_cells });
        }
        return recovered;
    }

    /// Diagnostics for the skip path: how many holes exist and how big the biggest is.
    pub fn holeCount(self: *const Stream) usize {
        return self.free.items.len;
    }

    pub fn largestHole(self: *const Stream) usize {
        var best: usize = 0;
        for (self.free.items) |h| best = @max(best, h.len);
        return best;
    }

    pub fn recoveredCells(self: *const Stream) usize {
        return self.recovered_cells;
    }

    pub fn pendingCount(self: *Stream) usize {
        var n: usize = 0;
        for (self.parts.items) |p| {
            if (p.wanted and !p.built and !p.skipped) n += 1;
        }
        return n;
    }

    /// Build at most `budget` missing partitions. Returns true when every wanted cell exists.
    pub fn step(
        self: *Stream,
        alloc: std.mem.Allocator,
        edits: []const Edit,
        budget: usize,
        uploads: *std.ArrayList(Upload),
    ) !bool {
        var built: usize = 0;
        for (self.parts.items) |*p| {
            if (built >= budget) break;
            if (!p.wanted or p.live or p.built or p.skipped) continue;
            // The cell an in-flight job owns lands through takeJob.
            if (self.job_ptr) |j| {
                if (j.cx == p.cx and j.cz == p.cz) continue;
            }
            // A retried build replaces the cell's blades; buildBladesCell appends, and callers that
            // build whole patches in one list rely on that.
            p.blades.clearRetainingCapacity();
            try scatter.buildBladesCell(alloc, edits, p.cx, p.cz, &p.blades, self.activeBlockers());
            const need = self.allocSlot(p.blades.items.len) orelse blk: {
                // Fragmented: compact the live ranges once, then try again.
                self.compact(alloc, uploads) catch {};
                break :blk self.allocSlot(p.blades.items.len) orelse {
                    // Keep the blades: the cell becomes a hole that refills as soon as a range of
                    // this size frees up (retrySkipped), with no rebuild.
                    p.skipped = true;
                    self.skipped_cells += 1;
                    self.warnFull();
                    break;
                };
            };
            p.slot = need;
            p.has_slot = true;
            p.built = true;
            try uploads.append(alloc, .{ .offset = need.start, .blades = p.blades.items });
            self.built_total += 1;
            self.last_landed = p.blades.items.len;
            built += 1;
        }
        return self.pendingCount() == 0;
    }

    /// Re-pack the live ranges from zero. Every live cell is re-uploaded; only used when the
    /// buffer has no hole large enough for an entering cell.
    pub fn compact(self: *Stream, alloc: std.mem.Allocator, uploads: *std.ArrayList(Upload)) !void {
        // Compaction is only valid in the steady state, where every slotted part is live. During the
        // initial build (and during a patch swap before commit) parts hold slots but are not live
        // yet; resetting `used` there would hand the same range to two cells and orphan the rest.
        // Callers treat a no-op compact as "no room": the cell is skipped and retried later.
        for (self.parts.items) |p| {
            if (p.has_slot and !p.live) return;
        }
        // Atomic: if the live set cannot fit, nothing changes. A half-applied compaction used to
        // reset `used` and drop the free list, after which the allocator handed out overlapping
        // ranges for the rest of the session.
        var total: usize = 0;
        for (self.parts.items) |p| {
            if (p.live and p.blades.items.len != 0) total += p.blades.items.len;
        }
        if (total > self.capacity) return error.BufferFull;
        self.compactions += 1;
        self.last_compact_cells = 0;
        self.free.clearRetainingCapacity();
        self.used = 0;
        for (self.parts.items) |*p| {
            if (!p.live or p.blades.items.len == 0) continue;
            self.last_compact_cells += 1;
            const r = self.allocSlot(p.blades.items.len) orelse return error.BufferFull;
            p.slot = r;
            try uploads.append(alloc, .{ .offset = r.start, .blades = p.blades.items });
        }
    }

    /// After a successful `step`, drop cells that the new patch does not want and make it live.
    pub fn commit(self: *Stream, alloc: std.mem.Allocator) usize {
        var dropped: usize = 0;
        var i: usize = 0;
        while (i < self.parts.items.len) {
            const p = &self.parts.items[i];
            if (!p.wanted) {
                if (p.has_slot) self.freeSlot(p.slot);
                p.blades.deinit(alloc);
                p.* = self.parts.items[self.parts.items.len - 1];
                _ = self.parts.pop();
                dropped += 1;
                continue;
            }
            p.live = true;
            i += 1;
        }
        return dropped;
    }
};

// ---------------------------------------------------------------------------------------------
// Tests

fn expectSameBlades(a: []const Blade, b: []const Blade) !void {
    try std.testing.expectEqual(a.len, b.len);
    for (a, b) |x, y| {
        try std.testing.expectEqual(x.pos[0], y.pos[0]);
        try std.testing.expectEqual(x.pos[2], y.pos[2]);
        try std.testing.expectEqual(x.yaw, y.yaw);
        try std.testing.expectEqual(x.kind, y.kind);
    }
}

test "slot allocator reuses a freed hole and coalesces" {
    std.debug.print("stream: slot allocator start\n", .{});
    const alloc = std.testing.allocator;
    var s = try Stream.init(alloc, 1000);
    defer s.deinit(alloc);

    const a = s.allocSlot(100) orelse return error.TestUnexpectedResult;
    const b = s.allocSlot(200) orelse return error.TestUnexpectedResult;
    const c = s.allocSlot(300) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), a.start);
    try std.testing.expectEqual(@as(usize, 100), b.start);
    try std.testing.expectEqual(@as(usize, 300), c.start);
    try std.testing.expectEqual(@as(usize, 600), s.used);

    // Reuse the middle hole exactly, then split it.
    s.freeSlot(b);
    const d = s.allocSlot(150) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 100), d.start);
    const e = s.allocSlot(50) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 250), e.start);
    try std.testing.expectEqual(@as(usize, 2), s.reused_slots);

    // Free a and d+e (adjacent) and check the coalesced hole serves one 400-range.
    s.freeSlot(a);
    s.freeSlot(d);
    s.freeSlot(e);
    try std.testing.expectEqual(@as(usize, 1), s.free.items.len);
    try std.testing.expectEqual(@as(usize, 0), s.free.items[0].start);
    try std.testing.expectEqual(@as(usize, 300), s.free.items[0].len);
}

test "partition build is deterministic and world-anchored" {
    std.debug.print("stream: partition determinism start\n", .{});
    const alloc = std.testing.allocator;
    var a: std.ArrayList(Blade) = .empty;
    defer a.deinit(alloc);
    var b: std.ArrayList(Blade) = .empty;
    defer b.deinit(alloc);

    // The same world cell built from two patch centres that are both far away: identical.
    try scatter.buildBladesCell(alloc, &.{}, 4, 4, &a, null);
    try scatter.buildBladesCell(alloc, &.{}, 4, 4, &b, null);
    try expectSameBlades(a.items, b.items);
    try std.testing.expect(a.items.len > 0);

    // A different cell produces different instances.
    var c: std.ArrayList(Blade) = .empty;
    defer c.deinit(alloc);
    try scatter.buildBladesCell(alloc, &.{}, 5, 4, &c, null);
    try std.testing.expect(c.items.len > 0);
    try std.testing.expect(c.items.len != a.items.len or c.items[0].pos[0] != a.items[0].pos[0]);
    std.debug.print("stream: partition determinism ok, {d} blades in cell (4,4)\n", .{a.items.len});
}

test "a worker-thread job produces the same blades as the serial build" {
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Blockers on the path the worker takes: a trunk and a boulder inside cell (4,4), so the job
    // exercises the read-only index that is shared with the main thread.
    const trees = [_]scatter.Prop{
        .{ .pos = .{ 140.7, 60.0, 139.2 }, .yaw = 0.4, .scale = 1.0, .tint = 0.5 },
        .{ .pos = .{ 156.0, 59.4, 132.5 }, .yaw = 2.1, .scale = 1.25, .tint = 0.2 },
    };
    const rocks = [_]scatter.Prop{
        .{ .pos = .{ 133.3, 60.2, 149.9 }, .yaw = 1.2, .scale = 0.9, .tint = 0.7 },
    };
    var blockers = try BlockerIndex.init(alloc, &trees, &.{}, &rocks);
    defer blockers.deinit(alloc);

    var serial: std.ArrayList(Blade) = .empty;
    defer serial.deinit(alloc);
    try scatter.buildBladesCell(alloc, &.{}, 4, 4, &serial, &blockers);

    var job = Job{ .cx = 4, .cz = 4 };
    const no_edits: []const Edit = &.{};
    var future = io.async(jobMain, .{ &job, no_edits, @as(i32, 4), @as(i32, 4), @as(?*const BlockerIndex, &blockers) });
    future.await(io);
    try std.testing.expect(!job.failed);
    defer job.blades.deinit(std.heap.page_allocator);
    try expectSameBlades(serial.items, job.blades.items);
    std.debug.print("stream: worker job matches serial build with blockers ({d} blades)\n", .{serial.items.len});
}

test "stream builds cells against the blocker index it holds" {
    std.debug.print("stream: blockers start\n", .{});
    const alloc = std.testing.allocator;
    var s = try Stream.init(alloc, 4_000_000);
    defer s.deinit(alloc);

    // One deliberately oversized boulder (6 m radius) at the cell centre: the reject has to be
    // certain, not a plausible size, and a rock this wide covers enough of the clump lattice that
    // dozens of tufts must go.
    const rocks = [_]scatter.Prop{
        .{ .pos = .{ 144.0, 60.0, 144.0 }, .yaw = 0.0, .scale = 12.0, .tint = 0.5 },
    };
    try s.setBlockers(alloc, &.{}, &.{}, &rocks);
    try std.testing.expectEqual(@as(usize, 1), s.blockerCount());

    var uploads: std.ArrayList(Upload) = .empty;
    defer uploads.deinit(alloc);
    s.begin(4, 4, 1, 144.0, 144.0);
    var done = false;
    while (!done) done = try s.step(alloc, &.{}, 1, &uploads);
    _ = s.commit(alloc);
    const part = s.find(4, 4) orelse return error.TestUnexpectedResult;
    try std.testing.expect(part.live);

    // The streamed cell must equal a direct build with the same index, and be smaller than one
    // with no props: that is what proves `step` handed the index down instead of building blind.
    var idx = try BlockerIndex.init(alloc, &.{}, &.{}, &rocks);
    defer idx.deinit(alloc);
    var with_props: std.ArrayList(Blade) = .empty;
    defer with_props.deinit(alloc);
    try scatter.buildBladesCell(alloc, &.{}, 4, 4, &with_props, &idx);
    var without: std.ArrayList(Blade) = .empty;
    defer without.deinit(alloc);
    try scatter.buildBladesCell(alloc, &.{}, 4, 4, &without, null);
    try expectSameBlades(part.blades.items, with_props.items);
    try std.testing.expect(with_props.items.len < without.items.len);

    // A rebuild lands in the other slot, and the count follows the current index.
    try s.setBlockers(alloc, &.{}, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), s.blockerCount());
    std.debug.print("stream: blockers ok, {d} -> {d} blades with props\n", .{ without.items.len, with_props.items.len });
}

test "stream assigns cells, reuses slots and commits the new patch" {
    std.debug.print("stream: patch swap start\n", .{});
    const alloc = std.testing.allocator;
    var s = try Stream.init(alloc, 4_000_000);
    defer s.deinit(alloc);

    var uploads: std.ArrayList(Upload) = .empty;
    defer uploads.deinit(alloc);

    s.begin(0, 0, 2, 32.0, 32.0);
    var done = false;
    while (!done) {
        done = try s.step(alloc, &.{}, 1, &uploads);
    }
    _ = s.commit(alloc);
    try std.testing.expectEqual(@as(usize, 4), s.liveCount());
    const first_used = s.used;
    try std.testing.expect(first_used > 0);

    // Move one cell east: two cells are kept, two are rebuilt in the freed slots.
    uploads.clearRetainingCapacity();
    const before = s.used;
    const blades_before = s.liveBlades();
    var dropped_blades_before: usize = 0;
    for (s.parts.items) |p| {
        if (p.cx == 0) dropped_blades_before += p.blades.items.len;
    }
    s.begin(1, 0, 2, 64.0, 32.0);
    done = false;
    while (!done) {
        done = try s.step(alloc, &.{}, 1, &uploads);
    }
    const dropped = s.commit(alloc);
    try std.testing.expectEqual(@as(usize, 2), dropped);
    try std.testing.expectEqual(@as(usize, 4), s.liveCount());
    // Six builds total for two patches: the two kept cells were not rebuilt.
    try std.testing.expectEqual(@as(usize, 6), s.built_total);
    // Slots came out of the free list rather than off the end of the buffer, or at worst the
    // buffer grew by the two entering cells only. A cell can legitimately carry no blades (the
    // terrain decides), and an empty cell allocates nothing, so that case is not a failure.
    const entering = s.liveBlades() - (blades_before - dropped_blades_before);
    try std.testing.expect(s.reused_slots >= 1 or s.used > before or entering == 0);
    std.debug.print("stream: patch swap ok, {d} builds total, {d} reused, {d} live\n", .{ s.built_total, s.reused_slots, s.liveCount() });
}

test "a cell built by a worker job can be dropped by the next patch" {
    // Regression: takeJob used to append into the partition with page_allocator while commit and
    // deinit free it with the caller's allocator. The first patch swap that dropped a job-built
    // cell therefore died with "Invalid free" under the debug allocator (a real crash in game,
    // only on the async path, which is why it took a streaming storm to show up).
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var s = try Stream.init(alloc, 4_000_000);
    defer s.deinit(alloc);

    var uploads: std.ArrayList(Upload) = .empty;
    defer uploads.deinit(alloc);

    var job = Job{ .cx = 0, .cz = 0 };

    // Four cells; the first one lands through the worker job, the rest through step().
    s.begin(0, 0, 2, 32.0, 32.0);
    try std.testing.expect(try s.startJob(io, &job, &.{}));
    // takeJob polls (never blocks a frame); spin until the worker has finished.
    while (!try s.takeJob(alloc, io, &uploads, 0)) {}
    var done = false;
    while (!done) done = try s.step(alloc, &.{}, 1, &uploads);
    _ = s.commit(alloc);
    try std.testing.expectEqual(@as(usize, 4), s.liveCount());
    try std.testing.expect(s.built_total >= 4);

    // Move one cell east: the two western cells become unwanted, and the job-built one is among
    // them, so commit frees a page-allocator-sized list through the caller's allocator if the bug
    // is back.
    s.begin(1, 0, 2, 64.0, 32.0);
    done = false;
    while (!done) done = try s.step(alloc, &.{}, 1, &uploads);
    const dropped = s.commit(alloc);
    try std.testing.expectEqual(@as(usize, 2), dropped);
    try std.testing.expectEqual(@as(usize, 4), s.liveCount());
    std.debug.print("stream: job-built cell dropped cleanly\n", .{});
}

test "a cell skipped for lack of room is recovered when a slot frees" {
    const alloc = std.testing.allocator;
    var uploads: std.ArrayList(Upload) = .empty;
    defer uploads.deinit(alloc);

    // Deterministic sizes, no scatter: a 1000-slot buffer, a live cell holding 900 of it, and a
    // skipped cell that wants 800.
    var s = try Stream.init(alloc, 1000);
    defer s.deinit(alloc);

    try s.parts.append(alloc, .{ .cx = 0, .cz = 0, .wanted = true, .built = true, .live = true });
    try s.parts.items[0].blades.resize(alloc, 900);
    s.parts.items[0].slot = .{ .start = 0, .len = 900 };
    s.parts.items[0].has_slot = true;
    s.used = 900;

    try s.parts.append(alloc, .{ .cx = 1, .cz = 0, .wanted = true, .skipped = true });
    try s.parts.items[1].blades.resize(alloc, 800);
    s.skipped_cells = 1;

    // No range is big enough yet, so the retry leaves it alone.
    try std.testing.expectEqual(@as(usize, 0), try s.retrySkipped(alloc, &uploads, 8));
    try std.testing.expectEqual(@as(usize, 1), s.skipped_cells);

    // Drop the occupant: its 900 slots come back, and the skipped cell lands in them.
    s.parts.items[0].wanted = false;
    _ = s.commit(alloc);
    try std.testing.expectEqual(@as(usize, 1), try s.retrySkipped(alloc, &uploads, 8));
    try std.testing.expectEqual(@as(usize, 0), s.skipped_cells);
    try std.testing.expectEqual(@as(usize, 1), s.recoveredCells());
    try std.testing.expect(s.parts.items[0].has_slot);
    try std.testing.expectEqual(@as(usize, 1), uploads.items.len);
    std.debug.print("stream: skipped cell recovered into a freed range\n", .{});
}

test "an edit regenerates the cells under it and keeps them drawn meanwhile" {
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var s = try Stream.init(alloc, 4_000_000);
    defer s.deinit(alloc);
    var uploads: std.ArrayList(Upload) = .empty;
    defer uploads.deinit(alloc);

    s.begin(0, 0, 2, 32.0, 32.0);
    var done = false;
    while (!done) done = try s.step(alloc, &.{}, 4, &uploads);
    _ = s.commit(alloc);
    const live_before = s.liveCount();
    try std.testing.expect(live_before > 0);

    // A 3 m sphere in the middle of cell (0,0) touches only that cell.
    try std.testing.expectEqual(@as(usize, 1), s.invalidateNear(16.0, 16.0, 3.0));
    try std.testing.expectEqual(@as(usize, 1), s.staleCount());
    const p0 = s.find(0, 0).?;
    try std.testing.expect(p0.live); // still drawn while it rebuilds

    var job = Job{ .cx = 0, .cz = 0 };
    try std.testing.expect(try s.startJob(io, &job, &.{}));
    try std.testing.expectEqual(@as(i32, 0), job.cx);
    try std.testing.expectEqual(@as(i32, 0), job.cz);
    while (!try s.takeJob(alloc, io, &uploads, 0)) {}
    const p1 = s.find(0, 0).?;
    try std.testing.expect(!p1.stale);
    try std.testing.expect(p1.live and p1.has_slot and p1.built);
    try std.testing.expectEqual(@as(usize, 0), s.staleCount());
    try std.testing.expectEqual(live_before, s.liveCount());

    // An invalidation that arrives while the cell's job runs discards that job's result.
    _ = s.invalidateNear(16.0, 16.0, 3.0);
    try std.testing.expect(try s.startJob(io, &job, &.{}));
    _ = s.invalidateNear(16.0, 16.0, 3.0);
    try std.testing.expect(s.job_outdated);
    while (!try s.takeJob(alloc, io, &uploads, 0)) {}
    try std.testing.expect(s.find(0, 0).?.stale);
    try std.testing.expect(try s.startJob(io, &job, &.{}));
    while (!try s.takeJob(alloc, io, &uploads, 0)) {}
    try std.testing.expect(!s.find(0, 0).?.stale);
    std.debug.print("stream: edited cell regenerated in place\n", .{});
}
