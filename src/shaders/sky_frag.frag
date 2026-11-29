#version 460 core
uniform mat4 u_inv_vp;
uniform vec3 u_eye;
uniform vec3 u_sun_dir;
uniform vec3 u_zenith;
uniform vec3 u_horizon;
uniform vec3 u_sun_colour;
uniform float u_stars; // 0 day, 1 night
uniform float u_clouds;        // 0 off, 1 on (3.11)
uniform float u_cloud_coverage;// 0..1, higher = fewer gaps
uniform vec3 u_cloud_shift;    // wind offset in cloud space
uniform int u_cloud_steps;     // march budget: the single biggest cost in this pass (ADR 0044)
uniform float u_cloud_bottom;
uniform float u_cloud_top;
uniform vec3 u_cloud_light;    // sun colour at cloud height
uniform float u_atmosphere;    // 0 off, 1 on: horizon haze + Mie glow (ADR 0021)
uniform float u_time_clouds;   // seconds, the clock the high decks advect with
uniform sampler2D u_sky_lut;   // physical sky-view LUT (ADR 0073)
uniform float u_use_lut;       // 1 = sample the LUT instead of the ramp
uniform float u_lut_scale;     // exposure applied to the LUT's HDR radiance
uniform vec3 u_range_colour;   // horizon colour from the model, for the far ranges

// Rebuild the LUT's own parameterisation from a direction: azimuth away from the sun on x,
// zenith angle (sqrt-biased) on y. Must match skyViewDir() in sky_model.zig.
vec2 skyLutUV(vec3 dir) {
    vec3 sun_az = normalize(vec3(u_sun_dir.x, 0.0, u_sun_dir.z));
    vec3 right = normalize(cross(sun_az, vec3(0.0, 1.0, 0.0)));
    float az = atan(dot(dir.xz, right.xz), dot(dir.xz, sun_az.xz));
    float zen = acos(clamp(dir.y, -1.0, 1.0));
    float v = zen / (3.14159265 * 0.5);
    return vec2(az / 3.14159265 * 0.5 + 0.5, v * v);
}
in vec2 v_ndc;
out vec4 f_colour;

float hash13(vec3 p) {
    p = fract(p * 0.1031);
    p += dot(p, p.yzx + 33.33);
    return fract((p.x + p.y) * p.z);
}

float hash31(vec3 p) {
    p = fract(p * 0.3183099 + vec3(0.11, 0.23, 0.37));
    p *= 17.0;
    return fract(p.x * p.y * p.z * (p.x + p.y + p.z));
}

float vnoise(vec3 x) {
    vec3 i = floor(x);
    vec3 f = fract(x);
    f = f * f * (3.0 - 2.0 * f);
    return mix(
        mix(mix(hash31(i), hash31(i + vec3(1,0,0)), f.x),
            mix(hash31(i + vec3(0,1,0)), hash31(i + vec3(1,1,0)), f.x), f.y),
        mix(mix(hash31(i + vec3(0,0,1)), hash31(i + vec3(1,0,1)), f.x),
            mix(hash31(i + vec3(0,1,1)), hash31(i + vec3(1,1,1)), f.x), f.y),
        f.z);
}

// Cheap fbm over the value noise, plus a 3-component version for domain warping.
float fbm(vec3 p) {
    float v = 0.0;
    float a = 0.5;
    for (int i = 0; i < 4; ++i) {
        v += a * vnoise(p);
        p *= 2.03;
        a *= 0.5;
    }
    return v;
}

vec3 fbm3(vec3 p) {
    return vec3(fbm(p), fbm(p + vec3(5.2, 1.3, 7.7)), fbm(p + vec3(11.4, 3.1, 2.7)));
}

