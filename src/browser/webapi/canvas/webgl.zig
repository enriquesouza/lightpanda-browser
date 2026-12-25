// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

//! The no-op WebGL behind `--experimental-features webgl`. Every call
//! succeeds and draws nothing: shaders compile, programs link, framebuffers
//! are complete. Renderers that have no fallback for a null context (Skia,
//! for Compose for Web) then run, and their accessibility trees carry the
//! page's content. WebGLRenderingContext.zig and WebGL2RenderingContext.zig
//! list every IDL member, with the methods that return nothing as noops; the
//! ones that return a value are here.

const std = @import("std");
const lp = @import("lightpanda");

const Canvas = @import("../element/html/Canvas.zig");
const OffscreenCanvas = @import("OffscreenCanvas.zig");

const js = lp.js;

pub const WebGLBuffer = Object("WebGLBuffer");
pub const WebGLFramebuffer = Object("WebGLFramebuffer");
pub const WebGLRenderbuffer = Object("WebGLRenderbuffer");
pub const WebGLTexture = Object("WebGLTexture");
pub const WebGLUniformLocation = Object("WebGLUniformLocation");
pub const WebGLQuery = Object("WebGLQuery");
pub const WebGLSampler = Object("WebGLSampler");
pub const WebGLSync = Object("WebGLSync");
pub const WebGLTransformFeedback = Object("WebGLTransformFeedback");
pub const WebGLVertexArrayObject = Object("WebGLVertexArrayObject");

pub const WebGLShader = struct {
    _shader_type: u32 = 0,
    _source: []const u8 = "",

    pub const JsApi = struct {
        pub const bridge = js.Bridge(WebGLShader);

        pub const Meta = struct {
            pub const name = "WebGLShader";
            pub const lazy = true;

            pub var class_id: bridge.ClassId = undefined;
            pub const optional_identity = true;
        };
    };
};

pub const UniformDecl = struct {
    name: []const u8,
    /// Array dimensions from outermost to innermost (empty for non-arrays).
    /// `null` means the bracket length expression could not be statically
    /// evaluated as a positive integer (e.g. a `const int` variable).
    dims: []const ?u32 = &.{},
};

pub const WebGLProgram = struct {
    _shaders: [2]?*WebGLShader = .{ null, null },
    _linked: bool = false,
    _uniforms: []const UniformDecl = &.{},

    pub const JsApi = struct {
        pub const bridge = js.Bridge(WebGLProgram);

        pub const Meta = struct {
            pub const name = "WebGLProgram";
            pub const lazy = true;

            pub var class_id: bridge.ClassId = undefined;
            pub const optional_identity = true;
        };
    };
};

pub const object_types = [_]type{
    WebGLBuffer,  WebGLFramebuffer, WebGLProgram,           WebGLRenderbuffer,
    WebGLShader,  WebGLTexture,     WebGLUniformLocation,   WebGLQuery,
    WebGLSampler, WebGLSync,        WebGLTransformFeedback, WebGLVertexArrayObject,
};

fn Object(comptime class_name: [:0]const u8) type {
    return struct {
        const Self = @This();

        pub const JsApi = struct {
            pub const bridge = js.Bridge(Self);

            pub const Meta = struct {
                pub const name = class_name;
                pub const lazy = true;

                pub var class_id: bridge.ClassId = undefined;
                pub const optional_identity = true;
                pub const empty_with_no_proto = true;
            };
        };
    };
}

pub const Version = enum { webgl1, webgl2 };

/// The canvas a context draws to, the `canvas` attribute
pub const Owner = union(enum) {
    canvas: *Canvas,
    offscreen: *OffscreenCanvas,

    fn width(self: Owner) u32 {
        return switch (self) {
            inline else => |c| c.getWidth(),
        };
    }

    fn height(self: Owner) u32 {
        return switch (self) {
            inline else => |c| c.getHeight(),
        };
    }
};

pub const Value = union(enum) {
    null: ?bool,
    bool: bool,
    int: i64,
    string: []const u8,
    int32: js.TypedArray(i32),
    uint32: js.TypedArray(u32),
    float32: js.TypedArray(f32),
    bools: []const bool,
};

pub const ContextAttributes = struct {
    alpha: bool = true,
    antialias: bool = true,
    depth: bool = true,
    desynchronized: bool = false,
    failIfMajorPerformanceCaveat: bool = false,
    powerPreference: []const u8 = "default",
    premultipliedAlpha: bool = true,
    preserveDrawingBuffer: bool = false,
    stencil: bool = false,

    pub fn normalize(self: *ContextAttributes) void {
        self.powerPreference = if (std.mem.eql(u8, self.powerPreference, "high-performance"))
            "high-performance"
        else if (std.mem.eql(u8, self.powerPreference, "low-power"))
            "low-power"
        else
            "default";
    }

    pub fn fromJs(options: ?js.Value) !ContextAttributes {
        var attrs: ContextAttributes = .{};
        if (options) |opt| {
            if (!opt.isNullOrUndefined() and opt.isObject()) {
                attrs = try opt.toZig(ContextAttributes);
                attrs.normalize();
            }
        }
        return attrs;
    }
};

const ShaderPrecisionFormat = struct {
    rangeMin: i32 = 127,
    rangeMax: i32 = 127,
    precision: i32 = 23,
};

// What a desktop GPU reports, so renderers size their atlases as usual
fn limit(pname: u32) ?i64 {
    return switch (pname) {
        0x0D33 => 16384, // MAX_TEXTURE_SIZE
        0x84E8 => 16384, // MAX_RENDERBUFFER_SIZE
        0x851C => 16384, // MAX_CUBE_MAP_TEXTURE_SIZE
        0x8073 => 2048, // MAX_3D_TEXTURE_SIZE
        0x88FF => 2048, // MAX_ARRAY_TEXTURE_LAYERS
        0x8869 => 16, // MAX_VERTEX_ATTRIBS
        0x8872 => 16, // MAX_TEXTURE_IMAGE_UNITS
        0x8B4C => 16, // MAX_VERTEX_TEXTURE_IMAGE_UNITS
        0x8B4D => 32, // MAX_COMBINED_TEXTURE_IMAGE_UNITS
        0x8DFB => 4096, // MAX_VERTEX_UNIFORM_VECTORS
        0x8DFD => 1024, // MAX_FRAGMENT_UNIFORM_VECTORS
        0x8DFC => 30, // MAX_VARYING_VECTORS
        0x8B4A => 16384, // MAX_VERTEX_UNIFORM_COMPONENTS
        0x8B49 => 4096, // MAX_FRAGMENT_UNIFORM_COMPONENTS
        0x8B4B => 120, // MAX_VARYING_COMPONENTS
        0x9122 => 64, // MAX_VERTEX_OUTPUT_COMPONENTS
        0x9125 => 128, // MAX_FRAGMENT_INPUT_COMPONENTS
        0x8D57 => 4, // MAX_SAMPLES
        0x8824 => 8, // MAX_DRAW_BUFFERS
        0x8CDF => 8, // MAX_COLOR_ATTACHMENTS
        0x8A2B => 16, // MAX_VERTEX_UNIFORM_BLOCKS
        0x8A2D => 16, // MAX_FRAGMENT_UNIFORM_BLOCKS
        0x8A2E => 32, // MAX_COMBINED_UNIFORM_BLOCKS
        0x8A2F => 32, // MAX_UNIFORM_BUFFER_BINDINGS
        0x8A30 => 65536, // MAX_UNIFORM_BLOCK_SIZE
        0x8A31 => 65536, // MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS
        0x8A33 => 65536, // MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS
        0x8A34 => 256, // UNIFORM_BUFFER_OFFSET_ALIGNMENT
        0x8C8A => 128, // MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS
        0x8C8B => 4, // MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS
        0x8C80 => 4, // MAX_TRANSFORM_FEEDBACK_SEPARATE_COMPONENTS
        0x8D6B => 4294967295, // MAX_ELEMENT_INDEX
        0x80E8 => 2147483647, // MAX_ELEMENTS_INDICES
        0x80E9 => 2147483647, // MAX_ELEMENTS_VERTICES
        0x84FD => 16, // MAX_TEXTURE_LOD_BIAS
        0x8904 => -8, // MIN_PROGRAM_TEXEL_OFFSET
        0x8905 => 7, // MAX_PROGRAM_TEXEL_OFFSET
        else => null,
    };
}

