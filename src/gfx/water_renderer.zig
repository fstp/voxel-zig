//! Sea surface for the DC world: a patch-sized grid whose vertices carry the water depth, so the
//! fragment shader can fade from shallow teal to deep blue, raise alpha with depth and draw a
//! shoreline foam band (9.2). Depth = SEA_LEVEL - heightAt(x,z); no depth texture is involved.

const std = @import("std");
const gl = @import("gl");
const atmo = @import("atmosphere.zig");
const Shader = @import("shader.zig").Shader;
const Mat4 = @import("../math/mat4.zig").Mat4;
const Vec3 = @import("../math/vec.zig").Vec3;
const dcw = @import("../world/dc_world.zig");
const ShadowRenderer = @import("shadow_renderer.zig").ShadowRenderer;

/// Cells per side. 96 over a 256 m patch is 2.67 m; fine enough for a shoreline band, cheap
/// enough to rebuild synchronously when the patch swaps.
// 2.0 m cells. The depth is interpolated from these vertices, and at 2.67 m the shoreline bands and
// the shallow/deep transition were visibly polygonal - and they MOVED on every patch swap, because a
// new origin puts the vertices in new places. That pop is what made the water look like it glitched
// when walking along a shore. The rebuild is synchronous on the swap frame and costs one heightAt
// per vertex, so this is the resolution that fits the frame budget: 96 -> ~9 ms, 128 -> ~16 ms,
// 160 -> ~24 ms of hitch. Spreading it over frames like the terrain mesher does is the real fix.
const GRID: usize = 128;
const VERTS: usize = GRID + 1;

const vertex_src =
    \\#version 330 core
    \\layout(location = 0) in vec2 a_xz;
    \\layout(location = 1) in float a_depth;
    \\uniform mat4 u_view_proj;
    \\uniform float u_min_x;
    \\uniform float u_min_z;
    \\uniform float u_size;
    \\uniform float u_sea;
    \\uniform float u_time;
    \\uniform vec3 u_eye;
    \\out vec3 v_world;
    \\out float v_depth;
    \\out vec3 v_normal;
    \\out float v_wave;
    \\
    \\// Deep-water Gerstner sum whose horizontal motion (the Q term) sharpens the crests instead of
    \\// leaving rolling sine hills. Wavelengths are chosen against the 2.67 m grid: 58/37/23 m are
    \\// resolved anywhere, 15 m is marginal, 9.5 and 6.1 m only add chop near the eye. Amplitude
    \\// fades with distance so the far field cannot alias into a shimmering mess.
    \\float hashV(vec2 p) {
    \\    return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453);
    \\}
    \\float noiseV(vec2 p) {
    \\    vec2 i = floor(p);
    \\    vec2 f = fract(p);
    \\    vec2 u = f * f * (3.0 - 2.0 * f);
    \\    return mix(mix(hashV(i), hashV(i + vec2(1.0, 0.0)), u.x),
    \\               mix(hashV(i + vec2(0.0, 1.0)), hashV(i + vec2(1.0, 1.0)), u.x), u.y);
    \\}
    \\
    \\void gerstner(vec2 p, float t, float fade_long, float fade_short, out vec3 disp, out vec3 n) {
    \\    // SIX trains, wavelengths deliberately non-harmonic. With four, and two of them dominant,
    \\    // the crests stay parallel across the whole sea, and at a grazing angle the sky reflected off
    \\    // them reads as light stripes. More trains would also do it; these six plus the weather
    \\    // fields below are enough to stop the eye finding the grid.
    \\    vec2 dirs[6] = vec2[6](normalize(vec2(1.0, 0.30)), normalize(vec2(0.70, -0.70)),
    \\                           normalize(vec2(-0.30, 1.0)), normalize(vec2(0.20, 0.95)),
    \\                           normalize(vec2(0.93, -0.36)), normalize(vec2(-0.62, -0.78)));
    \\    float lam[6] = float[6](58.0, 37.0, 23.0, 15.0, 9.5, 6.1);
    \\    float amp[6] = float[6](0.150, 0.115, 0.100, 0.070, 0.045, 0.028);
    \\    float q[6]   = float[6](0.45, 0.45, 0.45, 0.42, 0.40, 0.35);
    \\    // Weather: two slow fields bend the train directions and thin the crests, so no two stretches
    \\    // of sea are the same corrugation and the pattern cannot repeat across a whole basin.
    \\    float w1 = noiseV(p * 0.0045);
    \\    float w2 = noiseV(p * 0.013 + vec2(7.0, 3.0));
    \\    float ang = (w1 - 0.5) * 0.75;
    \\    float ca = cos(ang), sa = sin(ang);
    \\    float calm = 0.70 + 0.30 * w2;
    \\    disp = vec3(0.0);
    \\    vec3 tx = vec3(1.0, 0.0, 0.0);
    \\    vec3 tz = vec3(0.0, 0.0, 1.0);
    \\    for (int i = 0; i < 6; ++i) {
    \\        float rot = (i < 3) ? 1.0 : -0.7;
    \\        float cr = cos(ang * rot), sr = sin(ang * rot);
    \\        vec2 d = vec2(dirs[i].x * cr - dirs[i].y * sr, dirs[i].x * sr + dirs[i].y * cr);
    \\        float k = 6.2831853 / lam[i];
    \\        float w = sqrt(9.81 * k);
    \\        float a = amp[i] * (i < 3 ? fade_long : fade_short) * calm;
    \\        float f = k * dot(d, p) - w * t;
    \\        float s = sin(f);
    \\        float c = cos(f);
    \\        float qa = q[i] * a;
    \\        disp.x += qa * d.x * c;
    \\        disp.z += qa * d.y * c;
    \\        disp.y += a * s;
    \\        tx += vec3(-qa * d.x * d.x * s, a * d.x * c, -qa * d.x * d.y * s);
    \\        tz += vec3(-qa * d.x * d.y * s, a * d.y * c, -qa * d.y * d.y * s);
    \\    }
    \\    n = normalize(cross(tz, tx));
    \\}
    \\
    \\void main() {
    \\    vec3 base = vec3(u_min_x + a_xz.x * u_size, u_sea, u_min_z + a_xz.y * u_size);
    \\    float dist = length(base - u_eye);
    \\    // The 58 m and 23 m trains are resolved at any distance this patch reaches; the 11 m and 5.5 m
    \\    // ones are not, so they fade out first and never alias.
    \\    float fade_long = 1.0 - smoothstep(220.0, 520.0, dist);
    \\    float fade_short = 1.0 - smoothstep(60.0, 200.0, dist);
    \\    vec3 disp;
    \\    vec3 n;
    \\    gerstner(base.xz, u_time, fade_long, fade_short, disp, n);
    \\    vec3 p = base + disp;
    \\    v_world = p;
    \\    v_depth = a_depth;
    \\    v_normal = n;
    \\    v_wave = disp.y;
    \\    gl_Position = u_view_proj * vec4(p, 1.0);
    \\}
