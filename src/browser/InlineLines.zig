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

//! The lines a block's inline content breaks into (CSS 2 §9.4.2): where a
//! link goes when the text before it fills its line, and the pieces of one
//! that goes on over several lines. layout.zig and Element.LineCursor place
//! what fits on one line themselves; this lays out a run (what's between two
//! blocks or <br>s) that doesn't. Text isn't aligned, and boxes sit at the top
//! of their line, as they do there.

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

/// A piece of an inline box, on one line. From the left of its block's content
/// and from the top of its run.
pub const Rect = struct {
    left: f64,
    top: f64,
    right: f64,
    bottom: f64,
};

/// Where a run puts one of its boxes, from where Rect is: the box around all
/// its pieces.
pub const Place = struct {
    kind: Kind,
    left: f64 = 0,
    top: f64 = 0,
    // An inline box's. An atomic one's are layout's to say.
    width: f64 = 0,
    height: f64 = 0,
    // Its pieces, in Memo.pieces
    first: u32 = 0,
    count: u32 = 0,
    // The whole run's
    run_width: f64 = 0,
    run_height: f64 = 0,

    const Kind = enum {
        // Its run fits on one line, or isn't one laid out here
        flat,
        inline_box,
        atomic,
        // Out of the flow: where it would be, its margins not counted. A
        // float or a <br> in an inline box too, the float's left aside.
        static,
    };
};

/// Every place found since a box last moved. In LayoutMemo.
pub const Memo = struct {
    version: ?usize = null,
    places: StyleManager.Records(Place) = .{},
    pieces: std.ArrayList(Rect) = .empty,
    // The runs being laid out, one inside the other
    active: ?*const Active = null,

    const Active = struct { block: *Element, outer: ?*const Active };

    /// Empty, with the memory it has
    pub fn clear(self: *Memo) void {
        self.places.clear();
        self.pieces.clearRetainingCapacity();
        self.version = null;
        self.active = null;
    }

    fn isActive(self: *const Memo, block: *Element) bool {
        var current = self.active;
        while (current) |active| : (current = active.outer) {
            if (active.block == block) {
                return true;
            }
        }
        return false;
    }
};

/// Where `el`'s run puts it, null when it's not for this module to say. `el`
/// is on a line, or out of the flow.
pub fn placeOf(el: *Element, owner: *Frame) ?Place {
    const memo = freshMemo(owner) orelse return null;
    if (memo.places.get(el)) |place| {
        return if (place.kind == .flat) null else place;
    }
    const run = Run.of(el, owner) orelse return null;
    run.layOut(owner);

    // Its reads can have reset it
    const after = freshMemo(owner) orelse return null;
    if (after.places.get(el)) |place| {
        return if (place.kind == .flat) null else place;
    }
    // Hidden, or in a run already being laid out
    if (after.isActive(run.block) == false) {
        put(after, el, .{ .kind = .flat }, owner);
    }
    return null;
}

/// How far `el` is from where its parent's children start, its left margin not
/// counted (see Element.LineCursor.offsetOf).
pub fn leftOf(el: *Element, owner: *Frame) ?f64 {
    const style_manager = &owner._style_manager;
    const parent = el.asNode().flatTreeParentElement(owner) orelse return null;
    switch (style_manager.flowRole(el)) {
        .line, .out_of_flow => {},
        // One in the block is where its run ends
        .line_break => if (style_manager.isPlainInline(parent) == false) {
            return null;
        },
        .none, .block, .float => return null,
    }
    const place = placeOf(el, owner) orelse return null;
    const left = if (place.kind == .static) place.left else place.left - layout.marginOn(el, .left, owner);
    if (style_manager.isPlainInline(parent) == false) {
        return left;
    }
    const around = placeOf(parent, owner) orelse return null;
    return left - around.left - layout.contentStart(parent, .width, owner);
}

