// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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

const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");
const Viewport = @import("../../../Viewport.zig");

const units = @import("../../../css/units.zig");
const Calc = @import("../../../StyleManager.zig").Calc;
const MediaQuery = @import("../../../css/MediaQuery.zig");
const image_dimensions = @import("../../../image_dimensions.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const DOMException = @import("../../DOMException.zig");

const HtmlElement = @import("../Html.zig");
const reflection = @import("../reflection.zig");

const Source = @import("Source.zig");
const Picture = @import("Picture.zig");

const log = lp.log;
const String = lp.String;

const Image = @This();

pub const Proto = HtmlElement;

_generation: u32 = 0,
// Per spec, false only while a fetch is in flight.
_complete: bool = true,
// No source was selected, or its fetch failed.
_broken: bool = true,
_natural_width: u32 = 0,
_natural_height: u32 = 0,
// Hash of the URL the last update selected, so a <picture> mutation that
// leaves the selection unchanged doesn't restart the load.
_selected_hash: u64 = 0,
// True when `loading="lazy"` deferred the fetch: until a check finds the image
// connected, rendered and near the viewport (see LazyImages).
_lazy_deferred: bool = false,
// The frame whose LazyImages has it. An id: that frame can be gone, and the
// image adopted by another.
_lazy_frame: ?u32 = null,

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,

pub fn constructor(w_: ?u32, h_: ?u32, frame: *Frame) !*Image {
    const node = try Frame.node_factory.createElementNS(frame.document, .html, "img", null);
    const el = node.as(Element);

    if (w_) |w| {
        const w_string = try frame.local_arena.print("{d}", .{w});
        try el.setAttributeSafe(comptime .wrap("width"), .wrap(w_string), frame);
    }
    if (h_) |h| {
        const h_string = try frame.local_arena.print("{d}", .{h});
        try el.setAttributeSafe(comptime .wrap("height"), .wrap(h_string), frame);
    }
    return el.as(Image);
}

pub fn asHtml(self: *Image) *HtmlElement {
    return Factory.protoOf(self);
}
pub fn asElement(self: *Image) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asConstElement(self: *const Image) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Image) *Node {
    return self.asElement().asNode();
}

pub fn getSrc(self: *const Image, frame: *Frame) ![]const u8 {
    const element = self.asConstElement();
    const src = element.getAttributeInterned("src") orelse return "";
    return element.asConstNode().resolveURLReflect(src, frame, .{});
}

fn getCurrentSrc(self: *Image, frame: *Frame) ![]const u8 {
    const src = self.selectSource(frame);
    if (src.len == 0) {
        return "";
    }
    return self.asNode().resolveURLReflect(src, frame, .{});
}

fn setSrc(self: *Image, value: []const u8, frame: *Frame) !void {
    return self.asElement().setAttributeSafe(comptime .wrap("src"), .wrap(value), frame);
}

fn getLoading(self: *const Image) []const u8 {
    return self.asConstElement().getAttributeInterned("loading") orelse "eager";
}

fn setLoading(self: *Image, value: []const u8, frame: *Frame) !void {
    try self.asElement().setAttributeSafe(comptime .wrap("loading"), .wrap(value), frame);
}

fn getNaturalWidth(self: *const Image) u32 {
    return self._natural_width;
}

fn getNaturalHeight(self: *const Image) u32 {
    return self._natural_height;
}

fn getWidth(self: *const Image) u32 {
    return self.getDimension("width", self._natural_width);
}

fn setWidth(self: *Image, value: u32, frame: *Frame) !void {
    return self.setDimension("width", value, frame);
}

fn getHeight(self: *const Image) u32 {
    return self.getDimension("height", self._natural_height);
}

fn setHeight(self: *Image, value: u32, frame: *Frame) !void {
    return self.setDimension("height", value, frame);
}

