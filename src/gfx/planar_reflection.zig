//! Planar reflection for the sea (ADR 0065): the scene is drawn once more from a camera mirrored
//! across the water plane, into a half-resolution target, with the near plane moved onto the water
//! plane so nothing below the surface leaks in. The water shader samples the result in screen space
//! and bends it with the wave normal, which is what turns a flat Fresnel tint into a real mirror.

const std = @import("std");
const gl = @import("gl");
const Mat4 = @import("../math/mat4.zig").Mat4;

pub const PlanarReflection = struct {
    fbo: u32 = 0,
    colour: u32 = 0,
    depth: u32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn deinit(self: *PlanarReflection) void {
        if (self.fbo != 0) gl.DeleteFramebuffers(1, @ptrCast(&self.fbo));
        if (self.colour != 0) gl.DeleteTextures(1, @ptrCast(&self.colour));
        if (self.depth != 0) gl.DeleteRenderbuffers(1, @ptrCast(&self.depth));
        self.* = .{};
    }

    pub fn ensure(self: *PlanarReflection, w: i32, h: i32) void {
        if (w == self.w and h == self.h and self.fbo != 0) return;
        self.deinit();
        self.w = @max(w, 1);
        self.h = @max(h, 1);
        const cw = self.w;
        const ch = self.h;

        gl.GenFramebuffers(1, @ptrCast(&self.fbo));
        gl.BindFramebuffer(gl.FRAMEBUFFER, self.fbo);

        gl.GenTextures(1, @ptrCast(&self.colour));
        gl.BindTexture(gl.TEXTURE_2D, self.colour);
        gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, cw, ch, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, self.colour, 0);

        gl.GenRenderbuffers(1, @ptrCast(&self.depth));
        gl.BindRenderbuffer(gl.RENDERBUFFER, self.depth);
        gl.RenderbufferStorage(gl.RENDERBUFFER, gl.DEPTH_COMPONENT24, cw, ch);
        gl.FramebufferRenderbuffer(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.RENDERBUFFER, self.depth);

        if (gl.CheckFramebufferStatus(gl.FRAMEBUFFER) != gl.FRAMEBUFFER_COMPLETE) {
            std.debug.print("water: reflection framebuffer incomplete at {d}x{d}\n", .{ cw, ch });
        }
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0);
    }

    pub fn begin(self: *PlanarReflection) void {
        gl.BindFramebuffer(gl.FRAMEBUFFER, self.fbo);
        gl.Viewport(0, 0, self.w, self.h);
        gl.ClearColor(0.0, 0.0, 0.0, 1.0);
        gl.Clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    }

    pub fn end(self: *PlanarReflection, screen_w: i32, screen_h: i32) void {
        _ = self;
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0);
        gl.Viewport(0, 0, screen_w, screen_h);
    }

    pub fn texture(self: *const PlanarReflection) u32 {
        return self.colour;
    }
};

/// Mirrored view-projection for the reflection pass: the world is reflected about y = sea and viewed
/// through the normal camera. Points on the water plane map to themselves, so a water fragment's
/// screen position is also its reflection sample position.
///
/// Deliberately no oblique near-plane clipping. It was tried (Lengyel) and it removes the mirror
/// image of the very geometry the reflection exists for, because the mirrored copy of everything
/// above the water sits *below* the plane. The half of the target that is contaminated by the
/// mirrored seabed lands above the main camera's horizon, and water only ever samples below it.
pub fn mirroredViewProjection(view: Mat4, proj: Mat4, sea: f32) Mat4 {
    var mirror = Mat4.identity;
    mirror.m[5] = -1.0; // y -> -y
    mirror.m[13] = 2.0 * sea; // ...and back up to the plane
    return proj.mul(view.mul(mirror));
}

/// A colour-only target holding a copy of the frame before the water is drawn. The water shader
/// samples it with a wave-distorted UV, which is what turns "alpha blend over the bed" into real
/// refraction: the bed bends with the surface instead of sitting still behind it.
pub const CopyTarget = struct {
    fbo: u32 = 0,
    colour: u32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn deinit(self: *CopyTarget) void {
        if (self.fbo != 0) gl.DeleteFramebuffers(1, @ptrCast(&self.fbo));
        if (self.colour != 0) gl.DeleteTextures(1, @ptrCast(&self.colour));
        self.* = .{};
    }

    pub fn ensure(self: *CopyTarget, w: i32, h: i32) void {
        if (w == self.w and h == self.h and self.fbo != 0) return;
        self.deinit();
        self.w = @max(w, 1);
        self.h = @max(h, 1);
        gl.GenFramebuffers(1, @ptrCast(&self.fbo));
        gl.BindFramebuffer(gl.FRAMEBUFFER, self.fbo);
        gl.GenTextures(1, @ptrCast(&self.colour));
        gl.BindTexture(gl.TEXTURE_2D, self.colour);
        gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, self.w, self.h, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, self.colour, 0);
        if (gl.CheckFramebufferStatus(gl.FRAMEBUFFER) != gl.FRAMEBUFFER_COMPLETE) {
            std.debug.print("water: refraction target incomplete at {d}x{d}\n", .{ self.w, self.h });
        }
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0);
    }

    /// Copy the default framebuffer down into the target. Cheap: one blit, no draw calls.
    pub fn blitFromScreen(self: *CopyTarget, screen_w: i32, screen_h: i32) void {
        gl.BindFramebuffer(gl.READ_FRAMEBUFFER, 0);
        gl.BindFramebuffer(gl.DRAW_FRAMEBUFFER, self.fbo);
        gl.BlitFramebuffer(0, 0, screen_w, screen_h, 0, 0, self.w, self.h, gl.COLOR_BUFFER_BIT, gl.LINEAR);
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0);
    }

    pub fn texture(self: *const CopyTarget) u32 {
        return self.colour;
    }
};
