const std = @import("std");
const sdl = @import("sdl3");

pub const Config = struct {
    title: [:0]const u8 = "voxel-zig",
    width: i32 = 1280,
    height: i32 = 720,
    vsync: bool = true,
};

pub const Event = enum { none, quit, resize };

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// GLX_OML_sync_control entry points, resolved through SDL once the context is current. All null
/// on an EGL context or a driver without the extension.
pub const Oml = struct {
    const SyncFn = *const fn (?*anyopaque, c_ulong, *i64, *i64, *i64) callconv(.c) c_int;
    const SwapFn = *const fn (?*anyopaque, c_ulong, i64, i64, i64) callconv(.c) i64;
    const DpyFn = *const fn () callconv(.c) ?*anyopaque;
    const DrawFn = *const fn () callconv(.c) c_ulong;

    get_sync: ?SyncFn = null,
    swap_msc: ?SwapFn = null,
    dpy: ?*anyopaque = null,
    drawable: c_ulong = 0,

    pub fn load() Oml {
        const g = sdl.SDL_GL_GetProcAddress("glXGetSyncValuesOML") orelse return .{};
        const sw = sdl.SDL_GL_GetProcAddress("glXSwapBuffersMscOML") orelse return .{};
        const cd = sdl.SDL_GL_GetProcAddress("glXGetCurrentDisplay") orelse return .{};
        const cw = sdl.SDL_GL_GetProcAddress("glXGetCurrentDrawable") orelse return .{};
        const dpy = @as(DpyFn, @ptrCast(cd))() orelse return .{};
        return .{ .get_sync = @ptrCast(g), .swap_msc = @ptrCast(sw), .dpy = dpy, .drawable = @as(DrawFn, @ptrCast(cw))() };
    }

    /// Current vblank counter (msc) and completed swap count (sbc).
    pub fn sync(self: *const Oml) ?struct { msc: i64, sbc: i64 } {
        const g = self.get_sync orelse return null;
        var ust: i64 = 0;
        var msc: i64 = 0;
        var sbc: i64 = 0;
        if (g(self.dpy, self.drawable, &ust, &msc, &sbc) == 0) return null;
        return .{ .msc = msc, .sbc = sbc };
    }
};

