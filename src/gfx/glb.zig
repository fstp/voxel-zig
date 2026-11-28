//! Minimal GLB (binary glTF 2.0) reader for prop meshes (task 13.1).
//!
//! Scope is deliberately narrow, because it only has to read game-ready prop assets from the
//! sources in docs/asset-sources.md (Kenney Nature Kit, Poly Haven rocks, and anything else that
//! ships a plain GLB):
//!
//! - one JSON chunk + one BIN chunk, no external .bin or image URIs;
//! - `meshes[].primitives[]` with POSITION, NORMAL, TEXCOORD_0 and indices (u8/u16/u32);
//! - per-primitive material colour from `pbrMetallicRoughness.baseColorFactor`, plus the
//!   material's `baseColorTexture` / `normalTexture` returned as their encoded image bytes
//!   (JPEG/PNG embedded through `images[].bufferView`), so the caller decodes them with stb;
//! - accessor `byteOffset` and `byteStride` honoured; no skinning, morph targets or Draco.
//!
//! It returns positions/normals/colours/UVs in glTF space (Y up, metres). The caller applies
//! scale and offset, because those are asset-specific (a Kenney tree is ~1.15 m tall where the
//! procedural tree is 6.5 m).
const std = @import("std");

pub const RawVertex = struct {
    pos: [3]f32,
    nrm: [3]f32,
    col: [3]f32,
    /// TEXCOORD_0 verbatim (glTF convention: v = 0 is the top row of the image, which is also
    /// how an unflipped stb_image load lays rows out, so the two agree without a flip).
    uv: [2]f32 = .{ 0, 0 },
    /// Index into Mesh.material_names. The material name is what lets the importer choose an
    /// explicit palette entry and decide which parts of a tree move in the wind.
    mat: u16 = 0,
};

pub const MimeType = enum { jpeg, png, unknown };

/// One encoded image, copied out of the GLB's BIN chunk. The bytes outlive the file buffer the
/// parser was handed (the app frees it right after `loadFile`), and belong to the `Mesh`.
pub const Image = struct {
    bytes: []u8,
    mime: MimeType,
};

pub const Mesh = struct {
    verts: std.ArrayList(RawVertex) = .empty,
    idx: std.ArrayList(u32) = .empty,
    /// Base colour of the first primitive whose material names a `baseColorTexture`.
    albedo: ?Image = null,
    /// Tangent-space normal map of the first primitive whose material names a `normalTexture`.
    normal: ?Image = null,
    /// Packed occlusion/roughness/metallic map (glTF `metallicRoughnessTexture`: G = roughness,
    /// B = metallic; Poly Haven's ARM also uses R = occlusion). Linear data, never sRGB.
    arm: ?Image = null,
    /// Material name per primitive, owned by this Mesh. Empty strings for unnamed materials.
    material_names: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Mesh, alloc: std.mem.Allocator) void {
        self.verts.deinit(alloc);
        self.idx.deinit(alloc);
        if (self.albedo) |img| alloc.free(img.bytes);
        if (self.normal) |img| alloc.free(img.bytes);
        if (self.arm) |img| alloc.free(img.bytes);
        for (self.material_names.items) |name| alloc.free(name);
        self.material_names.deinit(alloc);
        self.albedo = null;
        self.normal = null;
        self.arm = null;
    }

    /// The material name for a vertex, or "" when the primitive was unnamed.
    pub fn materialName(self: *const Mesh, index: u16) []const u8 {
        if (index >= self.material_names.items.len) return "";
        return self.material_names.items[index];
    }

    pub fn triangleCount(self: Mesh) usize {
        return self.idx.items.len / 3;
    }
};

pub const GlbError = error{
    NotGlb,
    UnsupportedVersion,
    MissingChunk,
    MissingBuffer,
    MissingAttribute,
    UnsupportedComponent,
    UnsupportedType,
    IndexOutOfRange,
};

const GLB_MAGIC: u32 = 0x46546C67; // "glTF"
const CHUNK_JSON: u32 = 0x4E4F534A;
const CHUNK_BIN: u32 = 0x004E4942;

const COMP_FLOAT: u32 = 5126;
const COMP_U8: u32 = 5121;
const COMP_U16: u32 = 5123;
const COMP_U32: u32 = 5125;

