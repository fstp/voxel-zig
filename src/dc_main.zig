//! Dual-contouring world app: window, input, HUD, sky, streaming and save triggers. The field,
//! mesher, save format, renderer and player live in the engine modules (ADR 0022 / 8.4).

const std = @import("std");
const vz = @import("voxel_zig");
const sun_mod = vz.world.sun;
const foliage_anim = vz.world.foliage_animation;
const Vec3 = vz.math.Vec3;
const Mat4 = vz.math.Mat4;
const gfx = vz.gfx;
const sdl = @import("sdl3");
const gl = @import("gl");
const dcw = vz.world.dc_world;
const DcPlayer = vz.player.DcPlayer;
const WaterRenderer = vz.gfx.WaterRenderer;
const planar_reflection = vz.gfx.planar_reflection;
const GrassRenderer = vz.gfx.GrassRenderer;
const PropRenderer = vz.gfx.PropRenderer;
const scatter_mod = vz.world.scatter;
const blade_stream = vz.world.blade_stream;

const CHUNK: usize = dcw.CHUNK;
const PATCH: i32 = dcw.PATCH;
const BUILD_TAG = "dc-modules-1";

/// Monotonic nanoseconds for the app's own instrumentation. An extern `clock_gettime` against
/// this libc can land on a vDSO page that is resolved differently once a library is injected
/// (RenderDoc), which makes main-thread stamps non-monotonic in a way that looks like a 10 ms
/// stall in whichever block sits between two of them. `std.Io.Timestamp.now` goes through the
/// runtime's own clock and was monotonic under the same conditions.
fn nowNsIo(io: std.Io) i64 {
    const ts = std.Io.Timestamp.now(io, .awake);
    return @intCast(ts.nanoseconds);
}

/// GL_TIME_ELAPSED around one swap-frame section. The read is deferred one frame so the query is
/// already finished and costs no stall (ADR 0041/14.2).
const GpuQuery = struct {
    id: gl.uint = 0,
    active: bool = false,
    armed: bool = false,
    last_ms: f64 = 0,

    fn begin(self: *GpuQuery) void {
        if (self.id == 0) gl.GenQueries(1, @ptrCast(&self.id));
        gl.BeginQuery(gl.TIME_ELAPSED, self.id);
        self.active = true;
    }

    fn end(self: *GpuQuery) void {
        if (!self.active) return;
        gl.EndQuery(gl.TIME_ELAPSED);
        self.active = false;
        self.armed = true;
    }

    /// Blocks only until the frame that armed it has finished, which is at least one frame back.
    fn read(self: *GpuQuery) f64 {
        if (!self.armed) return self.last_ms;
        var ns: gl.uint = 0;
        gl.GetQueryObjectuiv(self.id, gl.QUERY_RESULT, @ptrCast(&ns));
        self.last_ms = @as(f64, @floatFromInt(ns)) / 1e6;
        self.armed = false;
        return self.last_ms;
    }
};

fn playerSave(p: DcPlayer) dcw.PlayerSave {
    return .{ .x = p.position.x, .y = p.position.y, .z = p.position.z, .yaw = p.yaw, .pitch = p.pitch, .flying = p.flying };
}

/// One resident terrain patch of the ring (task 15.36). The mesh itself lives in a `DcRenderer`
/// slot; this only remembers which cell the slot holds and whether it can be drawn.
///
/// A patch is never rebuilt because the player moved: the ring moves with him and only the
/// entering row is meshed, so the ground under his feet is the same vertices it was a frame ago.
/// `stale` keeps the previous mesh on screen while an edit re-meshes the cell that was carved.
const RingCell = struct {
    px: i32 = 0,
    pz: i32 = 0,
    state: enum { empty, queued, building, stale, ready } = .empty,
};

/// Slot holding that cell, if any.
fn ringSlotFor(ring: []const RingCell, px: i32, pz: i32) ?usize {
    for (ring, 0..) |c, i| {
        if (c.state != .empty and c.px == px and c.pz == pz) return i;
    }
    return null;
}

fn ringReady(ring: []const RingCell, px: i32, pz: i32) bool {
    const s = ringSlotFor(ring, px, pz) orelse return false;
    return ring[s].state == .ready or ring[s].state == .stale;
}

/// Picks the next patch to mesh: a stale cell first (the player is standing on it), then the
/// nearest cell of the ring that has no mesh yet. Returns null when the whole ring is resident.
fn ringPick(ring: []RingCell, base_x: i32, base_z: i32, step: i32, eye_x: f32, eye_z: f32, radius: i32) ?usize {
    for (ring, 0..) |c, i| {
        if (c.state == .stale) return i;
    }
    var best: ?usize = null;
    var best_d: f32 = std.math.inf(f32);
    var dz: i32 = -radius;
    while (dz <= radius) : (dz += 1) {
        var dx: i32 = -radius;
        while (dx <= radius) : (dx += 1) {
            const px = base_x + dx * step;
            const pz = base_z + dz * step;
            const slot = ringSlotFor(ring, px, pz) orelse continue;
            if (ring[slot].state != .queued) continue;
            const mx = @as(f32, @floatFromInt(px * @as(i32, @intCast(dcw.CHUNK)))) + 128.0;
            const mz = @as(f32, @floatFromInt(pz * @as(i32, @intCast(dcw.CHUNK)))) + 128.0;
            const d = (mx - eye_x) * (mx - eye_x) + (mz - eye_z) * (mz - eye_z);
            if (d < best_d) {
                best_d = d;
                best = slot;
            }
        }
    }
    return best;
}