/// An SDL3 window with an OpenGL 4.6 core context. Owns both, nothing else.
pub const Window = struct {
    handle: *sdl.SDL_Window,
    ctx: sdl.SDL_GLContext,
    width: i32,
    height: i32,
    oml: Oml = .{},
    /// > 1: show each frame for this many vblanks by explicit target (see `setPacing`).
    pace: i64 = 0,
    last_target: i64 = 0,

    pub fn init(config: Config) !Window {
        // Mesa runs GL on a second thread (glthread) by default on radeonsi. Every glBufferData /
        // glBufferSubData carrying more than ~8 KB then makes the app thread wait until the GL
        // thread has drained, including the previous frame's vsync-blocked swap, so the vsync wait
        // lands mid-frame (the hero-tree instance upload) instead of in swap. Frame-to-frame CPU
        // time then alternates 11/22 ms and moving pictures judder (15.39, ADR 0077). The engine
        // uploads instance and mesh data every frame and its CPU side is ~2 ms, so it gains nothing
        // from glthread. Set before SDL loads the driver; an explicit mesa_glthread wins (A/B).
        _ = setenv("mesa_glthread", "false", 0);
        if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) {
            std.debug.print("SDL_Init failed: {s}\n", .{sdl.SDL_GetError()});
            return error.SdlInit;
        }
        errdefer sdl.SDL_Quit();

        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_PROFILE_MASK, sdl.SDL_GL_CONTEXT_PROFILE_CORE);
        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_MAJOR_VERSION, 4);
        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_MINOR_VERSION, 6);
        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_DOUBLEBUFFER, 1);
        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_DEPTH_SIZE, 24);
        // RenderDoc: a GL application must say which attributes it enabled explicitly, or the
        // capture/replay cannot reproduce the context. Harmless when nothing is capturing.
        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_FLAGS, sdl.SDL_GL_CONTEXT_FORWARD_COMPATIBLE_FLAG);
        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_RELEASE_BEHAVIOR, sdl.SDL_GL_CONTEXT_RELEASE_BEHAVIOR_FLUSH);

        const handle = sdl.SDL_CreateWindow(
            config.title,
            config.width,
            config.height,
            sdl.SDL_WINDOW_OPENGL | sdl.SDL_WINDOW_RESIZABLE,
        ) orelse {
            std.debug.print("SDL_CreateWindow failed: {s}\n", .{sdl.SDL_GetError()});
            return error.Window;
        };
        errdefer sdl.SDL_DestroyWindow(handle);

        const ctx = sdl.SDL_GL_CreateContext(handle) orelse {
            std.debug.print("SDL_GL_CreateContext failed: {s}\n", .{sdl.SDL_GetError()});
            return error.GlContext;
        };
        errdefer _ = sdl.SDL_GL_DestroyContext(ctx);

        if (config.vsync and !sdl.SDL_GL_SetSwapInterval(1)) {
            std.debug.print("warning: vsync request failed\n", .{});
        }

        var width: i32 = 0;
        var height: i32 = 0;
        _ = sdl.SDL_GetWindowSizeInPixels(handle, &width, &height);

        var swap_interval: c_int = -1;
        _ = sdl.SDL_GL_GetSwapInterval(&swap_interval);
        std.debug.print(
            "window {d}x{d} flags=0x{x} swap_interval={d}\n",
            .{ width, height, sdl.SDL_GetWindowFlags(handle), swap_interval },
        );

        return .{ .handle = handle, .ctx = ctx, .width = width, .height = height, .oml = Oml.load() };
    }

    pub fn deinit(self: *Window) void {
        _ = sdl.SDL_GL_DestroyContext(self.ctx);
        sdl.SDL_DestroyWindow(self.handle);
        sdl.SDL_Quit();
    }

    /// Re-reads the framebuffer size after a resize event.
    pub fn syncSize(self: *Window) void {
        var width: i32 = 0;
        var height: i32 = 0;
        _ = sdl.SDL_GetWindowSizeInPixels(self.handle, &width, &height);
        self.width = width;
        self.height = height;
    }

    /// Frame cap below the refresh rate. With GLX_OML_sync_control each swap targets exactly
    /// `vblanks` after the previous target (or the next vblank when already late), so the cadence
    /// re-locks after a hitch. Mesa's own swap interval 2 derives the target from the last
    /// *completed* swap plus the queue depth, and after one long frame it can settle into frames
    /// shown for 3 then 1 vblanks indefinitely (15.39: 30x 3v + 30x 1v per second at 120 Hz).
    /// Returns false when the extension is missing; the caller then uses the swap interval.
    pub fn setPacing(self: *Window, vblanks: i64) bool {
        if (vblanks <= 1 or self.oml.swap_msc == null or self.oml.get_sync == null) {
            self.pace = 0;
            return false;
        }
        _ = sdl.SDL_GL_SetSwapInterval(1);
        self.pace = vblanks;
        self.last_target = 0;
        return true;
    }

    pub fn swap(self: *Window) void {
        if (self.pace > 1) {
            if (self.oml.sync()) |now| {
                var target = self.last_target + self.pace;
                if (target <= now.msc) target = now.msc + 1;
                self.last_target = target;
                _ = self.oml.swap_msc.?(self.oml.dpy, self.oml.drawable, target, 0, 0);
                return;
            }
        }
        _ = sdl.SDL_GL_SwapWindow(self.handle);
    }
};

/// Presentation cadence from GLX_OML_sync_control: how many vblanks each completed swap stayed on
/// screen. CPU loop time cannot show this (work after the swap or a wait moved to another call
/// changes it without changing what is displayed). At 120 Hz with swap interval 2 a clean frame
/// is 2 vblanks; 3+ is a visible hitch. Inactive (all zeros) on an EGL context.
pub const PresentClock = struct {
    oml: Oml = .{},
    last_sbc: i64 = -1,
    last_msc: i64 = 0,
    /// Swaps that spanned 1, 2, 3, 4 and 5+ vblanks since the last `reset`.
    spans: [5]u32 = .{ 0, 0, 0, 0, 0 },

    pub fn init(oml: Oml) PresentClock {
        return .{ .oml = oml };
    }

    pub fn active(self: *const PresentClock) bool {
        return self.oml.get_sync != null;
    }

    /// Once per frame. Attributes the vblanks since the previous completed swap to the swaps that
    /// completed in between (exact when one swap completes per call, which is the normal case).
    pub fn sample(self: *PresentClock) void {
        const now = self.oml.sync() orelse return;
        if (self.last_sbc < 0 or now.sbc < self.last_sbc) {
            self.last_sbc = now.sbc;
            self.last_msc = now.msc;
            return;
        }
        const swaps = now.sbc - self.last_sbc;
        if (swaps == 0) return;
        const per = @divTrunc(now.msc - self.last_msc, swaps);
        const idx: usize = @intCast(std.math.clamp(per, 1, 5) - 1);
        self.spans[idx] += @intCast(swaps);
        self.last_sbc = now.sbc;
        self.last_msc = now.msc;
    }

    pub fn reset(self: *PresentClock) void {
        self.spans = .{ 0, 0, 0, 0, 0 };
    }
};