float cloudDensity(vec3 p) {
    vec3 q = p * 0.0038 + u_cloud_shift;
    // Three octaves: the third is what breaks the edge into ragged detail
    // instead of a smooth blob. They share one shift on purpose: sliding the octaves relative
    // to each other decorrelates the cascade, and the deck loses its contrast (measured: it
    // turned the puffy cumulus into a solid overcast within ten seconds). Different cloud
    // speeds come from the separate high deck (`cirrus`), not from shearing these octaves.
    float n = vnoise(q) * 0.55 + vnoise(q * 2.6) * 0.29 + vnoise(q * 6.3) * 0.16;
    // Coverage is weather, not a constant: a low-frequency field puts clear
    // spells next to heavy patches, which is most of what makes a cloudscape
    // look unplanned.
    float weather = vnoise(q * 0.19 + 13.0);
    float cover = u_cloud_coverage + (weather - 0.5) * 0.34;
    // The base is uneven: offsetting the fade by the same weather field costs
    // nothing and stops the deck reading as a table top at the horizon.
    float base = u_cloud_bottom + (weather - 0.5) * 70.0;
    float vertical = smoothstep(base, base + 70.0, p.y)
                   * (1.0 - smoothstep(u_cloud_top - 70.0, u_cloud_top, p.y));
    float d = clamp((n - cover) / max(1.0 - cover, 0.05), 0.0, 1.0);
    // A linear ramp reads as fog; the curve gives the puffs a defined edge. 1.35 was soft enough
    // that the cumulus read as smudges against the much sharper physical sky, so the curve is
    // steeper and a fine octave adds the ragged rim.
    d = pow(d, 1.75);
    d += (vnoise(q * 14.0) - 0.5) * 0.06 * smoothstep(0.15, 0.55, d);
    return clamp(d, 0.0, 1.0) * 1.8 * vertical;
}

// Single scattering through one slab: 20 march steps, two light taps each.
// Hash noise instead of a 3D texture keeps it self-contained.
vec4 clouds(vec3 dir) {
    if (u_clouds < 0.5 || dir.y < 0.02) return vec4(0.0, 0.0, 0.0, 1.0);
    float t0 = max((u_cloud_bottom - u_eye.y) / dir.y, 0.0);
    // Stop the ray after a fixed distance. Seen edge-on the slab is thousands
    // of blocks deep, and marching that with a fixed step budget averages the
    // density into a flat band on the horizon; cutting the ray short and
    // fading what is left into haze is both cheaper and what the eye expects.
    const float MAX_TRAVEL = 3000.0;
    float t1 = min((u_cloud_top - u_eye.y) / dir.y, t0 + MAX_TRAVEL);
    if (t1 <= t0) return vec4(0.0, 0.0, 0.0, 1.0);

    int STEPS = max(u_cloud_steps, 4);
    float dt = (t1 - t0) / float(STEPS);
    float cos_angle = dot(dir, u_sun_dir);
    // Henyey-Greenstein, forward peaked: thin edges glow when backlit.
    float g = 0.55;
    float phase = (1.0 - g * g) / (4.0 * 3.14159 * pow(1.0 + g * g - 2.0 * g * cos_angle, 1.5));

    float transmittance = 1.0;
    vec3 scattered = vec3(0.0);
    // Per-pixel offset on the march: without it the fixed step shows as
    // banding rings near the horizon, which is the classic raymarch tell.
    float jitter = hash31(vec3(gl_FragCoord.xy, 7.0));
    for (int i = 0; i < STEPS; ++i) {
        vec3 p = u_eye + dir * (t0 + (float(i) + jitter) * dt);
        float distance = t0 + (float(i) + jitter) * dt;
        float density = cloudDensity(p);
        if (density > 0.002) {
            float shadow = cloudDensity(p + u_sun_dir * 45.0)
                         + cloudDensity(p + u_sun_dir * 110.0) * 0.6;
            float light = exp(-shadow * 2.2);
            // Extinction per block: the layer has to be thin enough to see through
            // at the edges and thick enough to read as cloud in the middle.
            float extinction = exp(-density * dt * 0.02);
            // Aerial perspective: air between the eye and a distant puff washes
            // it toward the sky, and it stops occluding at the same rate.
            float aerial = 1.0 - smoothstep(2200.0, MAX_TRAVEL, distance);
            vec3 lit = u_cloud_light * light * phase * 9.0 + u_zenith * 0.7;
            scattered += transmittance * (1.0 - extinction) * lit * aerial;
            transmittance *= mix(1.0, extinction, aerial);
        }
    }
    return vec4(scattered, transmittance);
}

// ---------------------------------------------------------------- cloud decks
// Three tiers, because one fuzzy layer is what makes a sky read as a backdrop:
//  - cirrus: thin, streaky, high, advected fast along the wind;
//  - altocumulus: a broken band of small puffs at mid height;
//  - the volumetric deck below (cumulus) stays as it was.
// All three are cheap: two or three noise octaves, no marching.