// We don't know. Use the attribute if it exists. Fallback to the natural siz
fn getDimension(self: *const Image, comptime attr: []const u8, natural: u32) u32 {
    const value = self.asConstElement().getAttributeInterned(attr) orelse return natural;
    const parsed = reflection.parseInteger(value) orelse return natural;
    if (parsed < 0 or parsed > std.math.maxInt(i32)) {
        return natural;
    }
    return @intCast(parsed);
}

fn setDimension(self: *Image, comptime attr: []const u8, value: u32, frame: *Frame) !void {
    const n = if (value > std.math.maxInt(i32)) 0 else value;
    const str = try frame.local_arena.print("{d}", .{n});
    try self.asElement().setAttributeSafe(comptime .wrap(attr), .wrap(str), frame);
}

fn getComplete(self: *const Image) bool {
    return self._complete;
}

/// Nothing is decoded here: the image is ready once its load has settled.
pub fn decode(self: *Image, frame: *Frame) !js.Promise {
    const resolver = frame.js.local.?.createPromiseResolver();
    if (self._complete) {
        settleDecode(resolver, self.isDecodable(self._generation, frame));
    } else {
        try frame._image_decodes.pending.append(frame.page_arena, .{
            .image = self,
            .generation = self._generation,
            .resolver = try resolver.persist(),
        });
    }
    return resolver.promise();
}

/// A frame's decode() promises still waiting on their image's load.
pub const Decodes = struct {
    settle_scheduled: bool = false,
    pending: std.ArrayList(PendingDecode) = .empty,

    const PendingDecode = struct {
        image: *Image,
        generation: u32,
        resolver: js.PromiseResolver.Global,
    };
};

/// Settles the decode() promises whose image has finished loading, or has
/// moved on to another source (which rejects them).
pub fn settleDecodes(frame: *Frame) void {
    const decodes = &frame._image_decodes.pending;
    if (decodes.items.len == 0) {
        return;
    }

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    // Settling runs microtasks, which can call decode() again and append.
    var i: usize = 0;
    while (i < decodes.items.len) {
        const pending = decodes.items[i];
        const image = pending.image;
        if (pending.generation == image._generation and image._complete == false) {
            i += 1;
            continue;
        }
        _ = decodes.orderedRemove(i);
        defer pending.resolver.release();
        settleDecode(ls.toLocal(pending.resolver), image.isDecodable(pending.generation, frame));
    }
}

fn isDecodable(self: *Image, generation: u32, frame: *Frame) bool {
    return generation == self._generation and self._broken == false and
        self.asElement().getDocument(frame)._frame != null;
}

fn settleDecode(resolver: js.PromiseResolver, decodable: bool) void {
    if (decodable) {
        return resolver.resolve("Image.decode", js.Undefined{});
    }
    resolver.reject("Image.decode", DOMException.init("The source image cannot be decoded.", "EncodingError"));
}

fn scheduleDecodeSettle(frame: *Frame) !void {
    const decodes = &frame._image_decodes;
    if (decodes.pending.items.len == 0 or decodes.settle_scheduled) {
        return;
    }
    try frame.js.scheduler.add(frame, struct {
        fn run(ctx: *anyopaque) !?u32 {
            const f: *Frame = @ptrCast(@alignCast(ctx));
            f._image_decodes.settle_scheduled = false;
            settleDecodes(f);
            return null;
        }
    }.run, 0, .{ .name = "Image.settleDecodes" });
    decodes.settle_scheduled = true;
}

// The spec fires `error` when nothing could be selected, unless there was
// nothing to select from.
fn hasSourceToSelect(self: *Image) bool {
    const element = self.asElement();
    if (element.getAttributeInterned("src") != null or element.getAttributeInterned("srcset") != null) {
        return true;
    }
    const parent = self.asNode()._parent orelse return false;
    return parent.is(Picture) != null;
}

pub fn isLazy(self: *const Image) bool {
    const val = self.asConstElement().getAttributeInterned("loading") orelse return false;
    return std.ascii.eqlIgnoreCase(val, "lazy");
}