// A fresh context's state, as Chrome reports it. The values a page can change
// aren't tracked, except the capabilities (see Cap): they read back as set.
fn initial(pname: u32) ?Value {
    return switch (pname) {
        0x0D52, 0x0D53, 0x0D54, 0x0D55 => .{ .int = 8 }, // RED_BITS, GREEN_BITS, BLUE_BITS, ALPHA_BITS
        0x0D56 => .{ .int = 24 }, // DEPTH_BITS
        0x0D50 => .{ .int = 4 }, // SUBPIXEL_BITS
        0x80A9 => .{ .int = 4 }, // SAMPLES
        0x80A8 => .{ .int = 1 }, // SAMPLE_BUFFERS
        0x0CF5, 0x0D05 => .{ .int = 4 }, // UNPACK_ALIGNMENT, PACK_ALIGNMENT
        0x8B9A => .{ .int = 0x1401 }, // IMPLEMENTATION_COLOR_READ_TYPE: UNSIGNED_BYTE
        0x8B9B => .{ .int = 0x1908 }, // IMPLEMENTATION_COLOR_READ_FORMAT: RGBA
        0x8A34 => .{ .int = 256 }, // UNIFORM_BUFFER_OFFSET_ALIGNMENT
        0x84E0 => .{ .int = 0x84C0 }, // ACTIVE_TEXTURE: TEXTURE0
        0x8009, 0x883D => .{ .int = 0x8006 }, // BLEND_EQUATION_RGB, BLEND_EQUATION_ALPHA: FUNC_ADD
        0x80C9, 0x80CB => .{ .int = 1 }, // BLEND_SRC_RGB, BLEND_SRC_ALPHA: ONE
        0x0B45 => .{ .int = 0x0405 }, // CULL_FACE_MODE: BACK
        0x0B46 => .{ .int = 0x0901 }, // FRONT_FACE: CCW
        0x0B74 => .{ .int = 0x0201 }, // DEPTH_FUNC: LESS
        0x0B73, 0x0B21, 0x80AA => .{ .int = 1 }, // DEPTH_CLEAR_VALUE, LINE_WIDTH, SAMPLE_COVERAGE_VALUE
        0x0B72 => .{ .bool = true }, // DEPTH_WRITEMASK
        0x80AB, 0x9240, 0x9241, 0x8E24, 0x8E23 => .{ .bool = false }, // SAMPLE_COVERAGE_INVERT, UNPACK_FLIP_Y_WEBGL, UNPACK_PREMULTIPLY_ALPHA_WEBGL, TRANSFORM_FEEDBACK_ACTIVE, TRANSFORM_FEEDBACK_PAUSED
        0x8192, 0x8B8B => .{ .int = 0x1100 }, // GENERATE_MIPMAP_HINT, FRAGMENT_SHADER_DERIVATIVE_HINT: DONT_CARE
        0x0B92, 0x8800 => .{ .int = 0x0207 }, // STENCIL_FUNC, STENCIL_BACK_FUNC: ALWAYS
        0x0B94, 0x0B95, 0x0B96, 0x8801, 0x8802, 0x8803 => .{ .int = 0x1E00 }, // STENCIL_[BACK_]FAIL, _PASS_DEPTH_FAIL, _PASS_DEPTH_PASS: KEEP
        0x0B93, 0x8CA4, 0x0B98, 0x8CA5 => .{ .int = 0xFFFFFFFF }, // STENCIL_[BACK_]VALUE_MASK, STENCIL_[BACK_]WRITEMASK
        0x9243 => .{ .int = 0x9244 }, // UNPACK_COLORSPACE_CONVERSION_WEBGL: BROWSER_DEFAULT_WEBGL
        0x0C02, 0x8825...0x882C => .{ .int = 0x0405 }, // READ_BUFFER, DRAW_BUFFER0-7: BACK
        // Bindings start out empty
        0x8894, 0x8895, 0x8CA6, 0x8CA7, 0x8069, 0x8514, 0x8B8D, 0x85B5, 0x8CAA, 0x8919, 0x88ED, 0x88EF, 0x8E25, 0x8F36, 0x8F37, 0x8C8F, 0x8A28, 0x806A, 0x8C1D => .{ .null = null },
        else => null,
    };
}

/// The capabilities enable and disable switch, which isEnabled and
/// getParameter read back
pub const Cap = enum(u32) {
    blend = 0x0BE2,
    cull_face = 0x0B44,
    depth_test = 0x0B71,
    dither = 0x0BD0,
    polygon_offset_fill = 0x8037,
    rasterizer_discard = 0x8C89,
    sample_alpha_to_coverage = 0x809E,
    sample_coverage = 0x80A0,
    scissor_test = 0x0C11,
    stencil_test = 0x0B90,
};

pub const Caps = std.EnumSet(Cap);

// Only dither starts on
pub const default_caps: Caps = .initOne(.dither);