;

const fragment_src =
    \\#version 330 core
    \\in vec3 v_world;
    \\in float v_depth;
    \\in vec3 v_normal;
    \\in float v_wave;
    \\uniform vec3 u_eye;
    \\uniform vec3 u_sun_dir;
    \\uniform vec3 u_sun_colour;
    \\uniform vec3 u_zenith;
    \\uniform vec3 u_horizon;
    \\uniform mat4 u_light_vp[2];
    \\uniform sampler2D u_shadow0;
    \\uniform sampler2D u_shadow1;
    \\uniform float u_shadow_enabled;
    \\uniform vec3 u_fog_colour;
    \\uniform vec3 u_fog_sun;
    \\uniform float u_fog_density;
    \\uniform float u_fog_height;
    \\uniform float u_fog_base;
    \\uniform float u_fog_veil;     // extinction of the distance veil, per block
    \\uniform float u_fog_veil_start; // distance where the veil begins, blocks
    \\uniform float u_time;
    \\uniform sampler2D u_reflection;
    \\uniform float u_reflect;
    \\uniform sampler2D u_scene;
    \\uniform float u_refract;
    \\// View rotation. The reflection and refraction offsets are screen-space, so the surface normal
    \\// has to be rotated into view space first. Adding a WORLD-space normal to a screen UV points the
    \\// distortion along a fixed world axis, so it slid sideways every time the camera turned, which is
    \\// what made the water look like it was tearing while moving (ADR 0074).
    \\uniform mat4 u_view_rot;
    \\uniform float u_far_on;      // 0 = no far-water ripple (A/B for the banding)
    \\uniform float u_chop_on;     // 0 = no near chop (A/B for the banding)
    \\uniform float u_debug;
    \\uniform float u_term;        // 1 = depth, 2 = foam, 3 = fresnel (diagnostic)
    \\out vec4 frag_colour;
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
    \\
    \\// Short crested chop on top of the Gerstner normal.
    \\float hash21(vec2 p) {
    \\    return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453);
    \\}
    \\float vnoise(vec2 p) {
    \\    vec2 i = floor(p);
    \\    vec2 f = fract(p);
    \\    vec2 u = f * f * (3.0 - 2.0 * f);
    \\    return mix(mix(hash21(i), hash21(i + vec2(1.0, 0.0)), u.x),
    \\               mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), u.x), u.y);
    \\}
    \\
    \\// Short crested chop on top of the Gerstner normal.
    \\vec3 detailNormal(vec3 n, vec2 p, float t, float dist) {
    \\    vec2 d1 = normalize(vec2(0.8, 0.6));
    \\    vec2 d2 = normalize(vec2(-0.6, 0.8));
    \\    // Sub-metre chop can only be resolved close to the eye. Left in at distance it aliases into a
    \\    // checkerboard on the specular, which is exactly what the first version did.
    \\    float near_amp = 0.075 * (1.0 - smoothstep(18.0, 75.0, dist)) * u_chop_on;
    \\    // Chop from the gradient of value noise, NOT from sines. Three fixed-frequency sines are a
    \\    // corrugation: at any angle where the eye takes in the whole surface they read as fine
    \\    // parallel lines, and no combination of them stops looking like a machined sheet.
    \\    const float e = 0.35;
    \\    vec2 q1 = p * 0.90 + vec2(t * 0.21, -t * 0.15);
    \\    vec2 q2 = p * 2.35 - vec2(t * 0.33, t * 0.27);
    \\    float a0 = vnoise(q1), ax = vnoise(q1 + vec2(e, 0.0)), az = vnoise(q1 + vec2(0.0, e));
    \\    float b0 = vnoise(q2), bx = vnoise(q2 + vec2(e, 0.0)), bz = vnoise(q2 + vec2(0.0, e));
    \\    vec2 gr1 = vec2(ax - a0, az - a0) / e;
    \\    vec2 gr2 = vec2(bx - b0, bz - b0) / e;
    \\    n = normalize(n + vec3(gr1.x, 0.0, gr1.y) * near_amp * 0.55);
    \\    n = normalize(n + vec3(gr2.x, 0.0, gr2.y) * near_amp * 0.22);
    \\    // Far-water ripple. A SINGLE sine here is what put parallel light bands across the sea at
    \\    // grazing angles: one direction, one wavelength, so the reflection distortion became a
    \\    // corrugation. Three trains at incommensurate angles and wavelengths, phase-modulated by
    \\    // noise, read as chop instead of stripes.
    \\    float far_amp = 0.040 * (1.0 - smoothstep(60.0, 260.0, dist)) * u_far_on;
    \\    float ph = vnoise(p * 0.035 + vec2(t * 0.03, 0.0)) * 6.0;
    \\    float g1 = sin(dot(p, normalize(vec2(0.90, 0.44))) * 0.72 + ph + t * 0.8);
    \\    float g2 = sin(dot(p, normalize(vec2(-0.36, 0.93))) * 1.13 - ph * 0.7 - t * 1.1);
    \\    float g3 = sin(dot(p, normalize(vec2(0.62, -0.78))) * 1.87 + ph * 0.4 + t * 1.4);
    \\    vec2 slope_far = vec2(0.90, 0.44) * g1 * 0.5
    \\                   + vec2(-0.36, 0.93) * g2 * 0.3
    \\                   + vec2(0.62, -0.78) * g3 * 0.2;
    \\    n = normalize(n + vec3(slope_far.x, 0.0, slope_far.y) * far_amp);
    \\    return n;
    \\}
    \\
    \\void main() {
    \\    // The grid covers the whole patch, including land. Where the ground is at or above sea level
    \\    // the plane is *under* the terrain, and the only way to see it is from inside a hill (back
    \\    // faces are culled), where it used to paint a foam-white sheet across the view.
    \\    if (v_depth < 0.02) discard;
    \\    float cam_dist = length(v_world - u_eye);
    \\    vec3 n = detailNormal(normalize(v_normal), v_world.xz, u_time, cam_dist);
    \\    vec3 view = normalize(u_eye - v_world);
    \\    float ndv = max(dot(n, view), 0.0);
    \\    float fresnel = 0.02 + 0.98 * pow(1.0 - ndv, 4.0);
    \\    float depth = max(v_depth, 0.0);
    \\
    \\    vec3 shallow = vec3(0.055, 0.190, 0.185);
    \\    vec3 deep = vec3(0.010, 0.045, 0.070);
    \\    vec3 body = mix(shallow, deep, clamp(depth / 8.0, 0.0, 1.0));
    \\    float sss = pow(max(dot(view, -u_sun_dir), 0.0), 3.0) * (1.0 - clamp(depth / 3.0, 0.0, 1.0));
    \\    body += u_sun_colour * sss * 0.16;
    \\
    \\    vec3 refl;
    \\    if (u_reflect > 0.5) {
    \\        vec2 uv = gl_FragCoord.xy / u_screen;
    \\        // The offset is screen-space, so the normal has to be in view space first. A WORLD-space
    \\        // normal added to a screen UV pushes the distortion along a fixed world axis, so it swung
    \\        // sideways every time the camera turned - the water looked like it was tearing as you
    \\        // moved past it (ADR 0074).
    \\        vec2 n_view = (u_view_rot * vec4(n, 0.0)).xy;
    \\        uv += n_view * (0.020 / (1.0 + cam_dist * 0.03));
    \\        // Outside the reflected view there is no pixel to read. Clamping to the edge smeared the
    \\        // last column of the reflection across the whole surface, and that column is a different
    \\        // piece of world every frame while the camera moves, so the smear crawled. Fall back to
    \\        // the sky, which is what is behind the screen edge and is continuous with the reflection
    \\        // inside it.
    \\        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
    \\            vec3 r = reflect(-view, n);
    \\            refl = u_sky_lut_on > 0.5 ? skyLutRadiance(r, u_sun_dir)
    \\                                      : mix(u_horizon, u_zenith, pow(clamp(r.y, 0.0, 1.0), 0.45));
    \\        } else {
    \\            refl = texture(u_reflection, uv).rgb;
    \\        }
    \\    } else {
    \\        vec3 r = reflect(-view, n);
    \\        if (u_sky_lut_on > 0.5) {
    \\            // The sky the water reflects has to be the sky that is drawn (ADR 0073). Sampling the
    \\            // ramp here left the sea reflecting a gradient nobody can see, which read as a pale
    \\            // film over the whole bay.
    \\            refl = skyLutRadiance(r, u_sun_dir);
    \\        } else {
    \\            float h = clamp(r.y, 0.0, 1.0);
    \\            refl = mix(u_horizon, u_zenith, pow(h, 0.45));
    \\            refl += u_sun_colour * pow(max(dot(r, u_sun_dir), 0.0), 400.0) * 2.0;
    \\        }
    \\    }
    \\    if (u_debug > 0.5) {
    \\        frag_colour = vec4(pow(max(refl, 0.0), vec3(0.4545)), 1.0);
    \\        return;
    \\    }
    \\
    \\    vec3 refl_tinted = refl * vec3(0.80, 0.88, 0.98);
    \\    vec3 col;
    \\    float alpha;
    \\    if (u_refract > 0.5) {
    \\        // Refraction: the bed is sampled from the frame as it was before the water pass, bent by
    \\        // the surface slope, and absorbed with depth. The water then composites opaquely, so the
    \\        // bed is not counted twice (once through the copy, once through blending).
    \\        vec2 n_view = (u_view_rot * vec4(n, 0.0)).xy;
    \\        vec2 ruv = gl_FragCoord.xy / u_screen + n_view * (0.050 * clamp(depth / 3.0, 0.0, 1.0));
    \\        // Same rule as the reflection: never smear the frame's edge column across the water.
    \\        // Off screen there is no bed, so the water shows its own body colour there.
    \\        vec3 bed = (ruv.x < 0.0 || ruv.x > 1.0 || ruv.y < 0.0 || ruv.y > 1.0)
    \\            ? body
    \\            : pow(texture(u_scene, ruv).rgb, vec3(2.2));
    \\        // Absorption is red-first, which is what turns a sandy bed turquoise rather than milky.
    \\        vec3 absorbed = bed * exp(-depth * vec3(1.60, 0.55, 0.40));
    \\        vec3 fill_water = body * (1.0 - exp(-depth * 1.20)) * 1.3;
    \\        col = mix(absorbed + fill_water, refl_tinted, fresnel);
    \\        // The far field has no bed to show: keep the deep colour instead of a black hole.
    \\        col = mix(col, refl_tinted, smoothstep(60.0, 220.0, cam_dist) * 0.85);
    \\        alpha = 1.0;
    \\    } else {
    \\        col = mix(body, refl_tinted, fresnel);
    \\        alpha = clamp(mix(0.42, 0.96, clamp(depth / 3.0, 0.0, 1.0)) + fresnel * 0.35, 0.0, 1.0);
    \\    }
    \\
    \\    vec3 half_dir = normalize(view + u_sun_dir);
    \\    float nh = max(dot(n, half_dir), 0.0);
    \\    float spec = pow(nh, 700.0) * 3.0 + pow(nh, 90.0) * 0.20;
    \\    float shadow = sunShadow(v_world, n);
    \\    body *= mix(0.72, 1.0, shadow);
    \\    col += u_sun_colour * spec * shadow;
    \\
    \\    // Shoreline foam: the thin band where the water meets the land. Broken up by NOISE, never a
    \\    // sine of world position: where the lagoon is shallower than the foam band the sine covered
    \\    // the whole surface and drew parallel white stripes across it, which reads as a corrugated
    \\    // sheet rather than water. Same mistake the crest foam had.
    \\    // A RIBBON, not "whiter the shallower it gets". Inverting a threshold made every fragment
    \\    // with depth ~0 fully foamed, and the grid carries land fragments too (they are discarded
    \\    // above), so any ground at sea level turned into a sheet of white. A band that peaks around
    \\    // 7 cm and falls to zero both at the waterline and by 30 cm keeps foam where a shore is.
    \\    float foam = smoothstep(0.0, 0.06, depth) * (1.0 - smoothstep(0.09, 0.30, depth));
    \\    float shore_n = vnoise(v_world.xz * 0.42 + vec2(u_time * 0.18, u_time * 0.11));
    \\    shore_n = 0.65 * shore_n + 0.35 * vnoise(v_world.xz * 1.30 - vec2(u_time * 0.22, 0.0));
    \\    foam *= 0.45 + 0.55 * smoothstep(0.32, 0.72, shore_n);
    \\    foam = max(foam, 0.0);
    \\    // Crest foam: whitecaps where the displaced surface is at the top of its swing, stronger in
    \\    // deep water (a shallow lagoon has no whitecaps, it has ripples).
    \\    float crest = smoothstep(0.35, 0.85, v_wave / 0.30);
    \\    // Noise, not sines: a product of two sine trains peaks on a lattice, which read as a grid of
    \\    // white squares over the whole lagoon.
    \\    float fnoise = vnoise(v_world.xz * 0.65 + vec2(u_time * 0.30, -u_time * 0.20));
    \\    fnoise = 0.62 * fnoise + 0.38 * vnoise(v_world.xz * 1.85 - vec2(u_time * 0.45, u_time * 0.10));
    \\    float crest_foam = crest * crest * smoothstep(0.30, 0.78, fnoise) * smoothstep(0.6, 3.0, depth) * 0.85;
    \\    float foam_total = clamp(foam * 0.45 + crest_foam, 0.0, 1.0);
    \\    col = mix(col, vec3(0.78, 0.84, 0.82), foam_total);
    \\    if (u_refract < 0.5) alpha = max(alpha, foam_total * 0.8);
    \\
    \\    if (u_term > 1.5 && u_term < 2.5) { frag_colour = vec4(vec3(foam_total), 1.0); return; }
    \\    if (u_term > 0.5 && u_term < 1.5) {
    \\        frag_colour = vec4(vec3(clamp(depth / 3.0, 0.0, 1.0)), 1.0); return;
    \\    }
    \\    if (u_term > 2.5) { frag_colour = vec4(vec3(fresnel), 1.0); return; }
    \\    vec3 outc = pow(max(col, 0.0), vec3(0.4545));
    \\    // Aerial perspective (ADR 0072): height layer + distance veil, in-scatter from the sky
    \\    // itself, so this surface dissolves into what is behind it instead of into a flat colour.
    \\    outc = applyAerial(outc, u_eye, v_world, normalize(v_world - u_eye), u_sun_dir, u_zenith,
    \\                      u_fog_colour, u_fog_sun, u_fog_density, u_fog_height, u_fog_base,
    \\                      u_fog_veil, u_fog_veil_start);
    \\
    \\    frag_colour = vec4(outc, alpha);
    \\}