/// How far `el`'s top is from its run's (a child of the block), or from
/// `parent`'s top, when that's an inline box.
pub fn topOf(el: *Element, parent: *Element, place: Place, owner: *Frame) ?f64 {
    const top = if (place.kind == .static) place.top + layout.blockMargins(el, owner)[0] else place.top;
    if (owner._style_manager.isPlainInline(parent) == false) {
        return top;
    }
    const around = placeOf(parent, owner) orelse return null;
    return top - around.top;
}

/// An inline box's pieces, one for each line it's on, from its own top left
/// corner. Null when it's all in one.
pub fn piecesOf(el: *Element, allocator: Allocator, owner: *Frame) !?[]Rect {
    if (owner._style_manager.isPlainInline(el) == false) {
        return null;
    }
    const place = placeOf(el, owner) orelse return null;
    if (place.count < 2) {
        return null;
    }
    const pieces = try allocator.dupe(Rect, piecesIn(place, owner));
    for (pieces) |*piece| {
        piece.* = .{
            .left = piece.left - place.left,
            .top = piece.top - place.top,
            .right = piece.right - place.left,
            .bottom = piece.bottom - place.top,
        };
    }
    return pieces;
}

/// Whether a point in `el`'s box, from its top left corner, is on one of its
/// pieces. Always, but for an inline box that goes on over several lines.
pub fn covers(el: *Element, x: f64, y: f64, owner: *Frame) bool {
    if (owner._style_manager.isPlainInline(el) == false) {
        return true;
    }
    const place = placeOf(el, owner) orelse return true;
    if (place.count < 2) {
        return true;
    }
    const at_x = place.left + x;
    const at_y = place.top + y;
    for (piecesIn(place, owner)) |piece| {
        if (at_x >= piece.left and at_x <= piece.right and at_y >= piece.top and at_y <= piece.bottom) {
            return true;
        }
    }
    return false;
}

fn piecesIn(place: Place, owner: *Frame) []const Rect {
    return owner._style_manager.layout_memo.lines.pieces.items[place.first..][0..place.count];
}

// Emptied when a box moved since it was filled. Null when the rules can't be
// rebuilt.
fn freshMemo(owner: *Frame) ?*Memo {
    const style_manager = &owner._style_manager;
    // Resets the arena the memo is in: first
    style_manager.rebuildIfDirty() catch return null;
    const memo = &style_manager.layout_memo.lines;
    // A scroll moves no box in its run
    const version = style_manager.hitVersion() - style_manager.scroll_bumps;
    if (memo.version != version) {
        memo.places.clear();
        memo.pieces.clearRetainingCapacity();
        memo.version = version;
    }
    return memo;
}

fn put(memo: *Memo, el: *Element, place: Place, owner: *Frame) void {
    const style_manager = &owner._style_manager;
    if (memo.places.contains(el)) {
        return;
    }
    const slot = style_manager.claimSlot(el) orelse return;
    memo.places.put(style_manager.arena.allocator(), slot, place) catch |err| {
        log.warn(.browser, "inline lines memo", .{ .err = err });
    };
}