const Type = enum { scalar, vec2, vec3, vec4 };

fn typeInfo(name: []const u8) ?struct { t: Type, n: usize } {
    if (std.mem.eql(u8, name, "SCALAR")) return .{ .t = .scalar, .n = 1 };
    if (std.mem.eql(u8, name, "VEC2")) return .{ .t = .vec2, .n = 2 };
    if (std.mem.eql(u8, name, "VEC3")) return .{ .t = .vec3, .n = 3 };
    if (std.mem.eql(u8, name, "VEC4")) return .{ .t = .vec4, .n = 4 };
    return null;
}

fn componentSize(comp: u32) ?usize {
    return switch (comp) {
        COMP_FLOAT, COMP_U32 => 4,
        COMP_U16 => 2,
        COMP_U8 => 1,
        else => null,
    };
}

/// Reads one accessor as f32 tuples of N components (padding missing components with 0). Used
/// for POSITION, NORMAL and TEXCOORD_0. Returns a slice owned by `alloc`.
fn readAccessor(
    comptime N: usize,
    alloc: std.mem.Allocator,
    json: std.json.Value,
    bin: []const u8,
    accessor_index: usize,
    out_count: *usize,
) ![] [N]f32 {
    const root = json.object;
    const accessors = root.get("accessors").?.array;
    if (accessor_index >= accessors.items.len) return GlbError.MissingAttribute;
    const acc = accessors.items[accessor_index].object;

    const comp: u32 = @intCast(acc.get("componentType").?.integer);
    const count: usize = @intCast(acc.get("count").?.integer);
    const type_name = acc.get("type").?.string;
    const ti = typeInfo(type_name) orelse return GlbError.UnsupportedType;
    if (ti.n != N) return GlbError.UnsupportedType;
    const csize = componentSize(comp) orelse return GlbError.UnsupportedComponent;

    const base_off: usize = if (acc.get("byteOffset")) |v| @intCast(v.integer) else 0;
    var stride: usize = csize * ti.n;
    if (acc.get("bufferView")) |bv_idx| {
        const views = root.get("bufferViews").?.array;
        const bv = views.items[@intCast(bv_idx.integer)].object;
        if (bv.get("byteStride")) |s| stride = @intCast(s.integer);
        const view_off: usize = if (bv.get("byteOffset")) |v| @intCast(v.integer) else 0;

        var out = try alloc.alloc([N]f32, count);
        errdefer alloc.free(out);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const at = view_off + base_off + i * stride;
            if (at + csize * N > bin.len) return GlbError.IndexOutOfRange;
            var v: [N]f32 = undefined;
            var c: usize = 0;
            while (c < N) : (c += 1) {
                const p = at + c * csize;
                v[c] = switch (comp) {
                    COMP_FLOAT => @bitCast(std.mem.readInt(u32, bin[p..][0..4], .little)),
                    COMP_U16 => @floatFromInt(std.mem.readInt(u16, bin[p..][0..2], .little)),
                    COMP_U8 => @floatFromInt(bin[p]),
                    else => return GlbError.UnsupportedComponent,
                };
            }
            out[i] = v;
        }
        out_count.* = count;
        return out;
    }
    return GlbError.MissingAttribute;
}

fn readIndices(
    alloc: std.mem.Allocator,
    json: std.json.Value,
    bin: []const u8,
    accessor_index: usize,
) ![]u32 {
    const root = json.object;
    const accessors = root.get("accessors").?.array;
    const acc = accessors.items[accessor_index].object;
    const comp: u32 = @intCast(acc.get("componentType").?.integer);
    const count: usize = @intCast(acc.get("count").?.integer);
    const csize = componentSize(comp) orelse return GlbError.UnsupportedComponent;
    const base_off: usize = if (acc.get("byteOffset")) |v| @intCast(v.integer) else 0;

    const views = root.get("bufferViews").?.array;
    const bv = views.items[@intCast(acc.get("bufferView").?.integer)].object;
    const view_off: usize = if (bv.get("byteOffset")) |v| @intCast(v.integer) else 0;

    var out = try alloc.alloc(u32, count);
    errdefer alloc.free(out);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const at = view_off + base_off + i * csize;
        if (at + csize > bin.len) return GlbError.IndexOutOfRange;
        out[i] = switch (comp) {
            COMP_U32 => std.mem.readInt(u32, bin[at..][0..4], .little),
            COMP_U16 => @intCast(std.mem.readInt(u16, bin[at..][0..2], .little)),
            COMP_U8 => bin[at],
            else => return GlbError.UnsupportedComponent,
        };
    }
    return out;
}