/// A frame's images that `loading="lazy"` deferred.
///
/// Whether one is due takes a layout, so the images inserted in a row are all
/// left to one check. Like browsers, that's also when an image that's already
/// in view starts.
pub const LazyImages = struct {
    // An image that isn't deferred anymore stays until the next check
    list: std.ArrayList(*Image) = .empty,
    check_scheduled: bool = false,
    checked_at: u64 = 0,

    // A page that keeps changing gets one check per frame
    const CHECK_MS = 16;
};

fn deferLazy(self: *Image, frame: *Frame) !void {
    if (self._lazy_frame != frame._frame_id) {
        try frame._lazy_images.list.append(frame.page_arena, self);
        self._lazy_frame = frame._frame_id;
    }
    self._lazy_deferred = true;
    self._complete = false;
    // Holds the page open: the image could be in view
    scheduleLazyCheckIn(frame, 0, true);
}

fn shouldDeferLazy(self: *Image, frame: *Frame) bool {
    if (!self.isLazy()) return false;
    if (!self.asNode().isConnected()) return true;
    const element = self.asElement();
    if (!element.isVisible(frame)) return true;

    const rect = element.boundingClientRectValuesForVisible(frame);
    const vp = frame.page.getViewport();
    const vp_w: f64 = @floatFromInt(vp.width);
    const vp_h: f64 = @floatFromInt(vp.height);
    // Match Blink's default desktop lazy-loading distance threshold (1250px).
    const margin: f64 = 1250.0;
    const in_range = (rect.y + rect.height) >= -margin and rect.y <= vp_h + margin and (rect.x + rect.width) >= -margin and rect.x <= vp_w + margin;
    return !in_range;
}

fn startDeferredLoad(self: *Image, frame: *Frame) !void {
    self._lazy_deferred = false;
    const src = self.selectSource(frame);
    if (src.len == 0) {
        self._complete = true;
        self._broken = true;
        return;
    }
    Frame.resource_load.image(frame, self, src, false) catch |err| {
        log.debug(.http, "image fetch", .{ .err = err, .src = src });
        self._complete = true;
        self._broken = true;
        self.setNaturalSize(0, 0, frame);
        return frame.queueImageEvent(self, .@"error");
    };
}

pub fn checkDeferredLazy(frame: *Frame) void {
    const lazy = &frame._lazy_images;
    if (lazy.list.items.len == 0 or frame.isGoingAway()) {
        return;
    }
    lazy.checked_at = lp.datetime.milliTimestamp(.boot);

    var kept: usize = 0;
    for (lazy.list.items) |img| {
        if (img._lazy_frame != frame._frame_id) {
            // Adopted, and deferred again there
            continue;
        }
        if (img._lazy_deferred) {
            const owner = img.asElement().getDocument(frame)._frame;
            if (owner == frame) {
                if (img.shouldDeferLazy(frame)) {
                    lazy.list.items[kept] = img;
                    kept += 1;
                    continue;
                }
                img.startDeferredLoad(frame) catch |err| {
                    log.debug(.http, "lazy image start", .{ .err = err });
                };
            } else if (owner) |other| {
                img.deferLazy(other) catch |err| {
                    log.debug(.http, "lazy image adopted", .{ .err = err });
                };
                continue;
            }
        }
        img._lazy_frame = null;
    }
    lazy.list.shrinkRetainingCapacity(kept);
}

/// Something that can put a deferred image in view changed.
pub fn scheduleLazyCheck(frame: *Frame) void {
    const lazy = &frame._lazy_images;
    if (lazy.list.items.len == 0 or lazy.check_scheduled) {
        return;
    }
    const since = lp.datetime.milliTimestamp(.boot) -| lazy.checked_at;
    scheduleLazyCheckIn(frame, @intCast(LazyImages.CHECK_MS -| since), false);
}