// The inline content of a block between two hard breaks: a block-level child,
// a <br>, or the block's edges
const Run = struct {
    block: *Element,
    first: *Node,
    starts_block: bool,

    // The run `el` is in, itself or in an inline box
    fn of(el: *Element, owner: *Frame) ?Run {
        const style_manager = &owner._style_manager;
        var child = el;
        var block = el.asNode().flatTreeParentElement(owner) orelse return null;
        while (style_manager.isPlainInline(block)) {
            child = block;
            block = block.asNode().flatTreeParentElement(owner) orelse return null;
        }
        if (breaksLines(block, style_manager) == false) {
            return null;
        }

        const start = block.asNode().flatFirstChild(owner) orelse return null;
        var run: Run = .{ .block = block, .first = start, .starts_block = true };
        const node = child.asNode();
        if (node._parent != block.asNode() or block._flags.shadow_host or node._flags.assigned_slot) {
            // Slotted, or in a shadow tree: its DOM siblings aren't those
            // it's laid out with
            var next: ?*Node = start;
            while (next) |n| : (next = n.flatNextSibling(owner)) {
                if (n == node) {
                    return run;
                }
                if (endsRun(n, style_manager)) {
                    run.first = n.flatNextSibling(owner) orelse return null;
                    run.starts_block = false;
                }
            }
            return null;
        }
        var previous = node.previousSibling();
        run.first = node;
        while (previous) |n| : (previous = n.previousSibling()) {
            if (endsRun(n, style_manager)) {
                run.starts_block = false;
                break;
            }
            run.first = n;
        }
        return run;
    }

    // Whether the block's inline content breaks between words. Not a flex or
    // grid container's, which has items, nor one that keeps its newlines.
    fn breaksLines(block: *Element, style_manager: *StyleManager) bool {
        const tag = block.getTag();
        if (tag.isReplacedOrControl() and tag != .button) {
            return false;
        }
        if (style_manager.wrapsOwnText(block) == false or style_manager.childFlow(block) != .block or style_manager.collapsesMargins(block) == false) {
            return false;
        }
        const white_space = style_manager.whiteSpace(block);
        return white_space.wrap and white_space.collapse and white_space.newlines == false;
    }

    fn endsRun(node: *Node, style_manager: *StyleManager) bool {
        const el = node.is(Element) orelse return false;
        return switch (style_manager.flowRole(el)) {
            .block, .line_break => true,
            .none, .out_of_flow, .float, .line => false,
        };
    }

    fn layOut(self: *const Run, owner: *Frame) void {
        const style_manager = &owner._style_manager;
        const memo = &style_manager.layout_memo.lines;
        if (memo.isActive(self.block)) {
            // A size it reads reads it back
            return;
        }
        const active: Memo.Active = .{ .block = self.block, .outer = memo.active };
        memo.active = &active;
        defer style_manager.layout_memo.lines.active = active.outer;

        var content: Content = .{};
        self.look(self.block, &content, owner);
        if (content.other) {
            // Until that box goes away
            style_manager.layout_memo.setHoldsLines(self.block);
            self.lieFlat(self.block, true, owner);
            return;
        }
        if (content.text == false) {
            // Boxes alone wrap as LineCursor and Flow have them, but for a float
            // beside them: text coming in can move them
            if (content.float) {
                style_manager.layout_memo.setHoldsLines(self.block);
            }
            self.lieFlat(self.block, false, owner);
            return;
        }
        style_manager.layout_memo.setWrapsLines(self.block);

        const width = layout.innerWidth(self.block, owner);
        if (width <= 0 or self.widthOnOneLine(owner) <= width + tolerance) {
            self.lieFlat(self.block, true, owner);
            return;
        }
        var lines: Lines = .{ .owner = owner, .allocator = owner.local_arena, .width = width };
        lines.fill(self) catch |err| {
            log.warn(.browser, "inline lines", .{ .err = err });
            self.lieFlat(self.block, true, owner);
            return;
        };
    }

    const Content = struct {
        text: bool = false, // its own, or an inline box
        other: bool = false, // a box in an inline box that isn't on its line
        float: bool = false,
    };

    // `parent`'s children in this run: all of an inline box's
    const Children = struct {
        next_: ?*Node,
        whole: bool,
        style_manager: *StyleManager,
        owner: *Frame,

        fn next(self: *Children) ?*Node {
            const node = self.next_ orelse return null;
            if (self.whole == false and endsRun(node, self.style_manager)) {
                self.next_ = null;
                return null;
            }
            self.next_ = node.flatNextSibling(self.owner);
            return node;
        }
    };

    fn children(self: *const Run, parent: *Element, owner: *Frame) Children {
        const whole = parent != self.block;
        return .{
            .next_ = if (whole) parent.asNode().flatFirstChild(owner) else self.first,
            .whole = whole,
            .style_manager = &owner._style_manager,
            .owner = owner,
        };
    }

    fn look(self: *const Run, parent: *Element, content: *Content, owner: *Frame) void {
        const style_manager = &owner._style_manager;
        var nodes = self.children(parent, owner);
        while (nodes.next()) |node| {
            const el = node.is(Element) orelse {
                if (content.text == false) {
                    if (node.is(Node.CData.Text)) |text| {
                        content.text = isAllWhitespace(text.ownData()) == false;
                    }
                }
                continue;
            };
            switch (style_manager.flowRole(el)) {
                .none, .out_of_flow, .line_break => {},
                .float => content.float = true,
                .block => content.other = true,
                .line => if (style_manager.isPlainInline(el)) {
                    content.text = true;
                    self.look(el, content, owner);
                } else if (style_manager.isAtomicInline(el) == false) {
                    // A display: contents box, a table's cell
                    content.other = true;
                },
            }
            if (content.other) {
                return;
            }
        }
    }

    // As wide as layout.contentWidth and LineCursor have it: a box as wide as
    // its content holds it on one line
    fn widthOnOneLine(self: *const Run, owner: *Frame) f64 {
        const style_manager = &owner._style_manager;
        var width: f64 = 0;
        var text: layout.LineText(.full) = .{ .parent = self.block };
        if (self.starts_block) {
            if (style_manager.pseudoBoxSize(self.block, .before, self.block)) |box| {
                width += if (box.kind == .block) 0 else box.width;
            }
        }
        var ended = false;
        var nodes = self.children(self.block, owner);
        while (nodes.next()) |node| {
            ended = node.flatNextSibling(owner) == null;
            const el = node.is(Element) orelse {
                if (node.is(Node.CData.Text)) |data| {
                    text.add(data.ownData(), owner);
                }
                continue;
            };
            switch (style_manager.flowRole(el)) {
                .none, .out_of_flow, .block, .line_break => {},
                .line => width += if (style_manager.isPlainInline(el))
                    layout.widthContribution(el, .full, owner)
                else
                    layout.boxWidth(el, owner) + layout.inlineMargins(el, owner),
                .float => width += layout.boxWidth(el, owner) + layout.inlineMargins(el, owner),
            }
        }
        if (ended) {
            if (style_manager.pseudoBoxSize(self.block, .after, self.block)) |box| {
                width += if (box.kind == .block) 0 else box.width;
            }
        }
        return width + text.end();
    }

    // Every box in it is layout.zig's to place. `marks`: a change can still
    // make it take several lines.
    fn lieFlat(self: *const Run, parent: *Element, marks: bool, owner: *Frame) void {
        const style_manager = &owner._style_manager;
        var nodes = self.children(parent, owner);
        while (nodes.next()) |node| {
            const el = node.is(Element) orelse continue;
            put(&style_manager.layout_memo.lines, el, .{ .kind = .flat }, owner);
            if (style_manager.flowRole(el) == .line and style_manager.isPlainInline(el)) {
                if (marks) {
                    style_manager.layout_memo.setOnLines(el);
                }
                self.lieFlat(el, marks, owner);
            }
        }
    }
};

