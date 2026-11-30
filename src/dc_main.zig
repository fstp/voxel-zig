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
const ring_mod = vz.world.patch_ring;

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

/// Props of one ring cell, built on the Io pool so the ~5.5 ms scatter never lands on a frame
/// (15.39). Owns a copy of the edits: the main thread may append to its list meanwhile.
const PropsJob = struct {
    edits: []dcw.Edit = &.{},
    mx: f32 = 0,
    mz: f32 = 0,
    span: f32 = 0,
    result: scatter_mod.Scatter = .{},
    failed: bool = false,
    ms: f64 = 0,
    done: std.atomic.Value(bool) = .init(false),
};

fn propsJobMain(job: *PropsJob, alloc: std.mem.Allocator, io: std.Io) void {
    defer job.done.store(true, .release);
    const t0 = nowNsIo(io);
    job.result = scatter_mod.buildProps(alloc, job.edits, job.mx, job.mz, job.span) catch {
        job.failed = true;
        return;
    };
    job.ms = @as(f64, @floatFromInt(nowNsIo(io) - t0)) / 1e6;
}

/// VOXEL_SLOW_FRAMES=1: CPU stamps at fixed points of the frame, printed for any frame over 20 ms.
/// CPU stamps around GL calls show where the CPU *waited* (queue depth), not what the GPU spent;
/// read them as "which section blocked", then confirm with a removal test.
const SlowLog = struct {
    labels: [16][]const u8 = undefined,
    ns: [16]i64 = undefined,
    n: usize = 0,
    t0: i64 = 0,
    fn mark(self: *SlowLog, label: []const u8, now: i64) void {
        if (self.n >= self.labels.len) return;
        self.labels[self.n] = label;
        self.ns[self.n] = now;
        self.n += 1;
    }
    fn print(self: *const SlowLog, frame_ms: f64, frame_no: u64) void {
        std.debug.print("slow frame {d}: {d:.2} ms |", .{ frame_no, frame_ms });
        var prev = self.t0;
        for (0..self.n) |i| {
            std.debug.print(" {s} {d:.2}", .{ self.labels[i], @as(f64, @floatFromInt(self.ns[i] - prev)) / 1e6 });
            prev = self.ns[i];
        }
        std.debug.print("\n", .{});
    }
};

