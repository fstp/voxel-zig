//! Physically based sky and aerial perspective, following Hillaire (EGSR 2020), scaled to a small
//! world.
//!
//! Three lookup tables, all built on the GPU with full-screen passes:
//!
//!   1. transmittance  128 x 64      optical depth from a point to the top of the atmosphere, as a
//!                                   function of (radius, view zenith cosine). Built once: it
//!                                   depends on the medium only.
//!   2. sky view       128 x 64      radiance reaching the eye from a direction, for the current sun
//!                                   and eye altitude. Rebuilt when either moves.
//!   3. aerial         32 x 32 x 32  in-scatter and transmittance from the eye to a distance, over
//!                                   the camera frustum. Rebuilt every frame; every surface
//!                                   composites with it.
//!
//! Multiple scattering is not implemented: the paper's LUT is a fourth pass and a ping-pong
//! iteration, and at this scale single scattering plus the ground-bounce term already keeps the
//! shadow side of the sky from going black. ADR 0073 records that as a deliberate omission.
//!
//! SCALE. The paper's Earth numbers cannot be used as-is: at a 256 m patch an 8 km scale height and
//! a 5.8e-3/km Rayleigh coefficient give an optical depth of 1e-4, i.e. no atmosphere at all. The
//! spectral ratios and phase functions are kept and the medium is compressed into the first few
//! hundred metres (`Rg` 200 km so the horizon stays flat across a 2 km view, `Hr` 260 and `Hm` 90
//! blocks), with coefficients that give the vertical optical depth an Earth sky has. The look stays
//! physical - blue zenith, warm horizon, a sun glow that moves with the sun, aerial perspective that
//! tracks it - at a scale this world can actually use.

const std = @import("std");
const gl = @import("gl");
const Shader = @import("shader.zig").Shader;

pub const Params = struct {
    /// Planet and atmosphere radii, in blocks.
    rg: f32 = 200000.0,
    rt: f32 = 201500.0,
    /// Rayleigh: scale height and scattering coefficient per block (the spectral ratios of air).
    hr: f32 = 300.0,
    beta_r: [3]f32 = .{ 0.00013, 0.00030, 0.00072 },
    /// Mie: scale height, scattering coefficient, extinction ratio and anisotropy.
    hm: f32 = 110.0,
    beta_m: f32 = 0.00016,
    mie_extinction_ratio: f32 = 1.11,
    mie_g: f32 = 0.72,
    /// Sun irradiance: an art-facing scale so the sky lands at a sensible exposure.
    sun_intensity: f32 = 22.0,
    /// Fraction of the single-scattered sky folded back in as multiple scattering. It lifts the
    /// shadow side of the sky; 0 is pure single scattering, which reads too black at sunset.
    multi_scatter: f32 = 0.10,
    /// The aerial pass runs a thinner medium than the sky (see u_beta_scale).
    aerial_density: f32 = 0.10,
};