fn mimeFromString(s: []const u8) MimeType {
    if (std.mem.eql(u8, s, "image/jpeg")) return .jpeg;
    if (std.mem.eql(u8, s, "image/png")) return .png;
    return .unknown;
}

/// Resolves material -> baseColorTexture/normalTexture -> textures[].source -> images[] ->
/// bufferView -> the BIN chunk. Returns null when the chain is absent (an untextured material,
/// or an image stored as an external URI, which this reader deliberately does not fetch).
fn imageForTexture(
    alloc: std.mem.Allocator,
    json: std.json.Value,
    bin: []const u8,
    texture_index: usize,
) !?Image {
    const root = json.object;
    const textures = root.get("textures") orelse return null;
    if (texture_index >= textures.array.items.len) return null;
    const tex = textures.array.items[texture_index].object;
    const src = tex.get("source") orelse return null;

    const images = root.get("images") orelse return null;
    const img_idx: usize = @intCast(src.integer);
    if (img_idx >= images.array.items.len) return null;
    const img = images.array.items[img_idx].object;
    const bv_idx = img.get("bufferView") orelse return null; // external `uri` image: skipped
    const views = root.get("bufferViews") orelse return null;
    const bv = views.array.items[@intCast(bv_idx.integer)].object;
    const off: usize = if (bv.get("byteOffset")) |v| @intCast(v.integer) else 0;
    const len: usize = @intCast(bv.get("byteLength").?.integer);
    if (off + len > bin.len) return GlbError.IndexOutOfRange;

    const copy = try alloc.dupe(u8, bin[off..][0..len]);
    errdefer alloc.free(copy);
    const mime: MimeType = if (img.get("mimeType")) |m| mimeFromString(m.string) else .unknown;
    return .{ .bytes = copy, .mime = mime };
}