/// Tight vertical extent of a patch's vertices, used for per-slot frustum culling AABBs.
fn meshYBounds(verts: []const dcw.Vertex) struct { min_y: f32, max_y: f32 } {
    if (verts.len == 0) return .{ .min_y = 18.0, .max_y = 140.0 };
    var lo: f32 = std.math.inf(f32);
    var hi: f32 = -std.math.inf(f32);
    for (verts) |v| {
        if (v.pos[1] < lo) lo = v.pos[1];
        if (v.pos[1] > hi) hi = v.pos[1];
    }
    return .{ .min_y = lo, .max_y = hi };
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
    // Free-running by default (no vsync, no cap): the frame rate is the engine's real headroom.
    // VOXEL_DC_FPS=120 syncs to every vblank; VOXEL_DC_FPS=60 shows each frame for exactly two
    // vblanks by explicit OML target (Window.setPacing), and VOXEL_DC_PACE=0 makes that the
    // driver's swap interval 2 instead (A/B for the 3v/1v pacing lock, 15.39).
    var target_fps: u32 = 0;
    if (init.environ_map.get("VOXEL_DC_FPS")) |raw| {
        target_fps = std.fmt.parseInt(u32, raw, 10) catch target_fps;
    }
    const pace_off = if (init.environ_map.get("VOXEL_DC_PACE")) |raw| raw.len > 0 and raw[0] == '0' else false;
    const paced = target_fps > 0 and target_fps < 120 and !pace_off and window.setPacing(2);
    if (!paced) {
        const interval: c_int = if (target_fps == 0) 0 else if (target_fps >= 120) 1 else 2;
        _ = sdl.SDL_GL_SetSwapInterval(interval);
    }
    var swap_interval: c_int = -1;
    _ = sdl.SDL_GL_GetSwapInterval(&swap_interval);
    if (target_fps == 0) {
        std.debug.print("fps uncapped (swap interval {d})\n", .{swap_interval});
    } else {
        std.debug.print("fps cap {d} via {s} (swap interval {d})\n", .{ target_fps, if (paced) "OML target every 2nd vblank" else "swap interval", swap_interval });
    }
    var present = vz.gfx.PresentClock.init(window.oml);
    std.debug.print("present clock: {s}\n", .{if (present.active()) "GLX_OML_sync_control" else "unavailable"});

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
    // Blade jobs read `edits.items` on a worker while the main thread may append a new edit; with
    // headroom reserved the append never reallocates under them (props jobs take their own copy).
    try edits.ensureTotalCapacity(alloc, edits.items.len + 4096);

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

    // 3x3 ring (task 15.36 / ADR 0076): the cell containing the player and its eight neighbours
    // stay resident, so the world does not end 128 m from the camera and no patch is rebuilt under
    // him. Nearest missing cell is meshed first, four chunks a frame.
    const RING_R: i32 = 1;
    const RING_N: usize = (2 * RING_R + 1) * (2 * RING_R + 1);
    comptime {
        if (RING_N != vz.gfx.DcRenderer.RING_SLOTS) @compileError("ring size and renderer slots disagree");
    }
    var ring: [RING_N]ring_mod.Cell = @splat(.{});
    // Props per resident cell, and their union - what is drawn. Trees, rocks, snow and shore are
    // world-anchored instances, so a union of nine cells is one instance list, not nine draws
    // (15.36c).
    var ring_props: [RING_N]scatter_mod.Scatter = @splat(.{});
    var ring_props_built: [RING_N]bool = @splat(false);
    defer {
        for (0..RING_N) |si| {
            if (ring_props_built[si]) ring_props[si].deinit(alloc);
        }
    }
    var props_union: scatter_mod.Scatter = .{};
    defer props_union.deinit(alloc);
    var props_union_dirty = true;
    var ring_warmed = false;
    var ring_build: ?usize = null;
    var ring_upload_slot: usize = 0;
    // Post-upload work for the cell in `ring_build`, one job per frame (0 = still meshing/uploading,
    // 1 sea tile, 2 AO, 3 props, 4 publish). Doing all of it on the upload frame cost 8-10 ms of CPU
    // on one frame and showed as a 25 ms frame at every ring boundary (15.39 flight log).
    var ring_finish: u8 = 0;
    var ring_pending_props: scatter_mod.Scatter = .{};
    var ring_pending_built = false;
    defer if (ring_pending_built) ring_pending_props.deinit(alloc);
    var props_job: PropsJob = .{};
    var props_future: ?std.Io.Future(void) = null;
    // Settles an in-flight props job: waits for it (it is already running, so at most one scatter)
    // and frees what it produced. Used on cancel and at exit.
    const props_drain = struct {
        fn run(job: *PropsJob, fut: *?std.Io.Future(void), a: std.mem.Allocator, i: std.Io) void {
            if (fut.*) |*f| {
                f.await(i);
                fut.* = null;
                if (!job.failed) job.result.deinit(a);
                a.free(job.edits);
                job.* = .{};
            }
        }
    };
    defer props_drain.run(&props_job, &props_future, alloc, io);
    // Wall-clock budget for meshing ring chunks per frame (VOXEL_RING_MESH_MS, default 3). A fixed
    // 4 chunks/frame was 6-10 ms, which free-running is a 20 ms frame between 12 ms ones.
    const ring_mesh_budget_ns: i64 = blk: {
        const raw = init.environ_map.get("VOXEL_RING_MESH_MS") orelse break :blk 3_000_000;
        const ms = std.fmt.parseFloat(f32, raw) catch break :blk 3_000_000;
        break :blk @intFromFloat(@max(ms, 0.1) * 1e6);
    };
    var ring_cursor: i32 = 0;
    var ring_up_v: usize = 0;
    var ring_up_i: usize = 0;
    var rebuilds: usize = 0;
    const seed_x = ring_mod.baseCoord(player.position.x, CHUNK, PATCH);
    const seed_z = ring_mod.baseCoord(player.position.z, CHUNK, PATCH);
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
    try dcw.diagnoseMesh(alloc, all_verts_s, all_idx_s, seed_x, seed_z);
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
    const probe = try dcw.meshPatch(alloc, edits.items, seed_x, seed_z, &probe_verts, &probe_idx);
    const rebuild_ms = @as(f64, @floatFromInt(nowNsIo(io) - t_rebuild)) / 1e6;
    const identical = probe_verts.items.len == all_verts_s.len and probe_idx.items.len == all_idx_s.len and probe.quads == first.quads;
    std.debug.print("rebuild: {d} quads in {d:.1} ms, identical to the first build: {}\n", .{ probe.quads, rebuild_ms, identical });

    // The AO map lives here (not in the swap) so a refresh is built before the frame that uses it.
    var ao_work: ?[]u8 = null;
    defer if (ao_work) |buf| alloc.free(buf);
    var renderer = try vz.gfx.DcRenderer.init();
    renderer.debug_snow = init.environ_map.get("VOXEL_DEBUG_SNOW") != null;
    defer renderer.deinit();
    // The centre patch (the aligned cell containing the player) goes straight into its ring slot;
    // the eight neighbours are meshed while the first seconds run (task 15.36).
    renderer.setAoEnabled(ao_enabled);
    {
        const slot = ring_mod.acquire(&ring, player.position.x, player.position.z, seed_x, seed_z, CHUNK) orelse 0;
        const yb = meshYBounds(all_verts_s);
        ring[slot].min_y = yb.min_y;
        ring[slot].max_y = yb.max_y;
        renderer.beginSlotUpload(slot, all_verts_s.len, all_idx_s.len);
        renderer.uploadSlotSlice(slot, all_verts_s, all_idx_s, 0, all_verts_s.len, 0, all_idx_s.len);
        renderer.setSlotCount(slot, all_idx_s.len);
        renderer.setSlotVertexCount(slot, all_verts_s.len);
        renderer.front = slot;
        ring[slot].state = .ready;
    }
    if (ao_enabled) {
        const ao_t0 = nowNsIo(io);
        const seed_mx: f32 = @floatFromInt(seed_x * @as(i32, @intCast(CHUNK)));
        const seed_mz: f32 = @floatFromInt(seed_z * @as(i32, @intCast(CHUNK)));
        const patch_span: f32 = @floatFromInt(PATCH * @as(i32, @intCast(CHUNK)));
        ao_work = try vz.world.heightfield_ao.build(alloc, seed_mx, seed_mz, patch_span);
        renderer.uploadAo(renderer.front, ao_work.?, seed_mx, seed_mz, patch_span);
        std.debug.print("ao: 64x64 in {d:.2} ms\n", .{@as(f64, @floatFromInt(nowNsIo(io) - ao_t0)) / 1e6});
    }
    // Props for the startup seed cell live in `ring_props[renderer.front]`, so slot 0 is included
    // in `props_union` from frame 1 (previously slot 0 had no props until evicted and re-entered).
    {
        const pt = nowNsIo(io);
        ring_props[renderer.front] = try scatter_mod.buildProps(
            alloc,
            edits.items,
            @floatFromInt(seed_x * @as(i32, @intCast(CHUNK))),
            @floatFromInt(seed_z * @as(i32, @intCast(CHUNK))),
            @floatFromInt(PATCH * @as(i32, @intCast(CHUNK))),
        );
        ring_props_built[renderer.front] = true;
        props_union_dirty = true;
        std.debug.print("ring: props for ({d},{d}) {d} trees, {d} rocks in {d:.1} ms\n", .{
            seed_x, seed_z, ring_props[renderer.front].trees.items.len, ring_props[renderer.front].rocks.items.len,
            @as(f64, @floatFromInt(nowNsIo(io) - pt)) / 1e6,
        });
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
    // VOXEL_TREE_SHADOW_LOD=0: shadow casters use exactly the colour-pass level (A/B for the
    // near-cascade bias and the solid far cascade, see PropRenderer.mapLevel).
    if (init.environ_map.get("VOXEL_TREE_SHADOW_LOD")) |raw| {
        props.tree_shadow_lod = !(raw.len > 0 and raw[0] == '0');
    }
    std.debug.print("tree shadow lod: {s}\n", .{if (props.tree_shadow_lod) "near keeps L0, rest +1, far cascade solid" else "same as colour pass"});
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
            edits.items,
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
    // VOXEL_RING_CULL=0 disables per-slot frustum culling for A/B measurements.
    const ring_cull = if (init.environ_map.get("VOXEL_RING_CULL")) |raw| !(raw.len > 0 and raw[0] == '0') else true;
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
    var q_hud = GpuQuery{};
    // VOXEL_GPU_SYNC=1: drain the GPU at frame end so the CPU frame time includes the queue.
    const gpu_sync = if (init.environ_map.get("VOXEL_GPU_SYNC")) |raw| raw.len > 0 and raw[0] == '1' else false;
    const slow_frames = if (init.environ_map.get("VOXEL_SLOW_FRAMES")) |raw| raw.len > 0 and raw[0] == '1' else false;
    // VOXEL_RING_STAGING=0: rebuild an edited cell in its own slot (it vanishes while it rebuilds).
    const ring_staging = if (init.environ_map.get("VOXEL_RING_STAGING")) |raw| !(raw.len > 0 and raw[0] == '0') else true;
    var frame_no: u64 = 0;
    const pre_swap_finish = if (init.environ_map.get("VOXEL_PRE_SWAP_FINISH")) |raw| raw.len > 0 and raw[0] == '1' else false;
    if (init.environ_map.get("VOXEL_CLOUD_STEPS")) |raw| {
        sky.cloud_steps = std.fmt.parseInt(i32, std.mem.trim(u8, raw, " \t"), 10) catch 22;
    }
    const fixed_dt: f64 = 1.0 / 60.0;
    var frame_ms: f64 = 0;
    var fps_now: f64 = 0;
    var drawn_slots_last: usize = 0;
    frame: while (true) {
        const frame_start = nowNsIo(io);
        var slow = SlowLog{ .t0 = frame_start };
        frame_no += 1;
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

        // Dig (left) and place (right): sphere-trace the field, append a sphere edit and mark every
        // ring cell the sphere (plus the 2 m DC skirt) touches `.stale`. Each stale cell rebuilds
        // into `DcRenderer.STAGING_SLOT` while its previous mesh stays drawn, then swaps atomically
        // alongside fresh sea depths, AO and props.
        if (input.primary_click or input.secondary_click) {
            const add = input.secondary_click;
            if (dcw.raycastField(edits.items, player.eyePosition(), player.forward(), 12.0)) |hit| {
                try edits.append(alloc, .{ .x = hit.x, .y = hit.y, .z = hit.z, .r = 3.0, .add = add });
                std.debug.print("edit {s} at ({d:.1},{d:.1},{d:.1}), {d} total\n", .{
                    if (add) "add" else "carve", hit.x, hit.y, hit.z, edits.items.len,
                });
                const margin: f32 = 5.0; // 3.0 m sphere radius + 2.0 m DC skirt
                // Grass cells under the sphere regenerate (old blades stay drawn until then).
                const stale_cells = stream.invalidateNear(hit.x, hit.z, margin);
                std.debug.print("blades: {d} cells marked for rebuild\n", .{stale_cells});
                for (&ring, 0..) |*c, si| {
                    if (c.state == .empty) continue;
                    const x0: f32 = @floatFromInt(c.px * @as(i32, @intCast(CHUNK)));
                    const z0: f32 = @floatFromInt(c.pz * @as(i32, @intCast(CHUNK)));
                    const span: f32 = @floatFromInt(PATCH * @as(i32, @intCast(CHUNK)));
                    if (hit.x + margin >= x0 and hit.x - margin <= x0 + span and
                        hit.z + margin >= z0 and hit.z - margin <= z0 + span)
                    {
                        if (c.state == .ready or c.state == .stale) c.state = .stale;
                        if (ring_build) |b| {
                            if (b == si) {
                                if (c.state == .building) c.state = .queued;
                                ring_build = null;
                            }
                        }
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
        present.sample();

        // Streaming: the blade field follows the player's chunk; the 3x3 ring stays anchored to
        // fixed 256 m patch cells centred on the cell that contains the player.
        const cur_cx: i32 = @divFloor(@as(i32, @intFromFloat(@floor(player.position.x))), @as(i32, @intCast(CHUNK)));
        const cur_cz: i32 = @divFloor(@as(i32, @intFromFloat(@floor(player.position.z))), @as(i32, @intCast(CHUNK)));
        const want_x = cur_cx - @divFloor(PATCH, 2);
        const want_z = cur_cz - @divFloor(PATCH, 2);

        const ring_base_x = ring_mod.baseCoord(player.position.x, CHUNK, PATCH);
        const ring_base_z = ring_mod.baseCoord(player.position.z, CHUNK, PATCH);
        if (slow_frames) slow.mark("input", nowNsIo(io));
        // The drawn prop set is the union of the resident cells: rebuilt when a cell lands or is
        // evicted, not per frame. Once the initial 3x3 ring is resident, blade blockers ride this
        // union too so moving 32 m no longer rebuilds a 5.2 ms scalar scatter.
        if (props_union_dirty) {
            const union_t0 = nowNsIo(io);
            props_union_dirty = false;
            props_union.deinit(alloc);
            props_union = .{};
            var cells: usize = 0;
            for (0..RING_N) |si| {
                if (!ring_props_built[si]) continue;
                const c = ring[si];
                if (!ring_mod.isDrawable(c)) continue;
                try props_union.trees.appendSlice(alloc, ring_props[si].trees.items);
                try props_union.bushes.appendSlice(alloc, ring_props[si].bushes.items);
                try props_union.rocks.appendSlice(alloc, ring_props[si].rocks.items);
                try props_union.snow.appendSlice(alloc, ring_props[si].snow.items);
                try props_union.shore.appendSlice(alloc, ring_props[si].shore.items);
                cells += 1;
            }
            if (cells == RING_N) ring_warmed = true;
            if (ring_warmed) {
                try stream.setBlockers(alloc, props_union.trees.items, props_union.bushes.items, props_union.rocks.items);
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
            std.debug.print("props: union of {d} cells - {d} trees, {d} rocks, {d} bushes, {d} snow, {d} shore in {d:.2} ms\n", .{
                cells, props_union.trees.items.len, props_union.rocks.items.len,
                props_union.bushes.items.len, props_union.snow.items.len, props_union.shore.items.len,
                @as(f64, @floatFromInt(nowNsIo(io) - union_t0)) / 1e6,
            });
        }
        if (slow_frames) slow.mark("union", nowNsIo(io));
        if (!pending and (want_x != patch_origin or want_z != patch_origin_z)) {
            pending = true;
            pending_x = want_x;
            pending_z = want_z;
            // Terrain, water and props come from the ring (15.36); this pipeline only streams
            // blade partitions. Never touch `next_verts`/`next_idx` here (they belong to `ring_progress`).
            props_ready = ring_warmed;
            stream.begin(pending_x, pending_z, PATCH, @as(f32, @floatFromInt(pending_x * @as(i32, @intCast(CHUNK)))) + 128.0, @as(f32, @floatFromInt(pending_z * @as(i32, @intCast(CHUNK)))) + 128.0);
        }
        // Edit rebuilds (15.39): stale grass cells regenerate through the job pipeline when no
        // patch move is running; during a move the block below drives them.
        if (!pending and (stream.job_ptr != null or stream.staleCount() > 0)) {
            const rcx = blade_job.cx;
            const rcz = blade_job.cz;
            if (try stream.takeJob(alloc, io, &uploads, nowNsIo(io))) {
                const rp = stream.find(rcx, rcz);
                std.debug.print("blades: edit rebuild of cell ({d},{d}) -> {d} blades, live {any}, {d} stale left\n", .{
                    rcx, rcz, if (rp) |q| q.blades.items.len else 0, if (rp) |q| q.live else false, stream.staleCount(),
                });
            }
            if (stream.job == null) _ = try stream.startJobTimed(io, &blade_job, edits.items, nowNsIo(io));
            for (uploads.items) |u| grass.uploadRange(u.offset, u.blades);
            uploads.clearRetainingCapacity();
        }
        if (pending) {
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

            // Startup fallback only: before the initial 3x3 ring finishes warming, keep blockers
            // current if the player crosses a 32 m chunk immediately after launch.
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
                try stream.setBlockers(alloc, scatter.trees.items, scatter.bushes.items, scatter.rocks.items);
                std.debug.print("scatter props (warmup): {d} trees, {d} rocks in {d:.1} ms, {d} blockers\n", .{
                    scatter.trees.items.len, scatter.rocks.items.len,
                    @as(f64, @floatFromInt(nowNsIo(io) - pt)) / 1e6, stream.blockerCount(),
                });
            }

            if (stream.pendingCount() == 0 and stream.job == null and props_ready and ring_mod.isReady(&ring, ring_base_x, ring_base_z)) {
                const swap_t = nowNsIo(io);
                renderer.front = ring_mod.slotFor(&ring, ring_base_x, ring_base_z) orelse renderer.front;
                patch_origin = pending_x;
                patch_origin_z = pending_z;
                if (pre_swap_finish) {
                    const f0 = nowNsIo(io);
                    gl.Finish();
                    std.debug.print("pre-swap finish: {d:.2} ms of queue drained before blade commit\n", .{
                        @as(f64, @floatFromInt(nowNsIo(io) - f0)) / 1e6,
                    });
                }
                {
                    const dropped = stream.commit(alloc);
                    const pmx = @as(f32, @floatFromInt(patch_origin * @as(i32, @intCast(CHUNK)))) + 128.0;
                    const pmz = @as(f32, @floatFromInt(patch_origin_z * @as(i32, @intCast(CHUNK)))) + 128.0;
                    grass.field_centre = .{ pmx, pmz };
                    renderer.meadow_centre = .{ pmx, pmz };
                    std.debug.print("swap: blades {d} partitions ({d} dropped), {d} instances, slots {d}/{d}; swap {d:.2} ms\n", .{
                        stream.liveCount(),
                        dropped,
                        stream.liveBlades(),
                        stream.used,
                        blade_capacity,
                        @as(f64, @floatFromInt(nowNsIo(io) - swap_t)) / 1e6,
                    });
                }
                pending = false;
                props_ready = false;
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
        if (slow_frames) slow.mark("stream", nowNsIo(io));
        if (shadow.enabled) {
            shadow.update(camera.position, player.forward(), lighting.sun_dir);
            for (0..2) |ci| {
                const shadow_frustum = vz.math.Frustum.fromViewProjection(shadow.vp[ci]);
                q_shadow[ci].begin();
                shadow.begin(@intCast(ci));
                for (0..RING_N) |si| {
                    if (!ring_mod.isDrawable(ring[si])) continue;
                    if (ring_cull and !shadow_frustum.containsAabb(ring_mod.slotAabb(ring[si].px, ring[si].pz, ring[si].min_y, ring[si].max_y, CHUNK, PATCH))) continue;
                    renderer.drawDepthSlot(si, shadow.vp[ci], renderer.slotCount(si));
                }
                props.drawTreesDepth(shadow.vp[ci], water_clock, props_union.trees.items, camera.position, ci);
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
        if (slow_frames) slow.mark("shadow+sky", nowNsIo(io));
        const main_frustum = vz.math.Frustum.fromViewProjection(vp);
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
        drawn_slots_last = 0;
        for (0..RING_N) |si| {
            if (!ring_mod.isDrawable(ring[si])) continue;
            if (ring_cull and !main_frustum.containsAabb(ring_mod.slotAabb(ring[si].px, ring[si].pz, ring[si].min_y, ring[si].max_y, CHUNK, PATCH))) continue;
            renderer.drawSlot(si, renderer.slotCount(si));
            drawn_slots_last += 1;
        }
        q_terrain.end();
        if (slow_frames) slow.mark("terrain", nowNsIo(io));
        q_grass.begin();
        for (stream.parts.items) |*p| {
            if (!p.live or p.blades.items.len == 0) continue;
            grass.drawRange(vp, camera.position, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow, p.slot.start, p.blades.items.len);
        }
        q_grass.end();
        if (slow_frames) slow.mark("grass", nowNsIo(io));
        q_props.begin();
        if (!hide_trees) props.drawTrees(vp, camera.position, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow, props_union.trees.items, .main);
        if (!hide_rocks) props.drawRocksWithHero(alloc, vp, camera.position, player.forward(), lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);
        if (!hide_bushes) props.drawBushes(vp, camera.position, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);
        if (!hide_snow) props.drawSnow(vp, camera.position, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);
        if (!hide_shore) props.drawShore(vp, camera.position, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow);

        q_props.end();
        // Planar reflection (ADR 0065): the scene once more from a camera mirrored across the water
        // plane, half res, with the frustum clipped at the surface so the seabed cannot leak in.
        // Grass is skipped - at half res it reads as noise and would cost a full instanced pass.
        if (slow_frames) slow.mark("props", nowNsIo(io));
        var reflect_tex: u32 = 0;
        if (water_reflect and !bg_magenta) {
            water_reflection.ensure(@divTrunc(window.width, 2), @divTrunc(window.height, 2));
            const vp_r = planar_reflection.mirroredViewProjection(camera.view(), camera.projection(aspect), dcw.SEA_LEVEL);
            const eye_r = Vec3.init(camera.position.x, 2.0 * dcw.SEA_LEVEL - camera.position.y, camera.position.z);
            const reflect_frustum = vz.math.Frustum.fromViewProjection(vp_r);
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
                if (!ring_mod.isDrawable(ring[si])) continue;
                if (ring_cull and !reflect_frustum.containsAabb(ring_mod.slotAabb(ring[si].px, ring[si].pz, ring[si].min_y, ring[si].max_y, CHUNK, PATCH))) continue;
                renderer.drawSlot(si, renderer.slotCount(si));
            }
            props.drawTrees(vp_r, eye_r, lighting.sun_dir, lighting.sun_colour, lighting.ambient_sky, lighting.ambient_ground, fog_col, fog_sun, fog_density, fog_height, fog_base, water_clock, &shadow, props_union.trees.items, .reflection);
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
        if (slow_frames) slow.mark("reflect", nowNsIo(io));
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
            if (!ring_mod.isDrawable(ring[si])) continue;
            if (ring_cull and !main_frustum.containsAabb(ring_mod.waterAabb(ring[si].px, ring[si].pz, dcw.SEA_LEVEL, CHUNK, PATCH))) continue;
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
        if (slow_frames) slow.mark("water", nowNsIo(io));
        if (show_hud) {
            q_hud.begin();
            // The HUD reports the whole ring: what is drawn is nine patches, not the centre alone.
            var hud_idx: usize = 0;
            var hud_v: usize = 0;
            for (0..RING_N) |si| {
                if (!ring_mod.isDrawable(ring[si])) continue;
                hud_idx += renderer.slotCount(si);
                hud_v += renderer.slotVerts(si);
            }
            drawHud(&hud, window.width, window.height, .{
                .fps = if (fps_now > 0) fps_now else 1000.0 / @max(frame_ms, 0.001),
                .frame_ms = frame_ms,
                .worst_ms = @as(f64, @floatFromInt(worst_ns)) / 1e6,
                .sky_ms = @floatCast(q_sky.last_ms),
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
                .trees = props_union.trees.items.len,
                .rocks = props_union.rocks.items.len,
                .snow = props_union.snow.items.len,
                .shore = props_union.shore.items.len,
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
        if (slow_frames) slow.mark("hud", nowNsIo(io));
        window.swap();
        if (slow_frames) slow.mark("swap", nowNsIo(io));
        // Ring meshing, slice uploads and the finish jobs run after the swap: the GPU is already
        // working on this frame and the CPU would otherwise sit in the next frame's back-buffer
        // wait (the Clear above). Run before the draws, the 6-7 ms of meshing pushed the GPU's
        // start past the vblank and every other frame took 25 ms while a cell built (15.39). The
        // ring and props state it publishes is drawn from the next frame on.
        ring_progress: {
            ring_mod.sync(&ring, &ring_build, ring_base_x, ring_base_z, PATCH, RING_R, player.position.x, player.position.z, CHUNK);
            for (ring, 0..) |c, si| {
                if (c.state != .empty) continue;
                water.dropTile(si);
                if (ring_props_built[si]) {
                    ring_props[si].deinit(alloc);
                    ring_props_built[si] = false;
                    props_union_dirty = true;
                }
            }
            // An eviction or an edit that cancelled the build also cancels its finish jobs.
            if (ring_build == null and ring_finish != 0) {
                ring_finish = 0;
                props_drain.run(&props_job, &props_future, alloc, io);
                if (ring_pending_built) {
                    ring_pending_props.deinit(alloc);
                    ring_pending_props = .{};
                    ring_pending_built = false;
                }
            }
            // Pick order: the cell containing the player if not yet resident, nearest stale cell
            // (edited), then nearest queued hole in the ring.
            if (ring_build == null) {
                var pick: ?usize = null;
                if (!ring_mod.isReady(&ring, ring_base_x, ring_base_z)) {
                    pick = ring_mod.slotFor(&ring, ring_base_x, ring_base_z);
                }
                if (pick == null) pick = ring_mod.pick(&ring, ring_base_x, ring_base_z, PATCH, player.position.x, player.position.z, RING_R, CHUNK);
                if (pick) |s| {
                    if (ring[s].state == .stale and ring_staging) {
                        // Keep `.stale` so the old mesh keeps rendering while we build into staging.
                        ring_upload_slot = vz.gfx.DcRenderer.STAGING_SLOT;
                    } else {
                        ring[s].state = .building;
                        ring_upload_slot = s;
                    }
                    ring_build = s;
                    ring_cursor = 0;
                    ring_up_v = 0;
                    ring_up_i = 0;
                    next_verts.clearRetainingCapacity();
                    next_idx.clearRetainingCapacity();
                    const est_v = @max(all_verts.items.len + all_verts.items.len / 2 + 8192, 165_000);
                    const est_i = @max(all_idx.items.len + all_idx.items.len / 2 + 32768, 825_000);
                    renderer.beginSlotUpload(ring_upload_slot, est_v, est_i);
                }
            }
            const s = ring_build orelse break :ring_progress;
            const mx: f32 = @floatFromInt(ring[s].px * @as(i32, @intCast(CHUNK)));
            const mz: f32 = @floatFromInt(ring[s].pz * @as(i32, @intCast(CHUNK)));
            const span: f32 = @floatFromInt(PATCH * @as(i32, @intCast(CHUNK)));
            if (ring_finish == 0) {
                // At least one chunk per frame, then as many as fit the budget.
                const mesh_t0 = nowNsIo(io);
                while (ring_cursor < PATCH * PATCH) {
                    const cx = @divTrunc(ring_cursor, PATCH);
                    const cz = @mod(ring_cursor, PATCH);
                    _ = try dcw.meshChunkInto(alloc, edits.items, ring[s].px, ring[s].pz, cx, cz, &next_verts, &next_idx);
                    ring_cursor += 1;
                    if (nowNsIo(io) - mesh_t0 >= ring_mesh_budget_ns) break;
                }
                // Grow the GPU buffer before slicing if a dense patch exceeds the initial estimate.
                if (!renderer.slotFits(ring_upload_slot, next_verts.items.len, next_idx.items.len)) {
                    const grow_v = next_verts.items.len + next_verts.items.len / 4 + 4096;
                    const grow_i = next_idx.items.len + next_idx.items.len / 4 + 16384;
                    renderer.beginSlotUpload(ring_upload_slot, grow_v, grow_i);
                    ring_up_v = 0;
                    ring_up_i = 0;
                }
                // A quad mesh emits ~4.75 indices per vertex (6 indices / ~1.26 shared verts), so the
                // index slice budget must be ~5x the vertex slice budget (~720 KB/frame total).
                const cap_v: usize = 12_000;
                const cap_i: usize = 60_000;
                const v_to = ring_mod.nextSliceEnd(ring_up_v, next_verts.items.len, cap_v);
                const i_to = ring_mod.nextSliceEnd(ring_up_i, next_idx.items.len, cap_i);
                if (v_to > ring_up_v or i_to > ring_up_i) {
                    renderer.uploadSlotSlice(ring_upload_slot, next_verts.items, next_idx.items, ring_up_v, v_to, ring_up_i, i_to);
                    ring_up_v = v_to;
                    ring_up_i = i_to;
                }
                // Finish only once every chunk is meshed AND 100% of verts + indices are uploaded.
                if (ring_mod.uploadComplete(ring_cursor, PATCH * PATCH, ring_up_v, next_verts.items.len, ring_up_i, next_idx.items.len)) {
                    ring_finish = 1;
                }
                break :ring_progress;
            }
            switch (ring_finish) {
                1 => {
                    // The sea over the same cell, in the tile with the same index: shares the terrain
                    // slot's life and follows sphere edits (15.36b / 15.39). Not drawn until the cell
                    // is drawable; for a stale cell it leads the mesh swap by three frames.
                    water.buildTile(s, edits.items, mx, mz, span);
                    ring_finish = 2;
                },
                2 => {
                    if (ao_enabled) {
                        if (ao_work) |old| alloc.free(old);
                        ao_work = null;
                        ao_work = try vz.world.heightfield_ao.build(alloc, mx, mz, span);
                        renderer.uploadAo(s, ao_work.?, mx, mz, span);
                    }
                    ring_finish = 3;
                },
                3 => {
                    // Props for this cell, built before it is published so a tree is already
                    // standing on the frame its ground appears, and rebuilt on carve. Off-thread.
                    props_drain.run(&props_job, &props_future, alloc, io);
                    props_job = .{ .edits = try alloc.dupe(dcw.Edit, edits.items), .mx = mx, .mz = mz, .span = span };
                    props_future = io.async(propsJobMain, .{ &props_job, alloc, io });
                    ring_finish = 5;
                },
                5 => {
                    if (!props_job.done.load(.acquire)) break :ring_progress;
                    props_future.?.await(io);
                    props_future = null;
                    alloc.free(props_job.edits);
                    props_job.edits = &.{};
                    if (props_job.failed) return error.PropsBuildFailed;
                    if (ring_pending_built) ring_pending_props.deinit(alloc);
                    ring_pending_props = props_job.result;
                    ring_pending_built = true;
                    std.debug.print("ring: props for ({d},{d}) {d} trees, {d} rocks in {d:.1} ms (worker)\n", .{
                        ring[s].px, ring[s].pz, ring_pending_props.trees.items.len, ring_pending_props.rocks.items.len, props_job.ms,
                    });
                    props_job = .{};
                    ring_finish = 4;
                },
                else => {
                    // Publish: terrain, sea, AO and props of the cell switch on the same frame.
                    renderer.setSlotCount(ring_upload_slot, next_idx.items.len);
                    renderer.setSlotVertexCount(ring_upload_slot, next_verts.items.len);
                    if (ring_upload_slot == vz.gfx.DcRenderer.STAGING_SLOT) {
                        renderer.swapStagingInto(s);
                    }
                    const yb = meshYBounds(next_verts.items);
                    ring[s].min_y = yb.min_y;
                    ring[s].max_y = yb.max_y;
                    if (ring_props_built[s]) ring_props[s].deinit(alloc);
                    ring_props[s] = ring_pending_props;
                    ring_props_built[s] = true;
                    ring_pending_props = .{};
                    ring_pending_built = false;
                    props_union_dirty = true;
                    ring[s].state = .ready;
                    ring_build = null;
                    ring_finish = 0;
                    var live: usize = 0;
                    for (ring) |c| {
                        if (ring_mod.isDrawable(c)) live += 1;
                    }
                    std.debug.print("ring: patch ({d},{d}) into slot {d}, {d} verts, {d} idx, {d}/{d} resident\n", .{
                        ring[s].px, ring[s].pz, s, next_verts.items.len, next_idx.items.len, live, RING_N,
                    });
                },
            }
        }
        if (slow_frames) {
            slow.mark("ring", nowNsIo(io));
            const ms = @as(f64, @floatFromInt(nowNsIo(io) - frame_start)) / 1e6;
            if (ms > 20.0) slow.print(ms, frame_no);
        }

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
            // The stats line reports the whole resident ring plus how many slots passed frustum culling.
            var ring_idx: usize = 0;
            var ring_v: usize = 0;
            var ring_live: usize = 0;
            for (0..RING_N) |si| {
                if (!ring_mod.isDrawable(ring[si])) continue;
                ring_idx += renderer.slotCount(si);
                ring_v += renderer.slotVerts(si);
                ring_live += 1;
            }
            if (present.active()) {
                std.debug.print("present: 1v {d}  2v {d}  3v {d}  4v {d}  5v+ {d}\n", .{
                    present.spans[0], present.spans[1], present.spans[2], present.spans[3], present.spans[4],
                });
                present.reset();
            }
            std.debug.print("fps {d:.1}  worst frame {d:.2} ms  verts {d}  quads {d}  slots {d}/{d}  pos {d:.1} {d:.1} {d:.1}  yaw {d:.3} pitch {d:.3}  {s} {s} speed {d:.0}  lodsw {d}\n", .{
                fps_now,
                @as(f64, @floatFromInt(worst_ns)) / 1e6,
                ring_v,
                ring_idx / 6,
                drawn_slots_last,
                ring_live,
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