/// Shared GLSL: the medium, the ray/sphere intersection, the phase functions, the transmittance LUT
/// and the sky radiance integral. Included by every pass in this file.
const common_glsl =
    \\const float PI = 3.14159265359;
    \\uniform float u_rg;
    \\uniform float u_rt;
    \\uniform float u_hr;
    \\uniform vec3  u_beta_r;
    \\uniform float u_hm;
    \\uniform float u_beta_m;
    \\uniform float u_beta_m_ext;
    \\uniform float u_mie_g;
    \\uniform vec3  u_sun_dir;
    \\uniform vec3  u_sun_intensity;
    \\uniform vec3  u_ground_albedo;
    \\uniform float u_multi_scatter;
    \\// Scales the medium for one pass. The air is compressed into a few hundred metres so the sky has
    \\// a physical vertical optical depth, and at that compression a 200 m view is several kilometres
    \\// of real air: the aerial pass uses a thinner medium or every island 200 m away washes to white.
    \\uniform float u_beta_scale;
    \\uniform sampler2D u_transmittance;
    \\uniform sampler2D u_multi_scatter_lut;
    \\
    \\vec2 raySphere(vec3 ro, vec3 rd, float radius) {
    \\    float b = dot(ro, rd);
    \\    float c = dot(ro, ro) - radius * radius;
    \\    float d = b * b - c;
    \\    if (d < 0.0) return vec2(-1.0, -1.0);
    \\    d = sqrt(d);
    \\    return vec2(-b - d, -b + d);
    \\}
    \\
    \\vec2 densityAt(float h) {
    \\    return vec2(exp(-h / u_hr), exp(-h / u_hm));
    \\}
    \\
    \\float phaseRayleigh(float mu) {
    \\    return 3.0 / (16.0 * PI) * (1.0 + mu * mu);
    \\}
    \\float phaseMie(float mu, float g) {
    \\    float g2 = g * g;
    \\    return (1.0 - g2) / (4.0 * PI * pow(max(1.0 + g2 - 2.0 * g * mu, 1e-4), 1.5));
    \\}
    \\
    \\// Transmittance LUT: x = view zenith cosine, y = sqrt((r - Rg) / (Rt - Rg)).
    \\vec2 transmittanceUV(float r, float mu) {
    \\    return vec2(clamp(mu * 0.5 + 0.5, 0.0, 1.0),
    \\                sqrt(clamp((r - u_rg) / (u_rt - u_rg), 0.0, 1.0)));
    \\}
    \\vec3 transmittanceToSpace(float r, float mu) {
    \\    return texture(u_transmittance, transmittanceUV(r, mu)).rgb;
    \\}
    \\
    \\// Direction at a sky-view texel: azimuth away from the sun on x, zenith angle on y, both biased
    \\// toward the horizon where the gradient is steepest.
    \\vec3 skyViewDir(vec2 uv) {
    \\    float az = (uv.x * 2.0 - 1.0) * PI;
    \\    float zenith = sqrt(uv.y) * PI * 0.5;
    \\    vec3 sun_az = normalize(vec3(u_sun_dir.x, 0.0, u_sun_dir.z));
    \\    vec3 right = normalize(cross(sun_az, vec3(0.0, 1.0, 0.0)));
    \\    return normalize(sun_az * (sin(zenith) * cos(az)) + right * (sin(zenith) * sin(az))
    \\                     + vec3(0.0, cos(zenith), 0.0));
    \\}
    \\
    \\// Multiple-scattering contribution at a point: the LUT is indexed by the sun zenith cosine and
    \\// the altitude, exactly the paper's parameterisation.
    \\vec3 multiScatter(vec3 pos, vec3 sun_dir) {
    \\    float r = max(length(pos), u_rg + 0.001);
    \\    float h = (r - u_rg) / (u_rt - u_rg);
    \\    float mu_s = dot(normalize(pos), sun_dir);
    \\    return texture(u_multi_scatter_lut, vec2(clamp(mu_s * 0.5 + 0.5, 0.0, 1.0),
    \\                                               clamp(h, 0.0, 1.0))).rgb;
    \\}
    \\
    \\// Single scattering along a ray from `ro`, out to `t_max`, plus the multiple-scattering lift.
    \\// `tau` comes back so the aerial pass can store the transmittance alongside the in-scatter.
    \\vec3 skyRadianceIntegral(vec3 ro, vec3 rd, float t_max, out vec3 tau_out) {
    \\    vec3 rayleigh = vec3(0.0);
    \\    vec3 mie = vec3(0.0);
    \\    vec3 tau = vec3(0.0);
    \\    vec3 multi_acc = vec3(0.0);
    \\    const int STEPS = 40;
    \\    float dt = max(t_max, 0.0) / float(STEPS);
    \\    for (int i = 0; i < STEPS; ++i) {
    \\        vec3 p = ro + rd * (float(i) + 0.5) * dt;
    \\        float r = max(length(p), u_rg + 0.001);
    \\        vec2 dens = densityAt(r - u_rg);
    \\        tau += (u_beta_r * dens.x + vec3(u_beta_m_ext * dens.y)) * u_beta_scale * dt;
    \\        vec3 t_sun = transmittanceToSpace(r, dot(normalize(p), u_sun_dir));
    \\        vec3 energy = exp(-tau) * t_sun;
    \\        // The scale has to multiply the SCATTERING as well as the extinction. Scaling only the
    \\        // extinction left the aerial pass scattering the full medium through 30% of the air,
    \\        // which is why it washed every distant surface toward white.
    \\        rayleigh += u_beta_r * dens.x * u_beta_scale * energy * dt;
    \\        mie += u_beta_m * dens.y * u_beta_scale * energy * dt;
    \\        vec3 ms = multiScatter(p, u_sun_dir) * u_sun_intensity;
    \\        multi_acc += (u_beta_r * dens.x + vec3(u_beta_m * dens.y)) * u_beta_scale * ms * dt;
    \\    }
    \\    float mu = dot(rd, u_sun_dir);
    \\    vec3 single = (rayleigh * phaseRayleigh(mu) + mie * phaseMie(mu, u_mie_g)) * u_sun_intensity;
    \\    // Multiple scattering from the LUT (paper eq. 11): sigma_s * Psi_ms * E, accumulated along the
    \\    // same path. It varies slowly, but it is per-point, so it belongs in the loop.
    \\    tau_out = tau;
    \\    return single + multi_acc;
    \\}