pub fn Methods(comptime Self: type, comptime version: Version) type {
    return struct {
        const vendor = "Lightpanda";
        const renderer = "Lightpanda (no-op WebGL)";
        const gl_version = switch (version) {
            .webgl1 => "WebGL 1.0 (Lightpanda no-op)",
            .webgl2 => "WebGL 2.0 (Lightpanda no-op)",
        };
        const glsl_version = switch (version) {
            .webgl1 => "WebGL GLSL ES 1.0 (Lightpanda no-op)",
            .webgl2 => "WebGL GLSL ES 3.00 (Lightpanda no-op)",
        };

        pub fn noop(_: *const Self) void {}

        pub fn getCanvas(self: *const Self) Owner {
            return self._canvas;
        }

        pub fn getDrawingBufferWidth(self: *const Self) u32 {
            return self._canvas.width();
        }

        pub fn getDrawingBufferHeight(self: *const Self) u32 {
            return self._canvas.height();
        }

        pub fn getDrawingBufferFormat(_: *const Self) u32 {
            return 0x8058; // RGBA8
        }

        pub fn getColorSpace(_: *const Self) []const u8 {
            return "srgb";
        }

        pub fn setColorSpace(_: *Self, _: []const u8) void {}

        pub fn getContextAttributes(self: *const Self) ContextAttributes {
            return self._attrs;
        }

        pub fn getParameter(self: *const Self, pname: u32, exec: *const js.Execution) !Value {
            switch (pname) {
                0x1F00, 0x9245 => return .{ .string = vendor }, // VENDOR, UNMASKED_VENDOR_WEBGL
                0x1F01, 0x9246 => return .{ .string = renderer }, // RENDERER, UNMASKED_RENDERER_WEBGL
                0x1F02 => return .{ .string = gl_version },
                0x8B8C => return .{ .string = glsl_version },
                0x0D57 => return .{ .int = if (self._attrs.stencil) 8 else 0 }, // STENCIL_BITS
                0x0D3A => return .{ .int32 = .{ .values = &.{ 16384, 16384 } } }, // MAX_VIEWPORT_DIMS
                0x0BA2, 0x0C10 => { // VIEWPORT, SCISSOR_BOX
                    const box = try exec.local_arena.dupe(i32, &.{ 0, 0, @intCast(self._canvas.width()), @intCast(self._canvas.height()) });
                    return .{ .int32 = .{ .values = box } };
                },
                0x846D, 0x846E => return .{ .float32 = .{ .values = &.{ 1, 1 } } }, // ALIASED_POINT_SIZE_RANGE, ALIASED_LINE_WIDTH_RANGE
                0x0B70 => return .{ .float32 = .{ .values = &.{ 0, 1 } } }, // DEPTH_RANGE
                0x0C22, 0x8005 => return .{ .float32 = .{ .values = &.{ 0, 0, 0, 0 } } }, // COLOR_CLEAR_VALUE, BLEND_COLOR
                0x0C23 => return .{ .bools = &.{ true, true, true, true } }, // COLOR_WRITEMASK
                0x86A3 => return .{ .uint32 = .{ .values = &.{} } }, // COMPRESSED_TEXTURE_FORMATS
                else => {},
            }
            if (std.enums.fromInt(Cap, pname)) |cap| {
                return .{ .bool = self._enabled.contains(cap) };
            }
            if (limit(pname)) |value| {
                return .{ .int = value };
            }
            return initial(pname) orelse .{ .int = 0 };
        }

        pub fn enable(self: *Self, cap: u32) void {
            self._enabled.insert(std.enums.fromInt(Cap, cap) orelse return);
        }

        pub fn disable(self: *Self, cap: u32) void {
            self._enabled.remove(std.enums.fromInt(Cap, cap) orelse return);
        }

        pub fn isEnabled(self: *const Self, cap: u32) bool {
            return self._enabled.contains(std.enums.fromInt(Cap, cap) orelse return false);
        }

        pub fn checkFramebufferStatus(_: *const Self) u32 {
            return 0x8CD5; // FRAMEBUFFER_COMPLETE
        }

        /// isBuffer, isTexture, …: whether a `T` exists and isn't deleted. As
        /// in GL, most only exist once bound (see bind). Null is false; another
        /// type is a TypeError.
        pub fn isLive(comptime T: type) fn (*const Self, ?js.Value) anyerror!bool {
            return struct {
                fn isLive(_: *const Self, object: ?js.Value) !bool {
                    const value = try objectOf(T, object) orelse return false;
                    if (comptime existsOnceBound(T)) {
                        if (!value.hasPrivateFlag("webgl_bound")) {
                            return false;
                        }
                    }
                    return !value.hasPrivateFlag("webgl_deleted");
                }
            }.isLive;
        }

        /// bindBuffer, bindTexture, beginQuery, …: the `T` after `skip`
        /// leading arguments exists from now on. Null unbinds; another type
        /// is a TypeError.
        pub fn bind(comptime T: type, comptime skip: enum { none, one, two }) switch (skip) {
            .none => fn (*const Self, ?js.Value) anyerror!void,
            .one => fn (*const Self, u32, ?js.Value) anyerror!void,
            .two => fn (*const Self, u32, u32, ?js.Value) anyerror!void,
        } {
            const Bind = struct {
                fn mark(object: ?js.Value) !void {
                    const value = try objectOf(T, object) orelse return;
                    value.setPrivateFlag("webgl_bound");
                }
                fn none(_: *const Self, object: ?js.Value) !void {
                    return mark(object);
                }
                fn one(_: *const Self, _: u32, object: ?js.Value) !void {
                    return mark(object);
                }
                fn two(_: *const Self, _: u32, _: u32, object: ?js.Value) !void {
                    return mark(object);
                }
            };
            return @field(Bind, @tagName(skip));
        }

        fn existsOnceBound(comptime T: type) bool {
            return switch (T) {
                WebGLBuffer, WebGLFramebuffer, WebGLRenderbuffer, WebGLTexture, WebGLQuery, WebGLTransformFeedback, WebGLVertexArrayObject => true,
                else => false,
            };
        }

        /// deleteBuffer, deleteTexture, …: marks a `T` deleted. Null does
        /// nothing; another type is a TypeError.
        pub fn delete(comptime T: type) fn (*const Self, ?js.Value) anyerror!void {
            return struct {
                fn delete(_: *const Self, object: ?js.Value) !void {
                    const value = try objectOf(T, object) orelse return;
                    value.setPrivateFlag("webgl_deleted");
                }
            }.delete;
        }

        fn objectOf(comptime T: type, object: ?js.Value) !?js.Value {
            const value = object orelse return null;
            if (value.isNullOrUndefined()) {
                return null;
            }
            if (!value.instanceOf(T)) {
                return error.InvalidArgument;
            }
            return value;
        }

        pub fn zero(_: *const Self) i32 {
            return 0;
        }

        pub fn emptyString(_: *const Self) []const u8 {
            return "";
        }

        pub fn emptyList(_: *const Self) []const u32 {
            return &.{};
        }

        pub fn none(_: *const Self) ?bool {
            return null;
        }

        pub fn no(_: *const Self) bool {
            return false;
        }

        /// A deleted shader has no parameters: null
        pub fn getShaderParameter(_: *const Self, shader: js.Value, pname: u32) Value {
            if (shader.hasPrivateFlag("webgl_deleted")) {
                return .{ .null = null };
            }
            return switch (pname) {
                0x8B4F => blk: { // SHADER_TYPE
                    const s = shader.toZig(*WebGLShader) catch break :blk .{ .int = 0 };
                    break :blk .{ .int = s._shader_type };
                },
                0x8B81 => .{ .bool = true }, // COMPILE_STATUS
                0x8B80 => .{ .bool = false }, // DELETE_STATUS
                else => .{ .int = 0 },
            };
        }

        pub fn createShader(_: *const Self, shader_type: u32, exec: *const js.Execution) !js.NoIdentity(WebGLShader) {
            return .wrap(try exec._factory.create(WebGLShader{ ._shader_type = shader_type }));
        }

        pub fn createProgram(_: *const Self, exec: *const js.Execution) !js.NoIdentity(WebGLProgram) {
            return .wrap(try exec._factory.create(WebGLProgram{}));
        }

        pub fn shaderSource(_: *const Self, shader_val: ?js.Value, source: []const u8, exec: *const js.Execution) !void {
            const val = try objectOf(WebGLShader, shader_val) orelse return;
            const shader = try val.toZig(*WebGLShader);
            shader._source = try exec._factory._arena.dupe(u8, source);
        }

        pub fn getShaderSource(_: *const Self, shader_val: ?js.Value) !?[]const u8 {
            const val = try objectOf(WebGLShader, shader_val) orelse return null;
            if (val.hasPrivateFlag("webgl_deleted")) return null;
            const shader = try val.toZig(*WebGLShader);
            return shader._source;
        }

        pub fn attachShader(_: *const Self, program_val: ?js.Value, shader_val: ?js.Value) !void {
            const p_val = try objectOf(WebGLProgram, program_val) orelse return;
            const s_val = try objectOf(WebGLShader, shader_val) orelse return;
            const program = try p_val.toZig(*WebGLProgram);
            const shader = try s_val.toZig(*WebGLShader);
            for (program._shaders) |existing| {
                if (existing == shader) return;
            }
            if (shader._shader_type == 0x8B31) { // VERTEX_SHADER
                program._shaders[0] = shader;
            } else if (shader._shader_type == 0x8B30) { // FRAGMENT_SHADER
                program._shaders[1] = shader;
            } else if (program._shaders[0] == null) {
                program._shaders[0] = shader;
            } else {
                program._shaders[1] = shader;
            }
        }

        pub fn detachShader(_: *const Self, program_val: ?js.Value, shader_val: ?js.Value) !void {
            const p_val = try objectOf(WebGLProgram, program_val) orelse return;
            const s_val = try objectOf(WebGLShader, shader_val) orelse return;
            const program = try p_val.toZig(*WebGLProgram);
            const shader = try s_val.toZig(*WebGLShader);
            for (&program._shaders) |*slot| {
                if (slot.* == shader) slot.* = null;
            }
        }

        pub fn linkProgram(_: *const Self, program_val: ?js.Value, exec: *const js.Execution) !void {
            const p_val = try objectOf(WebGLProgram, program_val) orelse return;
            const program = try p_val.toZig(*WebGLProgram);
            program._uniforms = try extractProgramUniforms(exec.local_arena, exec._factory._arena, &program._shaders);
            program._linked = true;
        }

        /// Mirrors Chromium/ANGLE glGetUniformLocation: returns null unless
        /// `program` is a live linked WebGLProgram and `name` resolves to a
        /// uniform declared in the active (preprocessed) shader sources.
        pub fn getUniformLocation(_: *const Self, program_val: ?js.Value, name: []const u8) !?js.NoIdentity(WebGLUniformLocation) {
            const p_val = try objectOf(WebGLProgram, program_val) orelse return null;
            if (p_val.hasPrivateFlag("webgl_deleted")) return null;
            const program = try p_val.toZig(*WebGLProgram);
            if (!program._linked) return null;
            const lookup = parseUniformLookup(name) orelse return null;
            if (std.mem.startsWith(u8, lookup.base, "gl_")) return null;
            for (program._uniforms) |u| {
                if (std.mem.eql(u8, u.name, lookup.base)) {
                    if (lookup.indices_len > u.dims.len) return null;
                    for (lookup.indices[0..lookup.indices_len], u.dims[0..lookup.indices_len]) |idx, maybe_len| {
                        if (maybe_len) |len| {
                            if (idx >= len) return null;
                        }
                    }
                    return .fresh;
                }
            }
            return null;
        }

        /// A deleted program has no parameters: null
        pub fn getProgramParameter(_: *const Self, program: js.Value, pname: u32) Value {
            if (program.hasPrivateFlag("webgl_deleted")) {
                return .{ .null = null };
            }
            return switch (pname) {
                0x8B82, 0x8B83 => .{ .bool = true }, // LINK_STATUS, VALIDATE_STATUS
                0x8B80 => .{ .bool = false }, // DELETE_STATUS
                else => .{ .int = 0 },
            };
        }

        pub fn getShaderPrecisionFormat(_: *const Self) ShaderPrecisionFormat {
            return .{};
        }

        pub fn getVertexAttrib(_: *const Self, _: u32, pname: u32) Value {
            return switch (pname) {
                0x8626 => .{ .float32 = .{ .values = &.{ 0, 0, 0, 1 } } }, // CURRENT_VERTEX_ATTRIB
                else => .{ .int = 0 },
            };
        }

        pub fn getInternalformatParameter(_: *const Self, _: u32, _: u32, pname: u32) Value {
            return switch (pname) {
                0x80A9 => .{ .int32 = .{ .values = &.{4} } }, // SAMPLES
                else => .{ .null = null },
            };
        }

        pub fn getQueryParameter(_: *const Self, _: js.Value, pname: u32) Value {
            return switch (pname) {
                0x8867 => .{ .bool = true }, // QUERY_RESULT_AVAILABLE
                else => .{ .int = 0 },
            };
        }

        pub fn getSyncParameter(_: *const Self, _: js.Value, pname: u32) Value {
            return switch (pname) {
                0x9114 => .{ .int = 0x9119 }, // SYNC_STATUS: SIGNALED
                0x9112 => .{ .int = 0x9116 }, // OBJECT_TYPE: SYNC_FENCE
                0x9113 => .{ .int = 0x9117 }, // SYNC_CONDITION: SYNC_GPU_COMMANDS_COMPLETE
                else => .{ .int = 0 },
            };
        }

        pub fn clientWaitSync(_: *const Self) u32 {
            return 0x911A; // ALREADY_SIGNALED
        }

        pub fn create(comptime T: type) fn (*const Self) js.NoIdentity(T) {
            return struct {
                fn create(_: *const Self) js.NoIdentity(T) {
                    return .fresh;
                }
            }.create;
        }
    };
}