fn scheduleLazyCheckIn(frame: *Frame, ms: u32, blocks_done: bool) void {
    const lazy = &frame._lazy_images;
    if (lazy.check_scheduled or frame.isGoingAway()) {
        return;
    }
    frame.js.scheduler.add(frame, struct {
        fn run(ctx: *anyopaque) !?u32 {
            const f: *Frame = @ptrCast(@alignCast(ctx));
            f._lazy_images.check_scheduled = false;
            checkDeferredLazy(f);
            return null;
        }
    }.run, ms, .{ .name = "Image.lazyCheck", .blocks_done = blocks_done }) catch return;
    lazy.check_scheduled = true;
}

// An image that isn't lazy anymore doesn't wait for a check, even disconnected.
fn loadingChanged(self: *Image, frame: *Frame) !void {
    if (self._lazy_deferred and self.isLazy() == false and frame.isGoingAway() == false) {
        try self.startDeferredLoad(frame);
    }
}

/// The one funnel for "this element's selected source may have changed":
/// parser-created images, `img.src = ...`, `setAttribute`/`removeAttribute`
/// of src/srcset and <picture> mutations all land here.
fn imageAddedCallback(self: *Image, frame: *Frame) !void {
    // if we're planning on navigating to another frame, don't trigger a load event
    // or start fetching a resource.
    if (frame.isGoingAway()) {
        return;
    }

    // A document without a browsing context (DOMParser et al.) loads nothing.
    if (self.asElement().getDocument(frame)._frame == null) {
        return;
    }

    self._lazy_deferred = false;
    self._generation +%= 1;
    self._complete = true;
    self._broken = false;

    // Pending decode() calls belong to the previous source and now reject.
    try scheduleDecodeSettle(frame);

    const src = self.selectSource(frame);
    self._selected_hash = std.hash.Wyhash.hash(0, src);
    if (src.len == 0) {
        self._broken = true;
        self.setNaturalSize(0, 0, frame);
        if (self.hasSourceToSelect()) {
            return frame.queueImageEvent(self, .@"error");
        }
        return;
    }

    // If image loading not desired, we just do fake "load" event. The image
    // stays incomplete until it fires.
    if (frame._session.load_resources.image == false) {
        frame.page.status.noteSkipped(.image);
        self._complete = false;
        return frame.queueImageEvent(self, .load);
    }

    if (self.isLazy() and frame._parse_mode != .fragment) {
        return self.deferLazy(frame);
    }

    Frame.resource_load.image(frame, self, src, !self.isLazy()) catch |err| {
        log.debug(.http, "image fetch", .{ .err = err, .src = src });
        self._broken = true;
        self.setNaturalSize(0, 0, frame);
        return frame.queueImageEvent(self, .@"error");
    };
}

/// Its box and aspect ratio follow its natural size: a change restyles it.
pub fn setNaturalSize(self: *Image, width: u32, height: u32, frame: *Frame) void {
    if (width == self._natural_width and height == self._natural_height) {
        return;
    }
    self._natural_width = width;
    self._natural_height = height;
    Frame.change.imageSized(self.asElement(), frame);
}

/// An insertion or <picture> mutation: only restart the load if it changed the
/// selection. A parser-created image has selected nothing until its insertion.
pub fn sourceChanged(self: *Image, frame: *Frame) !void {
    // Yes, we can get collisions, but even if it happens, the impact is low.
    if (std.hash.Wyhash.hash(0, self.selectSource(frame)) == self._selected_hash) {
        if (self._lazy_deferred) {
            try self.deferLazy(frame);
        }
        return;
    }
    return self.imageAddedCallback(frame);
}

