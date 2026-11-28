//! Explicit palette mapping for imported props (task 15.3).
//!
//! ADR 0048 converted every imported `baseColorFactor` with one per-channel weight
//! ({1.7, 1.0, 0.30}). That is right for Kenney's cyan-leaning canopy but wrong for bark: the
//! same red weight clamps 0.61 linear to 1.0 and the trunk renders orange. The fix is not another
//! weight set, it is to name the material and choose a palette entry from this engine's own
//! procedural bases. The weights stay only as the fallback for an asset whose materials are
//! unnamed (or named something we do not recognise).
//!
//! The targets are the exact bases `prop_renderer.buildTree`/`buildRock` use, in linear space:
//!   foliage {0.075, 0.20, 0.065}, bark {0.20, 0.14, 0.09}, rock {0.30, 0.29, 0.27}.
//! An imported, untextured part mapped through `mapLinear` therefore differs from the procedural
//! base by 0.0 in every channel. A textured part keeps its texture as albedo; tinting it with a
//! palette colour would double-count the material, so `mapTextured` returns white.

const std = @import("std");

pub const FOLIAGE = [3]f32{ 0.075, 0.20, 0.065 };
pub const BUSH = [3]f32{ 0.035, 0.105, 0.025 };
pub const BARK = [3]f32{ 0.20, 0.14, 0.09 };
pub const ROCK = [3]f32{ 0.30, 0.29, 0.27 };
/// Snow/shore props are deliberately bright; imported versions should not turn grey.
pub const SNOW = [3]f32{ 0.88, 0.92, 0.96 };
pub const SHORE = [3]f32{ 0.20, 0.26, 0.12 };

/// ADR 0048's weights, kept only for unnamed/unknown materials.
pub const LEGACY_WEIGHTS = [3]f32{ 1.7, 1.0, 0.30 };

pub const Kind = enum { foliage, bush, bark, rock, snow, shore, unknown };

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Classifies by substring so `leafsGreen`, `leafsDark`, `WoodBarkDark` and `moon_rock_02`
/// all land on the right entry without a per-asset table. Bark is checked before foliage because
/// `woodBark` and `bark` are unambiguous, while foliage names vary more.
pub fn classify(name: []const u8) Kind {
    if (containsIgnoreCase(name, "bark") or
        containsIgnoreCase(name, "trunk") or
        containsIgnoreCase(name, "branch") or
        containsIgnoreCase(name, "wood") or
        containsIgnoreCase(name, "stem"))
    {
        return .bark;
    }
    if (containsIgnoreCase(name, "leaf") or
        containsIgnoreCase(name, "leaves") or
        containsIgnoreCase(name, "foliage") or
        containsIgnoreCase(name, "canopy") or
        containsIgnoreCase(name, "needle") or
        containsIgnoreCase(name, "conifer") or
        containsIgnoreCase(name, "green"))
    {
        return .foliage;
    }
    if (containsIgnoreCase(name, "bush") or containsIgnoreCase(name, "shrub")) return .bush;
    if (containsIgnoreCase(name, "rock") or
        containsIgnoreCase(name, "stone") or
        containsIgnoreCase(name, "boulder") or
        containsIgnoreCase(name, "cliff") or
        containsIgnoreCase(name, "granite"))
    {
        return .rock;
    }
    if (containsIgnoreCase(name, "snow") or containsIgnoreCase(name, "ice")) return .snow;
    if (containsIgnoreCase(name, "shore") or containsIgnoreCase(name, "reed") or containsIgnoreCase(name, "mud")) return .shore;
    return .unknown;
}

pub fn target(kind: Kind) ?[3]f32 {
    return switch (kind) {
        .foliage => FOLIAGE,
        .bush => BUSH,
        .bark => BARK,
        .rock => ROCK,
        .snow => SNOW,
        .shore => SHORE,
        .unknown => null,
    };
}

pub fn legacyLinear(src: [3]f32) [3]f32 {
    return .{
        @min(src[0] * LEGACY_WEIGHTS[0], 1.0),
        @min(src[1] * LEGACY_WEIGHTS[1], 1.0),
        @min(src[2] * LEGACY_WEIGHTS[2], 1.0),
    };
}