// ============================================================================
// Lightweight GLSL ES 1.00 / 3.00 preprocessor + uniform declaration scanner
// ============================================================================
// Used by linkProgram() / getUniformLocation() so no-op WebGL matches real
// Chromium/ANGLE semantics: querying a uniform not declared in the linked
// shaders (e.g. MapLibre's solid `line` shader queried for `u_dasharray_to`)
// returns null instead of a bogus WebGLUniformLocation.

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

const UniformLookup = struct {
    base: []const u8,
    indices: [8]u32 = undefined,
    indices_len: usize = 0,
};

/// Validates a getUniformLocation(program, name) query string and returns its
/// root uniform identifier plus any leading `[idx]` subscripts before `.field`
/// (e.g. "u_arr[1].x" -> base="u_arr", indices=[1]; "u_struct.arr[2]" -> base="u_struct", indices=[]).
fn parseUniformLookup(name: []const u8) ?UniformLookup {
    if (name.len == 0 or !isIdentStart(name[0])) return null;
    var i: usize = 1;
    while (i < name.len and isIdentChar(name[i])) : (i += 1) {}
    var result: UniformLookup = .{ .base = name[0..i] };
    var seen_field = false;

    while (i < name.len) {
        if (name[i] == '[') {
            i += 1;
            const digits_start = i;
            while (i < name.len and name[i] >= '0' and name[i] <= '9') : (i += 1) {}
            if (i == digits_start or i >= name.len or name[i] != ']') return null;
            if (!seen_field) {
                const idx = std.fmt.parseInt(u32, name[digits_start..i], 10) catch return null;
                if (result.indices_len >= result.indices.len) return null;
                result.indices[result.indices_len] = idx;
                result.indices_len += 1;
            }
            i += 1;
        } else if (name[i] == '.') {
            seen_field = true;
            i += 1;
            if (i >= name.len or !isIdentStart(name[i])) return null;
            i += 1;
            while (i < name.len and isIdentChar(name[i])) : (i += 1) {}
        } else {
            return null;
        }
    }
    return result;
}

/// Strips backslash line continuations and GLSL comments (`//` and `/* */`),
/// preserving line boundaries so `#` directives remain line-anchored.
fn stripCommentsAndContinuations(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(allocator, src.len);

    var i: usize = 0;
    while (i < src.len) {
        // Backslash-newline line continuation
        if (src[i] == '\\') {
            if (i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
                continue;
            }
            if (i + 2 < src.len and src[i + 1] == '\r' and src[i + 2] == '\n') {
                i += 3;
                continue;
            }
        }
        // Single-line comment
        if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        // Multi-line block comment
        if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            try out.append(allocator, ' ');
            while (i < src.len) {
                if (src[i] == '*' and i + 1 < src.len and src[i + 1] == '/') {
                    i += 2;
                    break;
                }
                if (src[i] == '\n') {
                    try out.append(allocator, '\n');
                }
                i += 1;
            }
            continue;
        }
        try out.append(allocator, src[i]);
        i += 1;
    }
    return out.items;
}

const MacroMap = std.StringHashMapUnmanaged([]const u8);

// What the conditions of one shader can take, so that a hostile one neither
// overflows the stack nor keeps the thread. Past it they're all false, and no
// macro changes.
const PpBudget = struct {
    // Operands read, bytes of the macros expanded for them, and lookups
    steps: u32 = 1 << 20,
    // Operands being read at once: parentheses, unary operators and macros
    // inside each other
    nesting: u8 = 0,
    exhausted: bool = false,

    const max_nesting = 128;

    fn spend(self: *PpBudget, steps: usize) void {
        if (steps > self.steps) {
            self.exhausted = true;
            return;
        }
        self.steps -= @intCast(steps);
    }

    // Before each use of the table: it may go through all of it, for names
    // chosen to share a place or once #undef left its marks there
    fn mayLookUp(self: *PpBudget, macros: *const MacroMap) bool {
        self.spend(1 + macros.capacity() / 64);
        return self.exhausted == false;
    }
};