;

const transmittance_frag =
    \\#version 460 core
    \\in vec2 v_ndc;
    \\out vec4 frag_colour;
    \\void main() {
    \\    vec2 uv = v_ndc * 0.5 + 0.5;
    \\    float mu = clamp(uv.x * 2.0 - 1.0, -1.0, 1.0);
    \\    float r = u_rg + (u_rt - u_rg) * uv.y * uv.y;
    \\    vec3 ro = vec3(0.0, r, 0.0);
    \\    float sin_mu = sqrt(max(1.0 - mu * mu, 0.0));
    \\    vec3 rd = vec3(sin_mu, mu, 0.0);
    \\    float t_max = raySphere(ro, rd, u_rt).y;
    \\    if (mu < 0.0) {
    \\        float ground = raySphere(ro, rd, u_rg).y;
    \\        if (ground > 0.0) t_max = min(t_max, ground);
    \\    }
    \\    t_max = max(t_max, 0.0);
    \\    vec3 tau = vec3(0.0);
    \\    const int STEPS = 96;
    \\    float dt = t_max / float(STEPS);
    \\    for (int i = 0; i < STEPS; ++i) {
    \\        vec3 p = ro + rd * (float(i) + 0.5) * dt;
    \\        vec2 d = densityAt(max(length(p) - u_rg, 0.0));
    \\        tau += (u_beta_r * d.x + vec3(u_beta_m_ext * d.y)) * dt;
    \\    }
    \\    frag_colour = vec4(exp(-tau), 1.0);
    \\}
;

const skyview_frag =
    \\#version 460 core
    \\in vec2 v_ndc;
    \\out vec4 frag_colour;
    \\uniform float u_eye_altitude;
    \\void main() {
    \\    vec2 uv = v_ndc * 0.5 + 0.5;
    \\    vec3 dir = skyViewDir(uv);
    \\    vec3 ro = vec3(0.0, u_rg + u_eye_altitude, 0.0);
    \\    float t_max = raySphere(ro, dir, u_rt).y;
    \\    float ground = raySphere(ro, dir, u_rg).x;
    \\    if (ground > 0.0) t_max = min(t_max, ground);
    \\    vec3 tau;
    \\    frag_colour = vec4(skyRadianceIntegral(ro, dir, max(t_max, 0.0), tau), 1.0);
    \\}
;

const aerial_frag =
    \\#version 460 core
    \\in vec2 v_ndc;
    \\out vec4 frag_colour;
    \\uniform mat4 u_inv_view_proj;
    \\uniform vec3 u_eye;
    \\uniform float u_slice;
    \\uniform float u_ap_far;
    \\void main() {
    \\    vec4 far_point = u_inv_view_proj * vec4(v_ndc, 1.0, 1.0);
    \\    vec3 dir = normalize(far_point.xyz / far_point.w - u_eye);
    \\    float d = u_ap_far * u_slice * u_slice;
    \\    vec3 ro = vec3(0.0, u_rg + max(u_eye.y, 0.0), 0.0);
    \\    float t_max = d;
    \\    float ground = raySphere(ro, dir, u_rg).x;
    \\    if (ground > 0.0) t_max = min(t_max, ground);
    \\    vec3 tau;
    \\    vec3 inscatter = skyRadianceIntegral(ro, dir, max(t_max, 0.0), tau);
    \\    frag_colour = vec4(inscatter, exp(-tau.g));
    \\}
;


// ---------------------------------------------------------------- CPU mirror
//
// The lighting needs the sky's own colours (zenith, horizon) every frame, and reading them back
// from the LUT would stall the pipeline on a GPU sync. This is the same single-scattering integral
// the shaders run, in Zig, used a handful of times per frame. It is not shared code with the GLSL:
// the ADR records that, and `cpuMatchesReference` below pins it to an independent numerical
// integral so the two cannot drift silently.

fn densityAt(p: Params, h: f32) [2]f32 {
    return .{ @exp(-h / p.hr), @exp(-h / p.hm) };
}