float cirrus(vec3 dir, float t) {
    if (dir.y < 0.02) return 0.0;
    // Project onto a high plane; the higher the deck, the flatter it looks.
    vec2 p = dir.xz / max(dir.y, 0.02) * 900.0;
    vec2 q = p * 0.0016 + vec2(t * 0.010, t * 0.004);
    // Stretch along the wind: cirrus is sheared into streaks, so the noise is sampled
    // with x compressed far more than y.
    float n = fbm(vec3(q.x * 3.2, q.y * 0.55, 0.0));
    float n2 = fbm(vec3(q.x * 7.0, q.y * 1.4, 4.0));
    float streak = smoothstep(0.56, 0.80, n * 0.72 + n2 * 0.28);
    // Fade out toward the horizon and where the deck would be behind the mountains.
    return streak * smoothstep(0.05, 0.30, dir.y) * 0.48;
}

float altocumulus(vec3 dir, float t) {
    if (dir.y < 0.03) return 0.0;
    vec2 p = dir.xz / max(dir.y, 0.03) * 420.0;
    vec2 q = p * 0.0042 + vec2(t * 0.012, -t * 0.005);
    vec3 w = fbm3(vec3(q, 7.0));
    float d = fbm(vec3(q.x * 2.4 + w.x * 0.6, q.y * 2.4 + w.y * 0.6, 2.0));
    float cells = smoothstep(0.46, 0.68, d);
    // Break the band up into patches rather than an even sheet.
    float band = smoothstep(0.20, 0.45, dir.y) * (1.0 - smoothstep(0.55, 0.85, dir.y));
    return cells * band * 0.42;
}


// Far range: the outer patches end a few hundred metres out, and a horizon that stops is what makes
// a world feel like a diorama. This draws two fog-tinted ridge silhouettes beyond the draw distance,
// from noise only: no geometry, no patches, and it costs a handful of noise samples per sky pixel.
float ridgeHeight(float az, float seed, float freq) {
    // Azimuth is periodic, so build the ridge from a couple of sines of the angle itself rather than
    // from x/z noise, which would seam at the wrap.
    float a = az;
    float r = 0.0;
    r += sin(a * 3.0 + seed) * 0.5;
    r += sin(a * 7.0 + seed * 2.3) * 0.28;
    r += sin(a * 13.0 + seed * 3.7) * 0.14;
    r += sin(a * 31.0 + seed * 5.1) * 0.07;
    r = r * 0.5 + 0.5;
    // Fold into peaks the same way the terrain is built, so the silhouette matches the world.
    float folded = 1.0 - abs(r * 2.0 - 1.0);
    return pow(clamp(folded, 0.0, 1.0), 1.6) * freq;
}

// Returns (colour, coverage). It used to return colour alone and main ADDED it, which made the
// horizon band far brighter than the haze just below it and drew a hard line exactly where the
// transition was supposed to be. Blending toward the colour with the coverage as alpha keeps the
// ridge darker than the sky behind it, the way air works.
vec4 farRange(vec3 dir, float sun_up, vec3 horizon_ref) {
    float az = atan(dir.z, dir.x);
    // Two layers at different distances; the nearer one taller and less hazy.
    float near_h = 0.012 + ridgeHeight(az, 1.7, 0.10);
    float far_h = 0.006 + ridgeHeight(az * 0.8 + 1.9, 4.2, 0.07);
    float y_near = dir.y;
    float a_near = smoothstep(near_h, near_h - 0.0025, y_near);
    float a_far = smoothstep(far_h, far_h - 0.0025, y_near);
    // Silhouettes in the haze: the base sits a little darker than the horizon, only the crest
    // catches light. Near-white caps drew a bright band across the sky in the first version.
    vec3 near_col = mix(horizon_ref * 0.74, horizon_ref * 0.98 + vec3(0.03, 0.03, 0.04) * sun_up,
                        smoothstep(near_h * 0.55, near_h, y_near));
    vec3 far_col = mix(horizon_ref * 0.86, horizon_ref * 0.96, smoothstep(far_h * 0.6, far_h, y_near));
    // Their bases continue below the horizon: a camera above the ranges sees that, and cutting
    // them off at dir.y = 0 is what left the straight line across the frame.
    float below_fade = 1.0 - smoothstep(-0.02, -0.10, y_near);
    float cover = clamp((a_near * 0.62 + a_far * 0.38) * below_fade, 0.0, 1.0);
    vec3 c = mix(far_col, near_col, a_near);
    return vec4(c, cover * 0.85);
}