const PpExprParser = struct {
    src: []const u8,
    pos: usize = 0,
    macros: *const MacroMap,
    budget: *PpBudget,
    depth: u8 = 0,

    fn skipWs(self: *PpExprParser) void {
        while (self.pos < self.src.len and (self.src[self.pos] == ' ' or self.src[self.pos] == '\t' or self.src[self.pos] == '\r')) {
            self.pos += 1;
        }
    }

    fn peek(self: *PpExprParser) ?u8 {
        self.skipWs();
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn eat(self: *PpExprParser, lit: []const u8) bool {
        self.skipWs();
        if (self.pos + lit.len > self.src.len) return false;
        if (std.mem.eql(u8, self.src[self.pos..][0..lit.len], lit)) {
            self.pos += lit.len;
            return true;
        }
        return false;
    }

    fn readIdent(self: *PpExprParser) ?[]const u8 {
        self.skipWs();
        if (self.pos >= self.src.len or !isIdentStart(self.src[self.pos])) return null;
        const start = self.pos;
        self.pos += 1;
        while (self.pos < self.src.len and isIdentChar(self.src[self.pos])) : (self.pos += 1) {}
        return self.src[start..self.pos];
    }

    fn eval(self: *PpExprParser) i64 {
        const v = self.parseOr();
        return if (self.budget.exhausted) 0 else v;
    }

    fn parseOr(self: *PpExprParser) i64 {
        var v = self.parseAnd();
        while (self.eat("||")) {
            const r = self.parseAnd();
            v = if (v != 0 or r != 0) 1 else 0;
        }
        return v;
    }

    fn parseAnd(self: *PpExprParser) i64 {
        var v = self.parseBitOr();
        while (self.eat("&&")) {
            const r = self.parseBitOr();
            v = if (v != 0 and r != 0) 1 else 0;
        }
        return v;
    }

    fn parseBitOr(self: *PpExprParser) i64 {
        var v = self.parseBitXor();
        while (true) {
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == '|' and (self.pos + 1 >= self.src.len or self.src[self.pos + 1] != '|')) {
                self.pos += 1;
                v |= self.parseBitXor();
            } else break;
        }
        return v;
    }

    fn parseBitXor(self: *PpExprParser) i64 {
        var v = self.parseBitAnd();
        while (self.eat("^")) {
            v ^= self.parseBitAnd();
        }
        return v;
    }

    fn parseBitAnd(self: *PpExprParser) i64 {
        var v = self.parseEq();
        while (true) {
            self.skipWs();
            if (self.pos < self.src.len and self.src[self.pos] == '&' and (self.pos + 1 >= self.src.len or self.src[self.pos + 1] != '&')) {
                self.pos += 1;
                v &= self.parseEq();
            } else break;
        }
        return v;
    }

    fn parseEq(self: *PpExprParser) i64 {
        var v = self.parseRel();
        while (true) {
            if (self.eat("==")) {
                v = if (v == self.parseRel()) 1 else 0;
            } else if (self.eat("!=")) {
                v = if (v != self.parseRel()) 1 else 0;
            } else break;
        }
        return v;
    }

    fn parseRel(self: *PpExprParser) i64 {
        var v = self.parseShift();
        while (true) {
            if (self.eat("<=")) {
                v = if (v <= self.parseShift()) 1 else 0;
            } else if (self.eat(">=")) {
                v = if (v >= self.parseShift()) 1 else 0;
            } else if (self.peekOpNotDouble('<')) {
                self.pos += 1;
                v = if (v < self.parseShift()) 1 else 0;
            } else if (self.peekOpNotDouble('>')) {
                self.pos += 1;
                v = if (v > self.parseShift()) 1 else 0;
            } else break;
        }
        return v;
    }

    fn peekOpNotDouble(self: *PpExprParser, ch: u8) bool {
        self.skipWs();
        return self.pos < self.src.len and self.src[self.pos] == ch and (self.pos + 1 >= self.src.len or self.src[self.pos + 1] != ch);
    }

    fn parseShift(self: *PpExprParser) i64 {
        var v = self.parseAdd();
        while (true) {
            if (self.eat("<<")) {
                const r = self.parseAdd();
                v = if (r < 0 or r >= 64) 0 else @as(i64, @bitCast(@as(u64, @bitCast(v)) << @intCast(r)));
            } else if (self.eat(">>")) {
                const r = self.parseAdd();
                v = if (r < 0) 0 else if (r >= 64) (if (v < 0) -1 else 0) else v >> @intCast(r);
            } else break;
        }
        return v;
    }

    fn parseAdd(self: *PpExprParser) i64 {
        var v = self.parseMul();
        while (true) {
            if (self.eat("+")) {
                v +%= self.parseMul();
            } else if (self.eat("-")) {
                v -%= self.parseMul();
            } else break;
        }
        return v;
    }

    fn parseMul(self: *PpExprParser) i64 {
        var v = self.parseUnary();
        while (true) {
            if (self.eat("*")) {
                v *%= self.parseUnary();
            } else if (self.eat("/")) {
                const r = self.parseUnary();
                v = if (r == 0) 0 else if (r == -1) -%v else @divTrunc(v, r);
            } else if (self.eat("%")) {
                const r = self.parseUnary();
                v = if (r == 0 or r == -1) 0 else @rem(v, r);
            } else break;
        }
        return v;
    }

    fn parseUnary(self: *PpExprParser) i64 {
        const budget = self.budget;
        budget.spend(1);
        if (budget.nesting == PpBudget.max_nesting) {
            budget.exhausted = true;
        }
        if (budget.exhausted) {
            // Every loop over the operators ends there
            self.pos = self.src.len;
            return 0;
        }
        budget.nesting += 1;
        defer budget.nesting -= 1;

        if (self.eat("!")) return if (self.parseUnary() == 0) 1 else 0;
        if (self.eat("~")) return ~self.parseUnary();
        if (self.eat("+")) return self.parseUnary();
        if (self.eat("-")) return -%self.parseUnary();
        return self.parsePrimary();
    }

    fn parsePrimary(self: *PpExprParser) i64 {
        if (self.eat("(")) {
            const v = self.parseOr();
            _ = self.eat(")");
            return v;
        }
        if (self.readIdent()) |ident| {
            if (std.mem.eql(u8, ident, "defined")) {
                const has_paren = self.eat("(");
                const macro_name = self.readIdent() orelse return 0;
                if (has_paren) _ = self.eat(")");
                return if (self.budget.mayLookUp(self.macros) and self.macros.contains(macro_name)) 1 else 0;
            }
            if (self.depth < 8 and self.budget.mayLookUp(self.macros)) {
                if (self.macros.get(ident)) |body| {
                    if (body.len == 0) return 0;
                    self.budget.spend(body.len);
                    var sub: PpExprParser = .{ .src = body, .macros = self.macros, .budget = self.budget, .depth = self.depth + 1 };
                    return sub.eval();
                }
            }
            return 0;
        }
        self.skipWs();
        if (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') {
            const start = self.pos;
            while (self.pos < self.src.len and (isIdentChar(self.src[self.pos]))) : (self.pos += 1) {}
            var num_slice = self.src[start..self.pos];
            // Strip integer suffixes like u/U/l/L
            while (num_slice.len > 0 and (num_slice[num_slice.len - 1] == 'u' or num_slice[num_slice.len - 1] == 'U' or num_slice[num_slice.len - 1] == 'l' or num_slice[num_slice.len - 1] == 'L')) {
                num_slice = num_slice[0 .. num_slice.len - 1];
            }
            return std.fmt.parseInt(i64, num_slice, 0) catch 0;
        }
        return 0;
    }
};

fn expandMacrosInLine(
    allocator: std.mem.Allocator,
    line: []const u8,
    macros: *const MacroMap,
    budget: *PpBudget,
    out: *std.ArrayList(u8),
    depth: u8,
    expanding: []const []const u8,
) !void {
    if (macros.count() == 0 or depth >= 8 or budget.exhausted) {
        try out.appendSlice(allocator, line);
        return;
    }
    var i: usize = 0;
    while (i < line.len) {
        if (isIdentStart(line[i])) {
            const start = i;
            i += 1;
            while (i < line.len and isIdentChar(line[i])) : (i += 1) {}
            const ident = line[start..i];
            const already_expanding = for (expanding) |e| {
                if (std.mem.eql(u8, e, ident)) break true;
            } else false;
            if (!already_expanding and budget.mayLookUp(macros)) {
                if (macros.get(ident)) |body| {
                    if (body.len > 0) {
                        budget.spend(body.len);
                        if (!budget.exhausted) {
                            var next_exp: [8][]const u8 = undefined;
                            @memcpy(next_exp[0..expanding.len], expanding);
                            next_exp[expanding.len] = ident;
                            try expandMacrosInLine(allocator, body, macros, budget, out, depth + 1, next_exp[0 .. expanding.len + 1]);
                            continue;
                        }
                    }
                }
            }
            try out.appendSlice(allocator, ident);
        } else {
            try out.append(allocator, line[i]);
            i += 1;
        }
    }
}