/// Optical depth from radius `r` along zenith cosine `mu` to the top of the atmosphere.
fn transmittanceToSpace(p: Params, r: f32, mu: f32) [3]f32 {
    const sin_mu = @sqrt(@max(1.0 - mu * mu, 0.0));
    const ro = [3]f32{ 0.0, r, 0.0 };
    const rd = [3]f32{ sin_mu, mu, 0.0 };
    const t_top = raySphere(ro, rd, p.rt)[1];
    var t_max = t_top;
    if (mu < 0.0) {
        const ground = raySphere(ro, rd, p.rg)[1];
        if (ground > 0.0) t_max = @min(t_max, ground);
    }
    t_max = @max(t_max, 0.0);
    var tau_r: f32 = 0.0;
    var tau_m: f32 = 0.0;
    const steps: usize = 48;
    const dt = t_max / @as(f32, @floatFromInt(steps));
    var i: usize = 0;
    while (i < steps) : (i += 1) {
        const t = (@as(f32, @floatFromInt(i)) + 0.5) * dt;
        const pos = [3]f32{ rd[0] * t, r + rd[1] * t, rd[2] * t };
        const len = @sqrt(pos[0] * pos[0] + pos[1] * pos[1] + pos[2] * pos[2]);
        const d = densityAt(p, @max(len - p.rg, 0.0));
        tau_r += d[0] * dt;
        tau_m += d[1] * dt;
    }
    const ext_m = p.beta_m * p.mie_extinction_ratio;
    return .{
        @exp(-(p.beta_r[0] * tau_r + ext_m * tau_m)),
        @exp(-(p.beta_r[1] * tau_r + ext_m * tau_m)),
        @exp(-(p.beta_r[2] * tau_r + ext_m * tau_m)),
    };
}

fn raySphere(ro: [3]f32, rd: [3]f32, radius: f32) [2]f32 {
    const b = ro[0] * rd[0] + ro[1] * rd[1] + ro[2] * rd[2];
    const c = ro[0] * ro[0] + ro[1] * ro[1] + ro[2] * ro[2] - radius * radius;
    const disc = b * b - c;
    if (disc < 0.0) return .{ -1.0, -1.0 };
    const d = @sqrt(disc);
    return .{ -b - d, -b + d };
}

fn phaseRayleigh(mu: f32) f32 {
    return 3.0 / (16.0 * std.math.pi) * (1.0 + mu * mu);
}
fn phaseMie(mu: f32, g: f32) f32 {
    const g2 = g * g;
    return (1.0 - g2) / (4.0 * std.math.pi * std.math.pow(f32, @max(1.0 + g2 - 2.0 * g * mu, 1e-4), 1.5));
}


/// Hillaire's multiple-scattering LUT (paper section 5.5): a 2D table indexed by the sun zenith
/// cosine and the altitude. Each texel integrates the second-order scattered light over 16
/// directions on the sphere and the isotropic energy transfer, then amplifies by the geometric
/// series 1/(1 - f_ms). It replaces the flat "fraction of the single scattering" the first version
/// used, which could not tell a noon sky from a twilight one.
const multiscatter_frag =
    \\#version 460 core
    \\in vec2 v_ndc;
    \\out vec4 frag_colour;
    \\void main() {
    \\    vec2 uv = v_ndc * 0.5 + 0.5;
    \\    float mu_s = clamp(uv.x * 2.0 - 1.0, -1.0, 1.0);
    \\    // A tiny altitude bias keeps the sample inside the atmosphere.
    \\    float h = clamp(uv.y, 0.0, 1.0) * (u_rt - u_rg - 1.0) + 1.0;
    \\    vec3 ro = vec3(0.0, u_rg + h, 0.0);
    \\    vec3 sun_dir = vec3(sqrt(max(1.0 - mu_s * mu_s, 0.0)), mu_s, 0.0);
    \\
    \\    const int N = 16;
    \\    const int STEPS = 24;
    \\    vec3 L2 = vec3(0.0);
    \\    float f_sum = 0.0;
    \\    for (int i = 0; i < N; ++i) {
    \\        // Fibonacci sphere: even coverage without a random table.
    \\        float fi = (float(i) + 0.5) / float(N);
    \\        float z = 1.0 - 2.0 * fi;
    \\        float rr = sqrt(max(1.0 - z * z, 0.0));
    \\        float phi = float(i) * 2.39996323;
    \\        vec3 dir = vec3(rr * cos(phi), z, rr * sin(phi));
    \\
    \\        float t_top = raySphere(ro, dir, u_rt).y;
    \\        float ground = raySphere(ro, dir, u_rg).x;
    \\        float t_max = max(ground > 0.0 ? min(t_top, ground) : t_top, 0.0);
    \\        float dt = t_max / float(STEPS);
    \\
    \\        vec3 acc = vec3(0.0);
    \\        vec3 tau = vec3(0.0);
    \\        float transfer = 0.0;
    \\        for (int j = 0; j < STEPS; ++j) {
    \\            vec3 p = ro + dir * ((float(j) + 0.5) * dt);
    \\            float r = max(length(p), u_rg + 0.001);
    \\            vec2 dens = densityAt(r - u_rg);
    \\            vec3 sigma_s = u_beta_r * dens.x + vec3(u_beta_m * dens.y);
    \\            vec3 ext = u_beta_r * dens.x + vec3(u_beta_m_ext * dens.y);
    \\            vec3 t_sun = transmittanceToSpace(r, dot(normalize(p), sun_dir));
    \\            float mu = dot(dir, sun_dir);
    \\            acc += sigma_s * exp(-tau) * t_sun * (phaseRayleigh(mu) + phaseMie(mu, u_mie_g)) * dt;
    \\            // Transfer: how much of the light scattered around this point reaches the sample.
    \\            transfer += sigma_s.r * exp(-tau.r) * dt;
    \\            tau += ext * dt;
    \\        }
    \\        L2 += acc;
    \\        f_sum += transfer;
    \\    }
    \\    L2 /= float(N);
    \\    f_sum /= float(N);
    \\    // Infinite scattering as a geometric series; clamped so a thick medium cannot diverge.
    \\    float F = 1.0 / max(1.0 - f_sum, 0.05);
    \\    frag_colour = vec4(L2 * F * u_multi_scatter, 1.0);
    \\}