fn selectSource(self: *Image, frame: *Frame) []const u8 {
    const node = self.asNode();
    const viewport = (self.asElement().ownerFrame(frame) orelse frame).getViewport();

    if (node._parent) |parent| {
        if (parent.is(Picture) != null) {
            var it = parent.childrenIterator();
            while (it.next()) |child| {
                if (child == node) {
                    break;
                }
                const source = child.is(Source) orelse continue;
                const srcset = source.selectableSrcset(frame) orelse continue;
                const sizes = source.asConstElement().getAttributeSafe(comptime .wrap("sizes"));
                if (pickCandidate(srcset, "", sourceSize(sizes, viewport))) |url| {
                    return url;
                }
            }
        }
    }

    const element = self.asElement();
    const src = element.getAttributeInterned("src") orelse "";
    if (element.getAttributeInterned("srcset")) |srcset| {
        if (pickCandidate(srcset, src, sourceSize(element.getAttributeSafe(comptime .wrap("sizes")), viewport))) |url| {
            return url;
        }
    }
    return src;
}

// Picks the candidate with the smallest density that is still >= 1, falling
// back to the densest one. A width descriptor is measured against the source
// size (see sourceSize).
fn pickCandidate(srcset: []const u8, src: []const u8, source_size: f64) ?[]const u8 {
    var best: ?Candidate = null;
    var densest: ?Candidate = null;
    var has_1x = false;
    var has_width = false;

    var it: SrcsetIterator = .{ .input = srcset };
    while (it.next()) |candidate| {
        const density = switch (candidate.descriptor) {
            .density => |d| d,
            .width => |w| blk: {
                has_width = true;
                break :blk @as(f64, @floatFromInt(w)) / @max(source_size, 1);
            },
        };
        if (density == 1) {
            has_1x = true;
        }
        if (density >= 1 and (best == null or density < best.?.density)) {
            best = .{ .url = candidate.url, .density = density };
        }
        if (densest == null or density > densest.?.density) {
            densest = .{ .url = candidate.url, .density = density };
        }
    }

    if (src.len > 0 and !has_1x and !has_width) {
        // src is the 1x candidate, nothing in srcset can beat it.
        return src;
    }
    const chosen = best orelse densest orelse return null;
    return chosen.url;
}

/// The width an image is shown at, from a `sizes` attribute (HTML's "parse a
/// sizes attribute"); 100vw when no entry gives one.
fn sourceSize(sizes: ?[]const u8, viewport: Viewport) f64 {
    const full: f64 = @floatFromInt(viewport.width);
    var rest = sizes orelse return full;
    while (rest.len > 0) {
        const end = entryEnd(rest);
        const entry = MediaQuery.trimWsAndComments(rest[0..end]);
        rest = if (end < rest.len) rest[end + 1 ..] else "";

        // The length is the entry's last component value; what comes before
        // it is a <media-condition>
        const split = lastComponentStart(entry);
        const px = lengthPx(entry[split..], viewport) orelse continue;
        const condition = MediaQuery.trimWsAndComments(entry[0..split]);
        if (condition.len > 0 and (MediaQuery.matchesCondition(condition, viewport) orelse false) == false) {
            continue;
        }
        return px;
    }
    return full;
}

// Entries are split at commas outside blocks, comments, strings and escapes
fn entryEnd(s: []const u8) usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '\\' => i += 1,
            '/' => if (i + 1 < s.len and s[i + 1] == '*') {
                i = (std.mem.findPos(u8, s, i + 2, "*/") orelse return s.len) + 1;
            },
            '"', '\'' => |quote| {
                i += 1;
                while (i < s.len and s[i] != quote) : (i += 1) {
                    if (s[i] == '\\') i += 1;
                }
            },
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ',' => if (depth == 0) return i,
            else => {},
        }
    }
    return s.len;
}

// Where the entry's last component value starts: a run of characters, with
// any block or function it opens (to its end, or the entry's when unclosed)
fn lastComponentStart(entry: []const u8) usize {
    var last: usize = 0;
    var i: usize = 0;
    while (i < entry.len) {
        if (std.ascii.isWhitespace(entry[i])) {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, entry[i..], "/*")) {
            i = if (std.mem.findPos(u8, entry, i + 2, "*/")) |close| close + 2 else entry.len;
            continue;
        }
        last = i;
        var depth: usize = 0;
        while (i < entry.len) {
            const c = entry[i];
            if (c == '\\') {
                i += 2;
                continue;
            }
            if (depth == 0 and (std.ascii.isWhitespace(c) or std.mem.startsWith(u8, entry[i..], "/*"))) {
                break;
            }
            i += 1;
            switch (c) {
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => {
                    if (depth <= 1) break;
                    depth -= 1;
                },
                else => {},
            }
        }
    }
    return @min(last, entry.len);
}

