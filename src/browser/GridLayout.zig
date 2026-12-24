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

//! A grid laid out whole (CSS Grid 1): its items placed on rows and columns
//! (§8.5), which they size (§12), and the boxes they take there. layout.zig
//! lays out the plain grids itself, as a flow: those whose items fill, in
//! order, columns that no content sizes, on rows that stack (see
//! StyleManager.gridPlaced). Nothing is kept here: each item's box is cached
//! in the layout memo, all of them at once.

const std = @import("std");
const lp = @import("lightpanda");

const Frame = @import("Frame.zig");
const layout = @import("layout.zig");
const StyleManager = @import("StyleManager.zig");
const text_measure = @import("text_measure.zig");
const isAllWhitespace = @import("../string.zig").isAllWhitespace;

const Node = @import("webapi/Node.zig");
const Element = @import("webapi/Element.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;
const Line = StyleManager.GridLine;
const Tokens = StyleManager.GridTokens;

const inf = std.math.inf(f64);
const max_tracks = StyleManager.max_grid_tracks;

const GridLayout = @This();

allocator: Allocator,
owner: *Frame,
grid: *Element,
template: StyleManager.GridTemplate,
columns: Side,
rows: Side,
// The grid's element children, through its display: contents ones, in the
// order of the tree: the one the layout memo keeps their offsets in
children: std.ArrayList(Child) = .empty,
items: std.ArrayList(Item) = .empty,

const Child = struct {
    el: *Element,
    kind: Kind,

    const Kind = union(enum) {
        // Its index in items
        item: u32,
        // display: contents: its children are the grid's
        through,
        // Hidden, or out of the flow
        out,
    };
};

const Item = struct {
    // Null for a run of text in the grid, an item of its own
    el: ?*Element = null,
    text: []const *Node.CData.Text = &.{},
    // The text's
    parent: ?*Element = null,
    order: i32 = 0,
    // What a run of text declares: nothing
    lines: StyleManager.GridLines = .{ .column_start = .{}, .column_end = .{}, .row_start = .{}, .row_end = .{} },
    column: Span = .{},
    row: Span = .{},
    // Its own height, before its rows give it one: see measureHeights
    height: ?f64 = null,

    fn on(self: *Item, axis: Axis) *Span {
        return switch (axis) {
            .column => &self.column,
            .row => &self.row,
        };
    }

    fn isBefore(_: void, a: *Item, b: *Item) bool {
        return a.order < b.order;
    }
};

const Axis = enum { column, row };

// The tracks an item is in on an axis: from the explicit grid's first, then,
// once place() ran, from the implicit one's
const Span = struct {
    // Null until it's placed
    start: ?i32 = null,
    len: u32 = 1,

    // The tracks between two lines, by index: null for one that's auto or a
    // span (§8.3.1)
    fn between(from_index: ?i32, to_index: ?i32, from: Line, to: Line) Span {
        if (from_index) |first| {
            const last = to_index orelse return .{ .start = first, .len = @max(1, to.span) };
            return if (first == last) .{ .start = first } else .{ .start = @min(first, last), .len = @intCast(@abs(last - first)) };
        }
        // Of two spans, the end's is ignored
        const len: u32 = @max(1, if (from.span != 0) from.span else to.span);
        const last = to_index orelse return .{ .len = len };
        return .{ .start = last - @as(i32, @intCast(len)), .len = len };
    }

    fn end(self: Span) u32 {
        return @as(u32, @intCast(self.start orelse 0)) + self.len;
    }

    fn of(self: Span, tracks: []Track) []Track {
        return tracks[@intCast(self.start orelse 0)..][0..self.len];
    }
};

/// The columns' widths and where the items sit on them, cached for all of
/// grid's items. Returns asked's, whether or not it could be cached. Null
/// when there's no memory for it.
pub fn placeOnColumns(grid: *Element, asked: *Element, owner: *Frame) ?Column {
    const fill = StyleManager.fill_check.enter(&owner._style_manager);
    defer StyleManager.fill_check.exit(fill);
    return onColumns(grid, asked, owner) catch |err| {
        log.warn(.browser, "grid columns", .{ .err = err });
        return null;
    };
}

pub const Column = struct {
    // Its border box's
    width: f64 = 0,
    // Its margin box's, from the grid's content box
    left: f64 = 0,
};

fn onColumns(grid: *Element, asked: *Element, owner: *Frame) !Column {
    const style_manager = &owner._style_manager;
    const memo = &style_manager.layout_memo;
    const arena = try owner.getArena("GridLayout.columns");
    defer arena.release();

    const available = layout.innerWidth(grid, owner);
    var self: GridLayout = .init(arena.allocator(), grid, owner);
    try self.collect();
    try self.place(available, self.declaredHeight());
    if (try self.sizeColumns(available, .full)) {
        // An item's content sizes the others' columns
        memo.setSizesOthers(grid);
    }
    memo.setPlacesItems(grid);

    var found: Column = .{};
    for (self.items.items) |*item| {
        const el = item.el orelse continue;
        const area = areaOf(item.column.of(self.columns.tracks));
        const width = layout.gridAreaWidth(el, grid, area.size, owner);
        const free = area.size - width - style_manager.inlineMargins(el, area.size);
        const left = area.start + free * style_manager.gridShift(el, grid, .width, free);
        if (el == asked) {
            found = .{ .width = width, .left = left };
        }
        memo.setCacheColumn(el, width, left);
    }
    return found;
}

/// The grid's content width, unconstrained or at its least: its columns',
/// sized by what's in them. Null when there's no memory for it.
pub fn contentWidth(grid: *Element, comptime mode: layout.ContentMode, owner: *Frame) ?f64 {
    return columnsWidth(grid, mode, owner) catch |err| {
        log.warn(.browser, "grid content width", .{ .err = err });
        return null;
    };
}

fn columnsWidth(grid: *Element, comptime mode: layout.ContentMode, owner: *Frame) !f64 {
    const arena = try owner.getArena("GridLayout.contentWidth");
    defer arena.release();

    var self: GridLayout = .init(arena.allocator(), grid, owner);
    try self.collect();
    try self.place(null, self.declaredHeight());
    _ = try self.sizeColumns(null, mode);
    return self.columns.total();
}

/// The rows' heights, and the boxes and offsets of the items on them, cached
/// for all of grid's children. Null when there's no memory for it.
pub fn placeOnRows(grid: *Element, asked: ?*Element, owner: *Frame) ?Row {
    const fill = StyleManager.fill_check.enter(&owner._style_manager);
    defer StyleManager.fill_check.exit(fill);
    return onRows(grid, asked, owner) catch |err| {
        log.warn(.browser, "grid rows", .{ .err = err });
        return null;
    };
}

pub const Row = struct {
    // The grid's content height
    content: f64 = 0,
    // The box's height and the offset of the child asked for, whether or not
    // they could be cached
    height: f64 = 0,
    offset: f64 = 0,
};

fn onRows(grid: *Element, asked: ?*Element, owner: *Frame) !Row {
    const style_manager = &owner._style_manager;
    const memo = &style_manager.layout_memo;
    const arena = try owner.getArena("GridLayout.rows");
    defer arena.release();

    const width = layout.innerWidth(grid, owner);
    // Its items wrap in its columns, and repeat(auto-fill) adds those
    memo.setHeightReadsWidth(grid);
    var self: GridLayout = .init(arena.allocator(), grid, owner);
    try self.collect();

    var space: Space = .{ .content = style_manager.gridAlignment(grid, .height) };
    for (self.items.items) |item| {
        // Each reads the grid's height: a change there drops them all
        const el = item.el orelse continue;
        space.size = layout.containerSpace(el, grid, owner);
    }
    if (space.size == null) {
        space.min, space.max = layout.innerHeightLimits(grid, owner);
    }
    try self.place(width, space.size);
    for (self.items.items) |item| {
        if (item.el == null) {
            // Its text wraps in its columns
            _ = try self.sizeColumns(width, .full);
            break;
        }
    }

    if (memo.beginSizingItems(grid) == false) {
        // Can't be remembered: each item would size them all again
        return error.OutOfMemory;
    }
    {
        // Their own heights are read before the rows give them others, which
        // reading them after that would ask for
        defer memo.endSizingItems(grid);
        self.measureHeights(space);
    }
    try self.sizeRows(space);
    var row: Row = .{ .content = self.rows.total() };
    if (space.size == null and std.mem.findScalar(u8, self.template.rows, '%') != null) {
        // A percentage was auto: now it's of the height that gave the grid,
        // which doesn't follow (§7.2.1)
        space.size = std.math.clamp(row.content, space.min, @max(space.min, space.max));
        const listed = try self.listTracks(&self.rows, self.template.rows, space.size);
        self.rows.tracks = try self.allTracks(self.rows, listed, self.template.auto_rows, space.size, self.rows.tracks.len);
        try self.sizeRows(space);
    }
    if (style_manager.height_cut) {
        // Sized from heights that were cut: not ones to keep
        return row;
    }
    memo.setCacheLayout(grid, .content_height, row.content);

    const start = layout.contentStart(grid, .height, owner);
    var placed: u32 = 0;
    for (self.children.items, 0..) |child, position| {
        const el = child.el;
        const offset = start + switch (child.kind) {
            .through => blk: {
                memo.setWalksThrough(grid);
                break :blk 0;
            },
            // An out-of-flow one is placed as if it were alone (§9.2)
            .out => if (style_manager.hasDisplayNone(el)) 0 else layout.blockMargins(el, owner)[0],
            .item => |index| blk: {
                const item = &self.items.items[index];
                const area = areaOf(item.row.of(self.rows.tracks));
                const height = layout.gridAreaHeight(el, area.size, item.height orelse 0, owner);
                if (layout.isSizedByGrid(el, owner)) {
                    const definite = layout.takesAreaHeight(el, owner) or el.getElementAxis(owner, .height).explicit;
                    memo.setCacheItemHeight(el, height, item.height != null, definite);
                }
                if (el == asked) {
                    row.height = height;
                }
                const above, const below = layout.blockMargins(el, owner);
                const free = area.size - above - height - below;
                break :blk area.start + above + free * style_manager.gridShift(el, grid, .height, free);
            },
        };
        if (el == asked) {
            row.offset = offset;
        }
        if (placed == position and memo.setCacheOffset(el, placed, offset, 0)) {
            placed += 1;
        }
    }
    memo.setCachePlaced(grid, placed);
    return row;
}

fn init(allocator: Allocator, grid: *Element, owner: *Frame) GridLayout {
    const style_manager = &owner._style_manager;
    return .{
        .allocator = allocator,
        .owner = owner,
        .grid = grid,
        .template = style_manager.gridTemplate(allocator, grid),
        .columns = .{ .gap = style_manager.gap(grid, .width) },
        .rows = .{ .gap = style_manager.gap(grid, .height) },
    };
}

// The grid's content height when it declares one: known whatever its rows,
// for how many repeat(auto-fill) adds
fn declaredHeight(self: *const GridLayout) ?f64 {
    if (self.grid.isRootContainer() or self.grid.getElementAxis(self.owner, .height).explicit == false) {
        return null;
    }
    return layout.innerHeight(self.grid, self.owner);
}

// Fills children and items
fn collect(self: *GridLayout) !void {
    const style_manager = &self.owner._style_manager;
    var texts: std.ArrayList(*Node.CData.Text) = .empty;
    var next = self.grid.asNode().flatFirstChild(self.owner);
    var through = false;
    while (next) |node| : (next = layout.flowNext(node, self.grid, through, self.owner)) {
        through = false;
        const el = node.is(Element) orelse {
            const text = node.is(Node.CData.Text) orelse continue;
            // White space alone makes no item
            if (texts.items.len > 0 or isAllWhitespace(text.ownData()) == false) {
                try texts.append(self.allocator, text);
            }
            continue;
        };
        const kind: Child.Kind = switch (style_manager.flowRole(el)) {
            .none, .out_of_flow => .out,
            .line, .block, .float, .line_break => if (style_manager.flowsThrough(el)) .through else .{ .item = 0 },
        };
        if (kind != .out) {
            try self.addText(&texts);
        }
        through = kind == .through;
        if (kind != .item) {
            try self.children.append(self.allocator, .{ .el = el, .kind = kind });
            continue;
        }
        try self.children.append(self.allocator, .{ .el = el, .kind = .{ .item = @intCast(self.items.items.len) } });
        try self.items.append(self.allocator, .{ .el = el, .order = style_manager.flexOrder(el), .lines = style_manager.gridLines(el) });
    }
    try self.addText(&texts);
}

fn addText(self: *GridLayout, texts: *std.ArrayList(*Node.CData.Text)) !void {
    if (texts.items.len == 0) {
        return;
    }
    const parent = texts.items[0].asCData().asNode().flatTreeParentElement(self.owner);
    try self.items.append(self.allocator, .{ .text = try texts.toOwnedSlice(self.allocator), .parent = parent });
}

// Finds the tracks there are and those each item is in, on both axes. `width`
// and `height`: the grid's content box's, for what follows them (percentages,
// how many tracks repeat(auto-fill) adds); null for one its tracks size.
fn place(self: *GridLayout, width: ?f64, height: ?f64) !void {
    try self.nameAreas();
    const listed_columns = try self.listTracks(&self.columns, self.template.columns, width);
    const listed_rows = try self.listTracks(&self.rows, self.template.rows, height);
    self.columns.explicit = @max(self.columns.explicit, @as(u32, @intCast(listed_columns.len)));
    self.rows.explicit = @max(self.rows.explicit, @as(u32, @intCast(listed_rows.len)));
    self.columns.sortNames();
    self.rows.sortNames();

    const ordered = try self.allocator.alloc(*Item, self.items.items.len);
    for (self.items.items, ordered) |*item, *slot| {
        slot.* = item;
        item.column = self.columns.spanOf(item.lines.column_start, item.lines.column_end);
        item.row = self.rows.spanOf(item.lines.row_start, item.lines.row_end);
    }
    std.mem.sort(*Item, ordered, {}, Item.isBefore);
    inline for (.{ .{ &self.columns, .column }, .{ &self.rows, .row } }) |entry| {
        const side, const axis = entry;
        var first: i32 = 0;
        for (ordered) |item| {
            first = @min(first, item.on(axis).start orelse 0);
        }
        side.leading = @intCast(-first);
        for (ordered) |item| {
            const span = item.on(axis);
            if (span.start) |start| {
                span.start = start - first;
            }
        }
    }

    const by_column = self.template.by_column;
    var placement: Placement = .{
        .allocator = self.allocator,
        .items = ordered,
        .major = if (by_column) .column else .row,
        .minor = if (by_column) .row else .column,
        .dense = self.template.dense,
    };
    try placement.run(if (by_column) self.rows.leading + self.rows.explicit else self.columns.leading + self.columns.explicit);

    var columns = self.columns.leading + self.columns.explicit;
    var rows = self.rows.leading + self.rows.explicit;
    for (ordered) |item| {
        columns = @max(columns, item.column.end());
        rows = @max(rows, item.row.end());
    }
    self.columns.tracks = try self.allTracks(self.columns, listed_columns, self.template.auto_columns, width, columns);
    self.rows.tracks = try self.allTracks(self.rows, listed_rows, self.template.auto_rows, height, rows);
    self.collapse(&self.columns, .column);
    self.collapse(&self.rows, .row);
}

// Empty repeat(auto-fit) tracks take no room, nor do the gaps beside them
fn collapse(self: *GridLayout, side: *Side, axis: Axis) void {
    const first, const end = side.fitted;
    if (first == end) {
        return;
    }
    const tracks = side.tracks[side.leading + first .. side.leading + end];
    for (tracks) |*track| {
        track.collapsed = true;
    }
    for (self.items.items) |*item| {
        for (item.on(axis).of(side.tracks)) |*track| {
            track.collapsed = false;
        }
    }
    for (tracks) |*track| {
        if (track.collapsed) {
            track.* = .{ .min = .{ .px = 0 }, .max = .{ .px = 0 }, .collapsed = true };
        }
    }
}

// Counts the tracks of grid-template-areas, and names the lines around each
// area (§7.3)
fn nameAreas(self: *GridLayout) !void {
    const Named = struct {
        name: []const u8,
        column: Edges,
        row: Edges,

        const Edges = struct { start: u32, end: u32 };
    };
    var areas: std.ArrayList(Named) = .empty;
    var tokens: Tokens = .{ .rest = self.template.areas };
    var row: u32 = 0;
    while (tokens.next()) |token| {
        if (token[0] != '"' and token[0] != '\'') {
            continue;
        }
        var column: u32 = 0;
        var cells = std.mem.tokenizeAny(u8, std.mem.trim(u8, token, "\"'"), &std.ascii.whitespace);
        while (cells.next()) |cell| : (column += 1) {
            if (cell[0] == '.') {
                continue;
            }
            for (areas.items) |*area| {
                if (std.mem.eql(u8, area.name, cell)) {
                    area.column.end = @max(area.column.end, column + 1);
                    area.row.end = row + 1;
                    break;
                }
            } else {
                try areas.append(self.allocator, .{ .name = cell, .column = .{ .start = column, .end = column + 1 }, .row = .{ .start = row, .end = row + 1 } });
            }
        }
        self.columns.explicit = @max(self.columns.explicit, column);
        row += 1;
    }
    self.rows.explicit = row;
    for (areas.items) |area| {
        inline for (.{ .{ &self.columns, area.column }, .{ &self.rows, area.row } }) |entry| {
            const side, const edges = entry;
            try side.addName(self.allocator, try std.mem.concat(self.allocator, u8, &.{ area.name, "-start" }), edges.start);
            try side.addName(self.allocator, try std.mem.concat(self.allocator, u8, &.{ area.name, "-end" }), edges.end);
        }
    }
}

// The tracks a grid-template-columns or grid-template-rows lists. `size`: see
// place.
fn listTracks(self: *const GridLayout, side: *Side, text: []const u8, size: ?f64) ![]const Track {
    var list: TrackList = .{ .layout = self, .side = side, .text = text, .size = size };
    try list.add(text);
    try list.endRow();
    return list.tracks.items;
}

const TrackList = struct {
    layout: *const GridLayout,
    side: *Side,
    text: []const u8,
    size: ?f64,
    tracks: std.ArrayList(Track) = .empty,
    // After the string of a row, whose size comes next (grid-template)
    in_row: bool = false,

    fn add(self: *TrackList, text: []const u8) !void {
        const allocator = self.layout.allocator;
        var tokens: Tokens = .{ .rest = text };
        while (tokens.next()) |token| {
            switch (token[0]) {
                '[' => {
                    try self.endRow();
                    var names = std.mem.tokenizeAny(u8, std.mem.trim(u8, token, "[]"), &std.ascii.whitespace);
                    while (names.next()) |name| {
                        try self.side.addName(allocator, name, @intCast(self.tracks.items.len));
                    }
                },
                '"', '\'' => {
                    try self.endRow();
                    self.in_row = true;
                },
                else => {
                    self.in_row = false;
                    if (Tokens.repeat(token)) |args| {
                        try self.addRepeat(args[0], args[1]);
                    } else if (std.ascii.eqlIgnoreCase(token, "none") == false and self.tracks.items.len < max_tracks) {
                        try self.tracks.append(allocator, self.layout.trackOf(token, self.size));
                    }
                },
            }
        }
    }

    // A row with no size after its string is auto
    fn endRow(self: *TrackList) !void {
        if (self.in_row) {
            self.in_row = false;
            try self.tracks.append(self.layout.allocator, .{});
        }
    }

    // Of a list that has no other: repeat() doesn't nest
    fn addRepeat(self: *TrackList, times: []const u8, list: []const u8) std.mem.Allocator.Error!void {
        const fits = std.ascii.eqlIgnoreCase(times, "auto-fit");
        const count = if (fits or std.ascii.eqlIgnoreCase(times, "auto-fill")) self.fillCount(list) else std.fmt.parseInt(u32, times, 10) catch return;
        const first: u32 = @intCast(self.tracks.items.len);
        for (0..count) |_| {
            if (self.tracks.items.len >= max_tracks) {
                break;
            }
            try self.add(list);
        }
        if (fits) {
            self.side.fitted = .{ first, @intCast(self.tracks.items.len) };
        }
    }

    // How many times a repeat(auto-fill) goes: as many as fit beside the rest
    // of the list, once when that isn't known (§7.2.3.2)
    fn fillCount(self: *const TrackList, list: []const u8) u32 {
        const size = self.size orelse return 1;
        const others = self.extentOf(self.text);
        const one = self.extentOf(list);
        const gap = self.side.gap;
        const free = size + gap - others.size - others.count * gap;
        return @intFromFloat(std.math.clamp(@floor((free + 1e-6) / (@max(1, one.size) + one.count * gap)), 1, max_tracks));
    }

    const Extent = struct { size: f64 = 0, count: f64 = 0 };

    // What a list's tracks take when nothing is in them, but for its
    // repeat(auto-fill)'s
    fn extentOf(self: *const TrackList, text: []const u8) Extent {
        var extent: Extent = .{};
        var tokens: Tokens = .{ .rest = text };
        while (tokens.next()) |token| {
            if (token[0] == '[') {
                continue;
            }
            if (Tokens.repeat(token)) |args| {
                const times = std.fmt.parseInt(u32, args[0], 10) catch continue;
                const one = self.extentOf(args[1]);
                extent.size += one.size * @as(f64, @floatFromInt(times));
                extent.count += one.count * @as(f64, @floatFromInt(times));
                continue;
            }
            extent.size += self.layout.trackOf(token, self.size).declared();
            extent.count += 1;
        }
        return extent;
    }
};

// One of a track list's sizes
fn trackOf(self: *const GridLayout, token: []const u8, size: ?f64) Track {
    if (Tokens.arguments(token, "minmax")) |args| {
        const min, const max = Tokens.pair(args) orelse return .{};
        return .{ .min = self.breadthOf(min, size), .max = self.breadthOf(max, size) };
    }
    if (Tokens.arguments(token, "fit-content")) |args| {
        return .{ .max = .max_content, .fit = switch (self.breadthOf(std.mem.trim(u8, args, &std.ascii.whitespace), size)) {
            .px => |px| px,
            else => inf,
        } };
    }
    const both = self.breadthOf(token, size);
    return .{ .min = if (both == .fr) .auto else both, .max = both };
}

fn breadthOf(self: *const GridLayout, token: []const u8, size: ?f64) Breadth {
    inline for (.{ .{ "min-content", .min_content }, .{ "max-content", .max_content } }) |keyword| {
        if (std.ascii.eqlIgnoreCase(token, keyword[0])) {
            return keyword[1];
        }
    }
    if (std.ascii.endsWithIgnoreCase(token, "fr")) {
        if (std.fmt.parseFloat(f64, token[0 .. token.len - 2])) |factor| {
            return .{ .fr = @max(0, factor) };
        } else |_| {}
    }
    // A percentage of a size that isn't known is auto too (§7.2.1)
    const px = self.owner._style_manager.evalGridLength(self.grid, token, size) orelse return .auto;
    return .{ .px = floorUnit(px) };
}

// All of a side's tracks: the `listed` ones, with the implicit ones around
// them, which the sizes of `added` (grid-auto-columns) go round (§7.6)
fn allTracks(self: *const GridLayout, side: Side, listed: []const Track, added: []const u8, size: ?f64, count: usize) ![]Track {
    var sizes: std.ArrayList(Track) = .empty;
    var tokens: Tokens = .{ .rest = added };
    while (tokens.next()) |token| {
        try sizes.append(self.allocator, self.trackOf(token, size));
    }
    if (sizes.items.len == 0) {
        try sizes.append(self.allocator, .{});
    }
    const tracks = try self.allocator.alloc(Track, count);
    for (tracks, 0..) |*track, i| {
        track.* = if (i < side.leading)
            sizes.items[sizes.items.len - 1 - (side.leading - 1 - i) % sizes.items.len]
        else if (i - side.leading < listed.len)
            listed[i - side.leading]
        else
            sizes.items[(i - side.leading - listed.len) % sizes.items.len];
    }
    return tracks;
}

// Whether an item's content sized one of the columns. `width`: see place.
fn sizeColumns(self: *GridLayout, width: ?f64, comptime mode: layout.ContentMode) !bool {
    const space: Space = .{
        .size = width,
        .least = mode == .min,
        .content = self.owner._style_manager.gridAlignment(self.grid, .width),
    };
    // At their least, a max-content column's items still count unwrapped
    const widest = if (mode == .min) .full else mode;
    var needs: std.ArrayList(Need) = .empty;
    for (self.items.items) |*item| {
        const spanned = item.column.of(self.columns.tracks);
        if (space.readsContent(spanned) == false) {
            continue;
        }
        const size: layout.GridContribution = if (item.el) |el|
            layout.widthContributions(el, widest, hasAutomaticMinimum(spanned), self.owner)
        else blk: {
            const min = self.textWidth(item, .min);
            break :blk .{ .least = min, .min = min, .max = @max(min, self.textWidth(item, widest)) };
        };
        try needs.append(self.allocator, .{ .span = item.column, .size = size });
    }
    self.columns.sizeTracks(space, needs.items);
    return needs.items.len > 0;
}

fn textWidth(self: *const GridLayout, item: *const Item, comptime mode: layout.ContentMode) f64 {
    var line: layout.LineText(mode) = .{ .parent = item.parent orelse self.grid };
    for (item.text) |text| {
        line.add(text.ownData(), self.owner);
    }
    return layout.snapWidth(line.end());
}

// Reads each item's own height: the one it adds to the rows its content sizes,
// or keeps
fn measureHeights(self: *GridLayout, space: Space) void {
    for (self.items.items) |*item| {
        const el = item.el orelse {
            item.height = self.textHeight(item);
            continue;
        };
        if (space.readsContent(item.row.of(self.rows.tracks)) or layout.takesAreaHeight(el, self.owner) == false) {
            item.height = layout.boxHeight(el, self.owner);
        }
    }
}

fn textHeight(self: *const GridLayout, item: *const Item) f64 {
    const style_manager = &self.owner._style_manager;
    const parent = item.parent orelse self.grid;
    var wrap: text_measure.LineWrap = .{
        .line_width = areaOf(item.column.of(self.columns.tracks)).size,
        .font_size = style_manager.computedFontSize(parent),
        .white_space = style_manager.whiteSpace(parent),
        .line_height = style_manager.lineHeight(parent) orelse 0,
    };
    for (item.text) |text| {
        wrap.add(text.ownData());
    }
    return @max(wrap.wrappedHeight(), layout.textLineHeight(parent, self.owner));
}

fn sizeRows(self: *GridLayout, space: Space) !void {
    var needs: std.ArrayList(Need) = .empty;
    for (self.items.items) |*item| {
        const spanned = item.row.of(self.rows.tracks);
        const height = item.height orelse continue;
        if (space.readsContent(spanned) == false) {
            continue;
        }
        const size: layout.GridContribution = if (item.el) |el|
            layout.heightContributions(el, height, hasAutomaticMinimum(spanned), self.owner)
        else
            .{ .least = height, .min = height, .max = height };
        try needs.append(self.allocator, .{ .span = item.row, .size = size });
    }
    self.rows.sizeTracks(space, needs.items);
}

// Whether an item is at least as large as its content in these tracks (§6.6):
// not when it spans several, one of them flexible
fn hasAutomaticMinimum(tracks: []const Track) bool {
    return tracks.len == 1 or crossesFlexible(tracks) == false;
}

fn crossesFlexible(tracks: []const Track) bool {
    for (tracks) |track| {
        if (track.max == .fr) {
            return true;
        }
    }
    return false;
}

const Area = struct { start: f64, size: f64 };

// Where an item goes: the tracks it spans, and the gaps between them
fn areaOf(tracks: []const Track) Area {
    const first = tracks[0];
    const last = tracks[tracks.len - 1];
    return .{ .start = first.start, .size = @max(0, last.start + last.size - first.start) };
}

// Puts the items in the grid's cells (§8.5), in the order the grid flows: a
// row after the other (its `major` tracks) and along each (across its `minor`
// ones), or a column after the other.
const Placement = struct {
    allocator: Allocator,
    // By `order`
    items: []*Item,
    major: Axis,
    minor: Axis,
    dense: bool,
    // The cells taken: `stride` for each major track
    taken: std.DynamicBitSetUnmanaged = .{},
    stride: usize = 0,

    // `explicit`: the minor tracks there are without the items
    fn run(self: *Placement, explicit: u32) !void {
        var count = explicit;
        var locked: usize = 0;
        for (self.items) |item| {
            const minor = item.on(self.minor);
            count = @max(count, minor.end());
            if (minor.start == null and item.on(self.major).start != null) {
                locked += minor.len;
            }
        }
        count = @max(count, 1);
        // Those locked to a major track can go past the others
        self.stride = count + locked;

        // The ones placed on both axes
        for (self.items) |item| {
            if (item.on(self.major).start != null and item.on(self.minor).start != null) {
                try self.take(item);
            }
        }
        // The ones locked to a major track, each after those before it there
        var reached: std.AutoHashMapUnmanaged(i32, u32) = .empty;
        for (self.items) |item| {
            const minor = item.on(self.minor);
            const start = item.on(self.major).start orelse continue;
            if (minor.start != null) {
                continue;
            }
            const last = try reached.getOrPutValue(self.allocator, start, 0);
            minor.start = if (self.dense) 0 else @intCast(last.value_ptr.*);
            while (self.isTaken(item)) {
                minor.start.? += 1;
            }
            last.value_ptr.* = minor.end();
            count = @max(count, minor.end());
            try self.take(item);
        }
        // The others, from a cursor that only goes forward
        var major_at: i32 = 0;
        var minor_at: i32 = 0;
        for (self.items) |item| {
            const major = item.on(self.major);
            const minor = item.on(self.minor);
            if (major.start != null) {
                continue;
            }
            if (self.dense) {
                major_at = 0;
                minor_at = 0;
            }
            if (minor.start) |start| {
                if (start < minor_at) {
                    major_at += 1;
                }
                minor_at = start;
                major.start = major_at;
                while (self.isTaken(item)) {
                    major.start.? += 1;
                }
                major_at = major.start.?;
            } else {
                while (true) {
                    major.start = major_at;
                    minor.start = minor_at;
                    if (minor.end() > count) {
                        major_at += 1;
                        minor_at = 0;
                    } else if (self.isTaken(item)) {
                        minor_at += 1;
                    } else {
                        break;
                    }
                }
            }
            try self.take(item);
        }
    }

    fn isTaken(self: *const Placement, item: *Item) bool {
        const major = item.on(self.major);
        const minor = item.on(self.minor);
        const first: usize = @intCast(minor.start.?);
        for (@as(usize, @intCast(major.start.?))..major.end()) |track| {
            for (track * self.stride + first..track * self.stride + minor.end()) |cell| {
                if (cell >= self.taken.bit_length) {
                    return false;
                }
                if (self.taken.isSet(cell)) {
                    return true;
                }
            }
        }
        return false;
    }

    fn take(self: *Placement, item: *Item) !void {
        const major = item.on(self.major);
        const minor = item.on(self.minor);
        const length = major.end() * self.stride;
        if (length > self.taken.bit_length) {
            try self.taken.resize(self.allocator, @max(length, self.taken.bit_length * 2), false);
        }
        const first: usize = @intCast(minor.start.?);
        for (@as(usize, @intCast(major.start.?))..major.end()) |track| {
            self.taken.setRangeValue(.{ .start = track * self.stride + first, .end = track * self.stride + minor.end() }, true);
        }
    }
};

// One of a track's two sizes, as its list has it
const Breadth = union(enum) {
    px: f64,
    // A share of what the others leave
    fr: f64,
    auto,
    min_content,
    max_content,

    fn isIntrinsic(self: Breadth) bool {
        return switch (self) {
            .px, .fr => false,
            .auto, .min_content, .max_content => true,
        };
    }
};

const Track = struct {
    min: Breadth = .auto,
    max: Breadth = .auto,
    // fit-content()'s: how much of its max-content counts
    fit: f64 = inf,
    // See collapse
    collapsed: bool = false,

    // Its base size, and the limit it grows to (§12.4)
    size: f64 = 0,
    limit: f64 = inf,
    // From the grid's content box
    start: f64 = 0,

    // While items' space is shared: see Side.accommodate and share
    planned: f64 = 0,
    added: f64 = 0,
    room: f64 = 0,
    open: bool = false,
    touched: bool = false,
    // Its limit was infinite until its items' min-content set it
    growable: bool = false,

    // What it takes with nothing in it, for how many fit
    fn declared(self: Track) f64 {
        const min = switch (self.min) {
            .px => |px| px,
            else => 0,
        };
        return switch (self.max) {
            .px => |px| @max(min, px),
            else => min,
        };
    }
};

// What the grid has for its tracks on an axis
const Space = struct {
    // Its content box's, null when they give it its size
    size: ?f64 = null,
    // The limits of that one
    min: f64 = 0,
    max: f64 = inf,
    // Whether it's sized at its least
    least: bool = false,
    content: StyleManager.Justify = .start,

    // Whether what's in these tracks sizes one of them
    fn readsContent(self: Space, tracks: []const Track) bool {
        for (tracks) |track| {
            if (track.min.isIntrinsic() or track.max.isIntrinsic() or (track.max == .fr and self.size == null and self.least == false)) {
                return true;
            }
        }
        return false;
    }
};

// What an item needs of the tracks it spans
const Need = struct {
    span: Span,
    size: layout.GridContribution,

    fn isShorter(_: void, a: Need, b: Need) bool {
        return a.span.len < b.span.len;
    }
};

// The steps in which items' contributions grow tracks (§12.5): the first
// three their base sizes, the others their limits
const Phase = enum {
    minimum,
    content_minimum,
    max_content_minimum,
    intrinsic_maximum,
    max_content_maximum,

    fn growsLimits(self: Phase) bool {
        return self == .intrinsic_maximum or self == .max_content_maximum;
    }

    fn contribution(self: Phase, size: layout.GridContribution) f64 {
        return switch (self) {
            .minimum => size.least,
            .content_minimum, .intrinsic_maximum => size.min,
            .max_content_minimum, .max_content_maximum => size.max,
        };
    }

    fn affects(self: Phase, track: Track) bool {
        return switch (self) {
            .minimum => track.min.isIntrinsic(),
            .content_minimum => track.min == .min_content or track.min == .max_content,
            .max_content_minimum => track.min == .max_content,
            .intrinsic_maximum => track.max.isIntrinsic(),
            .max_content_maximum => track.max == .auto or track.max == .max_content,
        };
    }

    // Whether it's one of the tracks that go on growing past their limits,
    // before the others do
    fn goesOn(self: Phase, track: Track) bool {
        return switch (self) {
            .minimum, .content_minimum => track.max.isIntrinsic(),
            .max_content_minimum => track.max == .auto or track.max == .max_content,
            .intrinsic_maximum, .max_content_maximum => true,
        };
    }
};

const Name = struct {
    hash: u16,
    line: u32,
    edge: Edge,

    // [foo] names a line for either edge of an item, an area foo's start
    // (or [foo-start]) for a start only
    const Edge = enum { any, start, end };

    fn isBefore(_: void, a: Name, b: Name) bool {
        return a.line < b.line;
    }
};

// One of the grid's axes: its tracks, the implicit ones included
const Side = struct {
    gap: f64,
    tracks: []Track = &.{},
    // How many of the tracks are before the explicit grid's first
    leading: u32 = 0,
    explicit: u32 = 0,
    // The explicit ones repeat(auto-fit) added: from the first, to before the
    // second
    fitted: [2]u32 = .{ 0, 0 },
    // By line, once sortNames ran
    names: std.ArrayList(Name) = .empty,

    fn addName(self: *Side, allocator: Allocator, name: []const u8, line: u32) !void {
        try self.names.append(allocator, .{ .hash = StyleManager.gridNameHash(name), .line = line, .edge = .any });
        inline for (.{ .{ "-start", .start }, .{ "-end", .end } }) |suffix| {
            if (std.mem.cutSuffix(u8, name, suffix[0])) |area| {
                try self.names.append(allocator, .{ .hash = StyleManager.gridNameHash(area), .line = line, .edge = suffix[1] });
            }
        }
    }

    fn sortNames(self: *Side) void {
        std.mem.sort(Name, self.names.items, {}, Name.isBefore);
    }

    fn spanOf(self: *const Side, from: Line, to: Line) Span {
        return .between(self.lineIndex(from, .start), self.lineIndex(to, .end), from, to);
    }

    // A line, from the explicit grid's first; null for auto and a span (§8.3)
    fn lineIndex(self: *const Side, line: Line, edge: Name.Edge) ?i32 {
        // The explicit grid's last line
        const last: i32 = @intCast(self.explicit);
        if (line.name == 0) {
            if (line.number == 0) {
                return null;
            }
            return if (line.number > 0) @as(i32, line.number) - 1 else last + 1 + line.number;
        }
        const names = self.names.items;
        if (line.number == 0) {
            for (names) |name| {
                if (name.hash == line.name and name.edge == edge) {
                    return @intCast(name.line);
                }
            }
        }
        // The n-th of that name, from the end when negative. Every line past
        // the explicit grid has it too.
        var left: i32 = if (line.number == 0) 1 else line.number;
        const step: i32 = if (left > 0) 1 else -1;
        var seen: ?u32 = null;
        for (0..names.len) |i| {
            const name = names[if (step > 0) i else names.len - 1 - i];
            if (name.hash != line.name or name.edge != .any or name.line == seen) {
                continue;
            }
            seen = name.line;
            left -= step;
            if (left == 0) {
                return @intCast(name.line);
            }
        }
        return if (step > 0) last + left else left;
    }

    // What the tracks take together, with the gaps between them
    fn total(self: *const Side) f64 {
        var sum: f64 = 0;
        for (self.tracks) |track| {
            sum += track.size;
        }
        return sum + self.gapsIn(self.tracks);
    }

    fn gapsIn(self: *const Side, tracks: []const Track) f64 {
        var count: f64 = 0;
        for (tracks) |track| {
            if (track.collapsed == false) {
                count += 1;
            }
        }
        return self.gap * @max(0, count - 1);
    }

    // The track sizing algorithm (§12.3), and where each track starts then.
    // `needs`: those of the items in tracks that read them.
    fn sizeTracks(self: *Side, space: Space, needs: []Need) void {
        for (self.tracks) |*track| {
            track.size = switch (track.min) {
                .px => |px| px,
                else => 0,
            };
            track.limit = switch (track.max) {
                .px => |px| @max(px, track.size),
                else => inf,
            };
        }
        // Those in one track, then those that share two, three... and last
        // the ones that cross a flexible one, together (§12.5)
        std.mem.sort(Need, needs, {}, Need.isShorter);
        var rest = needs;
        while (rest.len > 0) {
            var count: usize = 1;
            while (count < rest.len and rest[count].span.len == rest[0].span.len) {
                count += 1;
            }
            self.accommodate(rest[0..count], false);
            rest = rest[count..];
        }
        self.accommodate(needs, true);
        for (self.tracks) |*track| {
            if (track.limit == inf) {
                track.limit = track.size;
            }
        }
        self.growToLimits(space);
        self.expandFlexible(space, needs);
        if (space.content == .stretch and space.least == false) {
            self.stretch(space.size orelse space.min);
        }
        self.setStarts(space);
    }

    // Grows the tracks until these items fit, whose spans are as long, or
    // that cross a flexible track (`flexible`: only those grow then)
    fn accommodate(self: *Side, needs: []const Need, flexible: bool) void {
        for (std.enums.values(Phase)) |phase| {
            if (phase == .intrinsic_maximum) {
                if (flexible) {
                    // Its limit isn't its items'
                    break;
                }
                for (self.tracks) |*track| {
                    track.limit = @max(track.limit, track.size);
                }
            }
            var grew = false;
            for (needs) |need| {
                const spanned = need.span.of(self.tracks);
                if (crossesFlexible(spanned) == flexible) {
                    self.distribute(phase, spanned, need.size, flexible);
                    grew = true;
                }
            }
            if (grew == false) {
                break;
            }
            for (self.tracks) |*track| {
                if (track.touched == false) {
                    continue;
                }
                if (phase.growsLimits() == false) {
                    track.size += track.planned;
                } else if (track.limit == inf) {
                    track.limit = track.size + track.planned;
                    track.growable = phase == .intrinsic_maximum;
                } else {
                    track.limit += track.planned;
                }
                track.planned = 0;
                track.touched = false;
            }
        }
        for (self.tracks) |*track| {
            track.growable = false;
        }
    }

    // Shares what an item needs past the tracks it spans among those the phase
    // grows (§12.5.1): up to their limits, then past them
    fn distribute(self: *const Side, phase: Phase, spanned: []Track, size: layout.GridContribution, flexible: bool) void {
        const limits = phase.growsLimits();
        var extra = phase.contribution(size) - self.gapsIn(spanned);
        var affected: f64 = 0;
        var factors: f64 = 0;
        for (spanned) |*track| {
            const grown = if (limits and track.limit != inf) track.limit else track.size;
            extra -= grown;
            track.added = 0;
            track.open = phase.affects(track.*) and (flexible == false or track.max == .fr);
            if (track.open == false) {
                continue;
            }
            track.touched = true;
            affected += 1;
            track.room = if (limits == false)
                @min(track.limit, track.fit) - track.size
            else if (track.limit == inf or track.growable) track.fit - grown else 0;
            switch (track.max) {
                .fr => |factor| factors += factor,
                else => {},
            }
        }
        if (affected == 0 or extra <= 0) {
            return;
        }
        if (flexible) {
            // By their factors, but for what a sum under 1 leaves
            const shared = if (factors > 0) extra * @min(1, factors) else 0;
            for (spanned) |*track| {
                if (track.open) {
                    track.planned = @max(track.planned, (if (factors > 0) shared * track.max.fr / factors else 0) + (extra - shared) / affected);
                }
            }
            return;
        }
        extra = share(spanned, extra);
        if (extra > 0) {
            var any = false;
            for (spanned) |track| {
                any = any or (phase.affects(track) and phase.goesOn(track));
            }
            for (spanned) |*track| {
                track.open = phase.affects(track.*) and (any == false or phase.goesOn(track.*));
                track.room = if (limits) track.fit - (if (track.limit == inf) track.size else track.limit) - track.added else inf;
            }
            _ = share(spanned, extra);
        }
        for (spanned) |*track| {
            track.planned = @max(track.planned, track.added);
        }
    }

    // Grows the tracks into the free space, up to their limits (§12.6)
    fn growToLimits(self: *Side, space: Space) void {
        if (space.least) {
            return;
        }
        const available = space.size orelse blk: {
            var most = self.gapsIn(self.tracks);
            for (self.tracks) |track| {
                most += track.limit;
            }
            break :blk @min(most, space.max);
        };
        const free = available - self.total();
        for (self.tracks) |*track| {
            track.added = 0;
            track.open = track.limit > track.size;
            track.room = track.limit - track.size;
        }
        _ = share(self.tracks, free);
        for (self.tracks) |*track| {
            track.size += track.added;
        }
    }

    // Gives the flexible tracks what the others leave (§12.7)
    fn expandFlexible(self: *Side, space: Space, needs: []const Need) void {
        if (space.least or crossesFlexible(self.tracks) == false) {
            return;
        }
        var fraction: f64 = 0;
        const available = space.size orelse blk: {
            for (self.tracks) |track| {
                switch (track.max) {
                    .fr => |factor| fraction = @max(fraction, track.size / @max(1, factor)),
                    else => {},
                }
            }
            for (needs) |need| {
                const spanned = need.span.of(self.tracks);
                if (crossesFlexible(spanned)) {
                    fraction = @max(fraction, self.fractionOf(spanned, need.size.max));
                }
            }
            var whole = self.total();
            for (self.tracks) |track| {
                switch (track.max) {
                    .fr => |factor| whole += @max(0, factor * fraction - track.size),
                    else => {},
                }
            }
            // Its limits, where it's past one, make its size known
            break :blk if (whole < space.min) space.min else if (whole > space.max) space.max else null;
        };
        if (available) |size| {
            if (size <= self.total()) {
                return;
            }
            fraction = self.fractionOf(self.tracks, size);
        }
        // In whole layout units: what one track loses goes to the next
        var lost: f64 = 0;
        for (self.tracks) |*track| {
            switch (track.max) {
                .fr => |factor| {
                    const exact = fraction * factor + lost;
                    const size = floorUnit(exact);
                    if (size >= track.size) {
                        track.size = size;
                        lost = @max(0, exact - size);
                    }
                },
                else => {},
            }
        }
    }

    // The size of 1fr when these tracks fill `size` (§12.7.1): one its content
    // makes larger than its share counts as it is
    fn fractionOf(self: *const Side, tracks: []Track, size: f64) f64 {
        for (tracks) |*track| {
            track.open = track.max == .fr;
        }
        while (true) {
            var left = size - self.gapsIn(tracks);
            var factors: f64 = 0;
            for (tracks) |track| {
                if (track.open) {
                    factors += track.max.fr;
                } else {
                    left -= track.size;
                }
            }
            const fraction = @max(0, left) / @max(1, factors);
            var settled = true;
            for (tracks) |*track| {
                if (track.open and fraction * track.max.fr < track.size) {
                    track.open = false;
                    settled = false;
                }
            }
            if (settled) {
                return fraction;
            }
        }
    }

    // Gives the auto tracks what's left of `size` (§12.8)
    fn stretch(self: *Side, size: f64) void {
        const free = size - self.total();
        for (self.tracks) |*track| {
            track.added = 0;
            track.open = track.max == .auto;
            track.room = inf;
        }
        _ = share(self.tracks, free);
        for (self.tracks) |*track| {
            track.size += track.added;
        }
    }

    // Lines the tracks up, where the grid's content alignment puts them (§10.5)
    fn setStarts(self: *Side, space: Space) void {
        const taken = self.total();
        const free = (space.size orelse std.math.clamp(taken, space.min, @max(space.min, space.max))) - taken;
        var count: f64 = 0;
        for (self.tracks) |track| {
            count += @floatFromInt(@intFromBool(track.collapsed == false));
        }
        // Only center and end move them when they overflow
        const spread = if (count > 0) @max(0, free) else 0;
        var at: f64, const between: f64 = switch (space.content) {
            .start, .stretch => .{ 0, 0 },
            .center => .{ free / 2, 0 },
            .end => .{ free, 0 },
            .space_between => .{ 0, if (count > 1) spread / (count - 1) else 0 },
            .space_around => .{ spread / @max(1, count) / 2, spread / @max(1, count) },
            .space_evenly => .{ spread / (count + 1), spread / (count + 1) },
        };
        for (self.tracks) |*track| {
            track.start = at;
            if (track.collapsed == false) {
                at += track.size + self.gap + between;
            }
        }
    }
};

// Shares `amount` among the open tracks equally, each no further than its
// room. Returns what none had room for.
fn share(tracks: []Track, amount: f64) f64 {
    var left = amount;
    while (left > 0) {
        var open: f64 = 0;
        for (tracks) |track| {
            open += @floatFromInt(@intFromBool(track.open));
        }
        if (open == 0) {
            return left;
        }
        // One with less room than its part leaves the rest to the others
        const part = left / open;
        var filled = false;
        for (tracks) |*track| {
            if (track.open and track.room <= part) {
                const given = @max(0, track.room);
                track.added += given;
                left -= given;
                track.open = false;
                filled = true;
            }
        }
        if (filled) {
            continue;
        }
        // In whole layout units: the last takes what that leaves
        for (tracks) |*track| {
            if (track.open) {
                const given = if (open == 1) left else floorUnit(left / open);
                track.added += given;
                left -= given;
                open -= 1;
            }
        }
        return 0;
    }
    return 0;
}

// In Chrome's 1/64px layout unit
fn floorUnit(size: f64) f64 {
    return @floor(size * 64 + 1e-6) / 64;
}
