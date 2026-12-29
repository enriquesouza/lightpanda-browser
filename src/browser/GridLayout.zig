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
const lengths = @import("css/lengths.zig");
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
// Tracks of an axis with the implicit ones, which items add up to any number
// of: those past it are on the last one (§6.6 of CSS Grid 2)
const max_placed_tracks = 200_000;
// Those of the grids being laid out one inside the other, together: each keeps
// its own while its items are. Past it, there are `min_placed_tracks` of them
// on an axis.
const max_open_tracks = 500_000;
const min_placed_tracks = 100;
// Names the lines of an axis can have. An area gives them four.
const max_names = 100_000;
const max_areas = max_names / 4;

const GridLayout = @This();

allocator: Allocator,
owner: *Frame,
grid: *Element,
template: StyleManager.GridTemplate,
// How many tracks an axis can have: see max_open_tracks
most: u32,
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

pub const Axis = enum { column, row };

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

    // Puts it at `start`, or as near as the grid goes: `most` tracks
    fn settle(self: *Span, start: u32, most: u32) void {
        const first = @min(start, most - 1);
        self.start = @intCast(first);
        self.len = @min(self.len, most - first);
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
        logFailure("grid columns", err);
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
    defer self.close();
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
        logFailure("grid content width", err);
        return null;
    };
}