// `auto`, a percentage, a negative length and the units we don't size (ex,
// ch...) are invalid, which skips the entry
fn lengthPx(raw: []const u8, viewport: Viewport) ?f64 {
    const width: f64 = @floatFromInt(viewport.width);
    const height: f64 = @floatFromInt(viewport.height);
    // Escapes read as the characters they stand for (`1\\p\\x`), and the
    // functions left open at the end close there (`calc(1px`)
    var buf: [128]u8 = undefined;
    const value = unescaped(raw, &buf) orelse return null;
    if (Calc.isCalc(value)) {
        var parser: Calc.Parser = .{ .tokenizer = .{ .input = value } };
        const calc = parser.calc() orelse return null;
        if (calc.number or parser.nextToken() != null or calc.terms[@backingInt(Calc.Term.percent)] != 0) {
            return null;
        }
        const t = calc.terms;
        const size = t[@backingInt(Calc.Term.px)] +
            t[@backingInt(Calc.Term.vw)] * width / 100 +
            t[@backingInt(Calc.Term.vh)] * height / 100 +
            (t[@backingInt(Calc.Term.em)] + t[@backingInt(Calc.Term.rem)]) * 16;
        // calc() is clamped to the range, never invalid for being negative
        return if (std.math.isFinite(size)) @max(size, 0) else null;
    }

    // A ch is at the initial font size, 0.6em as text_measure has it
    for ([_]struct { []const u8, f64 }{ .{ "ch", 16 * 0.6 }, .{ "q", 96.0 / 101.6 } }) |unit| {
        if (value.len > unit[0].len and std.ascii.endsWithIgnoreCase(value, unit[0])) {
            const number = std.fmt.parseFloat(f64, value[0 .. value.len - unit[0].len]) catch continue;
            return if (number < 0) null else number * unit[1];
        }
    }
    const parsed = units.parse(value) catch return null;
    if (parsed.unit == .ex) {
        return if (parsed.value < 0) null else parsed.value * 8;
    }
    const viewport_size = switch (parsed.unit) {
        // A bare number is only a length when it's 0
        .none => return if (parsed.value == 0) 0 else null,
        .vw => width,
        .vh => height,
        .vmin => @min(width, height),
        .vmax => @max(width, height),
        else => return image_dimensions.length(value),
    };
    return if (parsed.value < 0) null else parsed.value * viewport_size / 100;
}

// raw without its escapes and with its open functions closed: itself when it
// has neither, or else in buf, null when that doesn't fit
fn unescaped(raw: []const u8, buf: []u8) ?[]const u8 {
    if (std.mem.findScalar(u8, raw, '\\') == null and std.mem.count(u8, raw, "(") == std.mem.count(u8, raw, ")")) {
        return raw;
    }
    var len: usize = 0;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        var c = raw[i];
        if (c == '\\' and i + 1 < raw.len and std.ascii.isHex(raw[i + 1]) == false) {
            i += 1;
            c = raw[i];
        } else if (c == '(') {
            depth += 1;
        } else if (c == ')') {
            depth -|= 1;
        }
        if (len == buf.len) return null;
        buf[len] = c;
        len += 1;
    }
    if (len + depth > buf.len) return null;
    @memset(buf[len..][0..depth], ')');
    return buf[0 .. len + depth];
}

const Candidate = struct {
    url: []const u8,
    density: f64,
};