;

/// Owns the sea program, the patch grid and its per-vertex depth buffer.
pub const WaterRenderer = struct {
    /// Atmosphere for the aerial-perspective composite (ADR 0072): the sky's zenith colour in
    /// display space, and the distance veil that dissolves the patch edge. Set per frame.
    atmos_zenith: Vec3 = .{ .x = 0.30, .y = 0.45, .z = 0.70 },
    fog_veil: f32 = 2.6,
    fog_veil_start: f32 = 70.0,
    /// Physical aerial-perspective LUT (ADR 0073): bound texture, its far distance, and the
    /// viewport size the LUT was built for. ap_on = 0 falls back to the analytic fog.
    ap_on: bool = false,
    ap_tex: u32 = 0,
    ap_far: f32 = 2500.0,
    screen: [2]f32 = .{ 1920.0, 1080.0 },
    /// Sky-view LUT for the reflection fallback (ADR 0073).
    sky_lut_tex: u32 = 0,
    sky_lut_on: bool = false,
    lut_scale: f32 = 1.0,
    /// VOXEL_WATER_FAR=0 removes the far-water ripple, the A/B that proved the banding came
    /// from one sine carrying the whole far field.
    far_on: bool = true,
    /// VOXEL_WATER_CHOP=0 removes the near chop, to separate it from the far ripple.
    chop_on: bool = true,
    /// VOXEL_WATER_TERM=1|2|3 paints depth, foam or fresnel. Painting one term full-screen is
    /// what found the banding (it was the shore-foam sine, not the waves).
    debug_term: f32 = 0,
    shader: Shader,
    /// Two slots: the draw reads `front` while the upload fills the other one, so a patch can be
    /// streamed in slices without ever showing a half-written grid (ADR 0057).
    vao: [2]u32 = .{ 0, 0 },
    vbo: [2]u32 = .{ 0, 0 },
    front: usize = 0,
    /// Vertices already uploaded into the back slot for the current patch.
    upload_cursor: usize = 0,
    /// Vertices per call. 97x97 is 9,409 vertices, so 2,048 lands the whole grid in five frames.
    slice_verts: usize = 2048,
    ebo: u32 = 0,
    verts: [][3]f32,
    indices: []u32,
    built_min_x: f32 = -1e30,
    built_min_z: f32 = -1e30,
    built_size: f32 = 0,
    dirty: bool = true,
    /// Origin and size of the grid the FRONT buffer was built for. The draw uses these, not the
    /// caller's current patch, so the plane and the depths it carries can never disagree - the
    /// failure mode that made the sea sit in the wrong place (or discard itself to nothing) for a
    /// frame or, with a stale upload cursor, for every patch after the second.
    front_min_x: f32 = -1e30,
    front_min_z: f32 = -1e30,
    front_size: f32 = 0,
    /// The back slot holds a complete grid, waiting for the swap frame to promote it.
    back_ready: bool = false,
    /// One-shot diagnostics: depth range and non-finite count of the last grid.
    last_depth_max: f32 = 0,
    last_depth_bad: usize = 0,
    mismatch_reported: bool = false,

    pub fn init() !WaterRenderer {
        // The aerial-perspective helpers live in one shared snippet, spliced in after #version.
        // A temporary buffer at init only; the shader object owns the compiled program.
        const frag_src = try atmo.withAtmosphere(std.heap.page_allocator, fragment_src);
        defer std.heap.page_allocator.free(frag_src);
        var shader = try Shader.init(vertex_src, frag_src);
        errdefer shader.deinit();
        const alloc = std.heap.page_allocator;
        const verts = try alloc.alloc([3]f32, VERTS * VERTS);
        errdefer alloc.free(verts);
        const indices = try alloc.alloc(u32, GRID * GRID * 6);
        errdefer alloc.free(indices);

        var k: usize = 0;
        for (0..GRID) |j| {
            for (0..GRID) |i| {
                const a: u32 = @intCast(j * VERTS + i);
                const b = a + 1;
                const c = a + @as(u32, @intCast(VERTS));
                const d = c + 1;
                indices[k + 0] = a;
                indices[k + 1] = c;
                indices[k + 2] = b;
                indices[k + 3] = b;
                indices[k + 4] = c;
                indices[k + 5] = d;
                k += 6;
            }
        }
        return .{ .shader = shader, .verts = verts, .indices = indices };
    }

    pub fn deinit(self: *WaterRenderer) void {
        for (0..2) |i| {
            if (self.vao[i] != 0) gl.DeleteVertexArrays(1, @ptrCast(&self.vao[i]));
            if (self.vbo[i] != 0) gl.DeleteBuffers(1, @ptrCast(&self.vbo[i]));
        }
        if (self.ebo != 0) {
            gl.DeleteBuffers(1, @ptrCast(&self.ebo));
        }
        std.heap.page_allocator.free(self.verts);
        std.heap.page_allocator.free(self.indices);
        self.shader.deinit();
    }

    /// Rebuilds the grid when the patch moves. `min_x`/`min_z` are the patch's world minima.
    /// Build the sea grid for a patch. Split from the upload so the CPU half can run while the
    /// swap frame is still ahead of us (ADR 0042): the depth walk is a heightAt() per vertex.
    pub fn buildPatch(self: *WaterRenderer, min_x: f32, min_z: f32, size: f32) void {
        if (self.built_size == size and self.built_min_x == min_x and self.built_min_z == min_z) return;
        const step = size / @as(f32, @floatFromInt(GRID));
        self.last_depth_max = 0;
        self.last_depth_bad = 0;
        for (0..VERTS) |j| {
            for (0..VERTS) |i| {
                const fx: f32 = @floatFromInt(i);
                const fz: f32 = @floatFromInt(j);
                const x = min_x + fx * step;
                const z = min_z + fz * step;
                const raw = dcw.SEA_LEVEL - dcw.heightAt(x, z);
                if (!std.math.isFinite(raw) or raw < -1e6) self.last_depth_bad += 1;
                const depth = @max(raw, 0.0);
                if (depth > self.last_depth_max) self.last_depth_max = depth;
                self.verts[j * VERTS + i] = .{
                    fx / @as(f32, @floatFromInt(GRID)),
                    fz / @as(f32, @floatFromInt(GRID)),
                    depth,
                };
            }
        }
        self.built_min_x = min_x;
        self.built_min_z = min_z;
        self.built_size = size;
        self.dirty = true;
        // The whole grid was replaced on the CPU: the upload starts from vertex 0 in the back slot.
        // Leaving this to the first allocation of each slot meant the second rebuild into a slot
        // found the cursor already at the end, uploaded nothing and cleared `dirty` - the sea then
        // kept the depths of a patch two moves back while being drawn at the new origin.
        self.upload_cursor = 0;
        std.debug.print("water: grid ({d:.0},{d:.0}) {d:.0} m, depth 0..{d:.1} m, {d} bad\n", .{
            min_x, min_z, size, self.last_depth_max, self.last_depth_bad,
        });
    }

    /// Upload whatever `buildPatch` produced. Idempotent: the swap frame calls it, and a frame in
    /// which nothing changed costs one branch.
    pub fn uploadPatch(self: *WaterRenderer) void {
        if (!self.dirty) return;
        const back = 1 - self.front;
        const total = self.verts.len;
        if (self.upload_cursor >= total) {
            // Would have been a silent no-op that clears `dirty`: the sea keeps an old patch's
            // depths while the terrain moves. `buildPatch` resets the cursor, so this is a bug.
            std.debug.print("water: upload SKIPPED, cursor already at {d}/{d}\n", .{ self.upload_cursor, total });
            self.dirty = false;
            return;
        }
        if (self.vao[back] == 0) {
            gl.GenVertexArrays(1, @ptrCast(&self.vao[back]));
            gl.GenBuffers(1, @ptrCast(&self.vbo[back]));
            if (self.ebo == 0) gl.GenBuffers(1, @ptrCast(&self.ebo));
            gl.BindVertexArray(self.vao[back]);
            gl.BindBuffer(gl.ARRAY_BUFFER, self.vbo[back]);
            gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, self.ebo);
            gl.BufferData(gl.ELEMENT_ARRAY_BUFFER, @intCast(self.indices.len * @sizeOf(u32)), self.indices.ptr, gl.STATIC_DRAW);
            gl.EnableVertexAttribArray(0);
            gl.VertexAttribPointer(0, 2, gl.FLOAT, gl.FALSE, @sizeOf([3]f32), 0);
            gl.EnableVertexAttribArray(1);
            gl.VertexAttribPointer(1, 1, gl.FLOAT, gl.FALSE, @sizeOf([3]f32), @sizeOf([2]f32));
            gl.BindVertexArray(0);
            // Allocate the whole slot once; slices then append into existing storage.
            gl.BindBuffer(gl.ARRAY_BUFFER, self.vbo[back]);
            gl.BufferData(gl.ARRAY_BUFFER, @intCast(total * @sizeOf([3]f32)), null, gl.STREAM_DRAW);
            self.upload_cursor = 0;
        }
        if (self.upload_cursor < total) {
            const end = @min(total, self.upload_cursor + self.slice_verts);
            const count = end - self.upload_cursor;
            gl.BindBuffer(gl.ARRAY_BUFFER, self.vbo[back]);
            gl.BufferSubData(
                gl.ARRAY_BUFFER,
                @intCast(self.upload_cursor * @sizeOf([3]f32)),
                @intCast(count * @sizeOf([3]f32)),
                self.verts.ptr + self.upload_cursor,
            );
            self.upload_cursor = end;
            // Complete, but do NOT draw from it yet: the terrain patch this grid belongs to is not
            // on screen until the swap frame promotes it (see commitPending).
            if (self.upload_cursor >= total) self.back_ready = true;
        }
        if (self.upload_cursor >= total) self.dirty = false;
    }

    /// True when a complete grid is waiting for the swap frame.
    pub fn ready(self: *const WaterRenderer) bool {
        return self.back_ready;
    }

    /// Promotes the uploaded grid to the front slot. Called from the terrain swap, so the sea plane,
    /// its depths and the terrain under it change in the same frame.
    pub fn commitPending(self: *WaterRenderer) void {
        if (!self.back_ready) return;
        self.front = 1 - self.front;
        self.front_min_x = self.built_min_x;
        self.front_min_z = self.built_min_z;
        self.front_size = self.built_size;
        self.back_ready = false;
        self.mismatch_reported = false;
        std.debug.print("water: grid ({d:.0},{d:.0}) committed to the front slot\n", .{ self.front_min_x, self.front_min_z });
    }

    /// Build and upload in one call, for the startup path.
    pub fn ensurePatch(self: *WaterRenderer, min_x: f32, min_z: f32, size: f32) void {
        self.buildPatch(min_x, min_z, size);
        self.uploadPatch();
        self.commitPending();
    }

    pub fn draw(
        self: *WaterRenderer,
        view_projection: Mat4,
        view: Mat4,
        eye: Vec3,
        sun_dir: Vec3,
        sun_colour: Vec3,
        fog_colour: Vec3,
        fog_sun: Vec3,
        fog_density: f32,
        fog_height: f32,
        fog_base: f32,
        time: f32,
        min_x: f32,
        min_z: f32,
        size: f32,
        shadow: *ShadowRenderer,
        zenith: Vec3,
        horizon: Vec3,
        reflection_tex: u32,
        screen_w: f32,
        screen_h: f32,
        reflect_on: bool,
        debug_show_reflection: bool,
        scene_tex: u32,
        refract_on: bool,
    ) void {
        if (self.vao[self.front] == 0) return;

        gl.Enable(gl.DEPTH_TEST);
        gl.DepthMask(gl.TRUE);
        gl.Enable(gl.BLEND);
        gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
        gl.Disable(gl.CULL_FACE);
        self.shader.use();
        self.shader.setMat4("u_view_proj", view_projection.m);
        self.shader.setMat4("u_view_rot", view.m);
        self.shader.setFloat("u_min_x", self.front_min_x);
        self.shader.setFloat("u_min_z", self.front_min_z);
        self.shader.setFloat("u_size", self.front_size);
        // The plane is drawn at the origin its front grid was BUILT for, never at whatever patch the
        // caller is on. A mismatch here is the "sea slides, then vanishes while streaming" symptom:
        // new depths under an old origin (or the reverse) discards the surface where the other patch
        // is land. Report it once instead of letting it look like a shader bug.
        if (!self.mismatch_reported and (min_x != self.front_min_x or min_z != self.front_min_z or size != self.front_size)) {
            self.mismatch_reported = true;
            std.debug.print("water: DRAW MISMATCH - asked for ({d:.0},{d:.0}) {d:.0} m, front grid built for ({d:.0},{d:.0}) {d:.0} m\n", .{
                min_x, min_z, size, self.front_min_x, self.front_min_z, self.front_size,
            });
        }
        self.shader.setFloat("u_sea", dcw.SEA_LEVEL);
        self.shader.setVec3("u_eye", .{ eye.x, eye.y, eye.z });
        self.shader.setVec3("u_sun_dir", .{ sun_dir.x, sun_dir.y, sun_dir.z });
        self.shader.setVec3("u_sun_colour", .{ sun_colour.x, sun_colour.y, sun_colour.z });
        shadow.setUniforms(&self.shader);
        self.shader.setVec3("u_fog_colour", .{ fog_colour.x, fog_colour.y, fog_colour.z });
        self.shader.setVec3("u_fog_sun", .{ fog_sun.x, fog_sun.y, fog_sun.z });
        self.shader.setFloat("u_fog_density", fog_density);
        self.shader.setFloat("u_fog_height", fog_height);
        self.shader.setFloat("u_fog_base", fog_base);
        self.shader.setVec3("u_zenith", .{ self.atmos_zenith.x, self.atmos_zenith.y, self.atmos_zenith.z });
        self.shader.setFloat("u_fog_veil", self.fog_veil);
        self.shader.setFloat("u_fog_veil_start", self.fog_veil_start);
        self.shader.setFloat("u_ap_on", if (self.ap_on) 1.0 else 0.0);
        self.shader.setFloat("u_sky_lut_on", if (self.sky_lut_on) 1.0 else 0.0);
        self.shader.setFloat("u_lut_scale", self.lut_scale);
        gl.ActiveTexture(gl.TEXTURE17);
        gl.BindTexture(gl.TEXTURE_2D, self.sky_lut_tex);
        self.shader.setInt("u_sky_lut", 17);
        self.shader.setFloat("u_ap_far", self.ap_far);
        self.shader.setFloat2("u_screen", self.screen);
        gl.ActiveTexture(gl.TEXTURE16);
        gl.BindTexture(gl.TEXTURE_3D, self.ap_tex);
        self.shader.setInt("u_aerial", 16);
        self.shader.setFloat("u_time", time);
        self.shader.setVec3("u_zenith", .{ zenith.x, zenith.y, zenith.z });
        self.shader.setVec3("u_horizon", .{ horizon.x, horizon.y, horizon.z });
        const on = reflect_on and reflection_tex != 0;
        self.shader.setFloat("u_reflect", if (on) 1.0 else 0.0);
        const refract = refract_on and scene_tex != 0;
        self.shader.setFloat("u_refract", if (refract) 1.0 else 0.0);
        self.shader.setFloat("u_far_on", if (self.far_on) 1.0 else 0.0);
        self.shader.setFloat("u_chop_on", if (self.chop_on) 1.0 else 0.0);
        self.shader.setFloat("u_term", self.debug_term);
        if (refract) {
            gl.ActiveTexture(gl.TEXTURE3);
            gl.BindTexture(gl.TEXTURE_2D, scene_tex);
            self.shader.setInt("u_scene", 3);
            gl.ActiveTexture(gl.TEXTURE0);
        }
        self.shader.setFloat2("u_screen", .{ @max(screen_w, 1.0), @max(screen_h, 1.0) });
        self.shader.setFloat("u_debug", if (debug_show_reflection) 1.0 else 0.0);
        if (on) {
            gl.ActiveTexture(gl.TEXTURE0);
            gl.BindTexture(gl.TEXTURE_2D, reflection_tex);
            self.shader.setInt("u_reflection", 0);
        }
        gl.BindVertexArray(self.vao[self.front]);
        gl.DrawElements(gl.TRIANGLES, @intCast(self.indices.len), gl.UNSIGNED_INT, 0);
        gl.Disable(gl.BLEND);
    }
};