fn preprocessGlsl(allocator: std.mem.Allocator, raw_src: []const u8) ![]u8 {
    const clean = try stripCommentsAndContinuations(allocator, raw_src);

    var macros: MacroMap = .empty;
    try macros.put(allocator, "GL_ES", "1");
    try macros.put(allocator, "GL_FRAGMENT_PRECISION_HIGH", "1");
    try macros.put(allocator, "__VERSION__", "100");
    var budget: PpBudget = .{};

    const CondFrame = struct {
        parent_active: bool,
        branch_taken: bool,
        active: bool,
        seen_else: bool = false,
    };
    var conds: std.ArrayList(CondFrame) = .empty;
    var active_out: std.ArrayList(u8) = .empty;
    try active_out.ensureTotalCapacity(allocator, clean.len);

    var lines = std.mem.splitScalar(u8, clean, '\n');
    while (lines.next()) |line| {
        const cur_active = if (conds.items.len == 0) true else conds.items[conds.items.len - 1].active;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0 and trimmed[0] == '#') {
            const after_hash = std.mem.trimStart(u8, trimmed[1..], " \t");
            var kw_end: usize = 0;
            while (kw_end < after_hash.len and isIdentChar(after_hash[kw_end])) : (kw_end += 1) {}
            const kw = after_hash[0..kw_end];
            const rest = std.mem.trim(u8, after_hash[kw_end..], " \t\r");

            if (std.mem.eql(u8, kw, "ifdef")) {
                var p: PpExprParser = .{ .src = rest, .macros = &macros, .budget = &budget };
                const name = p.readIdent() orelse "";
                const take = cur_active and name.len > 0 and budget.mayLookUp(&macros) and macros.contains(name);
                try conds.append(allocator, .{ .parent_active = cur_active, .branch_taken = take, .active = take });
            } else if (std.mem.eql(u8, kw, "ifndef")) {
                var p: PpExprParser = .{ .src = rest, .macros = &macros, .budget = &budget };
                const name = p.readIdent() orelse "";
                const take = cur_active and (name.len == 0 or (budget.mayLookUp(&macros) and !macros.contains(name)));
                try conds.append(allocator, .{ .parent_active = cur_active, .branch_taken = take, .active = take });
            } else if (std.mem.eql(u8, kw, "if")) {
                const take = if (!cur_active) false else blk: {
                    var p: PpExprParser = .{ .src = rest, .macros = &macros, .budget = &budget };
                    break :blk p.eval() != 0;
                };
                try conds.append(allocator, .{ .parent_active = cur_active, .branch_taken = take, .active = take });
            } else if (std.mem.eql(u8, kw, "elif")) {
                if (conds.items.len > 0) {
                    const top = &conds.items[conds.items.len - 1];
                    if (!top.seen_else and top.parent_active and !top.branch_taken) {
                        var p: PpExprParser = .{ .src = rest, .macros = &macros, .budget = &budget };
                        const take = p.eval() != 0;
                        top.active = take;
                        top.branch_taken = take;
                    } else {
                        top.active = false;
                    }
                }
            } else if (std.mem.eql(u8, kw, "else")) {
                if (conds.items.len > 0) {
                    const top = &conds.items[conds.items.len - 1];
                    if (!top.seen_else) {
                        top.seen_else = true;
                        top.active = top.parent_active and !top.branch_taken;
                        top.branch_taken = true;
                    } else {
                        top.active = false;
                    }
                }
            } else if (std.mem.eql(u8, kw, "endif")) {
                if (conds.items.len > 0) _ = conds.pop();
            } else if (std.mem.eql(u8, kw, "define")) {
                if (cur_active) {
                    var name_end: usize = 0;
                    if (rest.len > 0 and isIdentStart(rest[0])) {
                        name_end = 1;
                        while (name_end < rest.len and isIdentChar(rest[name_end])) : (name_end += 1) {}
                        const name = rest[0..name_end];
                        // Function-like macro `#define FOO(x) ...` has '(' immediately after name.
                        const body = if (name_end < rest.len and rest[name_end] == '(')
                            ""
                        else
                            std.mem.trim(u8, rest[name_end..], " \t\r");
                        if (budget.mayLookUp(&macros)) try macros.put(allocator, name, body);
                    }
                }
            } else if (std.mem.eql(u8, kw, "version")) {
                if (cur_active) {
                    var ver_end: usize = 0;
                    while (ver_end < rest.len and rest[ver_end] >= '0' and rest[ver_end] <= '9') : (ver_end += 1) {}
                    if (ver_end > 0 and budget.mayLookUp(&macros)) {
                        try macros.put(allocator, "__VERSION__", rest[0..ver_end]);
                    }
                }
            } else if (std.mem.eql(u8, kw, "undef")) {
                if (cur_active) {
                    var p: PpExprParser = .{ .src = rest, .macros = &macros, .budget = &budget };
                    if (p.readIdent()) |name| {
                        if (budget.mayLookUp(&macros)) _ = macros.remove(name);
                    }
                }
            }
            continue;
        }
        if (cur_active) {
            try expandMacrosInLine(allocator, line, &macros, &budget, &active_out, 0, &.{});
            try active_out.append(allocator, '\n');
        }
    }
    return active_out.items;
}

const GlslTok = struct {
    kind: enum { ident, punct, other },
    text: []const u8,
};

const GlslScanner = struct {
    src: []const u8,
    pos: usize = 0,

    fn next(self: *GlslScanner) ?GlslTok {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
                continue;
            }
            if (isIdentStart(c)) {
                const start = self.pos;
                self.pos += 1;
                while (self.pos < self.src.len and isIdentChar(self.src[self.pos])) : (self.pos += 1) {}
                return .{ .kind = .ident, .text = self.src[start..self.pos] };
            }
            const start = self.pos;
            self.pos += 1;
            const kind: @FieldType(GlslTok, "kind") = switch (c) {
                ';', ',', '{', '}', '(', ')', '[', ']', '=' => .punct,
                else => .other,
            };
            return .{ .kind = kind, .text = self.src[start..self.pos] };
        }
        return null;
    }

    fn peek(self: *GlslScanner) ?GlslTok {
        const saved = self.pos;
        const tok = self.next();
        self.pos = saved;
        return tok;
    }

    fn skipBalanced(self: *GlslScanner, open: u8, close: u8) void {
        var depth: u32 = 1;
        while (self.next()) |tok| {
            if (tok.kind == .punct and tok.text.len == 1) {
                if (tok.text[0] == open) {
                    depth += 1;
                } else if (tok.text[0] == close) {
                    depth -= 1;
                    if (depth == 0) return;
                }
            }
        }
    }
};

fn isUniformQualifier(ident: []const u8) bool {
    const qualifiers = std.StaticStringMap(void).initComptime(.{
        .{ "lowp", {} },
        .{ "mediump", {} },
        .{ "highp", {} },
        .{ "invariant", {} },
        .{ "centroid", {} },
        .{ "flat", {} },
        .{ "smooth", {} },
        .{ "readonly", {} },
        .{ "writeonly", {} },
        .{ "coherent", {} },
        .{ "volatile", {} },
        .{ "restrict", {} },
        .{ "precise", {} },
    });
    return qualifiers.has(ident);
}

fn readBracketDim(scanner: *GlslScanner) ?u32 {
    const start = scanner.pos;
    scanner.skipBalanced('[', ']');
    const end = if (scanner.pos > start and scanner.src[scanner.pos - 1] == ']')
        scanner.pos - 1
    else
        scanner.pos;
    const expr = std.mem.trim(u8, scanner.src[start..end], " \t\r\n");
    if (expr.len == 0) return null;
    // Reject expressions referencing identifiers (e.g. `const int N = 4;`)
    // since their value isn't tracked here — returning null marks the bound
    // as dynamically unknown rather than mis-evaluating an identifier to 0.
    var i: usize = 0;
    while (i < expr.len) : (i += 1) {
        if (isIdentStart(expr[i])) {
            // Allow hex prefix 0x / integer suffix u/U/l/L only when preceded by a digit
            if (i > 0 and (expr[i - 1] >= '0' and expr[i - 1] <= '9')) continue;
            return null;
        }
    }
    const empty_macros: MacroMap = .empty;
    var budget: PpBudget = .{};
    var parser: PpExprParser = .{ .src = expr, .macros = &empty_macros, .budget = &budget };
    const val = parser.eval();
    if (budget.exhausted or val <= 0 or val > std.math.maxInt(u32)) return null;
    return @intCast(val);
}