// Candidates with invalid descriptors are skipped.
const SrcsetIterator = struct {
    input: []const u8,
    pos: usize = 0,

    const Parsed = struct {
        url: []const u8,
        descriptor: union(enum) {
            density: f64,
            width: u32,
        },
    };

    fn next(self: *SrcsetIterator) ?Parsed {
        const input = self.input;
        while (true) {
            while (self.pos < input.len and (std.ascii.isWhitespace(input[self.pos]) or input[self.pos] == ',')) {
                self.pos += 1;
            }
            if (self.pos >= input.len) {
                return null;
            }

            const url_start = self.pos;
            while (self.pos < input.len and !std.ascii.isWhitespace(input[self.pos])) {
                self.pos += 1;
            }
            var url = input[url_start..self.pos];

            var descriptors: []const u8 = "";
            if (url[url.len - 1] == ',') {
                url = std.mem.trimEnd(u8, url, ",");
            } else {
                const start = self.pos;
                var in_parens = false;
                while (self.pos < input.len) : (self.pos += 1) {
                    switch (input[self.pos]) {
                        '(' => in_parens = true,
                        ')' => in_parens = false,
                        ',' => if (!in_parens) break,
                        else => {},
                    }
                }
                descriptors = input[start..self.pos];
            }

            if (url.len == 0) {
                continue;
            }
            if (parseDescriptors(descriptors)) |descriptor| {
                return .{ .url = url, .descriptor = descriptor };
            }
        }
    }

    fn parseDescriptors(input: []const u8) ?@FieldType(Parsed, "descriptor") {
        var density: ?f64 = null;
        var width: ?u32 = null;
        var has_height = false;

        var it = std.mem.tokenizeAny(u8, input, " \t\n\r\x0c");
        while (it.next()) |token| {
            const value = token[0 .. token.len - 1];
            switch (token[token.len - 1]) {
                'x' => {
                    if (density != null or width != null or has_height) {
                        return null;
                    }
                    const d = std.fmt.parseFloat(f64, value) catch return null;
                    if (!std.math.isFinite(d) or d < 0 or !isFloatSyntax(value)) {
                        return null;
                    }
                    density = d;
                },
                'w' => {
                    if (density != null or width != null) {
                        return null;
                    }
                    const w = parseNonNegativeInt(value) orelse return null;
                    if (w == 0) {
                        return null;
                    }
                    width = w;
                },
                'h' => {
                    if (density != null or has_height) {
                        return null;
                    }
                    _ = parseNonNegativeInt(value) orelse return null;
                    has_height = true;
                },
                else => return null,
            }
        }

        if (width) |w| {
            return .{ .width = w };
        }
        if (has_height) {
            return null;
        }
        return .{ .density = density orelse 1 };
    }

    // parseInt also accepts a sign and '_' separators.
    fn parseNonNegativeInt(value: []const u8) ?u32 {
        for (value) |c| {
            if (!std.ascii.isDigit(c)) {
                return null;
            }
        }
        return std.fmt.parseInt(u32, value, 10) catch null;
    }

    // parseFloat also accepts "inf", "nan", hex and a leading '+'.
    fn isFloatSyntax(value: []const u8) bool {
        if (value.len == 0 or value[0] == '+') {
            return false;
        }
        for (value) |c| {
            switch (c) {
                '0'...'9', '.', 'e', 'E', '-', '+' => {},
                else => return false,
            }
        }
        return true;
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(Image);

    pub const Meta = struct {
        pub const name = "HTMLImageElement";
        pub const constructor_alias = "Image";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(Image.constructor, .{});
    pub const src = bridge.accessor(Image.getSrc, Image.setSrc, .{ .ce_reactions = true });
    pub const currentSrc = bridge.accessor(Image.getCurrentSrc, null, .{});
    pub const alt = reflect.string("alt");
    pub const width = bridge.accessor(Image.getWidth, Image.setWidth, .{ .ce_reactions = true });
    pub const height = bridge.accessor(Image.getHeight, Image.setHeight, .{ .ce_reactions = true });
    pub const crossOrigin = reflect.enumerated("crossorigin", &.{ "anonymous", "use-credentials" }, .{ .missing = null, .nullable = true, .invalid = "anonymous" });
    pub const loading = bridge.accessor(Image.getLoading, Image.setLoading, .{ .ce_reactions = true });
    const reflect = Element.Reflect(Image);
    pub const srcset = reflect.string("srcset");
    pub const sizes = reflect.string("sizes");
    pub const useMap = reflect.string("usemap");
    pub const isMap = reflect.boolean("ismap");
    pub const referrerPolicy = reflect.referrerPolicy();
    pub const decoding = reflect.enumerated("decoding", &.{ "async", "sync", "auto" }, .{ .missing = "auto" });
    pub const fetchPriority = reflect.fetchPriority();
    // Obsolete
    pub const name = reflect.string("name");
    pub const lowsrc = reflect.url("lowsrc");
    pub const @"align" = reflect.string("align");
    pub const hspace = reflect.unsignedLong("hspace", .{});
    pub const vspace = reflect.unsignedLong("vspace", .{});
    pub const longDesc = reflect.url("longdesc");
    pub const border = reflect.stringNullToEmpty("border");

    pub const naturalWidth = bridge.accessor(Image.getNaturalWidth, null, .{});
    pub const naturalHeight = bridge.accessor(Image.getNaturalHeight, null, .{});
    pub const complete = bridge.accessor(Image.getComplete, null, .{});
    pub const decode = bridge.function(Image.decode, .{});
};

pub const Build = struct {
    // The parser's images wait until they're inserted (sourceChanged), so a
    // <picture> parent's <source> elements take part in the selection.
    pub const parser_created_on_insert = true;

    pub fn created(node: *Node, frame: *Frame) !void {
        const self = node.as(Image);
        return self.imageAddedCallback(frame);
    }

    pub fn attributeChange(element: *Element, name: String, _: String, frame: *Frame) !void {
        const img = element.as(Image);
        if (name.eql(comptime .wrap("loading"))) {
            return img.loadingChanged(frame);
        }
        if (!isSourceAttribute(name)) {
            return;
        }
        if (name.eql(comptime .wrap("src")) and frame._session.load_resources.image) {
            const selected = img.selectSource(frame);
            const hash = std.hash.Wyhash.hash(0, selected);
            if (selected.len > 0 and hash == img._selected_hash and !img._broken) {
                // Nothing to fetch. Once loaded, its load event fires again.
                if (img._complete) {
                    img._generation +%= 1;
                    try scheduleDecodeSettle(frame);
                    try frame.queueImageEvent(img, .load);
                }
                return;
            }
        }
        return img.imageAddedCallback(frame);
    }

    // Removing the src leaves no request to make, but any in-flight one still
    // has to be invalidated.
    pub fn attributeRemove(element: *Element, name: String, frame: *Frame) !void {
        const img = element.as(Image);
        if (name.eql(comptime .wrap("loading"))) {
            return img.loadingChanged(frame);
        }
        if (!isSourceAttribute(name)) {
            return;
        }
        return img.imageAddedCallback(frame);
    }

    fn isSourceAttribute(name: String) bool {
        return name.eql(comptime .wrap("src")) or name.eql(comptime .wrap("srcset")) or name.eql(comptime .wrap("sizes"));
    }
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.Image" {
    try testing.htmlRunner("element/html/image.html", .{});
}

test "WebApi: HTML.Image srcset" {
    try testing.htmlRunner("element/html/image_srcset.html", .{});
}

test "WebApi: HTML.Image frameless load listener" {
    try testing.htmlRunner("element/html/image_frameless_load.html", .{});
}

test "WebApi: HTML.Image fetch" {
    try testing.htmlRunner("element/html/image_fetch.html", .{ .load_resources = .{ .image = true } });
}

test "WebApi: HTML.Image layout" {
    try testing.htmlRunner("element/html/image_layout.html", .{ .load_resources = .{ .image = true } });
}