// Sums of the same widths in another order differ by less
const tolerance = 1e-6;

// A run's lines as they fill, a word at a time
const Lines = struct {
    owner: *Frame,
    allocator: Allocator,
    // The block's content width
    width: f64,

    boxes: std.ArrayList(Box) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    done: std.ArrayList(Line) = .empty,

    // What has no break in it, up to the next space: it goes on a line whole
    word: std.ArrayList(Part) = .empty,
    word_width: f64 = 0,
    word_ends_in_space: bool = false,
    // An inline box starts where the word does, and goes on a line with it
    word_opens_box: bool = false,

    // The line being filled
    line: Line = .{},
    x: f64 = 0,
    space: f64 = 0, // due before the next word
    filled: bool = false, // it has something on it
    // Where it starts, from the run's top
    y: f64 = 0,

    left: Float = .{},
    right: Float = .{},

    // A line of the font's own height starts and ends on a whole pixel, as a
    // box with one line of text does (see text_measure.LineWrap)
    in_whole_pixels: bool = false,

    const Box = struct {
        el: *Element,
        kind: Place.Kind,
        // The inline box it's in
        parent: ?u32,
        // Its padding and border over and under its text
        above: f64 = 0,
        below: f64 = 0,
        has_parts: bool = false,
        // An inline box's last piece
        last: ?u32 = null,
        count: u32 = 0,
        // Of an atomic or a static one
        x: f64 = 0,
        line: u32 = 0,
        // The line had nothing on it yet: it can still go below the floats
        // there, not this
        before_gap: bool = false,
    };

    const Piece = struct {
        previous: ?u32, // the same box's
        line: u32,
        left: f64,
        right: f64,
        height: f64,
    };

    const Line = struct {
        height: f64 = 0,
        has_text: bool = false,
        // Down from the line before it, past a float it has no room beside
        gap: f64 = 0,
        // Right of the floats it's beside
        indent: f64 = 0,
        // Of those it went below
        indent_before_gap: f64 = 0,
        width: f64 = 0,
        // From the run's, once they're all there
        top: f64 = 0,
    };

    const Part = struct {
        // The innermost inline box it's in
        box: ?u32,
        width: f64,
        height: f64 = 0,
        is_text: bool = false,
        // The atomic or static box it is
        el: ?u32 = null,
    };

    // The floats on one side, taken together
    const Float = struct { width: f64 = 0, bottom: f64 = 0 };

    const Style = struct {
        font_size: f64,
        line_height: f64,
        white_space: text_measure.WhiteSpace,

        fn of(el: *Element, style_manager: *StyleManager) Style {
            const font_size = style_manager.computedFontSize(el);
            return .{
                .font_size = font_size,
                // Not in whole pixels: a paragraph's height isn't rounded for
                // each of its lines (see text_measure.LineWrap)
                .line_height = style_manager.lineHeight(el) orelse font_size * text_measure.LINE_HEIGHT,
                .white_space = style_manager.whiteSpace(el),
            };
        }
    };

    fn fill(self: *Lines, run: *const Run) !void {
        const style_manager = &self.owner._style_manager;
        const strut: Style = .of(run.block, style_manager);
        if (run.starts_block) {
            try self.addPseudo(run.block, .before, null, run.block);
        }
        var ended = false;
        var nodes = run.children(run.block, self.owner);
        while (nodes.next()) |node| {
            ended = node.flatNextSibling(self.owner) == null;
            try self.addNode(node, null, strut, strut, run);
        }
        if (ended) {
            try self.addPseudo(run.block, .after, null, run.block);
        }
        try self.placeWord(strut);
        if (self.filled) {
            try self.endLine(strut);
        }
        // What's left with no width of its own is at the end
        try self.done.append(self.allocator, self.line);
        self.in_whole_pixels = style_manager.lineHeight(run.block) == null;
        self.keep();
    }

    fn addNode(self: *Lines, node: *Node, parent: ?u32, style: Style, strut: Style, run: *const Run) anyerror!void {
        const el = node.is(Element) orelse {
            if (node.is(Node.CData.Text)) |text| {
                try self.addText(text.ownData(), parent, style, strut);
            }
            return;
        };
        const owner = self.owner;
        const style_manager = &owner._style_manager;
        switch (style_manager.flowRole(el)) {
            .none => {},
            .block => unreachable, // see Run.look
            .out_of_flow => if (self.word.items.len == 0 and self.word_opens_box == false) {
                // Between two words, it's on the line of the first
                try self.addHere(el, parent);
            } else {
                const index = try self.addBox(.{ .el = el, .kind = .static, .parent = parent });
                try self.addPart(.{ .box = parent, .width = 0, .el = index });
            },
            .float => {
                if (parent != null) {
                    try self.addHere(el, parent);
                }
                self.addFloat(el);
            },
            .line_break => {
                try self.placeWord(strut);
                try self.addHere(el, parent);
                self.line.has_text = true;
                try self.endLine(strut);
            },
            .line => if (style_manager.isPlainInline(el)) {
                try self.addInline(el, parent, strut, run);
            } else {
                if (style.white_space.wrap) {
                    try self.placeWord(strut);
                }
                const top, const bottom = layout.blockMargins(el, owner);
                const index = try self.addBox(.{ .el = el, .kind = .atomic, .parent = parent });
                try self.addPart(.{
                    .box = parent,
                    .width = layout.boxWidth(el, owner) + layout.inlineMargins(el, owner),
                    .height = top + layout.boxHeight(el, owner) + bottom,
                    .el = index,
                });
                if (style.white_space.wrap) {
                    try self.placeWord(strut);
                }
            },
        }
    }

    fn addInline(self: *Lines, el: *Element, parent: ?u32, strut: Style, run: *const Run) !void {
        const owner = self.owner;
        const style_manager = &owner._style_manager;
        style_manager.layout_memo.setOnLines(el);
        const style: Style = .of(el, style_manager);
        if (el.getTag() == .wbr) {
            try self.placeWord(strut);
        }
        self.word_opens_box = true;

        const above = layout.contentStart(el, .height, owner);
        const index = try self.addBox(.{
            .el = el,
            .kind = .inline_box,
            .parent = parent,
            .above = above,
            .below = layout.edgesOf(el, .height, owner) - above,
        });
        const before = layout.contentStart(el, .width, owner);
        const after = layout.edgesOf(el, .width, owner) - before;
        const margin_left = layout.marginOn(el, .left, owner);
        const margin_right = layout.inlineMargins(el, owner) - margin_left;

        if (margin_left != 0) {
            try self.addPart(.{ .box = parent, .width = margin_left });
        }
        if (before != 0) {
            try self.addPart(.{ .box = index, .width = before, .height = style.line_height });
        }
        try self.addPseudo(el, .before, index, run.block);
        var nodes = run.children(el, owner);
        while (nodes.next()) |node| {
            try self.addNode(node, index, style, strut, run);
        }
        try self.addPseudo(el, .after, index, run.block);
        if (after != 0) {
            try self.addPart(.{ .box = index, .width = after, .height = style.line_height });
        }
        if (self.boxes.items[index].has_parts == false) {
            // Empty: no size, but a place
            try self.addPart(.{ .box = index, .width = 0 });
        }
        if (margin_right != 0) {
            try self.addPart(.{ .box = parent, .width = margin_right });
        }
    }

    fn addPseudo(self: *Lines, el: *Element, pseudo: Element.PseudoElement, index: ?u32, block: *Element) !void {
        const box = self.owner._style_manager.pseudoBoxSize(el, pseudo, block) orelse return;
        if (box.kind == .line) {
            try self.addPart(.{ .box = index, .width = box.width, .height = box.height, .is_text = true });
        }
    }

    // As LineWrap.add, but the word can go on in the next box
    fn addText(self: *Lines, data: []const u8, parent: ?u32, style: Style, strut: Style) !void {
        const white_space = style.white_space;
        if (white_space.collapse == false or white_space.newlines) {
            // Its own lines aren't broken here: it's as wide as the widest
            const width = text_measure.layout(data, style.font_size, std.math.inf(f64), white_space).width;
            if (width > 0) {
                try self.addPart(.{ .box = parent, .width = width, .height = style.line_height, .is_text = true });
            }
            return;
        }
        var i: usize = 0;
        while (i < data.len) {
            const is_space = std.ascii.isWhitespace(data[i]);
            var end = i + 1;
            while (end < data.len and std.ascii.isWhitespace(data[end]) == is_space) {
                end += 1;
            }
            if (is_space) {
                try self.addSpace(parent, style, strut);
            } else {
                try self.addPart(.{
                    .box = parent,
                    .width = text_measure.width(data[i..end], style.font_size),
                    .height = style.line_height,
                    .is_text = true,
                });
            }
            i = end;
        }
    }

    fn addSpace(self: *Lines, parent: ?u32, style: Style, strut: Style) !void {
        const width = text_measure.width(" ", style.font_size);
        if (style.white_space.wrap == false and self.word_width > 0) {
            // No break here: it's in the word
            if (self.word_ends_in_space == false) {
                try self.addPart(.{ .box = parent, .width = width, .height = style.line_height, .is_text = true });
                self.word_ends_in_space = true;
            }
            return;
        }
        try self.placeWord(strut);
        if (self.filled and self.space == 0) {
            self.space = width;
        }
    }

    // Beside the line being filled and those after it, down to its bottom
    fn addFloat(self: *Lines, el: *Element) void {
        const owner = self.owner;
        const top, const bottom = layout.blockMargins(el, owner);
        const side = if (owner._style_manager.floatPlacement(el).side == .right) &self.right else &self.left;
        side.width += layout.boxWidth(el, owner) + layout.inlineMargins(el, owner);
        side.bottom = @max(side.bottom, self.y + top + layout.boxHeight(el, owner) + bottom);
    }

    // The index of the line being filled
    fn lineIndex(self: *const Lines) u32 {
        return @intCast(self.done.items.len);
    }

    fn addBox(self: *Lines, box: Box) !u32 {
        try self.boxes.append(self.allocator, box);
        return @intCast(self.boxes.items.len - 1);
    }

    // One that takes no room, where the line is now
    fn addHere(self: *Lines, el: *Element, parent: ?u32) !void {
        _ = try self.addBox(.{
            .el = el,
            .kind = .static,
            .parent = parent,
            .x = self.x + self.space,
            .line = self.lineIndex(),
            .before_gap = self.filled == false,
        });
    }

    fn addPart(self: *Lines, part: Part) !void {
        try self.word.append(self.allocator, part);
        self.word_width += part.width;
        self.word_ends_in_space = false;
        var box = part.box;
        while (box) |i| : (box = self.boxes.items[i].parent) {
            const b = &self.boxes.items[i];
            if (b.has_parts) {
                break;
            }
            b.has_parts = true;
        }
    }

    // How wide the line can be, beside the floats that reach it
    fn room(self: *Lines) f64 {
        inline for (.{ &self.left, &self.right }) |side| {
            if (side.width != 0 and side.bottom <= self.y + tolerance) {
                side.* = .{};
            }
        }
        return self.width - self.left.width - self.right.width;
    }

    // The word goes on the line, or starts the next one
    fn placeWord(self: *Lines, strut: Style) !void {
        self.word_opens_box = false;
        if (self.word.items.len == 0) {
            return;
        }
        defer {
            self.word.clearRetainingCapacity();
            self.word_width = 0;
            self.word_ends_in_space = false;
        }
        if (self.word_width > 0) {
            if (self.filled and self.x + self.space + self.word_width > self.room() + tolerance) {
                try self.endLine(strut);
            }
            // A line with no room beside a float goes below it
            while (self.filled == false and self.word_width > self.room() + tolerance) {
                const next = @min(
                    if (self.left.width != 0) self.left.bottom else std.math.inf(f64),
                    if (self.right.width != 0) self.right.bottom else std.math.inf(f64),
                );
                if (next == std.math.inf(f64)) {
                    break;
                }
                if (self.line.gap == 0) {
                    self.line.indent_before_gap = self.left.width;
                }
                self.line.gap += next - self.y;
                self.y = next;
            }
        }

        const line = self.lineIndex();
        var x = self.x + self.space;
        for (self.word.items) |part| {
            if (part.el) |i| {
                const box = &self.boxes.items[i];
                box.x = x;
                box.line = line;
            }
            try self.cover(part, line, x);
            self.line.height = @max(self.line.height, part.height);
            self.line.has_text = self.line.has_text or part.is_text;
            x += part.width;
        }
        if (self.word_width != 0) {
            self.x = x;
            self.space = 0;
            self.filled = true;
        }
    }

    // The inline boxes the part is in reach over it
    fn cover(self: *Lines, part: Part, line: u32, x: f64) !void {
        var current = part.box;
        while (current) |i| : (current = self.boxes.items[i].parent) {
            const box = &self.boxes.items[i];
            if (box.last) |last| {
                const piece = &self.pieces.items[last];
                if (piece.line == line) {
                    piece.left = @min(piece.left, x);
                    piece.right = @max(piece.right, x + part.width);
                    piece.height = @max(piece.height, part.height);
                    continue;
                }
                if (part.width == 0) {
                    // Nothing of it to see there
                    continue;
                }
            }
            try self.pieces.append(self.allocator, .{
                .previous = box.last,
                .line = line,
                .left = x,
                .right = x + part.width,
                .height = part.height,
            });
            box.last = @intCast(self.pieces.items.len - 1);
            box.count += 1;
        }
    }

    fn endLine(self: *Lines, strut: Style) !void {
        // Before y moves: the floats it was beside
        _ = self.room();
        self.line.indent = self.left.width;
        self.line.width = self.x;
        if (self.line.has_text) {
            self.line.height = @max(self.line.height, strut.line_height);
        }
        try self.done.append(self.allocator, self.line);
        self.y += self.line.height;
        self.line = .{};
        self.x = 0;
        self.space = 0;
        self.filled = false;
    }

    fn edge(self: *const Lines, y: f64) f64 {
        return if (self.in_whole_pixels) @ceil(y - tolerance) else y;
    }

    // Tells the memo where every box went
    fn keep(self: *Lines) void {
        const lines = self.done.items;
        var y: f64 = 0;
        var widest: f64 = 0;
        for (lines) |*line| {
            line.top = y + line.gap;
            y = line.top + line.height;
            widest = @max(widest, line.indent + line.width);
        }
        const run_height = self.edge(y);

        const memo = freshMemo(self.owner) orelse return;
        for (self.boxes.items) |box| {
            var place: Place = .{ .kind = box.kind, .run_width = widest, .run_height = run_height };
            switch (box.kind) {
                .flat => unreachable,
                .static, .atomic => {
                    const line = lines[box.line];
                    const before_gap = box.before_gap and line.gap != 0;
                    place.left = box.x + if (before_gap) line.indent_before_gap else line.indent;
                    place.top = self.edge(line.top - if (before_gap) line.gap else 0);
                    if (box.kind == .atomic) {
                        place.left += layout.marginOn(box.el, .left, self.owner);
                        place.top += layout.blockMargins(box.el, self.owner)[0];
                    }
                },
                .inline_box => self.join(box, &place, memo) catch |err| {
                    log.warn(.browser, "inline lines memo", .{ .err = err });
                    continue;
                },
            }
            put(memo, box.el, place, self.owner);
        }
    }

    // The box around an inline box's pieces, which it adds to the memo
    fn join(self: *const Lines, box: Box, place: *Place, memo: *Memo) !void {
        place.first = @intCast(memo.pieces.items.len);
        const pieces = try memo.pieces.addManyAsSlice(self.owner._style_manager.arena.allocator(), box.count);
        var next = box.last;
        var i = box.count;
        while (next) |index| : (next = self.pieces.items[index].previous) {
            const piece = self.pieces.items[index];
            const line = self.done.items[piece.line];
            i -= 1;
            // Without text, it has no height of its own
            const has_height = piece.height > 0;
            pieces[i] = .{
                .left = line.indent + piece.left,
                .top = self.edge(line.top) - if (has_height) box.above else 0,
                .right = line.indent + piece.right,
                .bottom = self.edge(line.top + piece.height) + if (has_height) box.below else 0,
            };
        }
        if (pieces.len == 0) {
            return;
        }
        var around = pieces[0];
        for (pieces[1..]) |piece| {
            around.left = @min(around.left, piece.left);
            around.top = @min(around.top, piece.top);
            around.right = @max(around.right, piece.right);
            around.bottom = @max(around.bottom, piece.bottom);
        }
        place.left = around.left;
        place.top = around.top;
        place.width = around.right - around.left;
        place.height = around.bottom - around.top;
        place.count = box.count;
    }
};

const testing = @import("../testing.zig");

test "InlineLines: links, boxes and floats on several lines" {
    try testing.htmlRunner("element/inline_lines.html", .{});
}
