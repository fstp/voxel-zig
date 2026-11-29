//! One source of truth for the atmosphere.
//!
//! The fog colour has to be the sky's own radiance in the same direction, or the far field ends at
//! a visible seam: a flat fog colour can match the horizon in one direction and nothing else, and
//! it cannot brighten toward the sun. Every surface shader includes this snippet, so terrain, water,
//! grass and props all converge to the same sky the sky pass draws, and the world dissolves instead
//! of being cut off (ADR 0072).
//!
//! The functions take their inputs as arguments rather than uniforms so a shader can include the
//! snippet without inheriting declarations it does not use.

const std = @import("std");

pub const glsl =
    \\// Physical aerial perspective (ADR 0073): in-scatter (rgb) and transmittance (a) from the eye to
    \\// a distance, precomputed over the camera frustum by sky_model.zig. When u_ap_on is 0 the
    \\// analytic path below runs instead.
    \\uniform sampler3D u_aerial;
    \\uniform sampler2D u_sky_lut;   // the physical sky-view LUT (ADR 0073)
    \\uniform float u_sky_lut_on;
    \\uniform float u_lut_scale;
    \\uniform float u_ap_on;
    \\uniform float u_ap_far;
    \\uniform vec2 u_screen;
    \\
    \\// The LUT's own parameterisation, from a direction: azimuth away from the sun on x, zenith
    \\// angle (sqrt-biased) on y. Must match skyViewDir() in sky_model.zig.
    \\vec2 skyLutUV(vec3 dir, vec3 sun_dir) {
    \\    vec3 sun_az = normalize(vec3(sun_dir.x, 0.0, sun_dir.z));
    \\    vec3 right = normalize(cross(sun_az, vec3(0.0, 1.0, 0.0)));
    \\    float az = atan(dot(dir.xz, right.xz), dot(dir.xz, sun_az.xz));
    \\    float zen = acos(clamp(dir.y, -1.0, 1.0));
    \\    float v = zen / (3.14159265 * 0.5);
    \\    return vec2(az / 3.14159265 * 0.5 + 0.5, v * v);
    \\}
    \\
    \\// Sky radiance in a direction, tonemapped into the linear range the surfaces work in, so a
    \\// reflection of the sky is the same sky the sky pass draws.
    \\vec3 skyLutRadiance(vec3 dir, vec3 sun_dir) {
    \\    vec3 L = texture(u_sky_lut, skyLutUV(dir, sun_dir)).rgb * u_lut_scale;
    \\    return 1.0 - exp(-max(L, 0.0));
    \\}
    \\
    \\// The sky's radiance in a direction: the same gradient and sun glow the sky pass draws, plus
    \\// the low-altitude haze lift, so a surface fading in fog converges to what is behind it.
    \\vec3 skyRadiance(vec3 dir, vec3 sun_dir, vec3 zenith, vec3 horizon, vec3 sun_colour) {
    \\    float h = clamp(dir.y, 0.0, 1.0);
    \\    vec3 base = mix(horizon, zenith, pow(h, 0.45));
    \\    float haze = exp(-h * 7.0);
    \\    base = mix(base, horizon * 1.06, haze * 0.30);
    \\    float mu = max(dot(dir, sun_dir), 0.0);
    \\    return base + sun_colour * (pow(mu, 8.0) * 0.22 + pow(mu, 220.0) * 0.55);
    \\}
    \\
    \\// Henyey-Greenstein. pow(dot, 6) cannot tell a twenty degree glance from a five degree one, so
    \\// the sunward haze stayed flat; this is the lobe that makes lit air read as air.
    \\float hgPhase(float cos_theta, float g) {
    \\    float g2 = g * g;
    \\    float d = max(1.0 + g2 - 2.0 * g * cos_theta, 1e-3);
    \\    return (1.0 - g2) / pow(d, 1.5);
    \\}
    \\
    \\// Aerosol optical depth: an exponential height layer plus a veil that starts past the near
    \\// field. The height layer alone leaves 73% contrast at the 256 m patch edge, which is exactly
    \\// why the world visibly ended.
    \\//
    \\// The veil SATURATES - it climbs over the first ~170 m past veil_start and then stops - so the
    \\// far field converges to one haze value instead of fading to white, and `veil` is a maximum
    \\// optical depth rather than an extinction. It also thins with altitude: a linear veil turned
    \\// the 150 m view into a white-out, because a camera on a peak looks through the same dense
    \\// media for a long way.
    \\float fogTau(vec3 eye, vec3 world, float density, float height, float base, float veil,
    \\             float veil_start) {
    \\    vec3 ray = world - eye;
    \\    float dist = length(ray);
    \\    float H = max(height, 1.0);
    \\    float k = ray.y / H;
    \\    float d0 = density * exp(-(eye.y - base) / H);
    \\    float tau = abs(k) > 1e-4 ? d0 * dist * (1.0 - exp(-k)) / k : d0 * dist;
    \\    float veil_tau = veil * (1.0 - exp(-max(dist - veil_start, 0.0) / 170.0))
    \\                          * exp(-(eye.y - base) / 130.0);
    \\    return max(tau, 0.0) + veil_tau;
    \\}
    \\
    \\// Aerial perspective: scene * transmittance + sky * (1 - transmittance).
    \\vec3 applyAerial(vec3 colour, vec3 eye, vec3 world, vec3 dir, vec3 sun_dir, vec3 zenith,
    \\                 vec3 horizon, vec3 sun_colour, float density, float height, float base,
    \\                 float veil, float veil_start) {
    \\    if (u_ap_on > 0.5) {
    \\        // The LUT is indexed by screen position and by a sqrt-biased distance slice, matching
    \\        // buildAerial() in sky_model.zig. Its radiance is HDR, this surface is display space.
    \\        vec2 uv = clamp(gl_FragCoord.xy / max(u_screen, vec2(1.0)), 0.0, 1.0);
    \\        float dist = length(world - eye);
    \\        float z = sqrt(clamp(dist / max(u_ap_far, 1.0), 0.0, 1.0));
    \\        vec4 ap = texture(u_aerial, vec3(uv, z));
    \\        // Composite in LINEAR space. The surface colour arrives display-encoded, and adding an
    \\        // encoded in-scatter to it over-brightens small values badly: 0.03 linear is 0.2 after
    \\        // an encode, which washed every surface toward white.
    \\        vec3 lin = pow(max(colour, 0.0), vec3(2.2)) * ap.a + max(ap.rgb, 0.0);
    \\        return pow(max(lin, 0.0), vec3(0.4545));
    \\    }
    \\    float tau = fogTau(eye, world, density, height, base, veil, veil_start);
    \\    float T = exp(-tau);
    \\    float lobe = min(hgPhase(dot(dir, sun_dir), 0.76) * 0.10, 1.6);
    \\    vec3 inscatter = skyRadiance(dir, sun_dir, zenith, horizon, sun_colour) * (0.82 + 0.35 * lobe);
    \\    return colour * T + inscatter * (1.0 - T);
    \\}
;

/// Insert the snippet after the `#version` line, which has to stay first. Returns a sentinel-
/// terminated buffer because that is what the shader compiler takes; the caller frees it once the
/// program has compiled.
pub fn withAtmosphere(alloc: std.mem.Allocator, src: []const u8) ![:0]u8 {
    const nl = std.mem.indexOfScalar(u8, src, '\n') orelse return alloc.dupeSentinel(u8, src, 0);
    const head = src[0..nl];
    const tail = src[nl + 1 ..];
    const total = head.len + 1 + glsl.len + 1 + tail.len;
    const out = try alloc.allocSentinel(u8, total, 0);
    var i: usize = 0;
    @memcpy(out[i..][0..head.len], head);
    i += head.len;
    out[i] = '\n';
    i += 1;
    @memcpy(out[i..][0..glsl.len], glsl);
    i += glsl.len;
    out[i] = '\n';
    i += 1;
    @memcpy(out[i..][0..tail.len], tail);
    return out;
}