/// Hands out a slot for a cell that is not resident (an empty one, else the one furthest from the
/// eye). The ring is sized so this cannot evict a cell that is still wanted.
fn ringAcquire(ring: []RingCell, eye_x: f32, eye_z: f32, px: i32, pz: i32) ?usize {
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
        const mx = @as(f32, @floatFromInt(c.px * @as(i32, @intCast(dcw.CHUNK)))) + 128.0;
        const mz = @as(f32, @floatFromInt(c.pz * @as(i32, @intCast(dcw.CHUNK)))) + 128.0;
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

/// Keeps the slot table in step with the ring around (cx,cz): a cell that leaves the ring stops
/// being drawn and frees its slot, a cell that enters gets one marked `.queued`.
fn ringSync(ring: []RingCell, base_x: i32, base_z: i32, step: i32, radius: i32, eye_x: f32, eye_z: f32) void {
    // Evict first, acquire second. The other order left no free slot on the frame the ring moved,
    // and the acquire then stole a resident cell - which made three cells rebuild forever.
    for (ring, 0..) |c, i| {
        if (c.state == .empty) continue;
        const inside = c.px >= base_x - radius * step and c.px <= base_x + radius * step and
            c.pz >= base_z - radius * step and c.pz <= base_z + radius * step;
        if (!inside and c.state != .building) ring[i] = .{};
    }
    var dz: i32 = -radius;
    while (dz <= radius) : (dz += 1) {
        var dx: i32 = -radius;
        while (dx <= radius) : (dx += 1) {
            const px = base_x + dx * step;
            const pz = base_z + dz * step;
            if (ringSlotFor(ring, px, pz) == null) _ = ringAcquire(ring, eye_x, eye_z, px, pz);
        }
    }
}

const HudStats = struct {
    fps: f64,
    frame_ms: f64,
    worst_ms: f64,
    sky_ms: f32,
    verts: usize,
    quads: usize,
    patch_x: i32,
    patch_z: i32,
    rebuilds: usize,
    player_x: f32,
    player_y: f32,
    player_z: f32,
    yaw: f32,
    pitch: f32,
    flying: bool,
    swimming: bool,
    on_ground: bool,
    grass: usize,
    parts: usize,
    dirty: usize,
    update_ms: f32,
    trees: usize,
    rocks: usize,
    snow: usize,
    shore: usize,
    fly_speed: f32,
    edits: usize,
    sun_hours: f32,
    sun_elevation: f32,
    sun_paused: bool,
};

/// The engine's HUD (baked atlas, panel behind the text), at a small scale for a 4K window.
fn drawHud(hud: *vz.gfx.Hud, width: i32, height: i32, s: HudStats) void {
    hud.begin(width, height);
    hud.scale = 0.85;
    hud.panel(0, 0, 900, 8 + 7 * hud.lineHeight(), 0.55);

    var buffer: [192]u8 = undefined;
    var y: f32 = 8;

    hud.setColour(1.0, 1.0, 0.6);
    if (std.fmt.bufPrint(&buffer, "FPS {d:.1}  FRAME {d:.2} MS  WORST {d:.2} MS  SKY {d:.2} MS", .{ s.fps, s.frame_ms, s.worst_ms, s.sky_ms })) |text| {
        hud.text(10, y, text);
    } else |_| {}
    y += hud.lineHeight();

    hud.setColour(0.85, 0.95, 1.0);
    if (std.fmt.bufPrint(&buffer, "VERTS {d}  QUADS {d}  PATCH {d},{d}  REBUILDS {d}", .{ s.verts, s.quads, s.patch_x, s.patch_z, s.rebuilds })) |text| {
        hud.text(10, y, text);
    } else |_| {}
    y += hud.lineHeight();

    hud.setColour(0.8, 0.8, 0.8);
    if (std.fmt.bufPrint(&buffer, "POS {d:.1} {d:.1} {d:.1}  YAW {d:.2}  PITCH {d:.2}", .{ s.player_x, s.player_y, s.player_z, s.yaw, s.pitch })) |text| {
        hud.text(10, y, text);
    } else |_| {}
    y += hud.lineHeight();

    hud.setColour(0.6, 0.9, 0.6);
    if (std.fmt.bufPrint(&buffer, "GRASS {d}  TREES {d}  ROCKS {d}  SNOW {d}  SHORE {d}", .{ s.grass, s.trees, s.rocks, s.snow, s.shore })) |text| {
        hud.text(10, y, text);
    } else |_| {}
    y += hud.lineHeight();

    hud.setColour(0.65, 0.9, 0.7);
    if (std.fmt.bufPrint(&buffer, "PARTS {d}  DIRTY {d}  BLADE UPD {d:.2} ms", .{ s.parts, s.dirty, s.update_ms })) |text| {
        hud.text(10, y, text);
    } else |_| {}
    y += hud.lineHeight();

    hud.setColour(1.0, 0.85, 0.45);
    const hours = @mod(s.sun_hours, 24.0);
    const hour: u32 = @intFromFloat(@floor(hours));
    const minute: u32 = @intFromFloat(@floor((hours - @floor(hours)) * 60.0));
    if (std.fmt.bufPrint(&buffer, "TIME {d:0>2}:{d:0>2}  SUN {d:.0}  {s}", .{
        hour, minute, s.sun_elevation, if (s.sun_paused) "PAUSED" else "RUNNING",
    })) |text| {
        hud.text(10, y, text);
    } else |_| {}
    y += hud.lineHeight();

    hud.setColour(0.7, 1.0, 0.7);
    const mode: []const u8 = if (s.flying) "FLY" else if (s.swimming) "SWIM" else "WALK";
    const where: []const u8 = if (s.flying) "AIR" else if (s.swimming) "WATER" else if (s.on_ground) "GROUND" else "AIR";
    if (std.fmt.bufPrint(&buffer, "{s}  {s}  FLY SPEED {d:.0}  EDITS {d}", .{
        mode, where, s.fly_speed, s.edits,
    })) |text| {
        hud.text(10, y, text);
    } else |_| {}
    y += hud.lineHeight();

    hud.setColour(0.6, 0.6, 0.6);
    if (std.fmt.bufPrint(&buffer, "F1 HUD  F FLY  TAB MOUSE  P PAUSE  ,/. TIME  1-4 DAWN/NOON/DUSK/MIDNIGHT", .{})) |text| {
        hud.text(10, y, text);
    } else |_| {}

    hud.setColour(0.55, 0.55, 0.55);
    hud.text(10, @as(f32, @floatFromInt(height)) - hud.lineHeight() - 4, "WASD MOVE  SHIFT SPRINT  SPACE JUMP/UP  CTRL DOWN  ESC QUIT");
    hud.end();
}

pub fn main(init: std.process.Init) !void {
    // VOXEL_DC_BG=magenta paints the background a colour that terrain shading cannot produce, so a
    // hole count can never be confused with a pixel that merely happens to land near the sky tone.
    // Sampling the background colour from the frame cannot make that distinction, and did not:
    // two builds with IDENTICAL geometry measured 74 vs 320 "hole" pixels purely from shading.
    const bg_magenta = if (init.environ_map.get("VOXEL_DC_BG")) |raw| raw.len > 0 and raw[0] == 'm' else false;
    const io = init.io;
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug_allocator.deinit();
    const alloc = debug_allocator.allocator();

    std.debug.print("dc spike {s}  {s}\n", .{ BUILD_TAG, @tagName(@import("builtin").mode) });
    // Debug is ~10x slower on the streaming path: a patch swap that costs 20 ms in ReleaseFast costs
    // 200+ in Debug, which reads as "fps drops to 7 when a new area loads". Say so once, loudly.
    if (@import("builtin").mode != .fast) {
        std.debug.print(
            "WARNING: this is a {s} build. Streaming costs ~10x more than ReleaseFast and will stall " ++
                "for ~200 ms per patch; build with -Doptimize=ReleaseFast to play.\n",
            .{@tagName(@import("builtin").mode)},
        );
    }

    // 4K by default: the point of the viewer is surface detail, and the panel is 3840x2160 at
    // 120 Hz. VOXEL_DC_SIZE=WxH overrides it for a quick low-res run.
    var win_w: i32 = 3840;
    var win_h: i32 = 2160;
    if (init.environ_map.get("VOXEL_DC_SIZE")) |raw| {
        if (std.mem.indexOfScalar(u8, raw, 'x')) |sep| {
            win_w = std.fmt.parseInt(i32, raw[0..sep], 10) catch win_w;
            win_h = std.fmt.parseInt(i32, raw[sep + 1 ..], 10) catch win_h;
        }
    }
    var window = try gfx.Window.init(.{
        .title = "voxel-zig dc spike",
        .width = win_w,
        .height = win_h,
        .vsync = true,
    });
    defer window.deinit();
    // A native-4K window plus decorations does not fit a 4K screen; borderless at the top-left
    // uses the whole panel and leaves the window manager nothing to clip.
    _ = sdl.SDL_SetWindowBordered(window.handle, false);
    _ = sdl.SDL_SetWindowPosition(window.handle, 0, 0);
    window.syncSize();
    // A 4K window at 120 Hz keeps this GPU at ~99 % and the fans at 3.2k RPM. The viewer does not
    // need 120 fps, so ask for every second refresh (60) instead. VOXEL_DC_FPS=120 restores it.
    var target_fps: u32 = 60;
    if (init.environ_map.get("VOXEL_DC_FPS")) |raw| {
        target_fps = std.fmt.parseInt(u32, raw, 10) catch target_fps;
    }
    _ = sdl.SDL_GL_SetSwapInterval(if (target_fps >= 120) 1 else 2);
    var swap_interval: c_int = -1;
    _ = sdl.SDL_GL_GetSwapInterval(&swap_interval);
    std.debug.print("fps cap {d} via swap interval {d}\n", .{ target_fps, swap_interval });

    // The engine loads its GL entry points into a ProcTable; without this every gl call
    // below is a null pointer, which is what segfaulted the first build.
    try vz.gl.init();

    // The engine's own input and HUD rather than copies: the controls should feel like the block
    // world (0.0022 rad/px look, clamped pitch, wheel fly speed, Tab releases the mouse).
    var input = vz.Input.init();
    input.setRelativeMouse(&window, true);
    var hud = try vz.gfx.Hud.init();
    defer hud.deinit();
    var show_hud = true;

    // ADR 0022: the save is a small line-based text file holding the player, the sun time and the
    // sphere edits. F5 writes it and quitting writes it; a missing file is a fresh world.
    const save_path = init.environ_map.get("VOXEL_DC_SAVE") orelse "dc_world.sav";
    var loaded = dcw.loadWorld(alloc, init.io, save_path) catch |err| blk: {
        std.debug.print("save load failed ({s}); starting fresh\n", .{@errorName(err)});
        break :blk dcw.LoadedWorld{};
    };
    defer loaded.deinit(alloc);
    var edits = loaded.edits;
    loaded.edits = .empty;
    defer edits.deinit(alloc);

    // The engine's own sky and volumetric clouds (ADR 0010), ported rather than reimplemented:
    // the point of the spike is to judge the DC surface, and it should be lit by the same sky the
    // block world uses so the two are comparable by eye.
    var sky = try vz.gfx.SkyRenderer.init();
    defer sky.deinit();
    // Physical sky and aerial perspective (ADR 0073). VOXEL_ATMOS=0 keeps the hand-authored ramp.
    var sky_model = try vz.gfx.SkyModel.init();
    defer sky_model.deinit();
    // The physical atmosphere is the default now (ADR 0073). VOXEL_ATMOS=0 falls back to the
    // hand-authored ramp plus the analytic aerial perspective of ADR 0072.
    var use_atmos_lut = true;
    // The aerial LUT is the default now; VOXEL_AP=0 falls back to the analytic aerial perspective
    // from ADR 0072. VOXEL_AP_DEBUG prints the LUT against the CPU mirror once.
    var use_ap_lut = true;
    if (init.environ_map.get("VOXEL_AP")) |raw| {
        if (raw.len > 0 and raw[0] == '0') use_ap_lut = false;
    }
    if (init.environ_map.get("VOXEL_ATMOS")) |raw| {
        if (raw.len > 0 and raw[0] == '0') use_atmos_lut = false;
    }
    sky.use_lut = use_atmos_lut;
    sky.lut_tex = sky_model.skyview_tex;
    sky.lut_scale = 1.0;
    // The high cirrus deck is gone (ADR 0021). The replacement is a horizon haze band in the sky
    // plus analytic height fog / aerial perspective on the terrain. VOXEL_ATMOSPHERE=0 turns both
    // off for A/B screenshots.
    var atmosphere = true;
    if (init.environ_map.get("VOXEL_ATMOSPHERE")) |raw| {
        if (raw.len > 0 and raw[0] == '0') atmosphere = false;
    }
    sky.atmosphere = atmosphere;
    var sun = sun_mod.Sun.init();
    // ADR 0009: noon sits at t = 0.30 of the 300 s cycle. VOXEL_DC_SUN pins another time for the
    // dawn/noon/dusk acceptance shots.
    var sun_time: f32 = loaded.sun_time orelse 0.30;
    if (init.environ_map.get("VOXEL_DC_SUN")) |raw| sun_time = std.fmt.parseFloat(f32, raw) catch sun_time;

    // VOXEL_DETAIL=0 is the A/B for 7.3: it skips the procedural noise and bump in the terrain
    // fragment shader, leaving the per-vertex material colours flat.
    var detail: f32 = 1.0;
    if (init.environ_map.get("VOXEL_DETAIL")) |raw| {
        if (raw.len > 0 and raw[0] == '0') detail = 0.0;
    }
    // VOXEL_SURFACES=0 is the A/B for 10.8: snow above the snow line, mud/wetness around the sea.
    var surfaces: f32 = 1.0;
    if (init.environ_map.get("VOXEL_SURFACES")) |raw| {
        if (raw.len > 0 and raw[0] == '0') surfaces = 0.0;
    }
    // The snow line went up with the plains: at 68 the open ground kept a white cap that made the
    // whole map read as alpine no matter what the height field did.
    const snow_line: f32 = 74.0;
    const mud_band: f32 = 1.4;
    var ao_enabled = true;
    if (init.environ_map.get("VOXEL_AO")) |raw| {
        if (raw.len > 0 and raw[0] == '0') ao_enabled = false;
    }
    sun.setTime(sun_time);
    // Start still so a screenshot/test is reproducible; P resumes the 300 s cycle, comma and
    // period scrub it, and 1-4 jump to dawn/noon/dusk/midnight.
    sun.paused = true;
    std.debug.print("sun time {d:.3} elevation {d:.1} deg paused={s}\n", .{ sun_time, sun.elevation(), if (sun.paused) "true" else "false" });
    var cloud_shift = Vec3.init(0, 0, 0);
    var water_clock: f32 = 0;
    var inside_warned: bool = false;
    var vp_inv_warned: bool = false;
    var ap_debug_done: bool = false;
    var atmos_print_done: bool = false;
    // Height-fog coefficients: a thin layer hugging the low ground, scale height 25 m, reaching
    // ~40 % at 200 m from the eye at terrain height. Density is a tuning constant, not a physical
    // atmosphere constant (ADR 0021).
    const fog_density: f32 = 0.0045;
    const fog_height: f32 = 20.0;
    const fog_base: f32 = 30.0;
    // The distance veil: a MAXIMUM optical depth reached about 170 m past `fog_veil_start`, so the
    // far field converges to one haze value instead of fading to white (ADR 0072). The height layer
    // alone leaves 73% contrast at the 256 m patch edge, which is what made the world end in a line.
    var fog_veil: f32 = 2.6;
    if (init.environ_map.get("VOXEL_FOG_VEIL")) |raw| {
        fog_veil = std.fmt.parseFloat(f32, raw) catch fog_veil;
    }
    // Far distance the aerial-perspective LUT covers. Past this the last slice is reused; 2.5 km
    // is well beyond the 256 m patch, so the haze has fully converged by the edge.
    var ap_far: f32 = 2500.0;
    if (init.environ_map.get("VOXEL_AP_FAR")) |raw| {
        ap_far = std.fmt.parseFloat(f32, raw) catch ap_far;
    }
    var fog_veil_start: f32 = 70.0;
    if (init.environ_map.get("VOXEL_FOG_VEIL_START")) |raw| {
        fog_veil_start = std.fmt.parseFloat(f32, raw) catch fog_veil_start;
    }

    var all_verts: std.ArrayList(dcw.Vertex) = .empty;
    defer all_verts.deinit(alloc);
    var all_idx: std.ArrayList(u32) = .empty;
    defer all_idx.deinit(alloc);

    // Spawn standing on the surface at the patch's south-east corner, looking back across it.
    const spawn_x: f32 = 48.0;
    const spawn_z: f32 = 48.0;
    // Spawn flying 40 m above the surface looking across the patch, the way the orbit view saw it.
    // F drops into walk mode and the height-field physics takes over.
    var player = DcPlayer{
        .position = Vec3.init(spawn_x, DcPlayer.groundAt(spawn_x, spawn_z) + 40.0, spawn_z),
        .yaw = -0.785,
        .pitch = -0.18,
        .flying = true,
    };
    if (loaded.player) |ps| {
        player.position = Vec3.init(ps.x, ps.y, ps.z);
        player.yaw = ps.yaw;
        player.pitch = ps.pitch;
        player.flying = ps.flying;
    }
    // VOXEL_DC_POS="x y z yaw pitch": place the camera exactly, for looking at one thing (water,
    // a shoreline, a tree) without flying there by hand.
    if (init.environ_map.get("VOXEL_DC_POS")) |raw| {
        var it = std.mem.tokenizeAny(u8, raw, " ,");
        var vals: [5]f32 = undefined;
        var n: usize = 0;
        while (n < 5) : (n += 1) {
            const tok = it.next() orelse break;
            vals[n] = std.fmt.parseFloat(f32, tok) catch 0.0;
        }
        if (n == 5) {
            player.position = Vec3.init(vals[0], vals[1], vals[2]);
            player.yaw = vals[3];
            player.pitch = vals[4];
            player.flying = true;
        } else if (n == 4) {
            // "x z yaw pitch": stand just above whatever is there (or just above the sea if it is
            // water), which is the quick way to get a ground-level look at a shoreline.
            const y = @max(dcw.heightAt(vals[0], vals[1]), dcw.SEA_LEVEL) + 1.8;
            player.position = Vec3.init(vals[0], y, vals[1]);
            player.yaw = vals[2];
            player.pitch = vals[3];
            player.flying = true;
        }
    }
    // A save made against an older height field can leave the player under the surface, and back
    // faces are culled, so the world reads as open sky (ADR 0071). Lift to the surface instead of
    // spawning buried: the field changed under the save when the ridged mountains went in (ADR 0067).
    {
        const ground_y = @max(dcw.heightAt(player.position.x, player.position.z), dcw.SEA_LEVEL);
        const eye = 1.8;
        if (player.position.y < ground_y + eye) {
            std.debug.print("spawn: lifted {d:.1} m to the surface at ({d:.0},{d:.0})\n", .{
                ground_y + eye - player.position.y,
                player.position.x,
                player.position.z,
            });
            player.position.y = ground_y + eye;
        }
    }
    var camera = vz.Camera{ .fov_y_deg = 70, .near = 0.1, .far = 1000 };
    var patch_origin: i32 = @divFloor(@as(i32, @intFromFloat(player.position.x)), @as(i32, @intCast(CHUNK))) - @divFloor(PATCH, 2);
    var patch_origin_z: i32 = @divFloor(@as(i32, @intFromFloat(player.position.z)), @as(i32, @intCast(CHUNK))) - @divFloor(PATCH, 2);
    std.debug.print("world: {d} edits from {s}\n", .{ edits.items.len, save_path });
    // Double buffering: the new patch is built a few chunks per frame into `next_*` while the old
    // one keeps rendering. Swapping only when it is complete means no frame ever sees a half-built
    // patch, and no frame pays the full 40-50 ms.
    var next_verts: std.ArrayList(dcw.Vertex) = .empty;
    defer next_verts.deinit(alloc);
    var next_idx: std.ArrayList(u32) = .empty;
    defer next_idx.deinit(alloc);
    var pending = false;
    var pending_x: i32 = 0;
    var pending_z: i32 = 0;
    var pending_cursor: i32 = 0;

    // 3x3 ring (task 15.36): the centre patch and its eight neighbours stay resident, so the world
    // does not end 128 m from the player and no patch is rebuilt under him. Nearest missing cell is
    // meshed first, four chunks a frame.
    const RING_R: i32 = 1;
    const RING_N: usize = (2 * RING_R + 1) * (2 * RING_R + 1);
    comptime {
        if (RING_N != vz.gfx.DcRenderer.RING_SLOTS) @compileError("ring size and renderer slots disagree");
    }
    var ring: [RING_N]RingCell = @splat(.{});
    // Props per resident cell, and their union - what is drawn. Trees, rocks, snow and shore are
    // world-anchored instances, so a union of nine cells is one instance list, not nine draws
    // (15.36c).
    var ring_props: [RING_N]scatter_mod.Scatter = @splat(.{});
    var ring_props_built: [RING_N]bool = @splat(false);
    var props_union: scatter_mod.Scatter = .{};
    var props_union_dirty = true;
    var ring_build: ?usize = null;
    var ring_cursor: i32 = 0;
    var ring_up_v: usize = 0;
    var ring_up_i: usize = 0;
    var rebuilds: usize = 0;
    const seed_x = @divFloor(patch_origin, PATCH) * PATCH;
    const seed_z = @divFloor(patch_origin_z, PATCH) * PATCH;
    const first = try dcw.meshPatch(alloc, edits.items, seed_x, seed_z, &all_verts, &all_idx);
    const all_verts_s = all_verts.items;
    const all_idx_s = all_idx.items;
    std.debug.print("DC viewer: {d} verts, {d} quads over {d} skirted chunks\n", .{ all_verts_s.len, first.quads, PATCH * PATCH });
    // VOXEL_DC_MESH_CHECK=1: the rendered mesh against the analytic field. Props are placed on
    // heightAt, so a mesh that sits below the field by metres on ridges is exactly what makes rocks
    // and snow patches appear to float there.
    if (init.environ_map.get("VOXEL_DC_MESH_CHECK") != null) {
        var above: f32 = 0;
        var below: f32 = 0;
        var ax: f32 = 0;
        var az: f32 = 0;
        for (all_verts_s) |v| {
            const h = dcw.heightAt(v.pos[0], v.pos[2]);
            const d = h - v.pos[1];
            if (d > above) {
                above = d;
                ax = v.pos[0];
                az = v.pos[2];
            }
            if (d < below) below = d;
        }
        std.debug.print("mesh check: field above mesh by {d:.2} m at ({d:.0},{d:.0}); field below mesh by {d:.2} m\n", .{ above, ax, az, -below });
    }
    std.debug.print("kernel: emitted {d}, skipped_missing {d}, skipped_bounds {d}, ambiguous cells {d}, degenerate quads {d}, min tri area {d:.6}\n", .{
        first.quads, first.skipped_missing, first.skipped_bounds, first.ambiguous, first.degenerate, first.min_area,
    });
    try dcw.diagnoseMesh(alloc, all_verts_s, all_idx_s, patch_origin, patch_origin_z);
    {
        const dup = try dcw.countNearDuplicates(alloc, all_verts_s);
        std.debug.print("duplicates: exact {d}, near (<0.5 block, >1e-5) {d}\n", .{ dup.exact, dup.near });
    }

    // Streaming plan step 1 and 2: a rebuild is just a second call, so prove that first.
    // Identical counts mean the build is a pure function of the origin; the timing says what a
    // chunk crossing would cost if it ran synchronously on this thread.
    var probe_verts: std.ArrayList(dcw.Vertex) = .empty;
    defer probe_verts.deinit(alloc);
    var probe_idx: std.ArrayList(u32) = .empty;
    defer probe_idx.deinit(alloc);
    const t_rebuild = nowNsIo(io);
    const probe = try dcw.meshPatch(alloc, edits.items, patch_origin, patch_origin_z, &probe_verts, &probe_idx);
    const rebuild_ms = @as(f64, @floatFromInt(nowNsIo(io) - t_rebuild)) / 1e6;
    const identical = probe_verts.items.len == all_verts_s.len and probe_idx.items.len == all_idx_s.len and probe.quads == first.quads;
    std.debug.print("rebuild: {d} quads in {d:.1} ms, identical to the first build: {}\n", .{ probe.quads, rebuild_ms, identical });

    // The AO map lives here (not in the swap) so a refresh is built before the frame that uses it.
    var ao_work: ?[]u8 = null;
    defer if (ao_work) |buf| alloc.free(buf);
    var renderer = try vz.gfx.DcRenderer.init();
    renderer.debug_snow = init.environ_map.get("VOXEL_DEBUG_SNOW") != null;
    defer renderer.deinit();
    // The centre patch goes straight into its ring slot; the eight neighbours are meshed while the
    // first seconds run, so nothing is ever rebuilt under the player (task 15.36).
    renderer.setAoEnabled(ao_enabled);
    {
        const slot = ringAcquire(&ring, player.position.x, player.position.z, seed_x, seed_z) orelse 0;
        renderer.beginSlotUpload(slot, all_verts_s.len, all_idx_s.len);
        renderer.uploadSlotSlice(slot, all_verts_s, all_idx_s, 0, all_verts_s.len, 0, all_idx_s.len);
        renderer.setSlotCount(slot, all_idx_s.len);
        renderer.setSlotVertexCount(slot, all_verts_s.len);
        renderer.front = slot;
        ring[slot].state = .ready;
    }
    if (ao_enabled) {
        const ao_t0 = nowNsIo(io);
        ao_work = try vz.world.heightfield_ao.build(
            alloc,
            @floatFromInt(patch_origin * @as(i32, @intCast(CHUNK))),
            @floatFromInt(patch_origin_z * @as(i32, @intCast(CHUNK))),
            @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))),
        );
        renderer.uploadAo(
            renderer.front,
            ao_work.?,
            @floatFromInt(patch_origin * @as(i32, @intCast(CHUNK))),
            @floatFromInt(patch_origin_z * @as(i32, @intCast(CHUNK))),
            @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))),
        );
        std.debug.print("ao: 64x64 in {d:.2} ms\n", .{@as(f64, @floatFromInt(nowNsIo(io) - ao_t0)) / 1e6});
    }

    const scatter_t0 = nowNsIo(io);
    var scatter = try scatter_mod.buildProps(
        alloc,
        edits.items,
        @floatFromInt(patch_origin * @as(i32, @intCast(CHUNK))),
        @floatFromInt(patch_origin_z * @as(i32, @intCast(CHUNK))),
        @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))),
    );
    std.debug.print("scatter props: {d} trees, {d} bushes, {d} rocks, {d} snow, {d} shore in {d:.1} ms\n", .{
        scatter.trees.items.len,
        scatter.bushes.items.len,
        scatter.rocks.items.len,
        scatter.snow.items.len,
        scatter.shore.items.len,
        @as(f64, @floatFromInt(nowNsIo(io) - scatter_t0)) / 1e6,
    });
    // VOXEL_DC_MESH_CHECK=1 also compares props with the field: a prop whose origin sits metres
    // above heightAt is what reads as floating, whatever placed it.
    if (init.environ_map.get("VOXEL_DC_MESH_CHECK") != null) {
        var worst: f32 = -1e9;
        var wx: f32 = 0;
        var wz: f32 = 0;
        var wy: f32 = 0;
        inline for (.{ scatter.rocks, scatter.snow, scatter.bushes, scatter.trees }) |list| {
            for (list.items) |p| {
                const d = p.pos[1] - dcw.heightAt(p.pos[0], p.pos[2]);
                if (d > worst) {
                    worst = d;
                    wx = p.pos[0];
                    wy = p.pos[1];
                    wz = p.pos[2];
                }
            }
        }
        std.debug.print("prop check: worst prop is {d:.2} m above the field at ({d:.0},{d:.0}) y {d:.1}\n", .{ worst, wx, wz, wy });
        // The props and the terrain must cover the same rect. A mismatch here is what puts a band of
        // props at heights that belong to a different part of the world.
        var lo_x: f32 = 1e9;
        var hi_x: f32 = -1e9;
        var lo_z: f32 = 1e9;
        var hi_z: f32 = -1e9;
        inline for (.{ scatter.rocks, scatter.snow, scatter.trees }) |list| {
            for (list.items) |p| {
                lo_x = @min(lo_x, p.pos[0]);
                hi_x = @max(hi_x, p.pos[0]);
                lo_z = @min(lo_z, p.pos[2]);
                hi_z = @max(hi_z, p.pos[2]);
            }
        }
        // For the highest props, the nearest terrain VERTEX in the built mesh. This is the check
        // that separates "the rock is above a hole in the mesh" from "the ground behind the crest is
        // simply hidden".
        {
            var probe_list = scatter.rocks.items;
            var count: usize = 0;
            while (count < 6 and count < probe_list.len) : (count += 1) {
                var bi: usize = count;
                for (count + 1..probe_list.len) |i| {
                    if (probe_list[i].pos[1] > probe_list[bi].pos[1]) bi = i;
                }
                const tmp = probe_list[count];
                probe_list[count] = probe_list[bi];
                probe_list[bi] = tmp;
                const p = probe_list[count];
                var best_d2: f32 = 1e18;
                var best_y: f32 = 0;
                for (all_verts_s) |v| {
                    const dx = v.pos[0] - p.pos[0];
                    const dz = v.pos[2] - p.pos[2];
                    const d2 = dx * dx + dz * dz;
                    if (d2 < best_d2) {
                        best_d2 = d2;
                        best_y = v.pos[1];
                    }
                }
                std.debug.print("rock {d:.0},{d:.0}: y {d:.1}  nearest mesh y {d:.1}  ({d:.2} m away)\n", .{
                    p.pos[0], p.pos[2], p.pos[1], best_y, @sqrt(best_d2),
                });
            }
        }
        std.debug.print("prop rect: x {d:.0}..{d:.0}  z {d:.0}..{d:.0}   patch: x {d:.0}..{d:.0}  z {d:.0}..{d:.0}\n", .{
            lo_x, hi_x, lo_z, hi_z,
            @as(f32, @floatFromInt(patch_origin * @as(i32, @intCast(CHUNK)))),
            @as(f32, @floatFromInt((patch_origin + PATCH) * @as(i32, @intCast(CHUNK)))),
            @as(f32, @floatFromInt(patch_origin_z * @as(i32, @intCast(CHUNK)))),
            @as(f32, @floatFromInt((patch_origin_z + PATCH) * @as(i32, @intCast(CHUNK)))),
        });
    }
    // VOXEL_PROP_DUMP=1 lists the largest rocks of the starting patch with their world positions.
    // Verification poses need a boulder that is provably in frame: aiming by eye kept producing
    // captures of grass and forest that proved nothing about the stone shader.
    if (init.environ_map.get("VOXEL_PROP_DUMP")) |raw| {
        if (raw.len > 0 and raw[0] == '1') {
            std.debug.print("prop dump: {d} rocks, {d} trees, {d} bushes\n", .{ scatter.rocks.items.len, scatter.trees.items.len, scatter.bushes.items.len });
            var shown: usize = 0;
            var threshold: f32 = 0.0;
            while (shown < 12) : (shown += 1) {
                var best: ?usize = null;
                for (scatter.rocks.items, 0..) |p, i| {
                    if (p.scale <= threshold) continue;
                    if (best == null or p.scale > scatter.rocks.items[best.?].scale) best = i;
                }
                if (best == null) break;
                const p = scatter.rocks.items[best.?];
                const proud = (1.0 - scatter_mod.ROCK_SINK) * scatter_mod.ROCK_HEIGHT * p.scale;
                std.debug.print("  rock {d}: pos ({d:.1}, {d:.2}, {d:.1}) scale {d:.2} rising ~{d:.2} m\n", .{ best.?, p.pos[0], p.pos[1], p.pos[2], p.scale, proud });
                threshold = p.scale;
                if (p.scale < 1.0) break; // smaller than a boulder: stop, the rest is scree
            }
            // What is actually within arm's reach of the loaded pose. A close-up pose that frames no
            // stone at all is a bad test, not a failing shader.
            var near: usize = 0;
            for (scatter.rocks.items) |p| {
                const dx = p.pos[0] - player.position.x;
                const dz = p.pos[2] - player.position.z;
                if (dx * dx + dz * dz < 9.0) {
                    near += 1;
                    std.debug.print("  near rock: pos ({d:.2}, {d:.2}, {d:.2}) scale {d:.2} rising ~{d:.2} m\n", .{ p.pos[0], p.pos[1], p.pos[2], p.scale, (1.0 - scatter_mod.ROCK_SINK) * scatter_mod.ROCK_HEIGHT * p.scale });
                }
            }
            std.debug.print("  rocks within 3 m of the player: {d}\n", .{near});
        }
    }
    defer scatter.deinit(alloc);
    var grass = try GrassRenderer.init();
    defer grass.deinit();
    // Blade partitions: the same stream the patch swap uses, run to completion once at startup.
    // 4M instances is the tuned default. VOXEL_BLADES_CAP moves it without a rebuild: a denser
    // world needs a bigger buffer, and a too-small one now degrades (drops cells) instead of
    // dying with error.BufferFull.
    var blade_capacity: usize = 4_000_000;
    if (init.environ_map.get("VOXEL_BLADES_CAP")) |raw| {
        blade_capacity = std.fmt.parseInt(usize, std.mem.trim(u8, raw, " \t"), 10) catch blade_capacity;
    }
    var stream = try blade_stream.Stream.init(alloc, blade_capacity);
    defer stream.deinit(alloc);
    // The blocker index is built from the props that were just placed, once per patch (not per
    // 32 m cell). Without it the stream still builds blades, it just cannot reject them.
    try stream.setBlockers(alloc, scatter.trees.items, scatter.bushes.items, scatter.rocks.items);
    // The stream is mutated in place by begin/step/commit/takeJob; taking the pointer once here
    // keeps that explicit for the compiler's "never mutated" check.
    const stream_ptr = &stream;
    _ = stream_ptr;
    var uploads: std.ArrayList(blade_stream.Upload) = .empty;
    defer uploads.deinit(alloc);
    {
        const st = nowNsIo(io);
        const patch_min_x = @as(f32, @floatFromInt(patch_origin * @as(i32, @intCast(CHUNK))));
        const patch_min_z = @as(f32, @floatFromInt(patch_origin_z * @as(i32, @intCast(CHUNK))));
        // Startup is synchronous: build every partition at once, then hand them to the GPU.
        stream.begin(patch_origin, patch_origin_z, PATCH, patch_min_x + 128.0, patch_min_z + 128.0);
        while (!(try stream.step(alloc, edits.items, 1 << 30, &uploads))) {}
        _ = stream.commit(alloc);
        grass.ensureCapacity(blade_capacity);
        for (uploads.items) |u| grass.uploadRange(u.offset, u.blades);
        std.debug.print("blades: {d} partitions, {d} instances, slots {d}/{d}, built in {d:.1} ms\n", .{
            stream.liveCount(), stream.liveBlades(), stream.used, blade_capacity,
            @as(f64, @floatFromInt(nowNsIo(io) - st)) / 1e6,
        });
        uploads.clearRetainingCapacity();

        // VOXEL_BLADE_CHECK=1: prove the streamed partitions carry exactly the instances of a
        // whole-patch build. Order-independent: count plus a commutative sum of per-blade hashes.
        if (init.environ_map.get("VOXEL_BLADE_CHECK")) |raw| {
            if (raw.len > 0 and raw[0] == '1') {
                const ct = nowNsIo(io);
                var ref = try scatter_mod.build(alloc, edits.items, patch_min_x, patch_min_z, @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))));
                defer ref.deinit(alloc);
                var stream_sum: u64 = 0;
                for (stream.parts.items) |*pp| {
                    if (!pp.live) continue;
                    for (pp.blades.items) |b| {
                        var hh = std.hash.Wyhash.init(0);
                        hh.update(std.mem.asBytes(&b));
                        stream_sum +%= hh.final();
                    }
                }
                var ref_sum: u64 = 0;
                for (ref.blades.items) |b| {
                    var hh = std.hash.Wyhash.init(0);
                    hh.update(std.mem.asBytes(&b));
                    ref_sum +%= hh.final();
                }
                std.debug.print("blade check: stream {d} blades sum {x}, full build {d} blades sum {x}, equal {}\n", .{
                    stream.liveBlades(), stream_sum, ref.blades.items.len, ref_sum,
                    stream.liveBlades() == ref.blades.items.len and stream_sum == ref_sum,
                });
                std.debug.print("blade check took {d:.1} ms\n", .{@as(f64, @floatFromInt(nowNsIo(io) - ct)) / 1e6});
            }
        }
    }
    var props = try PropRenderer.init(alloc);
    defer props.deinit(alloc);
    props.uploadRocks(alloc, scatter.rocks.items);
    props.uploadBushes(scatter.bushes.items);
    props.uploadSnow(scatter.snow.items);
    props.uploadShore(scatter.shore.items);
    // Hero prop: draw the nearest scatter rocks from an imported GLB with its albedo + normal map.
    // Off by default; the procedural rock layer is untouched when the flag is absent.
    // ADR 0051: an imported, UV-mapped rock replaces the procedural scatter rock.
    if (init.environ_map.get("VOXEL_ROCK_GLB")) |path| {
        if (path.len > 0) {
            const tris = props.replaceRockMeshFromGlb(alloc, io, path, 0.6, 2.2) catch |err| blk: {
                std.debug.print("rock glb: failed to load {s} ({s}); procedural rock kept\n", .{ path, @errorName(err) });
                break :blk 0;
            };
            if (tris > 0) std.debug.print("rock glb: {s} as the rock mesh, {d} triangles, scaled to 1.2 m\n", .{ path, tris });
        }
    }
    // ADR 0052: the full-resolution imported rock is the default near-rock mesh. It used to need
    // VOXEL_HERO_GLB to be set by hand, which is why "the new rocks" were often not there at all.
    // Set VOXEL_HERO_GLB="" to force the procedural rocks.
    const hero_glb_path: []const u8 = init.environ_map.get("VOXEL_HERO_GLB") orelse "assets/moon_rock_02.glb";
    if (hero_glb_path.len > 0) {
        const path = hero_glb_path;
        if (path.len > 0) {
            // 1.0 m wide matches the procedural rock (2 * ROCK_RADIUS); the two meshes swap at the
            // hero cutoff, so a size mismatch there is a visible pop rather than a detail.
            const tris = props.loadHeroGlb(alloc, io, path, 1.0) catch |err| blk: {
                std.debug.print("hero glb: failed to load {s} ({s}); procedural rocks kept\n", .{ path, @errorName(err) });
                break :blk 0;
            };
            if (tris > 0) std.debug.print("hero glb: {s} loaded, {d} triangles\n", .{ path, tris });
        }
    }
    if (init.environ_map.get("VOXEL_HERO_NORMAL")) |raw| {
        if (raw.len > 0 and raw[0] == '0') props.hero_use_normal = false;
    }
    // Task 15.6: the near trees come from Modular Tree (tools/tree_gen/gen_tree.py) as a bark mesh
    // plus an alpha-tested leaf-card mesh. Both default to the committed assets; VOXEL_HERO_TREE=""
    // turns the tier off and VOXEL_HERO_TREE_BARK/_LEAVES point it at another pair.
    const hero_tree_bark: []const u8 = init.environ_map.get("VOXEL_HERO_TREE_BARK") orelse "assets/trees/pine_hero_bark.glb";
    const hero_tree_leaf: []const u8 = init.environ_map.get("VOXEL_HERO_TREE_LEAVES") orelse "assets/trees/pine_hero_leaves.glb";
    const hero_tree_on = if (init.environ_map.get("VOXEL_HERO_TREE")) |raw| !(raw.len > 0 and raw[0] == '0') else true;
    if (hero_tree_on and hero_tree_bark.len > 0 and hero_tree_leaf.len > 0) {
        const levels = [_]struct { bark: []const u8, leaf: []const u8 }{
            .{ .bark = hero_tree_bark, .leaf = hero_tree_leaf },
            .{
                .bark = init.environ_map.get("VOXEL_HERO_TREE_L1_BARK") orelse "assets/trees/pine_hero_l1_bark.glb",
                .leaf = init.environ_map.get("VOXEL_HERO_TREE_L1_LEAVES") orelse "assets/trees/pine_hero_l1_leaves.glb",
            },
            .{
                .bark = init.environ_map.get("VOXEL_HERO_TREE_L2_BARK") orelse "assets/trees/pine_hero_l2_bark.glb",
                .leaf = init.environ_map.get("VOXEL_HERO_TREE_L2_LEAVES") orelse "assets/trees/pine_hero_l2_leaves.glb",
            },
            .{
                .bark = init.environ_map.get("VOXEL_HERO_TREE_L3_BARK") orelse "assets/trees/pine_hero_l3_bark.glb",
                .leaf = init.environ_map.get("VOXEL_HERO_TREE_L3_LEAVES") orelse "assets/trees/pine_hero_l3_leaves.glb",
            },
        };
        var levels_loaded: usize = 0;
        for (levels, 0..) |lp, level| {
            if (lp.bark.len == 0 or lp.leaf.len == 0) break;
            // A level that is missing (or fails to parse) ends the chain; the tier degrades to the
            // levels that did load rather than falling back to the procedural trees entirely.
            const tris = props.loadHeroTreeLevel(alloc, io, level, lp.bark, lp.leaf, 6.5) catch |err| {
                if (level == 0) {
                    std.debug.print("hero trees: failed to load {s} + {s} ({s}); procedural trees kept\n", .{ lp.bark, lp.leaf, @errorName(err) });
                    break;
                }
                std.debug.print("hero trees: L{d} unavailable ({s}: {s}), chain stops at {d} level(s)\n", .{ level, lp.bark, @errorName(err), levels_loaded });
                break;
            };
            levels_loaded += 1;
            std.debug.print("hero trees: L{d} {d} triangles across bark+leaves\n", .{ level, tris });
        }
    }
    // Diagnostic: move the hero cutoff, so the swap can be put in the middle of one frame.
    if (init.environ_map.get("VOXEL_HERO_TREE_DISTANCE")) |raw| {
        props.hero_tree_distance = std.fmt.parseFloat(f32, std.mem.trim(u8, raw, " \t")) catch props.hero_tree_distance;
    }
    props.updateHeroTreeBands();
    // Diagnostic: pin every tree to one level (0-3). With VOXEL_ANIM=0 the scene is static, so two
    // captures at the same pose differ only by the level: that is what tools/lod_metric.py measures.
    if (init.environ_map.get("VOXEL_HERO_TREE_PIN")) |raw| {
        const v = std.fmt.parseInt(u8, std.mem.trim(u8, raw, " \t"), 10) catch 255;
        if (v <= 3) props.hero_tree_pin = v;
    }
    // Diagnostic: dissolve half-width in metres. 0 disables the cross-fade, which is how the
    // "some trees look half transparent" reports get attributed to the dissolve or to the cards.
    if (init.environ_map.get("VOXEL_HERO_TREE_FADE")) |raw| {
        props.hero_tree_fade = std.fmt.parseFloat(f32, std.mem.trim(u8, raw, " \t")) catch props.hero_tree_fade;
    }
    // Diagnostic: comma-separated band cutoffs, so all three levels and both dissolve windows can be
    // put inside one frame (e.g. VOXEL_HERO_TREE_BANDS=5,8,11 at the forest spawn).
    if (init.environ_map.get("VOXEL_HERO_TREE_BANDS")) |raw| {
        var it = std.mem.splitScalar(u8, raw, ',');
        var i: usize = 0;
        while (it.next()) |tok| : (i += 1) {
            if (i >= props.hero_tree_bands.len) break;
            props.hero_tree_bands[i] = std.fmt.parseFloat(f32, std.mem.trim(u8, tok, " \t")) catch props.hero_tree_bands[i];
        }
        std.debug.print("hero tree bands (override): {d:.1} / {d:.1} / {d:.1} m\n", .{ props.hero_tree_bands[0], props.hero_tree_bands[1], props.hero_tree_bands[2] });
    }
    // Diagnostic: per-second line with the trees drawn per level and the triangles they submit, so
    // a band sweep can be costed from one log instead of from the HUD and mental arithmetic.
    if (init.environ_map.get("VOXEL_HERO_TREE_STATS")) |raw| {
        props.hero_tree_stats = !(raw.len > 0 and raw[0] == '0');
    }
    if (init.environ_map.get("VOXEL_HERO_TREE_NEAR")) |raw| {
        props.hero_tree_near = !(raw.len > 0 and raw[0] == '0');
    }
    // ADR 0058 A/B: VOXEL_MOSS=0 draws the same stones with the layer removed. Without this the
    // only evidence for "the moss changed that pixel" is the shader source.
    if (init.environ_map.get("VOXEL_MOSS")) |raw| {
        if (raw.len > 0 and raw[0] == '0') props.moss_on = false;
    }
    // ARM specular A/B and calibration: VOXEL_HERO_ARM=0 removes the term, the other two tune
    // the GGX lobe without a rebuild.
    if (init.environ_map.get("VOXEL_HERO_ARM")) |raw| {
        if (raw.len > 0 and raw[0] == '0') props.hero_use_arm = false;
    }
    if (init.environ_map.get("VOXEL_SPEC_STRENGTH")) |raw| {
        props.spec_strength = std.fmt.parseFloat(f32, std.mem.trim(u8, raw, " \t")) catch props.spec_strength;
    }
    if (init.environ_map.get("VOXEL_ARM_ROUGH")) |raw| {
        props.arm_rough_scale = std.fmt.parseFloat(f32, std.mem.trim(u8, raw, " \t")) catch props.arm_rough_scale;
    }
    if (init.environ_map.get("VOXEL_ARM_BIAS")) |raw| {
        props.arm_rough_bias = std.fmt.parseFloat(f32, std.mem.trim(u8, raw, " \t")) catch props.arm_rough_bias;
    }
    // ADR 0050: triplanar rock detail normals. On by default; VOXEL_ROCK_NORMAL=0 restores the
    // smooth-shaded look, VOXEL_ROCK_NORMAL_STRENGTH tunes it.
    if (init.environ_map.get("VOXEL_ROCK_NORMAL")) |raw| {
        if (raw.len > 0 and raw[0] == '0') props.rock_nrm_on = false;
    }
    if (init.environ_map.get("VOXEL_ROCK_NORMAL_STRENGTH")) |raw| {
        props.rock_nrm_strength = std.fmt.parseFloat(f32, std.mem.trim(u8, raw, " \t")) catch props.rock_nrm_strength;
    }
    // Trees are all hero geometry now; there is no merged far aggregate to build (ADR 0061).
    props.logAssetStats();

    // Wind is only worth paying for while its projected displacement can be seen. Use a
    // conservative 0.125 m foliage displacement and a 2 px target at the 4K window; the fade
    // band makes the cutoff invisible rather than a snap.
    var animation_enabled = true;
    if (init.environ_map.get("VOXEL_ANIM")) |raw| {
        if (raw.len > 0 and raw[0] == '0') {
            animation_enabled = false;
            std.debug.print("animation: DISABLED by VOXEL_ANIM=0 - the meadow and trees will be static\n", .{});
        }
    }
    var freeze_player = false;
    if (init.environ_map.get("VOXEL_DC_FREEZE")) |raw| {
        if (raw.len > 0 and raw[0] == '1') freeze_player = true;
    }
    const animation_cutoff: f32 = if (animation_enabled)
        @min(foliage_anim.cutoffDistance(0.125, 2.0, @floatFromInt(window.height), camera.fov_y_deg), 110.0)
    else
        0.0;
    const animation_fade: f32 = 15.0;
    grass.active_radius = scatter_mod.ACTIVE_RADIUS;
    grass.active_fade = scatter_mod.ACTIVE_FADE;
    grass.field_centre = .{
        @as(f32, @floatFromInt(patch_origin * @as(i32, @intCast(CHUNK)))) + 128.0,
        @as(f32, @floatFromInt(patch_origin_z * @as(i32, @intCast(CHUNK)))) + 128.0,
    };
    renderer.meadow_centre = grass.field_centre;
    grass.animation_cutoff = animation_cutoff;
    grass.animation_fade = animation_fade;
    // Far-field stamp A/B: VOXEL_STAMP=1 paints the meadow into the ground beyond the blades.
    // Off by default until the colour has been calibrated against the blades (ADR 0039).
    if (init.environ_map.get("VOXEL_STAMP")) |raw| {
        if (raw.len > 0 and raw[0] == '1') renderer.stamp_on = true;
    }
    // Every tree is drawn per-instance now, so the sway can run to the global cutoff; the old
    // aggregate snap it was clamped against no longer exists.
    props.animation_cutoff = animation_cutoff;
    props.animation_fade = @min(animation_fade, 12.0);
    {
        const eye = player.eyePosition();
        const c2 = animation_cutoff * animation_cutoff;
        var animated_trees: usize = 0;
        for (scatter.trees.items) |t| {
            const dx = t.pos[0] - eye.x;
            const dz = t.pos[2] - eye.z;
            if (dx * dx + dz * dz <= c2) animated_trees += 1;
        }
        // No blade count here. Blades stream through blade_stream (partitioned, ~2.9M instances),
        // so scanning `scatter.blades` - the pre-streaming list - always found zero and printed
        // "0 blades animated" while the meadow was visibly swaying. A false stat is worse than none:
        // it sent a whole debugging session after a bug that did not exist.
        std.debug.print(
            "animation: cutoff {d:.1} m, {d} trees animated, blades animate inside the cutoff, fade {d:.1} m, enabled={s}\n",
            .{ animation_cutoff, animated_trees, animation_fade, if (animation_enabled) "true" else "false" },
        );
    }

    var water = try WaterRenderer.init();
    if (init.environ_map.get("VOXEL_WATER_FAR")) |raw| {
        if (raw.len > 0 and raw[0] == '0') water.far_on = false;
    }
    if (init.environ_map.get("VOXEL_WATER_CHOP")) |raw| {
        if (raw.len > 0 and raw[0] == '0') water.chop_on = false;
    }
    if (init.environ_map.get("VOXEL_WATER_TERM")) |raw| water.debug_term = std.fmt.parseFloat(f32, raw) catch 0;
    defer water.deinit();
    var shadow = try vz.gfx.ShadowRenderer.init();
    defer shadow.deinit();
    var shadows_enabled = true;
    if (init.environ_map.get("VOXEL_SHADOWS")) |raw| {
        if (raw.len > 0 and raw[0] == '0') shadows_enabled = false;
    }
    shadow.enabled = shadows_enabled;
    {
        const t0 = nowNsIo(io);
        water.buildTile(
            renderer.front,
            @floatFromInt(seed_x * @as(i32, @intCast(CHUNK))),
            @floatFromInt(seed_z * @as(i32, @intCast(CHUNK))),
            @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))),
        );
        std.debug.print("water: tile built in {d:.1} ms\n", .{@as(f64, @floatFromInt(nowNsIo(io) - t0)) / 1e6});
    }
    // VOXEL_DC_FIND_WATER=1: name the deepest water in the patch, so a water test does not have to
    // guess coordinates. One-off diagnostic, two seconds of scanning at startup.
    if (init.environ_map.get("VOXEL_DC_FIND_WATER") != null) {
        const px0: f32 = @floatFromInt(patch_origin * @as(i32, @intCast(CHUNK)));
        const pz0: f32 = @floatFromInt(patch_origin_z * @as(i32, @intCast(CHUNK)));
        const span: f32 = @floatFromInt(PATCH * @as(i32, @intCast(CHUNK)));
        var best_x: f32 = px0;
        var best_z: f32 = pz0;
        var best_d: f32 = 0;
        var z = pz0;
        while (z < pz0 + span) : (z += 2.0) {
            var x = px0;
            while (x < px0 + span) : (x += 2.0) {
                const d = dcw.SEA_LEVEL - dcw.heightAt(x, z);
                if (d > best_d) {
                    best_d = d;
                    best_x = x;
                    best_z = z;
                }
            }
        }
        std.debug.print("water: deepest {d:.1} m at ({d:.0},{d:.0})\n", .{ best_d, best_x, best_z });
    }
    // VOXEL_DC_PROBE="x z": the field, the water depth and the mesh's height at one spot. A camera
    // that reports empty sky below it is either inside a hill (backfaces are culled) or above a
    // genuine hole, and this tells the two apart without another screenshot.
    if (init.environ_map.get("VOXEL_DC_PROBE")) |raw| {
        var it = std.mem.tokenizeAny(u8, raw, " ,");
        const px = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0;
        const pz = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0;
        var best_mesh: f32 = -1e9;
        for (all_verts_s) |v| {
            if (@abs(v.pos[0] - px) < 3.0 and @abs(v.pos[2] - pz) < 3.0) best_mesh = @max(best_mesh, v.pos[1]);
        }
        std.debug.print("probe ({d:.1},{d:.1}): field {d:.2}  sea depth {d:.2}  mesh top within 3 m {d:.2}\n", .{
            px, pz, dcw.heightAt(px, pz), dcw.SEA_LEVEL - dcw.heightAt(px, pz), best_mesh,
        });
    }
    // VOXEL_DC_TERRAIN_STATS=1: min/mean/max height and the highest point, for framing a mountain shot.
    if (init.environ_map.get("VOXEL_DC_TERRAIN_STATS") != null) {
        const px0: f32 = @floatFromInt(patch_origin * @as(i32, @intCast(CHUNK)));
        const pz0: f32 = @floatFromInt(patch_origin_z * @as(i32, @intCast(CHUNK)));
        const span: f32 = @floatFromInt(PATCH * @as(i32, @intCast(CHUNK)));
        var lo: f32 = 1e9;
        var hi: f32 = -1e9;
        var sum: f32 = 0;
        var n: usize = 0;
        var hi_x: f32 = 0;
        var hi_z: f32 = 0;
        var lo_x: f32 = 0;
        var lo_z: f32 = 0;
        var z = pz0;
        while (z < pz0 + span) : (z += 2.0) {
            var x = px0;
            while (x < px0 + span) : (x += 2.0) {
                const h = dcw.heightAt(x, z);
                if (h < lo) {
                    lo = h;
                    lo_x = x;
                    lo_z = z;
                }
                sum += h;
                n += 1;
                if (h > hi) {
                    hi = h;
                    hi_x = x;
                    hi_z = z;
                }
            }
        }
        // How much of the patch is walkable-open ground: the fraction of samples whose local slope
        // is gentle, and of those, how many are also above the water. This is the number that says
        // whether the plains mask is doing anything, which eyeballing a ridge shot cannot.
        var gentle: usize = 0;
        var gentle_dry: usize = 0;
        const step_sample: f32 = 2.0;
        var zz = pz0;
        while (zz < pz0 + span) : (zz += step_sample) {
            var xx = px0;
            while (xx < px0 + span) : (xx += step_sample) {
                const h0 = dcw.heightAt(xx, zz);
                const hx = dcw.heightAt(xx + step_sample, zz);
                const hz = dcw.heightAt(xx, zz + step_sample);
                const slope = @sqrt((hx - h0) * (hx - h0) + (hz - h0) * (hz - h0)) / step_sample;
                if (slope < 0.20) {
                    gentle += 1;
                    if (h0 > dcw.SEA_LEVEL) gentle_dry += 1;
                }
            }
        }
        std.debug.print("terrain: min {d:.1}  mean {d:.1}  max {d:.1}  highest at ({d:.0},{d:.0})  lowest at ({d:.0},{d:.0})  sea {d:.1}\n", .{
            lo, sum / @as(f32, @floatFromInt(@max(n, 1))), hi, hi_x, hi_z, lo_x, lo_z, dcw.SEA_LEVEL,
        });
        var plains_sum: f32 = 0;
        var zq = pz0;
        while (zq < pz0 + span) : (zq += 4.0) {
            var xq = px0;
            while (xq < px0 + span) : (xq += 4.0) plains_sum += dcw.plainsAt(xq, zq);
        }
        const plains_mean = plains_sum / 4096.0;
        const denom: f32 = @floatFromInt(@max(n, 1));
        std.debug.print("terrain: gentle (slope<0.20) {d:.1}%  of it dry {d:.1}%  plains mask mean {d:.2}\n", .{
            100.0 * @as(f32, @floatFromInt(gentle)) / denom,
            100.0 * @as(f32, @floatFromInt(gentle_dry)) / denom,
            plains_mean,
        });
    }

    // ADR 0008: the engine draws into an sRGB framebuffer and every shader writes LINEAR, so the
    // hardware does the encode. The spike omitted this line, which is why its terrain looked washed
    // out while the sky looked right - the sky does its own encode, the terrain does not.
    gl.Enable(gl.FRAMEBUFFER_SRGB);
    gl.Enable(gl.DEPTH_TEST);
    // Culling is off deliberately: with it on, quads whose winding heuristic had to
    // guess (near-degenerate cells) vanish into the background and read as holes.
    gl.Disable(gl.CULL_FACE);


    var frames: u64 = 0;
    var window_start = nowNsIo(io);
    var worst_ns: i64 = 0;
    var last_frame_ns = nowNsIo(io);
    var accumulator: f64 = 0;
    var was_swimming = false;
        var stream_update_ms: f32 = 0;
    var stream_dirty: usize = 0;
    var blade_job: blade_stream.Job = .{ .cx = 0, .cz = 0 };
    var props_ready = false;
    var ao_pending_done = false;
    var water_pending_done = false;
    var q_shadow = [2]GpuQuery{ GpuQuery{}, GpuQuery{} };
    var q_sky = GpuQuery{};
    var q_terrain = GpuQuery{};
    var q_grass = GpuQuery{};
    var q_props = GpuQuery{};
    var q_water = GpuQuery{};
    var q_reflect = GpuQuery{};
    var water_reflection = planar_reflection.PlanarReflection{};
    defer water_reflection.deinit();
    var water_scene = planar_reflection.CopyTarget{};
    defer water_scene.deinit();
    const water_refract = if (init.environ_map.get("VOXEL_WATER_REFRACT")) |raw| !(raw.len > 0 and raw[0] == '0') else true;
    // VOXEL_WATER_REFLECT=0 turns the planar pass off; on by default (ADR 0065).
    const water_reflect = if (init.environ_map.get("VOXEL_WATER_REFLECT")) |raw| !(raw.len > 0 and raw[0] == '0') else true;
    // VOXEL_WATER_DEBUG=1 blits the reflection target; =2 makes the water shader output the
    // reflection it sampled, which is what shows a UV mistake from a faint reflection.
    // VOXEL_PROP_HIDE="rocks,snow": skip individual prop classes in the main pass. Small and blunt on
    // purpose - it is how the draw that produces a stray object gets identified.
    const prop_hide = struct {
        fn has(raw: ?[]const u8, name: []const u8) bool {
            const r = raw orelse return false;
            var it = std.mem.tokenizeScalar(u8, r, ',');
            while (it.next()) |tok| {
                if (std.mem.eql(u8, std.mem.trim(u8, tok, " "), name)) return true;
            }
            return false;
        }
    };
    const hide_raw = init.environ_map.get("VOXEL_PROP_HIDE");
    const hide_trees = prop_hide.has(hide_raw, "trees");
    const hide_rocks = prop_hide.has(hide_raw, "rocks");
    const hide_bushes = prop_hide.has(hide_raw, "bushes");
    const hide_snow = prop_hide.has(hide_raw, "snow");
    const hide_shore = prop_hide.has(hide_raw, "shore");
    const water_debug_mode: u2 = if (init.environ_map.get("VOXEL_WATER_DEBUG")) |raw|
        (if (raw.len > 0 and raw[0] == '2') @as(u2, 2) else @as(u2, 1))
    else
        0;
    const water_debug = water_debug_mode == 2;
    var q_water_swap = GpuQuery{};
    var q_swprops = GpuQuery{};
    var q_hud = GpuQuery{};
    var q_flip = GpuQuery{};
    var q_ao = GpuQuery{};
    var swap_gpu_pending = false;
    // VOXEL_GPU_SYNC=1: drain the GPU at frame end so the CPU frame time includes the queue.
    const gpu_sync = if (init.environ_map.get("VOXEL_GPU_SYNC")) |raw| raw.len > 0 and raw[0] == '1' else false;
    const pre_swap_finish = if (init.environ_map.get("VOXEL_PRE_SWAP_FINISH")) |raw| raw.len > 0 and raw[0] == '1' else false;
    if (init.environ_map.get("VOXEL_CLOUD_STEPS")) |raw| {
        sky.cloud_steps = std.fmt.parseInt(i32, std.mem.trim(u8, raw, " \t"), 10) catch 22;
    }
    const fixed_dt: f64 = 1.0 / 60.0;
    var frame_ms: f64 = 0;
    var fps_now: f64 = 0;
    frame: while (true) {
        const frame_start = nowNsIo(io);
        if (swap_gpu_pending) {
            swap_gpu_pending = false;
            std.debug.print("swap gpu: flip {d:.3} ms | ao {d:.3} | water {d:.3} | props {d:.3} (GPU time)\n", .{
                q_flip.read(), q_ao.read(), q_water_swap.read(), q_swprops.read(),
            });
        }
        var frame_dt = @as(f64, @floatFromInt(frame_start - last_frame_ns)) / 1e9;
        last_frame_ns = frame_start;
        frame_dt = @min(frame_dt, 0.1);

        input.pump(&window);
        if (freeze_player) {
            input.mouse_dx = 0;
            input.mouse_dy = 0;
        }
        if (input.quit) {
            dcw.saveWorld(init.io, save_path, sun.time, playerSave(player), edits.items) catch |err| {
                std.debug.print("save on quit failed: {s}\n", .{@errorName(err)});
            };
            break :frame;
        }
        if (input.save_toggle) {
            dcw.saveWorld(init.io, save_path, sun.time, playerSave(player), edits.items) catch |err| {
                std.debug.print("save failed: {s}\n", .{@errorName(err)});
            };
            std.debug.print("saved {s} ({d} edits)\n", .{ save_path, edits.items.len });
        }
        if (input.hud_toggle) show_hud = !show_hud;
        if (input.pause_time) {
            sun.togglePaused();
            std.debug.print("sun {s} at time {d:.3}\n", .{ if (sun.paused) "paused" else "running", sun.time });
        }
        if (input.time_scrub != 0) {
            sun.setTime(sun.time + @as(f32, @floatFromInt(input.time_scrub)) * 0.02);
            std.debug.print("sun time {d:.3} ({d:.2} h)\n", .{ sun.time, sun.clockHours() });
        }
        if (input.time_jump) |t| {
            sun.setTime(t);
            std.debug.print("sun jump time {d:.3} ({d:.2} h)\n", .{ sun.time, sun.clockHours() });
        }
        if (input.fly_toggle) player.flying = !player.flying;
        if (input.wheel != 0) {
            player.fly_speed *= std.math.pow(f32, 1.25, input.wheel);
            player.fly_speed = std.math.clamp(player.fly_speed, 1, 400);
        }
        // Same look response as the engine's player (Camera.SENSITIVITY, clamped pitch).
        player.yaw += input.mouse_dx * vz.Camera.SENSITIVITY;
        player.pitch = std.math.clamp(
            player.pitch - input.mouse_dy * vz.Camera.SENSITIVITY,
            -vz.Camera.MAX_PITCH,
            vz.Camera.MAX_PITCH,
        );

        // Dig (left) and place (right): sphere-trace the field, append a sphere edit and rebuild
        // the current patch. The rebuild is spread over frames like a streaming swap.
        if (input.primary_click or input.secondary_click) {
            const add = input.secondary_click;
            if (dcw.raycastField(edits.items, player.eyePosition(), player.forward(), 12.0)) |hit| {
                try edits.append(alloc, .{ .x = hit.x, .y = hit.y, .z = hit.z, .r = 3.0, .add = add });
                std.debug.print("edit {s} at ({d:.1},{d:.1},{d:.1}), {d} total\n", .{
                    if (add) "add" else "carve", hit.x, hit.y, hit.z, edits.items.len,
                });
                pending = true;
                pending_x = patch_origin;
                pending_z = patch_origin_z;
                // Nothing to mesh here: re-mesh the resident slots the sphere touches, and keep the
                // old mesh on screen until each rebuild lands (15.36).
                pending_cursor = PATCH * PATCH;
                ao_pending_done = true;
                water_pending_done = false;
                next_verts.clearRetainingCapacity();
                next_idx.clearRetainingCapacity();
                for (&ring) |*c| {
                    if (c.state != .ready and c.state != .stale) continue;
                    const x0: f32 = @floatFromInt(c.px * @as(i32, @intCast(CHUNK)));
                    const z0: f32 = @floatFromInt(c.pz * @as(i32, @intCast(CHUNK)));
                    const span: f32 = @floatFromInt(PATCH * @as(i32, @intCast(CHUNK)));
                    if (hit.x + 3.5 >= x0 and hit.x - 3.5 <= x0 + span and
                        hit.z + 3.5 >= z0 and hit.z - 3.5 <= z0 + span)
                    {
                        c.state = .stale;
                    }
                }
            }
        }

        var wish = Vec3.zero;
        {
            const forward_amount: f32 = @floatFromInt(@intFromBool(input.down(sdl.SDL_SCANCODE_W)));
            const back_amount: f32 = @floatFromInt(@intFromBool(input.down(sdl.SDL_SCANCODE_S)));
            const right_amount: f32 = @floatFromInt(@intFromBool(input.down(sdl.SDL_SCANCODE_D)));
            const left_amount: f32 = @floatFromInt(@intFromBool(input.down(sdl.SDL_SCANCODE_A)));
            const forward = Vec3.init(@sin(player.yaw), 0, -@cos(player.yaw));
            const right = Vec3.init(@cos(player.yaw), 0, @sin(player.yaw));
            const v = forward.scale(forward_amount - back_amount).add(right.scale(right_amount - left_amount));
            const len = @sqrt(v.x * v.x + v.z * v.z);
            if (len > 1e-5) wish = Vec3.init(v.x / len, 0, v.z / len);
        }
        // Signed on purpose: subtracting two @intFromBool values infers u1 and overflows on Ctrl.
        const up: f32 = @floatFromInt(@as(i8, @intFromBool(input.down(sdl.SDL_SCANCODE_SPACE))) - @as(i8, @intFromBool(input.down(sdl.SDL_SCANCODE_LCTRL))));
        const sprint = input.down(sdl.SDL_SCANCODE_LSHIFT);

        // Player physics on the engine's fixed step; rendering on the frame delta.
        accumulator += frame_dt;
        var steps: u32 = 0;
        while (accumulator >= fixed_dt and steps < 5) : (steps += 1) {
            if (!freeze_player) player.update(@floatCast(fixed_dt), wish, up, sprint);
            if (!freeze_player) sun.update(@floatCast(fixed_dt));
            accumulator -= fixed_dt;
        }
        if (steps == 5) accumulator = @mod(accumulator, fixed_dt);
        if (player.swimming != was_swimming) {
            std.debug.print("swim: {s} at ({d:.1},{d:.1},{d:.1})\n", .{
                if (player.swimming) "enter" else "exit",
                player.position.x,
                player.position.y,
                player.position.z,
            });
            was_swimming = player.swimming;
        }
        input.endFrame();

        window.syncSize();
        const w: f32 = @floatFromInt(window.width);
        const h: f32 = @floatFromInt(window.height);
        const aspect = w / @max(h, 1.0);
        gl.Viewport(0, 0, window.width, window.height);
        if (bg_magenta) gl.ClearColor(1.0, 0.0, 1.0, 1.0) else gl.ClearColor(0.30, 0.38, 0.50, 1.0);
        gl.Clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);

        // Streaming: the patch follows the player's chunk now that the camera is free.
        const cur_cx: i32 = @divFloor(@as(i32, @intFromFloat(player.position.x)), @as(i32, @intCast(CHUNK)));
        const cur_cz: i32 = @divFloor(@as(i32, @intFromFloat(player.position.z)), @as(i32, @intCast(CHUNK)));
        const want_x = cur_cx - @divFloor(PATCH, 2);
        const want_z = cur_cz - @divFloor(PATCH, 2);

        // Ring (15.36): keep the 3x3 around the player resident. The centre cell is almost always
        // already there, so a swap costs no meshing; the entering row lands over the following
        // frames, long before he reaches it. Four chunks a frame is the same budget the old
        // single-patch stream used.
        // Cells are whole patches on a fixed grid, not chunks: aligning them to the chunk-sized
        // `want` made three cells rebuild every 32 m, which is the streaming the ring exists to
        // remove. `patch_origin` still advances a chunk at a time for the scatter and the sea.
        const ring_base_x = @divFloor(want_x, PATCH) * PATCH;
        const ring_base_z = @divFloor(want_z, PATCH) * PATCH;
        ring_progress: {
            ringSync(&ring, ring_base_x, ring_base_z, PATCH, RING_R, player.position.x, player.position.z);
            for (ring, 0..) |c, si| {
                if (c.state != .empty) continue;
                water.dropTile(si);
                if (ring_props_built[si]) {
                    ring_props[si].deinit(alloc);
                    ring_props_built[si] = false;
                    props_union_dirty = true;
                }
            }
            if (ring_build) |b| {
                const inside = ring[b].state != .empty and
                    ring[b].px >= ring_base_x - RING_R * PATCH and ring[b].px <= ring_base_x + RING_R * PATCH and
                    ring[b].pz >= ring_base_z - RING_R * PATCH and ring[b].pz <= ring_base_z + RING_R * PATCH;
                if (!inside) ring_build = null;
            }
            // A patch is chosen in this order: the cell the pending swap is waiting for, a stale
            // cell (the one just carved), then the nearest hole in the ring.
            if (ring_build == null) {
                var pick: ?usize = null;
                if (pending and !ringReady(&ring, ring_base_x, ring_base_z)) {
                    pick = ringSlotFor(&ring, ring_base_x, ring_base_z);
                }
                if (pick == null) pick = ringPick(&ring, ring_base_x, ring_base_z, PATCH, player.position.x, player.position.z, RING_R);
                if (pick) |s| {
                    ring[s].state = .building;
                    ring_build = s;
                    ring_cursor = 0;
                    ring_up_v = 0;
                    ring_up_i = 0;
                    next_verts.clearRetainingCapacity();
                    next_idx.clearRetainingCapacity();
                    renderer.beginSlotUpload(s, all_verts.items.len + all_verts.items.len / 4 + 4096, all_idx.items.len + all_idx.items.len / 4 + 4096);
                }
            }
            const s = ring_build orelse break :ring_progress;
            var done: i32 = 0;
            while (done < 4 and ring_cursor < PATCH * PATCH) : (done += 1) {
                const cx = @divTrunc(ring_cursor, PATCH);
                const cz = @mod(ring_cursor, PATCH);
                _ = try dcw.meshChunkInto(alloc, edits.items, ring[s].px, ring[s].pz, cx, cz, &next_verts, &next_idx);
                ring_cursor += 1;
            }
            {
                const cap_v: usize = 12000;
                const v_to = @min(next_verts.items.len, ring_up_v + cap_v);
                const i_to = @min(next_idx.items.len, ring_up_i + cap_v * 3 / 2);
                if (v_to > ring_up_v or i_to > ring_up_i) {
                    renderer.uploadSlotSlice(s, next_verts.items, next_idx.items, ring_up_v, v_to, ring_up_i, i_to);
                    ring_up_v = v_to;
                    ring_up_i = i_to;
                }
            }
            if (ring_cursor >= PATCH * PATCH) {
                renderer.setSlotCount(s, next_idx.items.len);
                renderer.setSlotVertexCount(s, next_verts.items.len);
                // The sea over the same cell, in the tile with the same index: it shares the terrain
                // slot's life, so nothing is rebuilt when the player moves (15.36b).
                water.buildTile(
                    s,
                    @floatFromInt(ring[s].px * @as(i32, @intCast(CHUNK))),
                    @floatFromInt(ring[s].pz * @as(i32, @intCast(CHUNK))),
                    @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))),
                );
                if (ao_enabled) {
                    const mx: f32 = @floatFromInt(ring[s].px * @as(i32, @intCast(CHUNK)));
                    const mz: f32 = @floatFromInt(ring[s].pz * @as(i32, @intCast(CHUNK)));
                    ao_work = try vz.world.heightfield_ao.build(alloc, mx, mz, @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))));
                    renderer.uploadAo(s, ao_work.?, mx, mz, @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))));
                }
                // Props for this cell, kept with the slot. Built here rather than at the swap so a
                // tree is already standing when its ground enters the ring.
                {
                    const pt = nowNsIo(io);
                    ring_props[s].deinit(alloc);
                    ring_props[s] = try scatter_mod.buildProps(
                        alloc,
                        edits.items,
                        @floatFromInt(ring[s].px * @as(i32, @intCast(CHUNK))),
                        @floatFromInt(ring[s].pz * @as(i32, @intCast(CHUNK))),
                        @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))),
                    );
                    ring_props_built[s] = true;
                    props_union_dirty = true;
                    std.debug.print("ring: props for ({d},{d}) {d} trees, {d} rocks in {d:.1} ms\n", .{
                        ring[s].px, ring[s].pz, ring_props[s].trees.items.len, ring_props[s].rocks.items.len,
                        @as(f64, @floatFromInt(nowNsIo(io) - pt)) / 1e6,
                    });
                }
                ring[s].state = .ready;
                ring_build = null;
                var live: usize = 0;
                for (ring) |c| {
                    if (c.state == .ready or c.state == .stale) live += 1;
                }
                std.debug.print("ring: patch ({d},{d}) into slot {d}, {d} verts, {d}/{d} resident\n", .{ ring[s].px, ring[s].pz, s, next_verts.items.len, live, RING_N });
            }
        }
        // The drawn prop set is the union of the resident cells: rebuilt when a cell lands or is
        // evicted, not per frame. ~3600 instances for a full ring, one upload.
        if (props_union_dirty) {
            props_union_dirty = false;
            props_union.deinit(alloc);
            props_union = .{};
            var cells: usize = 0;
            for (0..RING_N) |si| {
                if (!ring_props_built[si]) continue;
                const c = ring[si];
                if (c.state != .ready and c.state != .stale) continue;
                try props_union.trees.appendSlice(alloc, ring_props[si].trees.items);
                try props_union.bushes.appendSlice(alloc, ring_props[si].bushes.items);
                try props_union.rocks.appendSlice(alloc, ring_props[si].rocks.items);
                try props_union.snow.appendSlice(alloc, ring_props[si].snow.items);
                try props_union.shore.appendSlice(alloc, ring_props[si].shore.items);
                cells += 1;
            }
            // VOXEL_PROP_YCHECK=1: props are placed from the height field; the mesh is the DC
            // surface, which can disagree with it. A rock whose Y is far from the field is either
            // misplaced (wrong cell origin) or the surface under it is missing.
            if (init.environ_map.get("VOXEL_PROP_YCHECK") != null) {
                var bad: usize = 0;
                var worst: f32 = 0;
                var wx: f32 = 0;
                var wy: f32 = 0;
                var wz: f32 = 0;
                for (props_union.rocks.items) |r| {
                    const d = @abs(r.pos[1] - dcw.heightAt(r.pos[0], r.pos[2]));
                    if (d > 2.0) bad += 1;
                    if (d > worst) {
                        worst = d;
                        wx = r.pos[0];
                        wy = r.pos[1];
                        wz = r.pos[2];
                    }
                }
                std.debug.print("prop ycheck: {d}/{d} rocks more than 2 m off the field, worst {d:.2} m at ({d:.0},{d:.0}) y {d:.1} field {d:.1}\n", .{
                    bad, props_union.rocks.items.len, worst, wx, wz, wy, dcw.heightAt(wx, wz),
                });
            }
            props.uploadRocks(alloc, props_union.rocks.items);
            props.uploadBushes(props_union.bushes.items);
            props.uploadSnow(props_union.snow.items);
            props.uploadShore(props_union.shore.items);
            std.debug.print("props: union of {d} cells - {d} trees, {d} rocks, {d} bushes, {d} snow, {d} shore\n", .{
                cells, props_union.trees.items.len, props_union.rocks.items.len,
                props_union.bushes.items.len, props_union.snow.items.len, props_union.shore.items.len,
            });
        }
        if (!pending and (want_x != patch_origin or want_z != patch_origin_z)) {
            pending = true;
            pending_x = want_x;
            pending_z = want_z;
            // The terrain comes from the ring, so the pending pipeline only has the scatter, the
            // blades and the sea left to do (15.36). No mesh is built for a patch that is already
            // resident in a slot.
            pending_cursor = PATCH * PATCH;
            props_ready = false;
            ao_pending_done = true;
            water_pending_done = false;
            stream.begin(pending_x, pending_z, PATCH, @as(f32, @floatFromInt(pending_x * @as(i32, @intCast(CHUNK)))) + 128.0, @as(f32, @floatFromInt(pending_z * @as(i32, @intCast(CHUNK)))) + 128.0);
            next_verts.clearRetainingCapacity();
            next_idx.clearRetainingCapacity();
        }
        if (pending) {
            // The swap frame only uploads props and the sea: the terrain mesh is already resident in
            // the ring (15.36), so this pipeline meshes nothing.

            // Blade partitions: at most one generation job in flight, so the wait below is short;
            // on the frame a job lands it is already finished and costs only the copy.
            // Drain first, then refill: starting before draining would overwrite the in-flight job's
            // start stamp and report a bogus duration.
            const taken = try stream.takeJob(alloc, io, &uploads, nowNsIo(io));
            if (taken) {
                std.debug.print("blades: landed +{d} instances, {d:.2} ms from start to upload\n", .{
                    stream.last_landed, @as(f64, @floatFromInt(stream.last_job_ms_ns)) / 1e6,
                });
            }
            const job_t0 = nowNsIo(io);
            // A cell may only be dispatched once the pending patch's props (and so its blockers)
            // exist: a cell built against the previous index would keep blades inside the rocks
            // of the strip that just entered. The props build sets them later in this same frame.
            const started = if (stream.job == null and props_ready) try stream.startJobTimed(io, &blade_job, edits.items, job_t0) else false;
            if (started) {
                std.debug.print("blades: job started for cell ({d},{d}), dispatch {d} ns\n", .{
                    blade_job.cx, blade_job.cz, nowNsIo(io) - job_t0,
                });
            }
            // Not gated on `taken`: a recovered (previously skipped) cell appends uploads without a
            // job having landed.
            if (uploads.items.len > 0) {
                const up_t = nowNsIo(io);
                var bytes: usize = 0;
                for (uploads.items) |u| {
                    grass.uploadRange(u.offset, u.blades);
                    bytes += u.blades.len * @sizeOf(@TypeOf(u.blades[0]));
                }
                const up_ms = @as(f64, @floatFromInt(nowNsIo(io) - up_t)) / 1e6;
                // Anything over a couple of megabytes is worth a line: a compaction re-uploads the
                // whole live set in one frame.
                if (bytes > 2_000_000 or up_ms > 4.0) {
                    std.debug.print("blades: upload {d} ranges, {d:.1} MB in {d:.2} ms  (compactions {d}, last moved {d} cells)\n", .{
                        uploads.items.len, @as(f64, @floatFromInt(bytes)) / 1e6, up_ms,
                        stream.compactions, stream.last_compact_cells,
                    });
                }
                uploads.clearRetainingCapacity();
            }
            stream_update_ms = stream.last_wait_ms;
            stream_dirty = if (stream.job_ptr != null) 1 else 0;

            // Props for the pending patch, built once alongside the mesh slices (6.1 ms here).
            if (!props_ready) {
                const pt = nowNsIo(io);
                scatter.deinit(alloc);
                scatter = try scatter_mod.buildProps(
                    alloc,
                    edits.items,
                    @floatFromInt(pending_x * @as(i32, @intCast(CHUNK))),
                    @floatFromInt(pending_z * @as(i32, @intCast(CHUNK))),
                    @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))),
                );
                props_ready = true;
                // Blades must test the new patch's props. The index is rebuilt here, before any
                // cell of this patch is dispatched: `startJob` is gated on `props_ready`.
                try stream.setBlockers(alloc, scatter.trees.items, scatter.bushes.items, scatter.rocks.items);
                std.debug.print("scatter props: {d} trees, {d} bushes, {d} rocks, {d} snow, {d} shore in {d:.1} ms (off the swap frame), {d} blockers\n", .{
                    scatter.trees.items.len,
                    scatter.bushes.items.len,
                    scatter.rocks.items.len,
                    scatter.snow.items.len,
                    scatter.shore.items.len,
                    @as(f64, @floatFromInt(nowNsIo(io) - pt)) / 1e6,
                    stream.blockerCount(),
                });
            }


            if (pending_cursor >= PATCH * PATCH and stream.pendingCount() == 0 and stream.job == null and props_ready and ao_pending_done and ringReady(&ring, ring_base_x, ring_base_z)) {
                const swap_t = nowNsIo(io);
                // Complete: swap the buffers and upload both at once. Uploading is the only part that
                // must not be interrupted, and it is ~2 MB of vertex data.
                // The new centre is already resident in a ring slot: the swap re-points the draw
                // and the world-space origins that the scatter and the sea use, and uploads nothing
                // (15.36). Nothing here can show a half-built mesh, because the mesh was built while
                // the cell was still a neighbour.
                q_flip.begin();
                renderer.front = ringSlotFor(&ring, @divFloor(pending_x, PATCH) * PATCH, @divFloor(pending_z, PATCH) * PATCH) orelse renderer.front;
                q_flip.end();
                const t_flip = nowNsIo(io);
                patch_origin = pending_x;
                patch_origin_z = pending_z;
                const t_ao = nowNsIo(io);
                // DIAGNOSTIC (VOXEL_PRE_SWAP_FINISH=1): drain the queue before the water upload. If the
                // upload then costs ~0, the "water stall" is queue depth from the previous frame, not
                // the buffer write (ADR 0057 follow-up).
                if (pre_swap_finish) {
                    const f0 = nowNsIo(io);
                    gl.Finish();
                    std.debug.print("pre-swap finish: {d:.2} ms of queue drained before the water upload\n", .{
                        @as(f64, @floatFromInt(nowNsIo(io) - f0)) / 1e6,
                    });
                }
                // The water grid streams in slices from the per-frame call above, so the swap block
                // no longer uploads it and this query would measure nothing (ADR 0057).
                const t_water = nowNsIo(io);
                q_swprops.begin();
                {
                    const dropped = stream.commit(alloc);
                    const pmx = @as(f32, @floatFromInt(patch_origin * @as(i32, @intCast(CHUNK)))) + 128.0;
                    const pmz = @as(f32, @floatFromInt(patch_origin_z * @as(i32, @intCast(CHUNK)))) + 128.0;
                    grass.field_centre = .{ pmx, pmz };
                    renderer.meadow_centre = .{ pmx, pmz };
                    std.debug.print("swap: blades {d} partitions ({d} dropped), {d} instances, slots {d}/{d}; swap upload {d:.2} ms\n", .{
                        stream.liveCount(),
                        dropped,
                        stream.liveBlades(),
                        stream.used,
                        blade_capacity,
                        @as(f64, @floatFromInt(nowNsIo(io) - swap_t)) / 1e6,
                    });
                }
                q_swprops.end();
                swap_gpu_pending = true;
                const t_parts = nowNsIo(io);
                // Water is no longer part of this block: it streams a slice per frame (ADR 0057), so
                // printing a "water" figure here would report a bracket that measures nothing.
                std.debug.print("swap parts: remainder {d:.2} ms | flip {d:.2} | ao {d:.2} | props+commit {d:.2}\n", .{
                    @as(f64, @floatFromInt(t_flip - swap_t)) / 1e6,
                    @as(f64, @floatFromInt(t_ao - t_flip)) / 1e6,
                    @as(f64, @floatFromInt(t_water - t_ao)) / 1e6,
                    @as(f64, @floatFromInt(t_parts - t_water)) / 1e6,
                });
                pending = false;
                props_ready = false;
                ao_pending_done = true;
                water_pending_done = false;
                rebuilds += 1;
                std.debug.print("stream: patch ({d},{d}) ready, {d} rebuilds, swap {d:.2} ms\n", .{
                    patch_origin, patch_origin_z, rebuilds,
                    @as(f64, @floatFromInt(nowNsIo(io) - swap_t)) / 1e6,
                });
            }
        }

        camera.position = player.eyePosition();
        camera.yaw = player.yaw;
        camera.pitch = player.pitch;
        // A camera under the field sees the world's back faces, which are culled, so it looks
        // exactly like a hole in the terrain. Say so once instead of leaving the next screenshot
        // to be misread (a pose picked by hand can easily land inside a hill).
        if (!inside_warned and camera.position.y < dcw.heightAt(camera.position.x, camera.position.z) - 0.01) {
            inside_warned = true;
            std.debug.print("camera is {d:.1} m INSIDE the terrain at ({d:.0},{d:.0}) - back faces are culled, so the view reads as open sky\n", .{
                dcw.heightAt(camera.position.x, camera.position.z) - camera.position.y,
                camera.position.x,
                camera.position.z,
            });
        }
        const vp = camera.viewProjection(aspect);

        // The cumulus deck drifts on the frame delta at the engine's own wind speed (0.06 units/s,
        // `6.0 * dt * 0.01` in app.zig). The old fixed 0.016*2.0 per frame ran at 3.84 units/s on
        // a 120 Hz display, 64x the engine.
        const dt_f: f32 = @floatCast(frame_dt);
        if (!freeze_player) {
            water_clock += dt_f;
            cloud_shift = Vec3.init(cloud_shift.x + dt_f * 0.06, 0, cloud_shift.z + dt_f * 0.015);
        }
        const ramp = sun.ramp();
        var lighting = sun.lighting();
        var sky_sh = sun.skySh();
        if (use_atmos_lut) {
            // Light the world with the sky that is actually drawn (ADR 0073). The CPU mirror of the
            // atmosphere integral gives the zenith and horizon radiance; the SH is projected from
            // those colours instead of the hand-authored ramp, so the terrain's ambient and the
            // sky behind it cannot disagree.
            const sun_dir_v = lighting.sun_dir;
            const sky_up = Vec3.init(0.0, 1.0, 0.0);
            const zen = sky_model.radiance(.{ sun_dir_v.x, sun_dir_v.y, sun_dir_v.z }, @max(camera.position.y, 0.0), .{ sky_up.x, sky_up.y, sky_up.z });
            // Average four azimuths for the horizon: it is brighter toward the sun.
            var hor = [3]f32{ 0.0, 0.0, 0.0 };
            const az_dirs = [4][3]f32{ .{ 1, 0.06, 0 }, .{ -1, 0.06, 0 }, .{ 0, 0.06, 1 }, .{ 0, 0.06, -1 } };
            for (az_dirs) |d| {
                const c = sky_model.radiance(.{ sun_dir_v.x, sun_dir_v.y, sun_dir_v.z }, @max(camera.position.y, 0.0), d);
                hor[0] += c[0] * 0.25;
                hor[1] += c[1] * 0.25;
                hor[2] += c[2] * 0.25;
            }
            // radiance() returns display space, the same space the sky pass draws in; lighting is
            // linear, so convert first.
            const to_lin = struct {
                fn f(x: f32) f32 {
                    return std.math.pow(f32, @max(x, 0.0), 2.2);
                }
            }.f;
            const zen_lin = Vec3.init(to_lin(zen[0]), to_lin(zen[1]), to_lin(zen[2]));
            const hor_lin = Vec3.init(to_lin(hor[0]), to_lin(hor[1]), to_lin(hor[2]));

            // EXPOSURE. The compressed atmosphere is much brighter than the hand-authored ramp
            // (horizon 0.62 linear against 0.06), and feeding that raw made sh0 2.2/4.8/6.4: every
            // surface lit through the sky SH - terrain, trees, rocks - blew to white and read as
            // "the ground is gone" while grass and water, which do not use the SH, stayed normal.
            // The model keeps the hue and the sun dependence; the ramp keeps the exposure, by
            // matching the DC term of the two SH projections per channel.
            const model_sh = sun_mod.skyShFromColours(zen_lin, hor_lin);
            const scale_ch = struct {
                fn f(ramp_c: f32, model_c: f32) f32 {
                    return std.math.clamp(ramp_c / @max(model_c, 1e-4), 0.02, 2.0);
                }
            }.f;
            const ex = Vec3.init(
                scale_ch(sky_sh.c[0].x, model_sh.c[0].x),
                scale_ch(sky_sh.c[0].y, model_sh.c[0].y),
                scale_ch(sky_sh.c[0].z, model_sh.c[0].z),
            );
            const zen_v = Vec3.init(zen_lin.x * ex.x, zen_lin.y * ex.y, zen_lin.z * ex.z);
            const hor_v = Vec3.init(hor_lin.x * ex.x, hor_lin.y * ex.y, hor_lin.z * ex.z);
            var scaled_sh = model_sh;
            inline for (0..9) |i| {
                scaled_sh.c[i] = Vec3.init(
                    model_sh.c[i].x * ex.x,
                    model_sh.c[i].y * ex.y,
                    model_sh.c[i].z * ex.z,
                );
            }
            sky_sh = scaled_sh;
            lighting.ambient_sky = zen_v.scale(0.30);
            lighting.ambient_ground = hor_v.scale(0.15);
            sky.range_colour = Vec3.init(hor[0], hor[1], hor[2]);
            if (!atmos_print_done) {
                atmos_print_done = true;
                std.debug.print("atmos: zen ({d:.3},{d:.3},{d:.3}) hor ({d:.3},{d:.3},{d:.3}) amb_sky ({d:.3},{d:.3},{d:.3}) sh0 ({d:.3},{d:.3},{d:.3})\n", .{
                    zen_v.x, zen_v.y, zen_v.z, hor_v.x, hor_v.y, hor_v.z,
                    lighting.ambient_sky.x, lighting.ambient_sky.y, lighting.ambient_sky.z,
                    sky_sh.c[0].x, sky_sh.c[0].y, sky_sh.c[0].z,
                });
            }
        }
        if (shadow.enabled) {
            shadow.update(camera.position, player.forward(), lighting.sun_dir);
            for (0..2) |ci| {
                q_shadow[ci].begin();
                shadow.begin(@intCast(ci));
                for (0..RING_N) |si| {
                    if (ring[si].state != .ready and ring[si].state != .stale) continue;
                    renderer.drawDepthSlot(si, shadow.vp[ci], renderer.slotCount(si));
                }
                props.drawTreesDepth(shadow.vp[ci], water_clock, props_union.trees.items, camera.position);
                props.drawRocksDepth(shadow.vp[ci], water_clock, camera.position);
                props.drawBushesDepth(shadow.vp[ci], water_clock, camera.position);
                props.drawSnowDepth(shadow.vp[ci], water_clock, camera.position);
                props.drawShoreDepth(shadow.vp[ci], water_clock, camera.position);
                shadow.end();
                q_shadow[ci].end();
            }
        }
        // The shadow passes leave the 2048 viewport bound; restore the window before anything draws
        // to it (the per-frame state rules in the skill apply here too).
        gl.Viewport(0, 0, window.width, window.height);
        gl.Enable(gl.DEPTH_TEST);
        gl.DepthMask(gl.TRUE);
        gl.Disable(gl.BLEND);
        // The sky pass fills the whole screen, so with it running the magenta clear colour is never
        // visible and a hole shows sky instead. In the diagnostic mode the background is left empty
        // so every hole is the one colour the render cannot produce.
        if (use_atmos_lut) {
            sky_model.update(
                .{ lighting.sun_dir.x, lighting.sun_dir.y, lighting.sun_dir.z },
                @max(camera.position.y, 0.0),
                window.width,
                window.height,
            );
            sky.lut_tex = sky_model.skyview_tex;
            // The aerial LUT depends on the camera, so it is rebuilt every frame. It covers the
            // whole view distance: past it the last slice is reused, which is the same clamp the
            // shader does.
            const vp_inv_opt = camera.viewProjection(aspect).inverse();
            if (vp_inv_opt == null and !vp_inv_warned) {
                vp_inv_warned = true;
                std.debug.print("atmosphere: view-projection is singular, aerial LUT disabled\n", .{});
            }
            const vp_inv = vp_inv_opt orelse vp;
            sky_model.buildAerial(
                vp_inv.m,
                .{ camera.position.x, camera.position.y, camera.position.z },
                .{ lighting.sun_dir.x, lighting.sun_dir.y, lighting.sun_dir.z },
                ap_far,
                window.width,
                window.height,
            );
            // VOXEL_AP_DEBUG: the aerial LUT against the CPU mirror over the same path length. One
            // readback, once, so a wrong LUT cannot hide behind a plausible-looking frame.
            if (init.environ_map.get("VOXEL_AP_DEBUG") != null and !ap_debug_done) {
                ap_debug_done = true;
                const slice: i32 = 16;
                const frac = (@as(f32, @floatFromInt(slice + 1)) / 32.0);
                const dist = ap_far * frac * frac;
                const fwd = player.forward();
                const gpu = sky_model.readAerialTexel(slice);
                const cpu = sky_model.radiancePath(
                    .{ lighting.sun_dir.x, lighting.sun_dir.y, lighting.sun_dir.z },
                    @max(camera.position.y, 0.0),
                    .{ fwd.x, fwd.y, fwd.z },
                    dist,
                    sky_model.params.aerial_density,
                );
                std.debug.print("aerial check @ {d:.1} m: gpu inscatter ({d:.4},{d:.4},{d:.4}) T {d:.3} | cpu ({d:.4},{d:.4},{d:.4})\n", .{
                    dist, gpu[0], gpu[1], gpu[2], gpu[3], cpu[0], cpu[1], cpu[2],
                });
            }

        }
        q_sky.begin();
        if (!bg_magenta) sky.draw(vp, camera.position, &sun, true, cloud_shift);
        q_sky.end();

        // Fog colours are passed display-encoded because the terrain shader applies its own gamma
        // encode on top of the sRGB framebuffer; matching that space keeps the look and makes the
        // haze read like the sky's horizon.
        const encode = struct {
            fn f(x: f32) f32 {
                return std.math.pow(f32, @max(x, 0.0), 0.4545);
            }
        }.f;
        const fog_col = Vec3.init(encode(ramp.horizon.x), encode(ramp.horizon.y), encode(ramp.horizon.z));
        const fog_sun = Vec3.init(encode(ramp.sun.x), encode(ramp.sun.y), encode(ramp.sun.z));
        // The aerial-perspective in-scatter needs the zenith in the same display space, and the veil
        // parameters. Set once per frame on every surface renderer (ADR 0072).
        const fog_zenith = Vec3.init(encode(ramp.zenith.x), encode(ramp.zenith.y), encode(ramp.zenith.z));
        // The aerial LUT is built for this camera; hand it to every surface renderer.
        renderer.ap_on = use_atmos_lut and use_ap_lut;
        renderer.ap_tex = sky_model.aerial_tex;
        renderer.ap_far = ap_far;
        renderer.screen = .{ @floatFromInt(window.width), @floatFromInt(window.height) };
        grass.ap_on = use_atmos_lut and use_ap_lut;
        grass.ap_tex = sky_model.aerial_tex;
        grass.ap_far = ap_far;
        grass.screen = .{ @floatFromInt(window.width), @floatFromInt(window.height) };
        props.ap_on = use_atmos_lut and use_ap_lut;
        props.ap_tex = sky_model.aerial_tex;
        props.ap_far = ap_far;
        props.screen = .{ @floatFromInt(window.width), @floatFromInt(window.height) };
        water.sky_lut_on = use_atmos_lut;
        water.sky_lut_tex = sky_model.skyview_tex;
        water.lut_scale = 1.0;
        water.ap_on = use_atmos_lut and use_ap_lut;
        water.ap_tex = sky_model.aerial_tex;
        water.ap_far = ap_far;
        water.screen = .{ @floatFromInt(window.width), @floatFromInt(window.height) };
        renderer.atmos_zenith = fog_zenith;
        renderer.fog_veil = fog_veil;
        renderer.fog_veil_start = fog_veil_start;
        grass.atmos_zenith = fog_zenith;
        grass.fog_veil = fog_veil;
        grass.fog_veil_start = fog_veil_start;
        props.atmos_zenith = fog_zenith;
        props.fog_veil = fog_veil;
        props.fog_veil_start = fog_veil_start;
        water.atmos_zenith = fog_zenith;
        water.fog_veil = fog_veil;
        water.fog_veil_start = fog_veil_start;
        q_terrain.begin();