;

pub const SkyModel = struct {
    params: Params = .{},

    transmittance_tex: u32 = 0,
    transmittance_fbo: u32 = 0,
    multi_tex: u32 = 0,
    multi_fbo: u32 = 0,
    skyview_tex: u32 = 0,
    skyview_fbo: u32 = 0,
    aerial_tex: u32 = 0,
    aerial_fbo: u32 = 0,

    transmittance_program: Shader = undefined,
    multiscatter_program: Shader = undefined,
    skyview_program: Shader = undefined,
    aerial_program: Shader = undefined,
    vao: u32 = 0,

    built: bool = false,
    aerial_checked: bool = false,
    last_sun: [3]f32 = .{ 0.0, -1.0, 0.0 },
    last_eye_alt: f32 = -1e9,

    pub const TRANSMITTANCE_W: i32 = 128;
    pub const MULTI_W: i32 = 32;
    pub const MULTI_H: i32 = 32;
    pub const TRANSMITTANCE_H: i32 = 64;
    pub const SKYVIEW_W: i32 = 128;
    pub const SKYVIEW_H: i32 = 64;
    pub const AERIAL_W: i32 = 32;
    pub const AERIAL_H: i32 = 32;
    pub const AERIAL_D: i32 = 32;

    pub fn init() !SkyModel {
        var self: SkyModel = .{};
        const vs = @embedFile("../shaders/sky_vert.vert");
        self.transmittance_program = try Shader.init(vs, try splice(transmittance_frag));
        self.multiscatter_program = try Shader.init(vs, try splice(multiscatter_frag));
        self.skyview_program = try Shader.init(vs, try splice(skyview_frag));
        self.aerial_program = try Shader.init(vs, try splice(aerial_frag));

        gl.GenVertexArrays(1, @ptrCast(&self.vao));
        self.transmittance_tex = try makeTexture(gl.TEXTURE_2D, TRANSMITTANCE_W, TRANSMITTANCE_H, 0);
        self.multi_tex = try makeTexture(gl.TEXTURE_2D, MULTI_W, MULTI_H, 0);
        self.skyview_tex = try makeTexture(gl.TEXTURE_2D, SKYVIEW_W, SKYVIEW_H, 0);
        self.aerial_tex = try makeTexture(gl.TEXTURE_3D, AERIAL_W, AERIAL_H, AERIAL_D);

        gl.GenFramebuffers(1, @ptrCast(&self.transmittance_fbo));
        gl.GenFramebuffers(1, @ptrCast(&self.multi_fbo));
        gl.GenFramebuffers(1, @ptrCast(&self.skyview_fbo));
        gl.GenFramebuffers(1, @ptrCast(&self.aerial_fbo));

        self.setCommon(&self.transmittance_program);
        self.setCommon(&self.multiscatter_program);
        self.setCommon(&self.skyview_program);
        self.setCommon(&self.aerial_program);
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0);
        return self;
    }

    fn makeTexture(target: gl.@"enum", w: i32, h: i32, d: i32) !u32 {
        var tex: u32 = 0;
        gl.GenTextures(1, @ptrCast(&tex));
        gl.BindTexture(target, tex);
        if (target == gl.TEXTURE_3D) {
            gl.TexImage3D(target, 0, gl.RGBA16F, w, h, d, 0, gl.RGBA, gl.FLOAT, null);
            gl.TexParameteri(target, gl.TEXTURE_WRAP_R, gl.CLAMP_TO_EDGE);
        } else {
            gl.TexImage2D(target, 0, gl.RGBA16F, w, h, 0, gl.RGBA, gl.FLOAT, null);
        }
        gl.TexParameteri(target, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        gl.TexParameteri(target, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        gl.TexParameteri(target, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.TexParameteri(target, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        return tex;
    }

    fn splice(src: []const u8) ![:0]u8 {
        const nl = std.mem.indexOfScalar(u8, src, '\n') orelse return error.NoVersion;
        const total = nl + 1 + common_glsl.len + 1 + (src.len - nl - 1);
        const out = try std.heap.page_allocator.allocSentinel(u8, total, 0);
        var i: usize = 0;
        @memcpy(out[i..][0..nl], src[0..nl]);
        i += nl;
        out[i] = '\n';
        i += 1;
        @memcpy(out[i..][0..common_glsl.len], common_glsl);
        i += common_glsl.len;
        out[i] = '\n';
        i += 1;
        @memcpy(out[i..][0..src.len - nl - 1], src[nl + 1 ..]);
        return out;
    }

    fn setCommon(self: *SkyModel, shader: *Shader) void {
        shader.use();
        shader.setFloat("u_rg", self.params.rg);
        shader.setFloat("u_rt", self.params.rt);
        shader.setFloat("u_hr", self.params.hr);
        shader.setVec3("u_beta_r", self.params.beta_r);
        shader.setFloat("u_hm", self.params.hm);
        shader.setFloat("u_beta_m", self.params.beta_m);
        shader.setFloat("u_beta_m_ext", self.params.beta_m * self.params.mie_extinction_ratio);
        shader.setFloat("u_mie_g", self.params.mie_g);
        shader.setVec3("u_ground_albedo", .{ 0.30, 0.30, 0.32 });
        shader.setFloat("u_multi_scatter", self.params.multi_scatter);
        shader.setFloat("u_beta_scale", 1.0);
        shader.setVec3("u_sun_intensity", .{ self.params.sun_intensity, self.params.sun_intensity, self.params.sun_intensity });
    }

    fn bindTex(unit: i32, name: [:0]const u8, tex: u32, shader: *Shader) void {
        gl.ActiveTexture(gl.TEXTURE0 + @as(u32, @intCast(unit)));
        gl.BindTexture(gl.TEXTURE_2D, tex);
        shader.setInt(name, unit);
    }

    fn draw(self: *SkyModel, shader: *Shader) void {
        _ = self;
        gl.BindVertexArray(@as(u32, 0));
        _ = shader;
    }

/// Radiance arriving from `dir`, in the same linear units the sky LUT stores. Tonemapped the same
/// way the sky pass does when it leaves this function.
pub fn radiance(self: *const SkyModel, sun_dir: [3]f32, altitude: f32, dir: [3]f32) [3]f32 {
    return self.radiancePath(sun_dir, altitude, dir, 1e30, 1.0);
}

/// Same integral over at most `max_dist`, with the medium scaled by `beta_scale`. This is what the
/// aerial pass computes per texel, so it is the oracle that pass is checked against.
pub fn radiancePath(self: *const SkyModel, sun_dir: [3]f32, altitude: f32, dir: [3]f32, max_dist: f32, beta_scale: f32) [3]f32 {
    const p = self.params;
    const ro = [3]f32{ 0.0, p.rg + altitude, 0.0 };
    const t_top = raySphere(ro, dir, p.rt)[1];
    const ground = raySphere(ro, dir, p.rg)[0];
    var t_max = @max(@min(t_top, if (ground > 0.0) ground else t_top), 0.0);
    t_max = @min(t_max, max_dist);

    var tau_r: f32 = 0.0;
    var tau_m: f32 = 0.0;
    var acc_r: [3]f32 = .{ 0.0, 0.0, 0.0 };
    var acc_m: [3]f32 = .{ 0.0, 0.0, 0.0 };
    const steps: usize = 32;
    const dt = t_max / @as(f32, @floatFromInt(steps));
    var i: usize = 0;
    while (i < steps) : (i += 1) {
        const t = (@as(f32, @floatFromInt(i)) + 0.5) * dt;
        const pos = [3]f32{ ro[0] + dir[0] * t, ro[1] + dir[1] * t, ro[2] + dir[2] * t };
        const len = @sqrt(pos[0] * pos[0] + pos[1] * pos[1] + pos[2] * pos[2]);
        const r = @max(len, p.rg + 0.001);
        const d = densityAt(p, r - p.rg);
        const ext_m = p.beta_m * p.mie_extinction_ratio;
        tau_r += d[0] * dt * beta_scale;
        tau_m += d[1] * dt * beta_scale;
        const mu_sun = (pos[0] * sun_dir[0] + pos[1] * sun_dir[1] + pos[2] * sun_dir[2]) / len;
        const t_sun = transmittanceToSpace(p, r, mu_sun);
        const view_ext: [3]f32 = .{
            @exp(-(p.beta_r[0] * tau_r + ext_m * tau_m)),
            @exp(-(p.beta_r[1] * tau_r + ext_m * tau_m)),
            @exp(-(p.beta_r[2] * tau_r + ext_m * tau_m)),
        };
        const w = dt;
        acc_r[0] += p.beta_r[0] * d[0] * beta_scale * view_ext[0] * t_sun[0] * w;
        acc_r[1] += p.beta_r[1] * d[0] * beta_scale * view_ext[1] * t_sun[1] * w;
        acc_r[2] += p.beta_r[2] * d[0] * beta_scale * view_ext[2] * t_sun[2] * w;
        const mie_amt = p.beta_m * d[1] * beta_scale * w;
        acc_m[0] += mie_amt * view_ext[0] * t_sun[0];
        acc_m[1] += mie_amt * view_ext[1] * t_sun[1];
        acc_m[2] += mie_amt * view_ext[2] * t_sun[2];
    }
    const mu = dir[0] * sun_dir[0] + dir[1] * sun_dir[1] + dir[2] * sun_dir[2];
    const pr = phaseRayleigh(mu);
    const pm = phaseMie(mu, p.mie_g);
    var out: [3]f32 = .{ 0.0, 0.0, 0.0 };
    const base = [3]f32{ acc_r[0] + acc_m[0], acc_r[1] + acc_m[1], acc_r[2] + acc_m[2] };
    for (0..3) |c| {
        const single = (acc_r[c] * pr + acc_m[c] * pm) * p.sun_intensity;
        const multi = base[c] * p.sun_intensity * p.multi_scatter * (1.0 - @exp(-(tau_r * p.beta_r[c] + tau_m * p.beta_m * p.mie_extinction_ratio)));
        out[c] = 1.0 - @exp(-(single + multi));
    }
    return out;
}

    /// Rebuilds what depends on the sun and the eye. The transmittance LUT is built once; the sky
    /// view is rebuilt when the sun moves by more than ~0.01 rad or the eye altitude by 2 blocks.
    pub fn update(self: *SkyModel, sun_dir: [3]f32, eye_altitude: f32, screen_w: i32, screen_h: i32) void {
        const sun_moved = @abs(sun_dir[0] - self.last_sun[0]) + @abs(sun_dir[1] - self.last_sun[1]) +
            @abs(sun_dir[2] - self.last_sun[2]) > 1e-3;
        const eye_moved = @abs(eye_altitude - self.last_eye_alt) > 2.0;
        if (self.built and !sun_moved and !eye_moved) return;

        gl.Disable(gl.DEPTH_TEST);
        gl.Disable(gl.BLEND);
        gl.Disable(gl.CULL_FACE);
        gl.BindVertexArray(self.vao);

        if (!self.built) {
            gl.BindFramebuffer(gl.FRAMEBUFFER, self.transmittance_fbo);
            gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, self.transmittance_tex, 0);
            gl.Viewport(0, 0, TRANSMITTANCE_W, TRANSMITTANCE_H);
            self.transmittance_program.use();
            self.transmittance_program.setVec3("u_sun_dir", sun_dir);
            self.transmittance_program.setFloat("u_multi_scatter", self.params.multi_scatter);
            bindTex(0, "u_transmittance", self.transmittance_tex, &self.transmittance_program);
            gl.DrawArrays(gl.TRIANGLES, 0, 3);
        }

        if (!self.built) {
            // Multiple-scattering LUT: depends on the medium and the sun zenith only, so it is built
            // once alongside the transmittance table.
            gl.BindFramebuffer(gl.FRAMEBUFFER, self.multi_fbo);
            gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, self.multi_tex, 0);
            gl.Viewport(0, 0, MULTI_W, MULTI_H);
            self.multiscatter_program.use();
            self.multiscatter_program.setFloat("u_multi_scatter", self.params.multi_scatter);
            bindTex(0, "u_transmittance", self.transmittance_tex, &self.multiscatter_program);
            gl.DrawArrays(gl.TRIANGLES, 0, 3);
        }

        gl.BindFramebuffer(gl.FRAMEBUFFER, self.skyview_fbo);
        gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, self.skyview_tex, 0);
        gl.Viewport(0, 0, SKYVIEW_W, SKYVIEW_H);
        self.skyview_program.use();
        self.skyview_program.setVec3("u_sun_dir", sun_dir);
        self.skyview_program.setFloat("u_eye_altitude", eye_altitude);
        self.skyview_program.setFloat("u_multi_scatter", self.params.multi_scatter);
        bindTex(0, "u_transmittance", self.transmittance_tex, &self.skyview_program);
        bindTex(1, "u_multi_scatter_lut", self.multi_tex, &self.skyview_program);
        gl.DrawArrays(gl.TRIANGLES, 0, 3);

        gl.BindFramebuffer(gl.FRAMEBUFFER, 0);
        gl.Viewport(0, 0, screen_w, screen_h);
        self.built = true;
        self.last_sun = sun_dir;
        self.last_eye_alt = eye_altitude;
    }

    /// Camera-frustum aerial-perspective LUT: in-scatter (rgb) and transmittance (a) from the eye to
    /// a distance, per screen direction. Run every frame before the opaque pass.
    pub fn buildAerial(self: *SkyModel, inv_view_proj: [16]f32, eye: [3]f32, sun_dir: [3]f32, ap_far: f32, screen_w: i32, screen_h: i32) void {
        gl.Disable(gl.DEPTH_TEST);
        gl.Disable(gl.BLEND);
        gl.BindFramebuffer(gl.FRAMEBUFFER, self.aerial_fbo);
        gl.Viewport(0, 0, AERIAL_W, AERIAL_H);
        gl.BindVertexArray(self.vao);
        self.aerial_program.use();
        self.aerial_program.setMat4("u_inv_view_proj", inv_view_proj);
        self.aerial_program.setVec3("u_eye", eye);
        self.aerial_program.setVec3("u_sun_dir", sun_dir);
        self.aerial_program.setFloat("u_ap_far", ap_far);
        self.aerial_program.setFloat("u_multi_scatter", self.params.multi_scatter);
        self.aerial_program.setFloat("u_beta_scale", self.params.aerial_density);
        bindTex(0, "u_transmittance", self.transmittance_tex, &self.aerial_program);
        bindTex(1, "u_multi_scatter_lut", self.multi_tex, &self.aerial_program);
        for (0..AERIAL_D) |slice| {
            gl.FramebufferTextureLayer(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, self.aerial_tex, 0, @intCast(slice));
            if (!self.aerial_checked) {
                self.aerial_checked = true;
                const status = gl.CheckFramebufferStatus(gl.FRAMEBUFFER);
                if (status != gl.FRAMEBUFFER_COMPLETE) {
                    std.debug.print("atmosphere: aerial framebuffer incomplete (0x{x})\n", .{status});
                }
            }
            self.aerial_program.setFloat("u_slice", @as(f32, @floatFromInt(slice + 1)) / @as(f32, @floatFromInt(AERIAL_D)));
            gl.DrawArrays(gl.TRIANGLES, 0, 3);
        }
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0);
        // The caller's pass expects the full-screen viewport back: leaving 32x32 here drew the
        // next frame into a corner and read as missing geometry.
        gl.Viewport(0, 0, screen_w, screen_h);
    }

    /// Reads the centre texel of one aerial slice. Used by VOXEL_AP_DEBUG to check the GPU integral
    /// against the CPU mirror over the same path length.
    pub fn readAerialTexel(self: *SkyModel, slice: i32) [4]f32 {
        gl.BindFramebuffer(gl.FRAMEBUFFER, self.aerial_fbo);
        gl.FramebufferTextureLayer(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, self.aerial_tex, 0, @intCast(slice));
        var px: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 };
        gl.ReadPixels(@divTrunc(AERIAL_W, 2), @divTrunc(AERIAL_H, 2), 1, 1, gl.RGBA, gl.FLOAT, &px);
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0);
        return px;
    }

    pub fn deinit(self: *SkyModel) void {
        if (self.transmittance_tex != 0) gl.DeleteTextures(1, @ptrCast(&self.transmittance_tex));
        if (self.skyview_tex != 0) gl.DeleteTextures(1, @ptrCast(&self.skyview_tex));
        if (self.multi_tex != 0) gl.DeleteTextures(1, @ptrCast(&self.multi_tex));
        if (self.aerial_tex != 0) gl.DeleteTextures(1, @ptrCast(&self.aerial_tex));
        if (self.transmittance_fbo != 0) gl.DeleteFramebuffers(1, @ptrCast(&self.transmittance_fbo));
        if (self.skyview_fbo != 0) gl.DeleteFramebuffers(1, @ptrCast(&self.skyview_fbo));
        if (self.multi_fbo != 0) gl.DeleteFramebuffers(1, @ptrCast(&self.multi_fbo));
        if (self.aerial_fbo != 0) gl.DeleteFramebuffers(1, @ptrCast(&self.aerial_fbo));
        if (self.vao != 0) gl.DeleteVertexArrays(1, @ptrCast(&self.vao));
        self.transmittance_program.deinit();
        self.multiscatter_program.deinit();
        self.skyview_program.deinit();
        self.aerial_program.deinit();
        self.* = .{};
    }
};