/// Parses a GLB from memory. `lin` converts the stored base colour to the linear space the
/// renderer's lighting expects; pass 2.2 for sRGB-authored palettes and 1.0 for already-linear.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8, lin: f32) !Mesh {
    if (bytes.len < 12) return GlbError.NotGlb;
    if (std.mem.readInt(u32, bytes[0..4], .little) != GLB_MAGIC) return GlbError.NotGlb;
    const version = std.mem.readInt(u32, bytes[4..8], .little);
    if (version != 2) return GlbError.UnsupportedVersion;

    var json_bytes: ?[]const u8 = null;
    var bin_bytes: ?[]const u8 = null;
    var off: usize = 12;
    while (off + 8 <= bytes.len) {
        const clen = std.mem.readInt(u32, bytes[off..][0..4], .little);
        const ctype = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        const data = bytes[off + 8 ..][0..clen];
        if (ctype == CHUNK_JSON) json_bytes = data;
        if (ctype == CHUNK_BIN) bin_bytes = data;
        off += 8 + clen;
        if (clen % 4 != 0) off += 4 - (clen % 4);
    }
    const jb = json_bytes orelse return GlbError.MissingChunk;
    const bin = bin_bytes orelse return GlbError.MissingBuffer;

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, jb, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const meshes = root.get("meshes") orelse return GlbError.MissingAttribute;
    const materials = root.get("materials");

    var out = Mesh{};
    errdefer out.deinit(alloc);

    for (meshes.array.items) |mesh_val| {
        const prims = mesh_val.object.get("primitives").?.array;
        for (prims.items) |prim_val| {
            const prim = prim_val.object;
            const attrs = prim.get("attributes").?.object;
            const pos_val = attrs.get("POSITION") orelse return GlbError.MissingAttribute;
            const pos_idx: usize = @intCast(pos_val.integer);
            const uv_idx: ?usize = if (attrs.get("TEXCOORD_0")) |u| @intCast(u.integer) else null;

            // Material colour: baseColorFactor, gamma-corrected. A material that carries a
            // baseColorTexture but no factor is white, so vertex colour times albedo is the
            // texture exactly (glTF: the factor multiplies the texture).
            var col: [3]f32 = .{ 0.5, 0.5, 0.5 };
            var mat_name: []const u8 = "";
            if (materials) |mats| {
                if (prim.get("material")) |mi| {
                    const mat = mats.array.items[@intCast(mi.integer)].object;
                    if (mat.get("name")) |n| mat_name = n.string;
                    var factor: ?[3]f32 = null;
                    var textured = false;
                    if (mat.get("pbrMetallicRoughness")) |pbr| {
                        if (pbr.object.get("baseColorFactor")) |bcf| {
                            const a = bcf.array.items;
                            factor = .{
                                std.math.pow(f32, @floatCast(a[0].float), lin),
                                std.math.pow(f32, @floatCast(a[1].float), lin),
                                std.math.pow(f32, @floatCast(a[2].float), lin),
                            };
                        }
                        if (pbr.object.get("baseColorTexture")) |bct| {
                            textured = true;
                            const tex_idx: usize = @intCast(bct.object.get("index").?.integer);
                            if (try imageForTexture(alloc, parsed.value, bin, tex_idx)) |img| {
                                if (out.albedo == null) out.albedo = img else alloc.free(img.bytes);
                            }
                        }
                        // The packed metallic/roughness map: glTF stores roughness in G and
                        // metallic in B; an ARM export also puts occlusion in R. It is data,
                        // not colour, so the caller uploads it as RGBA8.
                        if (pbr.object.get("metallicRoughnessTexture")) |mrt| {
                            const tex_idx: usize = @intCast(mrt.object.get("index").?.integer);
                            if (try imageForTexture(alloc, parsed.value, bin, tex_idx)) |img| {
                                if (out.arm == null) out.arm = img else alloc.free(img.bytes);
                            }
                        }
                    }
                    if (mat.get("normalTexture")) |nt| {
                        const tex_idx: usize = @intCast(nt.object.get("index").?.integer);
                        if (try imageForTexture(alloc, parsed.value, bin, tex_idx)) |img| {
                            if (out.normal == null) out.normal = img else alloc.free(img.bytes);
                        }
                    }
                    col = factor orelse if (textured) .{ 1.0, 1.0, 1.0 } else col;
                }
            }
            // One name per primitive, so a vertex can say which part of the asset it belongs to
            // even when two primitives share a material name.
            const name_copy = try alloc.dupe(u8, mat_name);
            out.material_names.append(alloc, name_copy) catch |err| {
                alloc.free(name_copy);
                return err;
            };
            const prim_mat: u16 = @intCast(out.material_names.items.len - 1);

            var pos_count: usize = 0;
            const positions = try readAccessor(3, alloc, parsed.value, bin, pos_idx, &pos_count);
            defer alloc.free(positions);

            var normals: ?[] [3]f32 = null;
            defer if (normals) |n| alloc.free(n);
            if (attrs.get("NORMAL")) |ni| {
                var n_count: usize = 0;
                normals = readAccessor(3, alloc, parsed.value, bin, @intCast(ni.integer), &n_count) catch null;
            }

            var uvs: ?[] [2]f32 = null;
            defer if (uvs) |u| alloc.free(u);
            if (uv_idx) |ui| {
                var u_count: usize = 0;
                uvs = readAccessor(2, alloc, parsed.value, bin, ui, &u_count) catch null;
                if (uvs != null and uvs.?.len != pos_count) uvs = null;
            }

            const base: u32 = @intCast(out.verts.items.len);
            try out.verts.ensureUnusedCapacity(alloc, pos_count);
            for (positions, 0..) |p, i| {
                out.verts.appendAssumeCapacity(.{
                    .pos = p,
                    .nrm = if (normals) |n| n[i] else .{ 0, 1, 0 },
                    .col = col,
                    .uv = if (uvs) |u| u[i] else .{ 0, 0 },
                    .mat = prim_mat,
                });
            }

            if (prim.get("indices")) |ii| {
                const idx = try readIndices(alloc, parsed.value, bin, @intCast(ii.integer));
                defer alloc.free(idx);
                try out.idx.ensureUnusedCapacity(alloc, idx.len);
                for (idx) |v| {
                    if (v >= pos_count) return GlbError.IndexOutOfRange;
                    out.idx.appendAssumeCapacity(base + v);
                }
            } else {
                // Non-indexed: synthesise a triangle list.
                try out.idx.ensureUnusedCapacity(alloc, pos_count);
                var i: u32 = 0;
                while (i < pos_count) : (i += 1) out.idx.appendAssumeCapacity(base + i);
            }
        }
    }
    return out;
}