renderer.drawBegin(
            vp,
            camera.position,
            lighting.sun_dir,
            lighting.sun_colour,
            lighting.ambient_ground,
            sky_sh.c,
            fog_col,
            fog_sun,
            fog_density,
            fog_height,
            fog_base,
            atmosphere,
            detail,
            surfaces,
            dcw.SEA_LEVEL,
            snow_line,
            mud_band,
            &shadow,
        );
        for (0..RING_N) |si| {
            if (ring[si].state != .ready and ring[si].state != .stale) continue;
            renderer.drawSlot(si, renderer.slotCount(si));
        }
        q_terrain.end();
        q_grass.begin();
        for (stream.parts.items) |*p| {
            if (!p.live or p.blades.items.len == 0) continue;
            grass.drawRange(vp, camera.position, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow, p.slot.start, p.blades.items.len);
        }
        q_grass.end();
        q_props.begin();
        if (!hide_trees) props.drawTrees(vp, camera.position, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow, props_union.trees.items);
        if (!hide_rocks) props.drawRocksWithHero(alloc, vp, camera.position, player.forward(), lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);
        if (!hide_bushes) props.drawBushes(vp, camera.position, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);
        if (!hide_snow) props.drawSnow(vp, camera.position, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);
        if (!hide_shore) props.drawShore(vp, camera.position, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);

        q_props.end();
        // Planar reflection (ADR 0065): the scene once more from a camera mirrored across the water
        // plane, half res, with the frustum clipped at the surface so the seabed cannot leak in.
        // Grass is skipped - at half res it reads as noise and would cost a full instanced pass.
        var reflect_tex: u32 = 0;
        if (water_reflect and !bg_magenta) {
            water_reflection.ensure(@divTrunc(window.width, 2), @divTrunc(window.height, 2));
            const vp_r = planar_reflection.mirroredViewProjection(camera.view(), camera.projection(aspect), dcw.SEA_LEVEL);
            const eye_r = Vec3.init(camera.position.x, 2.0 * dcw.SEA_LEVEL - camera.position.y, camera.position.z);
            q_reflect.begin();
            water_reflection.begin();
            sky.draw(vp_r, eye_r, &sun, true, cloud_shift);
            renderer.drawBegin(
                vp_r,
                eye_r,
                lighting.sun_dir,
                lighting.sun_colour,
                lighting.ambient_ground,
                sky_sh.c,
                fog_col,
                fog_sun,
                fog_density,
                fog_height,
                fog_base,
                atmosphere,
                detail,
                surfaces,
                dcw.SEA_LEVEL,
                snow_line,
                mud_band,
                &shadow,
            );
            for (0..RING_N) |si| {
                if (ring[si].state != .ready and ring[si].state != .stale) continue;
                renderer.drawSlot(si, renderer.slotCount(si));
            }
            props.drawTrees(vp_r, eye_r, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow, props_union.trees.items);
            props.drawRocksWithHero(alloc, vp_r, eye_r, player.forward(), lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);
            props.drawBushes(vp_r, eye_r, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);
            props.drawSnow(vp_r, eye_r, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);
            props.drawShore(vp_r, eye_r, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);
            water_reflection.end(window.width, window.height);
            q_reflect.end();
            reflect_tex = water_reflection.texture();
        }

        // Refraction source: the frame as drawn so far (terrain, grass, props), copied down. The
        // water samples it with a wave-bent UV and composites opaquely (ADR 0066).
        var scene_tex: u32 = 0;
        if (water_refract) {
            water_scene.ensure(@divTrunc(window.width, 2), @divTrunc(window.height, 2));
            water_scene.blitFromScreen(window.width, window.height);
            scene_tex = water_scene.texture();
        }

        const water_on = init.environ_map.get("VOXEL_WATER") == null or
            (init.environ_map.get("VOXEL_WATER").?.len > 0 and init.environ_map.get("VOXEL_WATER").?[0] != '0');
        if (water_on) {
        q_water.begin();
        water.drawBegin(
            vp,
            camera.view(),
            camera.position,
            lighting.sun_dir,
            lighting.sun_colour,
            fog_col,
            fog_sun,
            fog_density,
            fog_height,
            fog_base,
            water_clock,
            &shadow,
            ramp.zenith,
            ramp.horizon,
            reflect_tex,
            @floatFromInt(window.width),
            @floatFromInt(window.height),
            reflect_tex != 0,
            water_debug,
            scene_tex,
            water_refract,
        );
        for (0..RING_N) |si| {
            if (ring[si].state != .ready and ring[si].state != .stale) continue;
            water.drawTile(si);
        }
        water.drawEnd();

        q_water.end();
        }
        // VOXEL_WATER_DEBUG=1: blit the reflection target to the screen. The only way to tell a
        // wrong mirrored camera from a reflection that is merely faint.
        if (water_reflect and water_debug_mode == 1 and reflect_tex != 0) {
            gl.BindFramebuffer(gl.READ_FRAMEBUFFER, water_reflection.fbo);
            gl.BindFramebuffer(gl.DRAW_FRAMEBUFFER, 0);
            gl.BlitFramebuffer(0, 0, water_reflection.w, water_reflection.h, 0, 0, window.width, window.height, gl.COLOR_BUFFER_BIT, gl.LINEAR);
            gl.BindFramebuffer(gl.FRAMEBUFFER, 0);
        }
        if (show_hud) {
            q_hud.begin();
            // The HUD reports the whole ring: what is drawn is nine patches, not the centre alone.
            var hud_idx: usize = 0;
            var hud_v: usize = 0;
            for (0..RING_N) |si| {
                if (ring[si].state != .ready and ring[si].state != .stale) continue;
                hud_idx += renderer.slotCount(si);
                hud_v += renderer.slotVerts(si);
            }
            drawHud(&hud, window.width, window.height, .{
                .fps = if (fps_now > 0) fps_now else 1000.0 / @max(frame_ms, 0.001),
                .frame_ms = frame_ms,
                .worst_ms = @as(f64, @floatFromInt(worst_ns)) / 1e6,
                .sky_ms = sky.last_ms,
                .verts = hud_v,
                .quads = hud_idx / 6,
                .patch_x = patch_origin,
                .patch_z = patch_origin_z,
                .rebuilds = rebuilds,
                .player_x = player.position.x,
                .player_y = player.position.y,
                .player_z = player.position.z,
                .yaw = player.yaw,
                .pitch = player.pitch,
                .flying = player.flying,
                .swimming = player.swimming,
                .on_ground = player.on_ground,
                .grass = stream.liveBlades(),
                .parts = stream.liveCount(),
                .dirty = stream_dirty,
                .update_ms = stream_update_ms,
                .trees = scatter.trees.items.len,
                .rocks = scatter.rocks.items.len,
                .snow = scatter.snow.items.len,
                .shore = scatter.shore.items.len,
                .fly_speed = player.fly_speed,
                .edits = edits.items.len,
                .sun_hours = sun.clockHours(),
                .sun_elevation = sun.elevation(),
                .sun_paused = sun.paused,
            });
            q_hud.end();
        }
        if (gpu_sync) {
            const sync_t = nowNsIo(io);
            gl.Finish();
            std.debug.print("gpu sync: {d:.2} ms of queue drained at frame end\n", .{@as(f64, @floatFromInt(nowNsIo(io) - sync_t)) / 1e6});
        }
        window.swap();

        const frame_ns = nowNsIo(io) - frame_start;
        frame_ms = @as(f64, @floatFromInt(frame_ns)) / 1e6;
        if (frame_ns > worst_ns) worst_ns = frame_ns;
        frames += 1;
        const elapsed = nowNsIo(io) - window_start;
        if (elapsed >= 1_000_000_000) {
            fps_now = @as(f64, @floatFromInt(frames)) * 1e9 / @as(f64, @floatFromInt(elapsed));
            std.debug.print("gpu passes: sky {d:.2} | terrain {d:.2} | grass {d:.2} | props {d:.2} | water {d:.2} | reflect {d:.2} | hud {d:.2} | shadow {d:.2}+{d:.2} ms\n", .{
                q_sky.read(), q_terrain.read(), q_grass.read(), q_props.read(), q_water.read(), q_reflect.read(), q_hud.read(),
                q_shadow[0].read(), q_shadow[1].read(),
            });
            std.debug.print("stream: parts {d}  dirty {d}  upd {d:.2} ms  blades {d}  slots {d}/{d}  skipped {d}  holes {d}  maxhole {d}\n", .{
                stream.liveCount(), stream_dirty, stream_update_ms, stream.liveBlades(), stream.used, blade_capacity, stream.skipped_cells,
                stream.holeCount(), stream.largestHole(),
            });
            // The stats line reports the whole ring, which is what is submitted.
            var ring_idx: usize = 0;
            var ring_v: usize = 0;
            for (0..RING_N) |si| {
                if (ring[si].state != .ready and ring[si].state != .stale) continue;
                ring_idx += renderer.slotCount(si);
                ring_v += renderer.slotVerts(si);
            }
            std.debug.print("fps {d:.1}  worst frame {d:.2} ms  verts {d}  quads {d}  pos {d:.1} {d:.1} {d:.1}  yaw {d:.3} pitch {d:.3}  {s} {s} speed {d:.0}  lodsw {d}\n", .{
                fps_now,
                @as(f64, @floatFromInt(worst_ns)) / 1e6,
                ring_v,
                ring_idx / 6,
                player.position.x,
                player.position.y,
                player.position.z,
                player.yaw,
                player.pitch,
                if (player.flying) "FLY" else if (player.swimming) "SWIM" else "WALK",
                if (player.flying) "AIR" else if (player.swimming) "WATER" else if (player.on_ground) "GROUND" else "AIR",
                player.fly_speed,
                props.hero_level_switches,
            });
            props.logHeroStats();
            frames = 0;
            worst_ns = 0;
            window_start = nowNsIo(io);
        }
    }
}