fn columnsWidth(grid: *Element, comptime mode: layout.ContentMode, owner: *Frame) !f64 {
    const arena = try owner.getArena("GridLayout.contentWidth");
    defer arena.release();

    var self: GridLayout = .init(arena.allocator(), grid, owner);
    defer self.close();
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
        logFailure("grid rows", err);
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
    defer self.close();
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
        try self.measureHeights(space);
    }
    try self.sizeRows(space);
    var row: Row = .{ .content = self.rows.total() };
    if (space.size == null and std.mem.findScalar(u8, self.template.rows, '%') != null) {
        // A percentage was auto: now it's of the height that gave the grid,
        // which doesn't follow (§7.2.1)
        space.size = std.math.clamp(row.content, space.min, @max(space.min, space.max));
        const listed = try self.listTracks(self.allocator, &self.rows, self.template.rows, space.size);
        try self.fillTracks(self.rows, listed, self.template.auto_rows, space.size);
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

/// The resolved track sizes of `grid` along `axis` (CSS Grid §7.2.6),
/// formatted as space-separated pixel lengths or `"none"` when there are no
/// tracks. Returns null on failure.
pub fn resolvedTracks(grid: *Element, comptime axis: Axis, arena: Allocator, owner: *Frame) ?[]const u8 {
    const fill = StyleManager.fill_check.enter(&owner._style_manager);
    defer StyleManager.fill_check.exit(fill);
    return resolvedTracksInner(grid, axis, arena, owner) catch |err| {
        logFailure("grid resolved", err);
        return null;
    };
}

fn resolvedTracksInner(grid: *Element, comptime axis: Axis, out_arena: Allocator, owner: *Frame) ![]const u8 {
    const style_manager = &owner._style_manager;
    const memo = &style_manager.layout_memo;
    const scratch = try owner.getArena("GridLayout.resolved");
    defer scratch.release();

    const width = layout.innerWidth(grid, owner);
    var self: GridLayout = .init(scratch.allocator(), grid, owner);
    defer self.close();
    try self.collect();

    const tracks: []const Track = switch (axis) {
        .column => blk: {
            try self.place(width, self.declaredHeight());
            _ = try self.sizeColumns(width, .full);
            break :blk self.columns.tracks;
        },
        .row => blk: {
            var space: Space = .{ .content = style_manager.gridAlignment(grid, .height) };
            for (self.items.items) |item| {
                const el = item.el orelse continue;
                space.size = layout.containerSpace(el, grid, owner);
            }
            if (space.size == null) {
                space.min, space.max = layout.innerHeightLimits(grid, owner);
            }
            try self.place(width, space.size);
            for (self.items.items) |item| {
                if (item.el == null) {
                    _ = try self.sizeColumns(width, .full);
                    break;
                }
            }
            if (memo.beginSizingItems(grid)) {
                defer memo.endSizingItems(grid);
                try self.measureHeights(space);
            } else {
                try self.measureHeights(space);
            }
            try self.sizeRows(space);
            if (space.size == null and std.mem.findScalar(u8, self.template.rows, '%') != null) {
                const content = self.rows.total();
                space.size = std.math.clamp(content, space.min, @max(space.min, space.max));
                const listed = try self.listTracks(self.allocator, &self.rows, self.template.rows, space.size);
                try self.fillTracks(self.rows, listed, self.template.auto_rows, space.size);
                try self.sizeRows(space);
            }
            break :blk self.rows.tracks;
        },
    };

    if (tracks.len == 0) {
        return "none";
    }
    var buf = std.Io.Writer.Allocating.init(out_arena);
    for (tracks, 0..) |track, i| {
        if (i != 0) {
            try buf.writer.writeByte(' ');
        }
        try lengths.writeNumber(&buf.writer, track.size);
        try buf.writer.writeAll("px");
    }
    return buf.written();
}

fn init(allocator: Allocator, grid: *Element, owner: *Frame) GridLayout {
    const style_manager = &owner._style_manager;
    return .{
        .allocator = allocator,
        .owner = owner,
        .grid = grid,
        .template = style_manager.gridTemplate(allocator, grid),
        .most = @max(min_placed_tracks, @min(max_placed_tracks, (max_open_tracks -| style_manager.grid_tracks) / 2)),
        .columns = .{ .owner = owner, .gap = style_manager.gap(grid, .width) },
        .rows = .{ .owner = owner, .gap = style_manager.gap(grid, .height) },
    };
}

fn close(self: *GridLayout) void {
    self.owner._style_manager.grid_tracks -= self.columns.tracks.len + self.rows.tracks.len;
}

fn logFailure(comptime message: []const u8, err: anyerror) void {
    // A page being stopped is no failure
    if (err != error.Terminated) {
        log.warn(.browser, message, .{ .err = err });
    }
}

// Its lists and items can be of any length: asked in the loops that go through
// them, where nothing else would stop the thread. Only a script is given up on,
// see Caller.deinit for what it measured: a stopped page can still be drawn.
fn checkTerminated(owner: *const Frame) error{Terminated}!void {
    const env = owner.js.env;
    if (env.terminatePending() and env.isRunningScript()) {
        return error.Terminated;
    }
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
    try checkTerminated(self.owner);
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
    // Only what's left of it is kept while the items are laid out
    const scratch = try self.owner.getArena("GridLayout.place");
    defer scratch.release();
    const allocator = scratch.allocator();
    defer {
        self.columns.names = .empty;
        self.rows.names = .empty;
    }

    try self.nameAreas(allocator);
    const listed_columns = try self.listTracks(allocator, &self.columns, self.template.columns, width);
    const listed_rows = try self.listTracks(allocator, &self.rows, self.template.rows, height);
    self.columns.explicit = @max(self.columns.explicit, @as(u32, @intCast(listed_columns.len)));
    self.rows.explicit = @max(self.rows.explicit, @as(u32, @intCast(listed_rows.len)));
    self.columns.sortNames();
    self.rows.sortNames();

    const ordered = try allocator.alloc(*Item, self.items.items.len);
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
        side.leading = @min(@as(u32, @intCast(-first)), self.most - @max(1, side.explicit));
        for (ordered) |item| {
            const span = item.on(axis);
            if (span.start) |start| {
                span.settle(@intCast(@max(0, start + @as(i32, @intCast(side.leading)))), self.most);
            } else {
                span.len = @min(span.len, self.most);
            }
        }
    }

    const by_column = self.template.by_column;
    var placement: Placement = .{
        .allocator = allocator,
        .layout = self,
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
    inline for (.{ .{ &self.columns, columns }, .{ &self.rows, rows } }) |entry| {
        const side, const count = entry;
        side.tracks = try self.allocator.alloc(Track, count);
        self.owner._style_manager.grid_tracks += count;
    }
    try self.fillTracks(self.columns, listed_columns, self.template.auto_columns, width);
    try self.fillTracks(self.rows, listed_rows, self.template.auto_rows, height);
    try self.collapse(&self.columns, .column);
    try self.collapse(&self.rows, .row);
}

// Empty repeat(auto-fit) tracks take no room, nor do the gaps beside them
fn collapse(self: *GridLayout, side: *Side, axis: Axis) !void {
    const first, const end = side.fitted;
    if (first == end) {
        return;
    }
    const tracks = side.tracks[side.leading + first .. side.leading + end];
    for (tracks) |*track| {
        track.collapsed = true;
    }
    for (self.items.items) |*item| {
        for (try side.tracksOf(item.on(axis).*)) |*track| {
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
fn nameAreas(self: *GridLayout, allocator: Allocator) !void {
    const Named = struct {
        column: Edges,
        row: Edges,

        const Edges = struct { start: u32, end: u32 };
    };
    const most = @min(self.most, max_tracks);
    var areas: std.StringHashMapUnmanaged(Named) = .empty;
    var tokens: Tokens = .{ .rest = self.template.areas };
    var row: u32 = 0;
    while (tokens.next()) |token| {
        if (token[0] != '"' and token[0] != '\'') {
            continue;
        }
        if (row == most) {
            break;
        }
        try checkTerminated(self.owner);
        var column: u32 = 0;
        var cells = std.mem.tokenizeAny(u8, std.mem.trim(u8, token, "\"'"), &std.ascii.whitespace);
        while (cells.next()) |cell| {
            if (column == most) {
                break;
            }
            defer column += 1;
            if (cell[0] == '.') {
                continue;
            }
            if (areas.getPtr(cell)) |area| {
                area.column.end = @max(area.column.end, column + 1);
                area.row.end = row + 1;
            } else if (areas.count() < max_areas) {
                try areas.put(allocator, cell, .{ .column = .{ .start = column, .end = column + 1 }, .row = .{ .start = row, .end = row + 1 } });
            }
        }
        self.columns.explicit = @max(self.columns.explicit, column);
        row += 1;
    }
    self.rows.explicit = row;
    var it = areas.iterator();
    while (it.next()) |area| {
        const name = area.key_ptr.*;
        inline for (.{ .{ &self.columns, area.value_ptr.column }, .{ &self.rows, area.value_ptr.row } }) |entry| {
            const side, const edges = entry;
            try side.addName(allocator, try std.mem.concat(allocator, u8, &.{ name, "-start" }), edges.start);
            try side.addName(allocator, try std.mem.concat(allocator, u8, &.{ name, "-end" }), edges.end);
        }
    }
}

// The tracks a grid-template-columns or grid-template-rows lists. `size`: see
// place.
fn listTracks(self: *const GridLayout, allocator: Allocator, side: *Side, text: []const u8, size: ?f64) ![]const Track {
    var list: TrackList = .{ .allocator = allocator, .layout = self, .side = side, .text = text, .size = size, .most = @min(self.most, max_tracks) };
    try list.add(text, .list);
    try list.endRow();
    return list.tracks.items;
}

const TrackList = struct {
    allocator: Allocator,
    layout: *const GridLayout,
    side: *Side,
    text: []const u8,
    size: ?f64,
    most: u32,
    tracks: std.ArrayList(Track) = .empty,
    // After the string of a row, whose size comes next (grid-template)
    in_row: bool = false,
    // A repeat(auto-fill) or repeat(auto-fit) was: there's one at most
    filled: bool = false,

    const Kind = enum { list, repeated };
    const Error = error{ OutOfMemory, Terminated };

    fn add(self: *TrackList, text: []const u8, kind: Kind) Error!void {
        var tokens: Tokens = .{ .rest = text };
        while (tokens.next()) |token| {
            try checkTerminated(self.layout.owner);
            switch (token[0]) {
                '[' => {
                    try self.endRow();
                    var names = std.mem.tokenizeAny(u8, std.mem.trim(u8, token, "[]"), &std.ascii.whitespace);
                    while (names.next()) |name| {
                        try self.side.addName(self.allocator, name, @intCast(self.tracks.items.len));
                    }
                },
                '"', '\'' => {
                    try self.endRow();
                    self.in_row = true;
                },
                else => {
                    self.in_row = false;
                    if (Tokens.repeat(token)) |args| {
                        if (kind == .repeated) {
                            // repeat() doesn't nest
                            continue;
                        }
                        try self.addRepeat(args[0], args[1]);
                    } else if (std.ascii.eqlIgnoreCase(token, "none") == false) {
                        try self.addTrack(self.layout.trackOf(token, self.size));
                    }
                },
            }
        }
    }

    fn addTrack(self: *TrackList, track: Track) !void {
        if (self.tracks.items.len < self.most) {
            try self.tracks.append(self.allocator, track);
        }
    }

    // A row with no size after its string is auto
    fn endRow(self: *TrackList) !void {
        if (self.in_row) {
            self.in_row = false;
            try self.addTrack(.{});
        }
    }

    fn addRepeat(self: *TrackList, times: []const u8, list: []const u8) Error!void {
        const fits = std.ascii.eqlIgnoreCase(times, "auto-fit");
        const fills = fits or std.ascii.eqlIgnoreCase(times, "auto-fill");
        if (fills and self.filled) {
            return;
        }
        self.filled = self.filled or fills;
        const count = if (fills) self.fillCount(list) else std.fmt.parseInt(u32, times, 10) catch return;
        if (count == 0) {
            return;
        }
        const names = &self.side.names;
        const first: u32 = @intCast(self.tracks.items.len);
        const first_name = names.items.len;
        try self.add(list, .repeated);
        const tracks: u32 = @intCast(self.tracks.items.len - first);
        const named = names.items.len - first_name;
        // The others are as the first
        for (1..count) |i| {
            if (tracks == 0 or self.tracks.items.len == self.most) {
                break;
            }
            for (0..tracks) |track| {
                try self.addTrack(self.tracks.items[first + track]);
            }
            for (0..@min(named, max_names -| names.items.len)) |at| {
                var name = names.items[first_name + at];
                name.line = @intCast(@min(name.line + i * tracks, self.most));
                try names.append(self.allocator, name);
            }
        }
        if (fits) {
            self.side.fitted = .{ first, @intCast(self.tracks.items.len) };
        }
    }

    // How many times a repeat(auto-fill) goes: as many as fit beside the rest
    // of the list, once when that isn't known (§7.2.3.2)
    fn fillCount(self: *const TrackList, list: []const u8) u32 {
        const size = self.size orelse return 1;
        const others = self.extentOf(self.text, .list);
        const one = self.extentOf(list, .repeated);
        const gap = self.side.gap;
        const free = size + gap - others.size - others.count * gap;
        return @intFromFloat(std.math.clamp(@floor((free + 1e-6) / (@max(1, one.size) + one.count * gap)), 1, max_tracks));
    }

    const Extent = struct { size: f64 = 0, count: f64 = 0 };

    // What a list's tracks take when nothing is in them, but for its
    // repeat(auto-fill)'s
    fn extentOf(self: *const TrackList, text: []const u8, kind: Kind) Extent {
        var extent: Extent = .{};
        var tokens: Tokens = .{ .rest = text };
        while (tokens.next()) |token| {
            if (token[0] == '[') {
                continue;
            }
            if (Tokens.repeat(token)) |args| {
                if (kind == .repeated) {
                    continue;
                }
                const times = std.fmt.parseInt(u32, args[0], 10) catch continue;
                const one = self.extentOf(args[1], .repeated);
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

// A side's tracks: the `listed` ones, with the implicit ones around them,
// which the sizes of `added` (grid-auto-columns) go round (§7.6)
fn fillTracks(self: *const GridLayout, side: Side, listed: []const Track, added: []const u8, size: ?f64) !void {
    var sizes: std.ArrayList(Track) = .empty;
    var tokens: Tokens = .{ .rest = added };
    while (tokens.next()) |token| {
        try checkTerminated(self.owner);
        if (sizes.items.len == max_tracks) {
            break;
        }
        try sizes.append(self.allocator, self.trackOf(token, size));
    }
    if (sizes.items.len == 0) {
        try sizes.append(self.allocator, .{});
    }
    for (side.tracks, 0..) |*track, i| {
        track.* = if (i < side.leading)
            sizes.items[sizes.items.len - 1 - (side.leading - 1 - i) % sizes.items.len]
        else if (i - side.leading < listed.len)
            listed[i - side.leading]
        else
            sizes.items[(i - side.leading - listed.len) % sizes.items.len];
    }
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
        const spanned = try self.columns.tracksOf(item.column);
        if (space.readsContent(spanned) == false) {
            continue;
        }
        const flexible = crossesFlexible(spanned);
        const size: layout.GridContribution = if (item.el) |el|
            layout.widthContributions(el, widest, hasAutomaticMinimum(spanned, flexible), self.owner)
        else blk: {
            const min = self.textWidth(item, .min);
            break :blk .{ .least = min, .min = min, .max = @max(min, self.textWidth(item, widest)) };
        };
        try needs.append(self.allocator, .{ .span = item.column, .size = size, .flexible = flexible });
    }
    try self.columns.sizeTracks(space, needs.items);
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
fn measureHeights(self: *GridLayout, space: Space) !void {
    for (self.items.items) |*item| {
        const el = item.el orelse {
            item.height = self.textHeight(item);
            continue;
        };
        if (space.readsContent(try self.rows.tracksOf(item.row)) or layout.takesAreaHeight(el, self.owner) == false) {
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
        const spanned = try self.rows.tracksOf(item.row);
        const height = item.height orelse continue;
        if (space.readsContent(spanned) == false) {
            continue;
        }
        const flexible = crossesFlexible(spanned);
        const size: layout.GridContribution = if (item.el) |el|
            layout.heightContributions(el, height, hasAutomaticMinimum(spanned, flexible), self.owner)
        else
            .{ .least = height, .min = height, .max = height };
        try needs.append(self.allocator, .{ .span = item.row, .size = size, .flexible = flexible });
    }
    try self.rows.sizeTracks(space, needs.items);
}

// Whether an item is at least as large as its content in these tracks (§6.6):
// not when it spans several, one of them flexible
fn hasAutomaticMinimum(tracks: []const Track, flexible: bool) bool {
    return tracks.len == 1 or flexible == false;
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
    layout: *const GridLayout,
    // By `order`
    items: []*Item,
    major: Axis,
    minor: Axis,
    dense: bool,
    // What those placed take, by minor track
    taken: std.ArrayList(Taken) = .empty,
    ranges: usize = 0,
    // Past the last major track taken
    end: u32 = 0,
    // See freeFrom
    window: std.ArrayList(Cell) = .empty,

    // Ranges there are at most. Past it, each item goes after all the others.
    const max_ranges = 2_000_000;

    const Cell = struct { major: u32 = 0, minor: u32 = 0 };

    // Where the search for a place goes on from. A dense one starts over for
    // each item, but one of the same shape finds taken what the last found so.
    const Search = struct {
        // The track it's locked to
        line: ?i32 = null,
        size: Cell = .{},
    };
    const Searches = std.AutoHashMapUnmanaged(Search, Cell);

    // The major tracks taken on a minor one: ranges, in order, with free ones
    // between them
    const Taken = struct {
        ranges: std.ArrayList(Range) = .empty,

        const Range = struct {
            start: u32,
            // Past its last
            end: u32,

            fn endsBefore(track: u32, range: Range) bool {
                return range.end < track;
            }
        };

        // The first of `len` free ones in a row, from `from` on
        fn freeFrom(self: *const Taken, from: u32, len: u32) u32 {
            const ranges = self.ranges.items;
            if (ranges.len == 0 or ranges[ranges.len - 1].end <= from) {
                return from;
            }
            var first = from;
            for (ranges[std.sort.partitionPoint(Range, ranges, from + 1, Range.endsBefore)..]) |range| {
                if (range.start >= first + len) {
                    break;
                }
                first = range.end;
            }
            return first;
        }

        // One with those it touches
        fn add(self: *Taken, allocator: Allocator, range: Range) !void {
            const ranges = self.ranges.items;
            if (ranges.len == 0 or ranges[ranges.len - 1].end < range.start) {
                return self.ranges.append(allocator, range);
            }
            const first = std.sort.partitionPoint(Range, ranges, range.start, Range.endsBefore);
            var joined = range;
            var end = first;
            while (end < ranges.len and ranges[end].start <= range.end) : (end += 1) {
                joined.start = @min(joined.start, ranges[end].start);
                joined.end = @max(joined.end, ranges[end].end);
            }
            try self.ranges.replaceRange(allocator, first, end - first, &.{joined});
        }
    };

    // `explicit`: the minor tracks there are without the items
    fn run(self: *Placement, explicit: u32) !void {
        var count = @max(explicit, 1);
        for (self.items) |item| {
            count = @max(count, item.on(self.minor).end());
        }

        // The ones placed on both axes
        for (self.items) |item| {
            const major = item.on(self.major).start orelse continue;
            const minor = item.on(self.minor).start orelse continue;
            try self.take(item, .{ .major = @intCast(major), .minor = @intCast(minor) });
        }
        // The ones locked to a major track, each after those before it there
        var locked: Searches = .empty;
        for (self.items) |item| {
            const start = item.on(self.major).start orelse continue;
            if (item.on(self.minor).start != null) {
                continue;
            }
            const size = self.sizeOf(item);
            const last = try locked.getOrPutValue(self.allocator, .{ .line = start, .size = if (self.dense) size else .{} }, .{});
            try self.take(item, self.freeAlong(.{ .major = @intCast(start), .minor = last.value_ptr.minor }, size));
            last.value_ptr.minor = item.on(self.minor).end();
            count = @max(count, last.value_ptr.minor);
        }
        // The others, from a cursor that only goes forward
        var cursor: Cell = .{};
        var searches: Searches = .empty;
        for (self.items) |item| {
            if (item.on(self.major).start != null) {
                continue;
            }
            const line = item.on(self.minor).start;
            const size = self.sizeOf(item);
            const search: Search = .{ .line = line, .size = size };
            if (self.dense) {
                cursor = searches.get(search) orelse .{};
            }
            if (line) |start| {
                if (start < cursor.minor) {
                    cursor.major += 1;
                }
                cursor.minor = @intCast(start);
                cursor.major = try self.freeDown(cursor, size);
            } else {
                cursor = try self.freeFrom(cursor, size, count);
            }
            try self.take(item, cursor);
            if (self.dense) {
                try searches.put(self.allocator, search, cursor);
            }
        }
    }

    fn sizeOf(self: *const Placement, item: *Item) Cell {
        return .{ .major = item.on(self.major).len, .minor = item.on(self.minor).len };
    }

    fn isFull(self: *const Placement) bool {
        return self.ranges >= max_ranges;
    }

    // The first of `len` free major tracks in a row on a minor one
    fn freeOn(self: *const Placement, minor: u32, from: u32, len: u32) u32 {
        return if (minor < self.taken.items.len) self.taken.items[minor].freeFrom(from, len) else from;
    }

    // The first place from `from` on, on the major tracks it's at
    fn freeAlong(self: *const Placement, from: Cell, size: Cell) Cell {
        var first = from;
        if (self.isFull()) {
            return first;
        }
        var minor = from.minor;
        while (minor < @min(first.minor + size.minor, self.taken.items.len)) : (minor += 1) {
            if (self.freeOn(minor, from.major, size.major) != from.major) {
                first.minor = minor + 1;
            }
        }
        return first;
    }

    // The major track of the first place from `from` on, on the minor tracks
    // it's at
    fn freeDown(self: *const Placement, from: Cell, size: Cell) !u32 {
        var major = from.major;
        if (self.isFull()) {
            return @max(major, self.end);
        }
        // Goes round them until they all are free from the same one. Those
        // nothing was put on are from any.
        const count = @min(from.minor + size.minor, self.taken.items.len) -| from.minor;
        var agreed: usize = 0;
        var i: usize = 0;
        while (agreed < count) : (i = (i + 1) % count) {
            try checkTerminated(self.layout.owner);
            const free = self.taken.items[from.minor + i].freeFrom(major, size.major);
            agreed = if (free == major) agreed + 1 else 1;
            major = free;
        }
        return major;
    }

    // The first place from `from` on, a major track after the other, across
    // `count` minor ones: at least as many as `size` has
    fn freeFrom(self: *Placement, from: Cell, size: Cell, count: u32) !Cell {
        if (self.isFull()) {
            return .{ .major = @max(from.major, self.end) };
        }
        var at = from;
        while (at.major < self.layout.most) {
            try checkTerminated(self.layout.owner);
            // Each minor track is free from some major one on. Those of a
            // place all are from the last of them: the first place can't be
            // before the least of that, and those before at.minor weren't
            // looked at.
            var least: u32 = if (at.minor > 0) at.major + 1 else std.math.maxInt(u32);
            // The ones that can be the last in the places that end past here
            const window = &self.window;
            window.clearRetainingCapacity();
            var first: usize = 0;
            for (at.minor..count) |i| {
                const minor: u32 = @intCast(i);
                const free = self.freeOn(minor, at.major, size.major);
                while (window.items.len > first and window.items[window.items.len - 1].major <= free) {
                    window.items.len -= 1;
                }
                try window.append(self.allocator, .{ .major = free, .minor = minor });
                if (minor + 1 < at.minor + size.minor) {
                    continue;
                }
                const start = minor + 1 - size.minor;
                if (window.items[first].minor < start) {
                    first += 1;
                }
                if (window.items[first].major == at.major) {
                    return .{ .major = at.major, .minor = start };
                }
                least = @min(least, window.items[first].major);
            }
            at = .{ .major = least };
        }
        return at;
    }

    fn take(self: *Placement, item: *Item, at: Cell) !void {
        try checkTerminated(self.layout.owner);
        const major = item.on(self.major);
        const minor = item.on(self.minor);
        major.settle(at.major, self.layout.most);
        minor.settle(at.minor, self.layout.most);
        self.end = @max(self.end, major.end());
        if (self.isFull()) {
            return;
        }
        if (minor.end() > self.taken.items.len) {
            try self.taken.appendNTimes(self.allocator, .{}, minor.end() - self.taken.items.len);
        }
        for (self.taken.items[@intCast(minor.start.?)..minor.end()]) |*taken| {
            self.ranges -= taken.ranges.items.len;
            try taken.add(self.allocator, .{ .start = @intCast(major.start.?), .end = major.end() });
            self.ranges += taken.ranges.items.len;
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
    // Whether one of them is flexible
    flexible: bool,

    // Those in one track, then those that share two, three... and last the
    // ones that cross a flexible one, together (§12.5)
    fn isBefore(_: void, a: Need, b: Need) bool {
        return a.step() < b.step();
    }

    fn step(self: Need) u32 {
        return if (self.flexible) std.math.maxInt(u32) else self.span.len;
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
    hash: u32,
    edge: Edge,
    line: u32,

    // [foo] names a line for either edge of an item, an area foo's start
    // (or [foo-start]) for a start only
    const Edge = enum(u8) { any, start, end };

    fn isBefore(_: void, a: Name, b: Name) bool {
        const order = a.compare(b.hash, b.edge);
        return if (order == .eq) a.line < b.line else order == .lt;
    }

    fn compare(self: Name, hash: u32, edge: Edge) std.math.Order {
        const order = std.math.order(self.hash, hash);
        return if (order == .eq) std.math.order(@backingInt(self.edge), @backingInt(edge)) else order;
    }
};

// One of the grid's axes: its tracks, the implicit ones included
const Side = struct {
    owner: *Frame,
    gap: f64,
    tracks: []Track = &.{},
    // How many of the tracks are before the explicit grid's first
    leading: u32 = 0,
    explicit: u32 = 0,
    // The explicit ones repeat(auto-fit) added: from the first, to before the
    // second
    fitted: [2]u32 = .{ 0, 0 },
    // By hash, edge and line, each once, when sortNames ran
    names: std.ArrayList(Name) = .empty,

    fn addName(self: *Side, allocator: Allocator, name: []const u8, line: u32) !void {
        if (self.names.items.len >= max_names) {
            return;
        }
        try self.names.append(allocator, .{ .hash = StyleManager.gridNameHash(name), .line = line, .edge = .any });
        inline for (.{ .{ "-start", .start }, .{ "-end", .end } }) |suffix| {
            if (std.mem.cutSuffix(u8, name, suffix[0])) |area| {
                try self.names.append(allocator, .{ .hash = StyleManager.gridNameHash(area), .line = line, .edge = suffix[1] });
            }
        }
    }

    fn sortNames(self: *Side) void {
        const names = self.names.items;
        std.mem.sort(Name, names, {}, Name.isBefore);
        var count: usize = 0;
        for (names) |name| {
            if (count == 0 or std.meta.eql(name, names[count - 1]) == false) {
                names[count] = name;
                count += 1;
            }
        }
        self.names.items.len = count;
    }

    // The lines of that name, in order
    fn linesNamed(self: *const Side, hash: u32, edge: Name.Edge) []const Name {
        const Key = struct {
            hash: u32,
            edge: Name.Edge,

            fn compare(key: @This(), name: Name) std.math.Order {
                return name.compare(key.hash, key.edge).invert();
            }
        };
        const first, const end = std.sort.equalRange(Name, self.names.items, Key{ .hash = hash, .edge = edge }, Key.compare);
        return self.names.items[first..end];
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
        if (line.number == 0) {
            const areas = self.linesNamed(line.name, edge);
            if (areas.len > 0) {
                return @intCast(areas[0].line);
            }
        }
        // The n-th of that name, from the end when negative. Every line past
        // the explicit grid has it too.
        const named = self.linesNamed(line.name, .any);
        const count: i32 = @intCast(named.len);
        const number: i32 = if (line.number == 0) 1 else line.number;
        if (number > 0) {
            return if (number > count) last + number - count else @intCast(named[@intCast(number - 1)].line);
        }
        return if (number < -count) number + count else @intCast(named[@intCast(count + number)].line);
    }

    // Those a span is on. An item can be on all of them, and so can the next.
    fn tracksOf(self: *const Side, span: Span) ![]Track {
        try checkTerminated(self.owner);
        return span.of(self.tracks);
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
    fn sizeTracks(self: *Side, space: Space, needs: []Need) !void {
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
        std.mem.sort(Need, needs, {}, Need.isBefore);
        var rest = needs;
        while (rest.len > 0) {
            var count: usize = 1;
            while (count < rest.len and rest[count].step() == rest[0].step()) {
                count += 1;
            }
            try self.accommodate(rest[0..count]);
            rest = rest[count..];
        }
        for (self.tracks) |*track| {
            if (track.limit == inf) {
                track.limit = track.size;
            }
        }
        try self.growToLimits(space);
        try self.expandFlexible(space, needs);
        if (space.content == .stretch and space.least == false) {
            try self.stretch(space.size orelse space.min);
        }
        self.setStarts(space);
    }

    // Grows the tracks until these items fit, which are of one step (see
    // Need.isBefore). Only those they span change.
    fn accommodate(self: *Side, needs: []const Need) !void {
        // Then only the flexible ones grow
        const flexible = needs[0].flexible;
        for (std.enums.values(Phase)) |phase| {
            if (phase == .intrinsic_maximum) {
                if (flexible) {
                    // Its limit isn't its items'
                    break;
                }
                for (needs) |need| {
                    for (try self.tracksOf(need.span)) |*track| {
                        track.limit = @max(track.limit, track.size);
                    }
                }
            }
            for (needs) |need| {
                try self.distribute(phase, try self.tracksOf(need.span), need.size, flexible);
            }
            for (needs) |need| {
                for (try self.tracksOf(need.span)) |*track| {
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
        }
        for (needs) |need| {
            for (try self.tracksOf(need.span)) |*track| {
                track.growable = false;
            }
        }
    }

    // Shares what an item needs past the tracks it spans among those the phase
    // grows (§12.5.1): up to their limits, then past them
    fn distribute(self: *const Side, phase: Phase, spanned: []Track, size: layout.GridContribution, flexible: bool) !void {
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
        extra = try self.share(spanned, extra);
        if (extra > 0) {
            var any = false;
            for (spanned) |track| {
                any = any or (phase.affects(track) and phase.goesOn(track));
            }
            for (spanned) |*track| {
                track.open = phase.affects(track.*) and (any == false or phase.goesOn(track.*));
                track.room = if (limits) track.fit - (if (track.limit == inf) track.size else track.limit) - track.added else inf;
            }
            _ = try self.share(spanned, extra);
        }
        for (spanned) |*track| {
            track.planned = @max(track.planned, track.added);
        }
    }

    // Grows the tracks into the free space, up to their limits (§12.6)
    fn growToLimits(self: *Side, space: Space) !void {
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
        _ = try self.share(self.tracks, free);
        for (self.tracks) |*track| {
            track.size += track.added;
        }
    }

    // Gives the flexible tracks what the others leave (§12.7)
    fn expandFlexible(self: *Side, space: Space, needs: []const Need) !void {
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
                if (need.flexible) {
                    fraction = @max(fraction, try self.fractionOf(need.span.of(self.tracks), need.size.max));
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
            fraction = try self.fractionOf(self.tracks, size);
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
    fn fractionOf(self: *const Side, tracks: []Track, size: f64) !f64 {
        for (tracks) |*track| {
            track.open = track.max == .fr;
        }
        const available = size - self.gapsIn(tracks);
        while (true) {
            try checkTerminated(self.owner);
            var left = available;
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
    fn stretch(self: *Side, size: f64) !void {
        const free = size - self.total();
        for (self.tracks) |*track| {
            track.added = 0;
            track.open = track.max == .auto;
            track.room = inf;
        }
        _ = try self.share(self.tracks, free);
        for (self.tracks) |*track| {
            track.size += track.added;
        }
    }

    // Shares `amount` among the open tracks equally, each no further than its
    // room. Returns what none had room for.
    fn share(self: *const Side, tracks: []Track, amount: f64) !f64 {
        var left = amount;
        while (left > 0) {
            try checkTerminated(self.owner);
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
            .flex_start, .flex_end, .left, .right => unreachable, // see gridAlignment
        };
        for (self.tracks) |*track| {
            track.start = at;
            if (track.collapsed == false) {
                at += track.size + self.gap + between;
            }
        }
    }
};

// In Chrome's 1/64px layout unit
fn floorUnit(size: f64) f64 {
    return @floor(size * 64 + 1e-6) / 64;
}

const testing = @import("../testing.zig");
test "GridLayout: grids inside one another share their tracks" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const style_manager = &frame._style_manager;
    const grid = try testingGrid(frame);

    try testing.expectEqual(5000, placeOnRows(grid, null, frame).?.content);
    try testing.expectEqual(0, style_manager.grid_tracks);

    // As if it were in others that have them all
    style_manager.grid_tracks = max_open_tracks;
    defer style_manager.grid_tracks = 0;
    try testing.expectEqual(min_placed_tracks, placeOnRows(grid, null, frame).?.content);
    try testing.expectEqual(max_open_tracks, style_manager.grid_tracks);
}

test "GridLayout: a script being stopped doesn't finish its layout" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const grid = try testingGrid(frame);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const env = frame.js.env;
    defer env.cancelTerminate();
    {
        // As for a script that reads a size
        var caller: lp.js.Caller = undefined;
        caller.initWithContext(frame.js, ls.local.handle);
        defer caller.deinit();

        // Stopped once the items are in
        const arena = try frame.getArena("GridLayout.test");
        defer arena.release();
        var self: GridLayout = .init(arena.allocator(), grid, frame);
        defer self.close();
        try self.collect();
        env.requestTerminate();
        try testing.expectError(error.Terminated, self.place(null, null));

        // and before
        try testing.expectEqual(null, placeOnRows(grid, null, frame));
        try testing.expectEqual(null, contentWidth(grid, .full, frame));
        try testing.expectEqual(0, layout.contentHeight(grid, frame));
    }
    try testing.expectEqual(0, frame._style_manager.grid_tracks);

    // What it was told isn't kept, and the stopped page can be drawn
    try testing.expectEqual(true, env.terminatePending());
    try testing.expectEqual(5000, layout.contentHeight(grid, frame));
}

// One item, on the 5000th row
fn testingGrid(frame: *Frame) !*Element {
    const doc = frame.document;
    const html = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(html, frame);
    const grid = try doc.createElement("body", null, frame);
    try grid.setStyle("display: grid; grid-auto-rows: 1px", frame);
    _ = try html.appendChild(grid.asNode(), frame);
    const item = try doc.createElement("div", null, frame);
    try item.setStyle("grid-row: 5000", frame);
    _ = try grid.asNode().appendChild(item.asNode(), frame);
    return grid;
}
