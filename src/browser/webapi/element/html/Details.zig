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

const lp = @import("lightpanda");

const js = @import("../../../js/js.zig");
const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");

const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");
const ToggleEvent = @import("../../event/ToggleEvent.zig");

const HtmlElement = @import("../Html.zig");

const String = lp.String;

const Details = @This();

pub const Proto = HtmlElement;

_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
// Whether it had the open attribute at its last change: writing it again is
// no change
_open: bool = false,
// The toggle event still to fire
_toggle: ?*ToggleTask = null,

pub fn asElement(self: *Details) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asConstElement(self: *const Details) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Details) *Node {
    return self.asElement().asNode();
}

// A closed <details> renders only its summary.
pub fn isClosed(self: *Details) bool {
    return self.getOpen() == false;
}

/// Its first <summary> child: the one a closed details renders and a click
/// toggles it from. Any other <summary> is content.
pub fn summary(self: *Details) ?*Element {
    var child = self.asElement().firstElementChild();
    while (child) |c| : (child = c.nextElementSibling()) {
        if (c.getTag() == .summary) return c;
    }
    return null;
}

pub fn setOpen(self: *Details, open: bool, frame: *Frame) !void {
    if (open) {
        try self.asElement().setAttributeSafe(comptime .wrap("open"), .wrap(""), frame);
    } else {
        try self.asElement().removeAttribute(comptime .wrap("open"), frame);
    }
}

pub fn getOpen(self: *const Details) bool {
    return self.asConstElement().getAttributeSafe(comptime .wrap("open")) != null;
}

fn openChanged(self: *Details, open: bool, frame: *Frame) !void {
    if (self._open == open) {
        return;
    }
    self._open = open;

    const owner = self.asNode().ownerFrame(frame) orelse return;
    if (owner.isGoingAway()) {
        return;
    }
    try ToggleTask.schedule(self, open, owner);
}

// Fires toggle from a task. One at a time: a change while one is waiting
// replaces it, and the event then goes from the state before the first change
// to the last one, even when they're the same.
// https://html.spec.whatwg.org/multipage/interactive-elements.html#queue-a-details-toggle-event-task
const ToggleTask = struct {
    details: ?*Details, // null: replaced
    frame: *Frame,
    was_open: bool,
    is_open: bool,

    fn schedule(details: *Details, open: bool, frame: *Frame) !void {
        const self = try frame._factory.create(ToggleTask{
            .details = details,
            .frame = frame,
            .was_open = if (details._toggle) |waiting| waiting.was_open else open == false,
            .is_open = open,
        });
        errdefer frame._factory.destroy(self);
        try frame.js.scheduler.add(self, ToggleTask.run, 0, .{
            .name = "Details.toggle",
            .finalizer = ToggleTask.finalizer,
        });
        if (details._toggle) |waiting| {
            waiting.details = null;
        }
        details._toggle = self;
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *ToggleTask = @ptrCast(@alignCast(ctx));
        const task = self.*;
        task.frame._factory.destroy(self);

        const details = task.details orelse return null;
        details._toggle = null;
        const frame = task.frame;
        if (frame.isGoingAway()) {
            return null;
        }
        const event = (try ToggleEvent.initTrusted(comptime .wrap("toggle"), .{
            .oldState = stateName(task.was_open),
            .newState = stateName(task.is_open),
        }, frame)).asEvent();
        try frame._event_manager.dispatch(details.asElement().asEventTarget(), event);
        return null;
    }

    fn finalizer(ctx: *anyopaque) void {
        const self: *ToggleTask = @ptrCast(@alignCast(ctx));
        if (self.details) |details| {
            details._toggle = null;
        }
        self.frame._factory.destroy(self);
    }

    fn stateName(open: bool) []const u8 {
        return if (open) "open" else "closed";
    }
};

pub const Build = struct {
    // The parser and cloneNode fill the attributes without attributeChange
    pub fn created(node: *Node, frame: *Frame) !void {
        const self = node.as(Details);
        try self.openChanged(self.getOpen(), frame);
    }

    pub fn attributeChange(element: *Element, name: String, _: String, frame: *Frame) !void {
        if (name.eql(comptime .wrap("open"))) {
            try element.as(Details).openChanged(true, frame);
        }
    }

    pub fn attributeRemove(element: *Element, name: String, frame: *Frame) !void {
        if (name.eql(comptime .wrap("open"))) {
            try element.as(Details).openChanged(false, frame);
        }
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(Details);

    pub const Meta = struct {
        pub const name = "HTMLDetailsElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    const reflect = Element.Reflect(Details);

    pub const open = reflect.boolean("open");
    pub const name = reflect.string("name");
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTML.Details" {
    try testing.htmlRunner("element/html/details.html", .{});
}

test "WebApi: HTML.Summary click toggles parent details" {
    try testing.htmlRunner("element/html/summary_click.html", .{});
}