/// Zig 0.17 reads through the Io interface (`std.Io.Dir.cwd()`), not `std.fs.cwd()`.
pub fn loadFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8, lin: f32) !Mesh {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, std.Io.Limit.limited(64 * 1024 * 1024));
    defer alloc.free(bytes);
    return parse(alloc, bytes, lin);
}

// A Kenney Nature Kit tree, embedded so the parser has a test that does not depend on a download.
// CC0 (kenney.nl/assets/nature-kit); see docs/asset-sources.md.
const test_glb = @embedFile("test_glb/tree_fat.glb");

test "GLB parse reads a Kenney tree: 2 primitives, 50 triangles, UVs, no textures" {
    const alloc = std.testing.allocator;
    var mesh = try parse(alloc, test_glb, 2.2);
    defer mesh.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 50), mesh.triangleCount());
    try std.testing.expect(mesh.verts.items.len > 0);

    // Bounds of tree_fat: about 1.15 m tall and 0.75 m wide, standing on y = 0.
    var lo = [3]f32{ std.math.floatMax(f32), std.math.floatMax(f32), std.math.floatMax(f32) };
    var hi = [3]f32{ -std.math.floatMax(f32), -std.math.floatMax(f32), -std.math.floatMax(f32) };
    for (mesh.verts.items) |v| {
        for (0..3) |c| {
            lo[c] = @min(lo[c], v.pos[c]);
            hi[c] = @max(hi[c], v.pos[c]);
        }
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), lo[1], 0.01);
    try std.testing.expect(hi[1] > 1.1 and hi[1] < 1.2);
    try std.testing.expect(hi[0] - lo[0] > 0.7 and hi[0] - lo[0] < 0.8);

    // Both materials must have produced distinct colours (leafs vs bark).
    const c0 = mesh.verts.items[0].col;
    var differs = false;
    for (mesh.verts.items) |v| {
        if (@abs(v.col[0] - c0[0]) > 0.01 or @abs(v.col[1] - c0[1]) > 0.01) differs = true;
    }
    try std.testing.expect(differs);

    // tree_fat carries TEXCOORD_0 but no images/textures: UVs must be real, texture slots null.
    var uv_span: f32 = 0.0;
    for (mesh.verts.items) |v| {
        uv_span = @max(uv_span, @abs(v.uv[0]) + @abs(v.uv[1]));
    }
    try std.testing.expect(uv_span > 0.01);
    try std.testing.expect(mesh.albedo == null);
    try std.testing.expect(mesh.normal == null);
    try std.testing.expect(mesh.arm == null);
    // Material names survive so the importer can pick a palette entry by part.
    try std.testing.expectEqualStrings("leafsGreen", mesh.material_names.items[0]);
    try std.testing.expectEqualStrings("woodBark", mesh.material_names.items[1]);
    try std.testing.expectEqual(@as(u16, 1), mesh.verts.items[mesh.verts.items.len - 1].mat);
}