fn scanUniformDecls(allocator: std.mem.Allocator, preprocessed: []const u8, decls: *std.ArrayList(UniformDecl)) !void {
    var scanner: GlslScanner = .{ .src = preprocessed };
    var brace_depth: u32 = 0;
    var paren_depth: u32 = 0;

    while (scanner.next()) |tok| {
        if (tok.kind == .punct and tok.text.len == 1) {
            switch (tok.text[0]) {
                '{' => brace_depth += 1,
                '}' => brace_depth -|= 1,
                '(' => paren_depth += 1,
                ')' => paren_depth -|= 1,
                else => {},
            }
            continue;
        }
        if (brace_depth != 0 or paren_depth != 0) continue;
        if (tok.kind != .ident or !std.mem.eql(u8, tok.text, "uniform")) continue;

        // Skip qualifiers (layout(...), precision, memory qualifiers) until the type.
        const type_tok: GlslTok = while (scanner.next()) |t| {
            if (t.kind == .ident and std.mem.eql(u8, t.text, "layout")) {
                if (scanner.peek()) |p| {
                    if (p.kind == .punct and p.text[0] == '(') {
                        _ = scanner.next();
                        scanner.skipBalanced('(', ')');
                    }
                }
                continue;
            }
            if (t.kind == .ident and isUniformQualifier(t.text)) continue;
            break t;
        } else break;

        if (type_tok.kind != .ident) {
            // Malformed or unexpected token; resync to ';'
            if (type_tok.kind == .punct and type_tok.text[0] == '{') brace_depth += 1;
            continue;
        }

        if (std.mem.eql(u8, type_tok.text, "struct")) {
            // Inline struct uniform: `uniform struct [Tag] { ... } name1, name2;`
            if (scanner.peek()) |p| {
                if (p.kind == .ident) _ = scanner.next();
            }
            if (scanner.peek()) |p| {
                if (p.kind == .punct and p.text[0] == '{') {
                    _ = scanner.next();
                    scanner.skipBalanced('{', '}');
                }
            }
        } else if (scanner.peek()) |p| {
            // Uniform interface block (`uniform BlockName { ... } [inst];`) — not
            // addressable by getUniformLocation per WebGL 2.0 / GLSL ES 3.00 spec.
            if (p.kind == .punct and p.text[0] == '{') {
                _ = scanner.next();
                scanner.skipBalanced('{', '}');
                while (scanner.next()) |t| {
                    if (t.kind == .punct and t.text[0] == ';') break;
                }
                continue;
            }
        }

        // GLSL ES 3.00 allows array dimensions on the type specifier:
        // `uniform vec4[2] u_arr;` or `uniform vec4[2][3] u_mat;`
        var type_dims: std.ArrayList(?u32) = .empty;
        while (scanner.peek()) |p| {
            if (p.kind == .punct and p.text[0] == '[') {
                _ = scanner.next();
                try type_dims.append(allocator, readBracketDim(&scanner));
            } else break;
        }

        // Parse comma-separated declarators up to ';'
        while (scanner.next()) |d| {
            if (d.kind == .punct and d.text[0] == ';') break;
            if (d.kind == .ident) {
                var decl_dims: std.ArrayList(?u32) = .empty;
                while (scanner.peek()) |p| {
                    if (p.kind == .punct and p.text[0] == '[') {
                        _ = scanner.next();
                        try decl_dims.append(allocator, readBracketDim(&scanner));
                    } else break;
                }
                // Per GLSL ES 3.00 §4.1.9, `vec4[3] a[2]` has outer dim 2, inner dim 3.
                const total_dims = decl_dims.items.len + type_dims.items.len;
                const combined: []const ?u32 = if (total_dims == 0) &.{} else blk: {
                    const slice = try allocator.alloc(?u32, total_dims);
                    @memcpy(slice[0..decl_dims.items.len], decl_dims.items);
                    @memcpy(slice[decl_dims.items.len..], type_dims.items);
                    break :blk slice;
                };
                try decls.append(allocator, .{ .name = d.text, .dims = combined });
            }
            // Skip any remaining array dimensions or initializers `= ...` until ',' or ';'
            var nested: u32 = 0;
            var ended_stmt = false;
            while (scanner.next()) |t| {
                if (t.kind == .punct and t.text.len == 1) {
                    switch (t.text[0]) {
                        '(', '[', '{' => nested += 1,
                        ')', ']', '}' => nested -|= 1,
                        ',' => if (nested == 0) break,
                        ';' => if (nested == 0) {
                            ended_stmt = true;
                            break;
                        },
                        else => {},
                    }
                }
            } else break;
            if (ended_stmt) break;
        }
    }
}

fn extractProgramUniforms(
    scratch: std.mem.Allocator,
    persist: std.mem.Allocator,
    shaders: *const [2]?*WebGLShader,
) ![]const UniformDecl {
    var decls: std.ArrayList(UniformDecl) = .empty;
    for (shaders.*) |maybe_shader| {
        const shader = maybe_shader orelse continue;
        if (shader._source.len == 0) continue;
        const preprocessed = try preprocessGlsl(scratch, shader._source);
        try scanUniformDecls(scratch, preprocessed, &decls);
    }

    // Both shaders can declare the same uniform.
    std.mem.sort(UniformDecl, decls.items, {}, struct {
        fn isBefore(_: void, a: UniformDecl, b: UniformDecl) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.isBefore);
    var out: std.ArrayList(UniformDecl) = .empty;
    for (decls.items) |decl| {
        if (out.items.len == 0 or !std.mem.eql(u8, decl.name, out.items[out.items.len - 1].name)) {
            const dims: []const ?u32 = if (decl.dims.len == 0) &.{} else try persist.dupe(?u32, decl.dims);
            try out.append(persist, .{
                .name = try persist.dupe(u8, decl.name),
                .dims = dims,
            });
        }
    }
    return out.items;
}

const testing = @import("../../../testing.zig");
test "WebApi: WebGL" {
    try testing.htmlRunner("canvas/webgl.html", .{ .experimental_features = .{ .webgl = true } });
}

test "WebApi: WebGL GLSL uniform extraction matches Chromium/ANGLE active-uniform filtering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // MapLibre-style solid `line` shader: HAS_UNIFORM_u_dasharray_to is #defined
    // in the preamble, but only `lineSDF` declares `uniform vec4 u_dasharray_to`.
    var vs = WebGLShader{
        ._shader_type = 0x8B31,
        ._source =
        \\#version 300 es
        \\#define HAS_UNIFORM_u_color
        \\#define HAS_UNIFORM_u_dasharray_to
        \\#define HAS_UNIFORM_u_dasharray_from
        \\#ifdef GL_ES
        \\precision mediump float;
        \\#endif
        \\/* uniform float u_commented_out; */
        \\// uniform vec4 u_line_comment;
        \\layout(std140) uniform CameraBlock { mat4 view; } cam;
        \\uniform mat4 u_projection_matrix;
        \\#ifdef HAS_UNIFORM_u_color
        \\uniform highp vec4 u_color;
        \\#else
        \\in vec4 a_color;
        \\#endif
        \\#ifdef TERRAIN3D
        \\uniform sampler2D u_terrain;
        \\#endif
        \\uniform lowp float u_a, u_arr[4];
        \\uniform struct Light { vec3 pos; } u_light;
        \\void main() { gl_Position = u_projection_matrix * vec4(1.0); }
        ,
    };
    var fs = WebGLShader{
        ._shader_type = 0x8B30,
        ._source =
        \\#version 300 es
        \\#define MODE 2
        \\#if MODE == 1
        \\uniform float u_mode1;
        \\#elif MODE == 2 && !defined(DISABLED)
        \\uniform lowp float u_opacity;
        \\#endif
        \\void main() {}
        ,
    };
    const shaders = [2]?*WebGLShader{ &vs, &fs };
    const uniforms = try extractProgramUniforms(alloc, alloc, &shaders);

    const has = struct {
        fn check(list: []const UniformDecl, name: []const u8) bool {
            for (list) |item| {
                if (std.mem.eql(u8, item.name, name)) return true;
            }
            return false;
        }
    }.check;

    try std.testing.expect(has(uniforms, "u_projection_matrix"));
    try std.testing.expect(has(uniforms, "u_color"));
    try std.testing.expect(has(uniforms, "u_a"));
    try std.testing.expect(has(uniforms, "u_arr"));
    try std.testing.expect(has(uniforms, "u_light"));
    try std.testing.expect(has(uniforms, "u_opacity"));

    // Must NOT include undeclared, commented, #ifdef-skipped, or UBO uniforms
    try std.testing.expect(!has(uniforms, "u_dasharray_to"));
    try std.testing.expect(!has(uniforms, "u_dasharray_from"));
    try std.testing.expect(!has(uniforms, "u_commented_out"));
    try std.testing.expect(!has(uniforms, "u_line_comment"));
    try std.testing.expect(!has(uniforms, "u_terrain"));
    try std.testing.expect(!has(uniforms, "u_mode1"));
    try std.testing.expect(!has(uniforms, "CameraBlock"));
    try std.testing.expect(!has(uniforms, "cam"));
    try std.testing.expect(!has(uniforms, "view"));

    // Uniform lookup syntax parsing
    try std.testing.expectEqualStrings("u_arr", parseUniformLookup("u_arr[0]").?.base);
    try std.testing.expectEqual(@as(usize, 1), parseUniformLookup("u_arr[0]").?.indices_len);
    try std.testing.expectEqual(@as(u32, 0), parseUniformLookup("u_arr[0]").?.indices[0]);
    try std.testing.expectEqualStrings("u_light", parseUniformLookup("u_light.pos").?.base);
    try std.testing.expectEqual(@as(usize, 0), parseUniformLookup("u_light.pos").?.indices_len);
    try std.testing.expectEqualStrings("u_lights", parseUniformLookup("u_lights[2].pos").?.base);
    try std.testing.expectEqual(@as(usize, 1), parseUniformLookup("u_lights[2].pos").?.indices_len);
    try std.testing.expectEqual(@as(u32, 2), parseUniformLookup("u_lights[2].pos").?.indices[0]);
    try std.testing.expectEqual(@as(?UniformLookup, null), parseUniformLookup(""));
    try std.testing.expectEqual(@as(?UniformLookup, null), parseUniformLookup("u_arr[]"));
    try std.testing.expectEqual(@as(?UniformLookup, null), parseUniformLookup("u_foo "));
}

