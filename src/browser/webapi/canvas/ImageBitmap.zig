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

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Page = @import("../../Page.zig");
const PageGroup = @import("../../PageGroup.zig");
const image_dimensions = @import("../../image_dimensions.zig");

const Blob = @import("../Blob.zig");
const ImageData = @import("../ImageData.zig");
const Canvas = @import("../element/html/Canvas.zig");
const Image = @import("../element/html/Image.zig");
const VideoFrame = @import("../webcodecs/VideoFrame.zig");
const OffscreenCanvas = @import("OffscreenCanvas.zig");

const Execution = js.Execution;

/// https://html.spec.whatwg.org/multipage/imagebitmap-and-animations.html#imagebitmap
const ImageBitmap = @This();

_rc: lp.RC = .{},
_width: u32,
_height: u32,
_closed: bool = false,

pub fn init(width: u32, height: u32, exec: *const Execution) !*ImageBitmap {
    return exec._factory.create(ImageBitmap{
        ._width = width,
        ._height = height,
    });
}

pub fn deinit(self: *ImageBitmap, group: *PageGroup) void {
    group.factory.destroy(self);
}

pub fn acquireRef(self: *ImageBitmap) void {
    self._rc.acquire();
}

pub fn releaseRef(self: *ImageBitmap, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn close(self: *ImageBitmap) void {
    self._closed = true;
    self._width = 0;
    self._height = 0;
}

pub fn structuredSerialize(self: *const ImageBitmap, writer: *js.StructuredWriter) !void {
    if (self._closed) return error.DataClone;
    writer.writeUint32(self._width);
    writer.writeUint32(self._height);
}

pub fn structuredDeserialize(reader: *js.StructuredReader, page: *Page) !*ImageBitmap {
    const width = try reader.readUint32();
    const height = try reader.readUint32();
    return page.factory.create(ImageBitmap{
        ._width = width,
        ._height = height,
    });
}

const Options = struct {
    colorSpaceConversion: []const u8 = "default",
    imageOrientation: []const u8 = "from-image",
    premultiplyAlpha: []const u8 = "default",
    resizeHeight: ?js.EnforceRange(u32) = null,
    resizeQuality: []const u8 = "low",
    resizeWidth: ?js.EnforceRange(u32) = null,
};

const Source = union(enum) {
    blob: *Blob,
    image_data: *ImageData,
    canvas: *Canvas,
    offscreen_canvas: *OffscreenCanvas,
    image: *Image,
    image_bitmap: *ImageBitmap,
    video_frame: *VideoFrame,

    fn fromJs(val: js.Value) !Source {
        if (val.toZig(*Blob)) |v| return .{ .blob = v } else |_| {}
        if (val.toZig(*ImageData)) |v| return .{ .image_data = v } else |_| {}
        if (val.toZig(*Canvas)) |v| return .{ .canvas = v } else |_| {}
        if (val.toZig(*OffscreenCanvas)) |v| return .{ .offscreen_canvas = v } else |_| {}
        if (val.toZig(*Image)) |v| return .{ .image = v } else |_| {}
        if (val.toZig(*ImageBitmap)) |v| return .{ .image_bitmap = v } else |_| {}
        if (val.toZig(*VideoFrame)) |v| return .{ .video_frame = v } else |_| {}
        return error.TypeError;
    }

    fn dimensions(self: Source, local: *const js.Local) error{InvalidStateError}!image_dimensions.Dimensions {
        switch (self) {
            .blob => |blob| {
                return image_dimensions.parse(blob._slice) orelse error.InvalidStateError;
            },
            .image_data => |image_data| {
                if (image_data._width == 0 or image_data._height == 0) {
                    return error.InvalidStateError;
                }
                const data_val: js.Value = .{ .local = local, .handle = image_data._data.local(local).handle };
                if (data_val.isDetachedBufferSource()) {
                    return error.InvalidStateError;
                }
                return .{ .width = image_data._width, .height = image_data._height };
            },
            .canvas => |canvas| {
                const w = canvas.getWidth();
                const h = canvas.getHeight();
                if (w == 0 or h == 0) return error.InvalidStateError;
                return .{ .width = w, .height = h };
            },
            .offscreen_canvas => |canvas| {
                const w = canvas.getWidth();
                const h = canvas.getHeight();
                if (w == 0 or h == 0) return error.InvalidStateError;
                return .{ .width = w, .height = h };
            },
            .image => |img| {
                if (img._broken or !img._complete or img._natural_width == 0 or img._natural_height == 0) {
                    return error.InvalidStateError;
                }
                return .{ .width = img._natural_width, .height = img._natural_height };
            },
            .image_bitmap => |bmp| {
                if (bmp._closed or bmp._width == 0 or bmp._height == 0) {
                    return error.InvalidStateError;
                }
                return .{ .width = bmp._width, .height = bmp._height };
            },
            .video_frame => |frame| {
                if (frame.isClosed() or frame._display_width == 0 or frame._display_height == 0) {
                    return error.InvalidStateError;
                }
                return .{ .width = frame._display_width, .height = frame._display_height };
            },
        }
    }
};

fn validateOptions(opts: Options) !void {
    if (!std.mem.eql(u8, opts.colorSpaceConversion, "none") and
        !std.mem.eql(u8, opts.colorSpaceConversion, "default"))
    {
        return error.TypeError;
    }
    if (!std.mem.eql(u8, opts.imageOrientation, "from-image") and
        !std.mem.eql(u8, opts.imageOrientation, "flipY") and
        !std.mem.eql(u8, opts.imageOrientation, "none"))
    {
        return error.TypeError;
    }
    if (!std.mem.eql(u8, opts.premultiplyAlpha, "none") and
        !std.mem.eql(u8, opts.premultiplyAlpha, "premultiply") and
        !std.mem.eql(u8, opts.premultiplyAlpha, "default"))
    {
        return error.TypeError;
    }
    if (!std.mem.eql(u8, opts.resizeQuality, "pixelated") and
        !std.mem.eql(u8, opts.resizeQuality, "low") and
        !std.mem.eql(u8, opts.resizeQuality, "medium") and
        !std.mem.eql(u8, opts.resizeQuality, "high"))
    {
        return error.TypeError;
    }
}

fn scaleDimension(other: u32, target: u32, from: u32) u32 {
    const scaled = @round(@as(f64, @floatFromInt(other)) * (@as(f64, @floatFromInt(target)) / @as(f64, @floatFromInt(from))));
    const clamped = std.math.clamp(scaled, 1.0, @as(f64, @floatFromInt(std.math.maxInt(u32))));
    return @intFromFloat(clamped);
}

pub fn createFromJs(
    source: js.Value,
    arg2: ?js.Value,
    arg3: ?js.Value,
    arg4: ?js.Value,
    arg5: ?js.Value,
    arg6: ?js.Value,
    exec: *const Execution,
) !js.Promise {
    const local = exec.js.local.?;

    const src = Source.fromJs(source) catch {
        return local.rejectPromise(.{ .type_error = "The provided value is not of type ImageBitmapSource" });
    };

    var crop_sw: ?i32 = null;
    var crop_sh: ?i32 = null;
    const options_val: ?js.Value = if (arg3 == null)
        arg2
    else if (arg4 != null and arg5 != null) blk: {
        _ = try arg2.?.toI32();
        _ = try arg3.?.toI32();
        crop_sw = try arg4.?.toI32();
        crop_sh = try arg5.?.toI32();
        break :blk arg6;
    } else {
        return local.rejectPromise(.{ .type_error = "Invalid number of arguments" });
    };

    const opts: Options = if (options_val) |v| blk: {
        if (v.isNullOrUndefined()) break :blk .{};
        break :blk try v.toZig(Options);
    } else .{};
    try validateOptions(opts);

    if (crop_sw) |sw| {
        if (sw == 0 or crop_sh.? == 0) {
            return local.rejectPromise(.{ .range_error = "The crop rect width and height must be non-zero" });
        }
    }

    const resize_w = if (opts.resizeWidth) |rw| rw.value else null;
    const resize_h = if (opts.resizeHeight) |rh| rh.value else null;
    if ((resize_w != null and resize_w.? == 0) or (resize_h != null and resize_h.? == 0)) {
        return local.rejectPromise(.{ .dom_exception = .{ .err = error.InvalidStateError } });
    }

    const dims = src.dimensions(local) catch |err| {
        return local.rejectPromise(.{ .dom_exception = .{ .err = err } });
    };

    const base_w: u32 = if (crop_sw) |sw| @abs(sw) else dims.width;
    const base_h: u32 = if (crop_sh) |sh| @abs(sh) else dims.height;

    const out_w: u32, const out_h: u32 = if (resize_w != null and resize_h != null)
        .{ resize_w.?, resize_h.? }
    else if (resize_w) |rw|
        .{ rw, scaleDimension(base_h, rw, base_w) }
    else if (resize_h) |rh|
        .{ scaleDimension(base_w, rh, base_h), rh }
    else
        .{ base_w, base_h };

    const bitmap = try ImageBitmap.init(out_w, out_h, exec);
    return local.resolvePromise(bitmap);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(ImageBitmap);

    pub const Meta = struct {
        pub const name = "ImageBitmap";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const width = bridge.fastAccessor("_width", null);
    pub const height = bridge.fastAccessor("_height", null);
    pub const close = bridge.function(ImageBitmap.close, .{});
};