/// Builds a one-triangle GLB with three embedded 4-byte "JPEG" images, entirely in a stack buffer,
/// so the texture and ARM resolution path is exercised without embedding a 1.5 MB asset in the binary.
/// Layout of the BIN chunk: positions 0..36, uvs 36..60, normal image 60..64, albedo image 64..68,
/// ARM image 68..72.
fn buildMiniGlb(buf: []u8) []const u8 {
    const json =
        \\{"asset":{"version":"2.0"},"buffers":[{"byteLength":72}],
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36},
        \\{"buffer":0,"byteOffset":36,"byteLength":24},
        \\{"buffer":0,"byteOffset":60,"byteLength":4},
        \\{"buffer":0,"byteOffset":64,"byteLength":4},
        \\{"buffer":0,"byteOffset":68,"byteLength":4}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"},
        \\{"bufferView":1,"componentType":5126,"count":3,"type":"VEC2"}],
        \\"materials":[{"name":"testMat","pbrMetallicRoughness":{"baseColorTexture":{"index":1},
        \\"metallicRoughnessTexture":{"index":2}},
        \\"normalTexture":{"index":0}}],
        \\"textures":[{"source":0},{"source":1},{"source":2}],
        \\"images":[{"mimeType":"image/jpeg","bufferView":2},
        \\{"mimeType":"image/jpeg","bufferView":3},
        \\{"mimeType":"image/jpeg","bufferView":4}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1},"material":0}]}]}
    ;
    const json_pad = (4 - json.len % 4) % 4;
    const json_len = json.len + json_pad;
    const bin_len: usize = 72;
    const total = 12 + 8 + json_len + 8 + bin_len;

    var w: usize = 0;
    std.mem.writeInt(u32, buf[w..][0..4], GLB_MAGIC, .little);
    w += 4;
    std.mem.writeInt(u32, buf[w..][0..4], 2, .little);
    w += 4;
    std.mem.writeInt(u32, buf[w..][0..4], @intCast(total), .little);
    w += 4;
    std.mem.writeInt(u32, buf[w..][0..4], @intCast(json_len), .little);
    w += 4;
    std.mem.writeInt(u32, buf[w..][0..4], CHUNK_JSON, .little);
    w += 4;
    @memcpy(buf[w..][0..json.len], json);
    w += json.len;
    var p: usize = 0;
    while (p < json_pad) : (p += 1) {
        buf[w] = ' ';
        w += 1;
    }
    std.mem.writeInt(u32, buf[w..][0..4], @intCast(bin_len), .little);
    w += 4;
    std.mem.writeInt(u32, buf[w..][0..4], CHUNK_BIN, .little);
    w += 4;

    const verts = [3][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } };
    for (verts) |v| {
        for (v) |f| {
            std.mem.writeInt(u32, buf[w..][0..4], @bitCast(f), .little);
            w += 4;
        }
    }
    const uvs = [3][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } };
    for (uvs) |v| {
        for (v) |f| {
            std.mem.writeInt(u32, buf[w..][0..4], @bitCast(f), .little);
            w += 4;
        }
    }
    @memcpy(buf[w..][0..4], &[_]u8{ 0xFF, 0xD8, 0x01, 0xD9 }); // normal, bufferView 2
    w += 4;
    @memcpy(buf[w..][0..4], &[_]u8{ 0xFF, 0xD8, 0x02, 0xD9 }); // albedo, bufferView 3
    w += 4;
    @memcpy(buf[w..][0..4], &[_]u8{ 0xFF, 0xD8, 0x03, 0xD9 }); // ARM, bufferView 4
    w += 4;
    return buf[0..w];
}

test "GLB parse resolves baseColorTexture and normalTexture through images[].bufferView" {
    const alloc = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    const bytes = buildMiniGlb(&buf);
    var mesh = try parse(alloc, bytes, 2.2);
    defer mesh.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), mesh.triangleCount());
    try std.testing.expectEqual(@as(usize, 3), mesh.verts.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), mesh.verts.items[1].uv[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), mesh.verts.items[2].uv[1], 1e-6);
    // A textured material with no baseColorFactor must be white, not the 0.5 grey default.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), mesh.verts.items[0].col[0], 1e-6);

    const albedo = mesh.albedo orelse return error.MissingAlbedo;
    const normal = mesh.normal orelse return error.MissingNormal;
    const arm = mesh.arm orelse return error.MissingArm;
    try std.testing.expectEqual(MimeType.jpeg, albedo.mime);
    try std.testing.expectEqual(MimeType.jpeg, normal.mime);
    try std.testing.expectEqual(MimeType.jpeg, arm.mime);
    try std.testing.expectEqual(@as(usize, 4), albedo.bytes.len);
    try std.testing.expectEqual(@as(u8, 0xFF), albedo.bytes[0]);
    try std.testing.expectEqual(@as(u8, 0xD8), albedo.bytes[1]);
    try std.testing.expectEqual(@as(u8, 2), albedo.bytes[2]); // bufferView 3 = albedo
    try std.testing.expectEqual(@as(u8, 1), normal.bytes[2]); // bufferView 2 = normal
    try std.testing.expectEqual(@as(u8, 3), arm.bytes[2]); // bufferView 4 = ARM
    try std.testing.expectEqualStrings("testMat", mesh.materialName(0));
}