void main() {
    // Unproject the far plane at this corner and take the direction from the eye.
    vec4 far_point = u_inv_vp * vec4(v_ndc, 1.0, 1.0);
    vec3 dir = normalize(far_point.xyz / far_point.w - u_eye);

    float h = clamp(dir.y, 0.0, 1.0);
    vec3 col;
    if (u_use_lut > 0.5) {
        // Physical sky: Rayleigh + Mie single scattering with a multiple-scattering lift, from the
        // sky-view LUT. Tonemapped into the display space the rest of the frame works in.
        vec3 radiance = texture(u_sky_lut, skyLutUV(dir)).rgb * u_lut_scale;
        col = pow(max(1.0 - exp(-radiance), 0.0), vec3(0.4545));
    } else {
        col = mix(u_horizon, u_zenith, pow(h, 0.45));
    }

    float c = dot(dir, u_sun_dir);
    // 0.5 degree disc plus a wide glow, both in linear space (ADR 0008).
    float disc = smoothstep(0.99985, 0.99995, c);
    float glow = pow(max(c, 0.0), 220.0) * 0.55;
    if (u_use_lut < 0.5) col += u_sun_colour * (disc * 3.0 + glow);

    if (u_atmosphere > 0.5 && u_use_lut < 0.5) {
        // Atmospheric depth without a second deck: a denser scattering layer toward the horizon,
        // tinted by the horizon colour, plus a Mie-like glow around the sun. Decima/Frostbite
        // shape; see ADR 0021.
        float haze = exp(-max(dir.y, 0.0) * 7.0);
        float mie = pow(max(c, 0.0), 8.0);
        vec3 haze_col = u_horizon * 1.06 + u_sun_colour * mie * 0.35;
        col = mix(col, haze_col, haze * 0.30);
    }

    // Far ranges sit on the horizon behind everything: a few hundred metres out the patches end,
    // and a horizon that stops is what makes a world read as a diorama (ADR 0069).
    vec3 horizon_ref = u_use_lut > 0.5 ? u_range_colour : u_horizon;
    vec4 fr = farRange(dir, clamp(c * 0.5 + 0.5, 0.0, 1.0), horizon_ref);

    // Below the horizon: the air over an average ground, not sky. Without this the world sits in a
    // hole the moment the camera is high enough to see past the last patch (ADR 0072). It starts
    // from the gradient's own value at dir.y = 0 and darkens downward, so there is no step at the
    // seam; clouds and ranges are skipped, because nothing below the horizon can be behind them.
    if (dir.y < 0.0) {
        // Distant ground/sea, not sky: it has to be clearly darker than the horizon or a high camera
        // sees a white wall where the world should be (the first version used 0.80 and did exactly
        // that). A slight blue-green shift reads as haze over water.
        float below = smoothstep(0.0, 0.55, -dir.y);
        vec3 ground_haze = mix(col, col * vec3(0.52, 0.58, 0.60), below);
        ground_haze = mix(ground_haze, fr.rgb, fr.a);
        ground_haze += u_sun_colour * pow(max(c, 0.0), 6.0) * 0.18;
        f_colour = vec4(ground_haze, 1.0);
        return;
    }


    col = mix(col, fr.rgb, fr.a);

    // The high decks first, then the volumetric cumulus in front of them: compositing in that
    // order is what lets a cumulus occlude the cirrus behind it.
    if (u_clouds > 0.5) {
        float sun_up = clamp(c * 0.5 + 0.5, 0.0, 1.0);
        vec3 cir_col = mix(u_zenith * 1.25, u_sun_colour * 1.15, pow(sun_up, 6.0) * 0.55);
        vec3 alt_col = mix(u_cloud_light * 0.95, u_sun_colour * 1.05, pow(sun_up, 4.0) * 0.45);
        col = mix(col, cir_col, cirrus(dir, u_time_clouds));
        col = mix(col, alt_col, altocumulus(dir, u_time_clouds));
    }

    // Clouds composite over the gradient and the disc: a cloud in front of the
    // sun dims it, which is the whole point of drawing them here.
    vec4 cloud = clouds(dir);
    col = col * cloud.a + cloud.rgb;

    if (u_stars > 0.01) {
        // Sparse point stars: one candidate per cell, drawn as a soft dot.
        vec3 scaled = dir * 320.0;
        vec3 cell = floor(scaled);
        if (hash13(cell) > 0.9955) {
            vec3 jitter = vec3(hash13(cell + 1.0), hash13(cell + 2.0), hash13(cell + 3.0));
            float d = length(scaled - (cell + 0.5 + (jitter - 0.5) * 0.6));
            float brightness = smoothstep(0.6, 0.0, d);
            // Fade stars out near the horizon, where the sky glow is.
            col += vec3(brightness * u_stars * smoothstep(0.02, 0.25, dir.y));
        }
    }
    f_colour = vec4(col, 1.0);
}