test "WebApi: WebGL GLSL ES 3.00 array-on-type, macros, __VERSION__, and shifts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var vs: WebGLShader = .{
        ._shader_type = 0x8B31,
        ._source =
        \\#version 300 es
        \\#define U_TYPE vec4
        \\#define U_DECL uniform float u_from_macro;
        \\#define FLAG (1 << 3)
        \\#if __VERSION__ >= 300
        \\uniform vec4[2] u_arr_type;
        \\uniform U_TYPE u_macro_type;
        \\U_DECL
        \\#endif
        \\#if (FLAG >> 2) == 2 && (1 << 4) == 16
        \\uniform int u_shift_ok;
        \\#else
        \\uniform int u_shift_bad;
        \\#endif
        \\void main() {}
        ,
    };
    const uniforms = try extractProgramUniforms(allocator, allocator, &.{ &vs, null });
    const has = struct {
        fn has(list: []const UniformDecl, target: []const u8) bool {
            for (list) |item| if (std.mem.eql(u8, item.name, target)) return true;
            return false;
        }
    }.has;

    try std.testing.expect(has(uniforms, "u_arr_type"));
    try std.testing.expect(has(uniforms, "u_macro_type"));
    try std.testing.expect(has(uniforms, "u_from_macro"));
    try std.testing.expect(has(uniforms, "u_shift_ok"));
    try std.testing.expect(!has(uniforms, "u_shift_bad"));

    // Verify GLSL ES 3.00 §4.1.9 combined dims (decl_dims ++ type_dims)
    var vs2: WebGLShader = .{
        ._shader_type = 0x8B31,
        ._source =
        \\#version 300 es
        \\uniform vec4[3] u_mat[2];
        \\uniform float u_scalar;
        \\void main() {}
        ,
    };
    const u_mat = try extractProgramUniforms(allocator, allocator, &.{ &vs2, null });
    try std.testing.expectEqual(@as(usize, 2), u_mat.len);
    try std.testing.expectEqualStrings("u_mat", u_mat[0].name);
    try std.testing.expectEqualSlices(?u32, &.{ 2, 3 }, u_mat[0].dims);
    try std.testing.expectEqualStrings("u_scalar", u_mat[1].name);
    try std.testing.expectEqual(@as(usize, 0), u_mat[1].dims.len);
}

test "WebApi: WebGL GLSL conditions of a hostile shader are bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const expectTaken = struct {
        fn expectTaken(a: std.mem.Allocator, expected: bool, defines: []const u8, condition: []const u8) !void {
            const source = try std.mem.concat(a, u8, &.{ defines, "\n#if ", condition, "\ntaken\n#endif\n" });
            try testing.expectEqual(if (expected) "taken" else "", std.mem.trim(u8, try preprocessGlsl(a, source), "\n"));
        }
    }.expectTaken;
    const repeated = struct {
        fn repeated(a: std.mem.Allocator, text: []const u8, times: usize) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (0..times) |_| {
                try out.appendSlice(a, text);
            }
            return out.items;
        }
    }.repeated;

    // Nested deeper than any shader's own ones
    for ([_][]const u8{ "(", "!", "~", "-", "+" }) |nested| {
        const deep = try repeated(allocator, nested, 1_000_000);
        try expectTaken(allocator, false, "", try std.mem.concat(allocator, u8, &.{ deep, "1" }));
    }
    const open, const close = .{ try repeated(allocator, "(", 50), try repeated(allocator, ")", 50) };
    try expectTaken(allocator, true, "", try std.mem.concat(allocator, u8, &.{ open, "1", close }));
    // A long one isn't a deep one
    try expectTaken(allocator, true, "", try std.mem.concat(allocator, u8, &.{ try repeated(allocator, "0 || ", 5000), "1" }));

    // Each macro is the one before it, many times
    var bomb: std.ArrayList(u8) = .empty;
    try bomb.appendSlice(allocator, "#define A0 1\n");
    for (1..8) |i| {
        const term = try std.fmt.allocPrint(allocator, " + A{d}", .{i - 1});
        try bomb.print(allocator, "#define A{d} 0{s}\n", .{ i, try repeated(allocator, term, 100) });
    }
    try expectTaken(allocator, false, bomb.items, "A7");
    try expectTaken(allocator, true, bomb.items, "A1 == 100");
    try expectTaken(allocator, false, "#define A A + A + A + A\n", "A");

    // More lookups than their table's size allows
    for ([_]struct { usize, bool }{ .{ 200, true }, .{ 20_000, false } }) |churn| {
        const count, const expected = churn;
        var defines: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ "define", "undef" }) |directive| {
            for (0..count) |i| {
                try defines.print(allocator, "#{s} a{d}\n", .{ directive, i });
            }
        }
        try expectTaken(allocator, expected, defines.items, "!defined(a0)");
    }

    // The one quotient an i64 has no room for
    try expectTaken(allocator, true, "", "(-9223372036854775807 - 1) / -1 != 0");
    try expectTaken(allocator, true, "", "(-9223372036854775807 - 1) % -1 == 0");
    try expectTaken(allocator, true, "", "-7 / -1 == 7 && 7 / 2 == 3 && 7 % 4 == 3 && 1 / 0 == 0");
}

test "WebApi: WebGL names each uniform once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var vs: WebGLShader = .{ ._shader_type = 0x8B31, ._source = "uniform float b, a; uniform float a;" };
    var fs: WebGLShader = .{ ._shader_type = 0x8B30, ._source = "uniform float ab; uniform float b;" };
    const uniforms = try extractProgramUniforms(arena.allocator(), arena.allocator(), &.{ &vs, &fs });
    try testing.expectEqual(3, uniforms.len);
    for ([_][]const u8{ "a", "ab", "b" }, uniforms) |expected, decl| {
        try testing.expectEqual(expected, decl.name);
    }
}

test "WebApi: WebGL disabled" {
    try testing.htmlRunner("canvas/webgl_disabled.html", .{ .experimental_features = .{ .webgl = false } });
}