/// Maps one untextured material's linear base colour to the engine palette. A known material
/// name selects the explicit entry; anything else keeps the ADR 0048 weights.
pub fn mapLinear(name: []const u8, src: [3]f32) [3]f32 {
    if (target(classify(name))) |t| return t;
    return legacyLinear(src);
}

/// Maps a textured material's vertex tint. The texture is the albedo, so a known kind keeps a
/// neutral white tint; an unknown material still gets the legacy fallback.
pub fn mapTextured(name: []const u8, src: [3]f32) [3]f32 {
    if (classify(name) != .unknown) return .{ 1.0, 1.0, 1.0 };
    return legacyLinear(src);
}

/// For an albedo-textured material, choose the constant tint that makes the texture's mean linear
/// albedo equal the procedural palette entry. A photographic rock is darker than the procedural
/// base on average; multiplying by white leaves it too dark, while the old hardcoded 0.42 made it
/// darker still. Returns white for an unknown material (the texture is the colour) and clamps the
/// tint so a nearly black map cannot produce an unbounded multiplier.
pub fn calibrateTexturedTint(name: []const u8, mean_linear: [3]f32) [3]f32 {
    const k = classify(name);
    const t = target(k) orelse return mapTextured(name, mean_linear);
    return .{
        std.math.clamp(t[0] / @max(mean_linear[0], 1e-4), 0.25, 2.0),
        std.math.clamp(t[1] / @max(mean_linear[1], 1e-4), 0.25, 2.0),
        std.math.clamp(t[2] / @max(mean_linear[2], 1e-4), 0.25, 2.0),
    };
}

/// Largest absolute channel difference, used by the acceptance test and the runtime log.
pub fn maxChannelDelta(a: [3]f32, b: [3]f32) f32 {
    return @max(@abs(a[0] - b[0]), @max(@abs(a[1] - b[1]), @abs(a[2] - b[2])));
}

test "named materials match the procedural palette exactly, unknown keeps the old weights" {
    // Kenney's real factors, gamma-decoded as the loader does. The result must be the procedural
    // bases regardless of how cyan or orange the source is.
    const kenney_leaf = [3]f32{ 0.160784319, 0.7882353, 0.670588255 };
    const kenney_bark = [3]f32{ 0.8, 0.4627451, 0.368627459 };
    try std.testing.expectEqual(Kind.foliage, classify("leafsDark"));
    try std.testing.expectEqual(Kind.foliage, classify("leafsGreen"));
    try std.testing.expectEqual(Kind.bark, classify("woodBarkDark"));
    try std.testing.expectEqual(Kind.bark, classify("woodBark"));
    try std.testing.expectEqual(Kind.rock, classify("moon_rock_02"));

    const leaf = mapLinear("leafsDark", kenney_leaf);
    const bark = mapLinear("woodBarkDark", kenney_bark);
    const rock = mapLinear("moon_rock_02", .{ 0.5, 0.5, 0.5 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), maxChannelDelta(leaf, FOLIAGE), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), maxChannelDelta(bark, BARK), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), maxChannelDelta(rock, ROCK), 1e-6);

    // A material with no recognised name still uses the 0048 weights.
    const legacy = mapLinear("", .{ 0.1, 0.2, 0.3 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.17), legacy[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.20), legacy[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.09), legacy[2], 1e-6);

    // Textured parts keep white so the map carries the colour.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), mapTextured("moon_rock_02", .{ 0.5, 0.5, 0.5 })[0], 1e-6);

    // A textured rock: the tint times the measured mean lands on the procedural rock palette.
    const mean = [3]f32{ 0.23930768, 0.21626519, 0.17598787 };
    const tint = calibrateTexturedTint("moon_rock_02", mean);
    const matched = [3]f32{ mean[0] * tint[0], mean[1] * tint[1], mean[2] * tint[2] };
    try std.testing.expect(maxChannelDelta(matched, ROCK) < 1e-4);
    try std.testing.expect(tint[0] > 1.0 and tint[2] > tint[0]);
    // An unknown textured material still takes the legacy path, not the calibration.
    const unknown = calibrateTexturedTint("", .{ 0.1, 0.1, 0.1 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.17), unknown[0], 1e-6);
}
