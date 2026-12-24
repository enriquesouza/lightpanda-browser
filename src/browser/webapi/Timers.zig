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

// Shared bookkeeping for setTimeout / setInterval (and Window-only
// requestAnimationFrame / requestIdleCallback). Both Window
// and WorkerGlobalScope embed a Timers and forward their JS-bridged
// methods through `schedule` / `clear`.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../js/js.zig");

const log = lp.log;

const CLAMP_MS = 4;
// Render loops on a no-op WebGL context draw nothing yet burn ~30% of a core
// at the default 5 ms cadence during long serve/MCP sessions. Keep startup
// frames (1..CLAMP_NESTING) unthrottled so initial mount and double-rAF stay
// fast and block completion, then cap deeper loops to 4 Hz.
const NOOP_WEBGL_RAF_MS: u32 = 250;
const CLAMP_NESTING = 5;

// Once we hit this depth, tasks are scheduled with blocks_done = false. This
// prevents, for example, a setTimeout that sets itself, from blocking the Runner
// from considering the page "done" forever (more commonly seen with requestAnimationFrame)
// It's also where a timer chain stops being tracked for `settled`: polling loops
// re-arm with short delays forever.
const BLOCKING_NESTING = 10;

// Every pending timeout, interval, animation frame and idle callback. Past
// the cap setTimeout throws, which no browser does; keep it a backstop for
// runaway pages, not a budget (a paginated storefront listing holds ~2.7k, an
// event bus that relays through setTimeout(fn, 0) ~8.4k from one task).
const MAX_CALLBACKS = 65536;

// lower limit for repeating timers since they never clean up
// (unless clearInterval is called)
const MAX_REPEATING = 2048;

const Timers = @This();

_timer_id: u30 = 0,
_repeating: u32 = 0, // # of repeating timers we have
_callbacks: CallbackHashMap = .{},
_raf_callbacks: RafCallbackHashMap = .{},
_raf_pending: ?*RafBatch = null,
_raf_throttled: ?*RafBatch = null,
_raf_input_boost_until: u64 = 0,

// We keep the depth of the timers (a setTimeout calling a setTimeout). When
// the timer depth reaches CLAMP_NESTING, the minimum timeout is 4ms. This is
// per-spec and it's necessary to prevent some sites from virtually breaking
// because they repeatedly do heavy work in endlessly looping setTimeout with
// a short timeout (often of 0ms).
_nesting_level: u8 = 0,

_in_animation_frame: bool = false,

// The global's close() ran: what it schedules from there on never runs.
_closed: bool = false,

// A no-op WebGL context was created in this global (Window or WorkerGlobalScope).
// Used to throttle self-rescheduling requestAnimationFrame loops.
has_noop_webgl: bool = false,

const Key = u32;
const KeyContext = struct {
    pub fn hash(_: @This(), key: Key) Key {
        return std.hash.int(key);
    }

    pub fn eql(_: @This(), a: Key, b: Key) bool {
        return std.meta.eql(a, b);
    }
};
const CallbackHashMap = std.HashMapUnmanaged(
    Key,
    *ScheduleCallback,
    KeyContext,
    std.hash_map.default_max_load_percentage,
);
const RafCallbackHashMap = std.HashMapUnmanaged(
    Key,
    *RafEntry,
    KeyContext,
    std.hash_map.default_max_load_percentage,
);

pub const Mode = enum {
    idle,
    normal,
    animation_frame,
};

const ScheduleOpts = struct {
    repeat: bool,
    params: []const js.Value.Global,
    name: []const u8,
    blocks_done: bool = true,
    mode: Mode = .normal,
};

// setTimeout/setInterval take the delay as a WebIDL long: wrapped to 32 bits, negatives clamped to 0.
pub fn delayFromJs(delay_ms: ?i32) u32 {
    return @intCast(@max(delay_ms orelse 0, 0));
}

pub fn schedule(
    self: *Timers,
    exec: *js.Execution,
    cb: js.Function.Global,
    delay_ms: u32,
    opts: ScheduleOpts,
) !u32 {
    if (self._closed) {
        cb.release();
        for (opts.params) |param| {
            param.release();
        }
        self._timer_id +%= 1;
        return self._timer_id;
    }
    if (self._callbacks.count() + self._raf_callbacks.count() >= MAX_CALLBACKS) {
        return error.TooManyTimeout;
    }
    if (opts.mode == .animation_frame and !opts.repeat and opts.params.len == 0) {
        return self.scheduleAnimationFrame(exec, cb, delay_ms, opts);
    }
    if (opts.repeat and self._repeating >= MAX_REPEATING) {
        return error.TooManyTimeout;
    }

    const arena = try exec.getArena("Timers.schedule");
    errdefer arena.release();

    const timer_id = self._timer_id +% 1;
    self._timer_id = timer_id;

    const nesting = @min(self._nesting_level + 1, BLOCKING_NESTING + 1);
    const is_raf_loop = opts.mode == .animation_frame and self._in_animation_frame;
    const throttled_raf = is_raf_loop and self.has_noop_webgl and nesting > CLAMP_NESTING;
    const delay = if (throttled_raf)
        @max(delay_ms, NOOP_WEBGL_RAF_MS)
    else if (nesting > CLAMP_NESTING and delay_ms < CLAMP_MS)
        CLAMP_MS
    else
        delay_ms;

    var persisted_params: []js.Value.Global = &.{};
    if (opts.params.len > 0) {
        persisted_params = try arena.dupe(js.Value.Global, opts.params);
    }

    const gop = try self._callbacks.getOrPut(exec.page_arena, timer_id);
    if (gop.found_existing) {
        // 2^31 would have to wrap for this to happen.
        return error.TooManyTimeout;
    }
    errdefer _ = self._callbacks.remove(timer_id);

    const callback = try arena.create(ScheduleCallback);
    callback.* = .{
        .cb = cb,
        .exec = exec,
        .timers = self,
        .arena = arena,
        .mode = opts.mode,
        .name = opts.name,
        .nesting = nesting,
        .timer_id = timer_id,
        .params = persisted_params,
        .repeat_ms = if (opts.repeat) if (delay == 0) 1 else delay else null,
    };
    gop.value_ptr.* = callback;

    const kind: js.Attribution.Kind = switch (opts.mode) {
        .idle => .idle,
        .animation_frame => .animation_frame,
        .normal => if (opts.repeat) .interval else .timeout,
    };

    try exec.js.scheduler.add(callback, ScheduleCallback.run, delay, .{
        .name = opts.name,
        .kind = kind,
        // We cut on a deep nested, or a RAF calling a RAF (which we assume is a
        // render loop, not a polling loop). Throttled no-op WebGL loops also
        // stop blocking completion so `.done` doesn't wait seconds on no-op draws.
        .cut = (nesting > BLOCKING_NESTING) or is_raf_loop,
        .blocks_done = opts.blocks_done and nesting <= BLOCKING_NESTING and !throttled_raf,
        .finalizer = ScheduleCallback.cancelled,
    });

    if (opts.repeat) {
        self._repeating += 1;
    }
    return timer_id;
}

fn scheduleAnimationFrame(
    self: *Timers,
    exec: *js.Execution,
    cb: js.Function.Global,
    delay_ms: u32,
    opts: ScheduleOpts,
) !u32 {
    const timer_id = self._timer_id +% 1;
    self._timer_id = timer_id;

    const nesting = @min(self._nesting_level + 1, BLOCKING_NESTING + 1);
    const is_raf_loop = self._in_animation_frame;
    const now_ms = lp.datetime.milliTimestamp(.boot);
    const input_boosted = now_ms < self._raf_input_boost_until;
    const throttled_raf = is_raf_loop and self.has_noop_webgl and nesting > CLAMP_NESTING and !input_boosted;
    const delay = if (throttled_raf)
        @max(delay_ms, NOOP_WEBGL_RAF_MS)
    else if (nesting > CLAMP_NESTING and delay_ms < CLAMP_MS)
        CLAMP_MS
    else
        delay_ms;
    const cut = (nesting > BLOCKING_NESTING) or is_raf_loop;
    const blocks_done = opts.blocks_done and nesting <= BLOCKING_NESTING and !throttled_raf;

    const slot = if (throttled_raf) &self._raf_throttled else &self._raf_pending;
    const batch = blk: {
        if (slot.*) |existing| {
            if ((!blocks_done or existing.blocks_done) and (cut or !existing.cut)) {
                break :blk existing;
            }
        }
        const arena = try exec.getArena("Timers.raf");
        errdefer arena.release();

        const created = try arena.create(RafBatch);
        created.* = .{
            .exec = exec,
            .timers = self,
            .arena = arena,
            .name = opts.name,
            .cut = cut,
            .blocks_done = blocks_done,
        };
        try exec.js.scheduler.add(created, RafBatch.run, delay, .{
            .name = opts.name,
            .kind = .animation_frame,
            .cut = cut,
            .blocks_done = blocks_done,
            .finalizer = RafBatch.cancelled,
        });
        slot.* = created;
        break :blk created;
    };

    const gop = try self._raf_callbacks.getOrPut(exec.page_arena, timer_id);
    if (gop.found_existing) {
        return error.TooManyTimeout;
    }
    errdefer _ = self._raf_callbacks.remove(timer_id);

    const entry = try batch.arena.create(RafEntry);
    entry.* = .{
        .timer_id = timer_id,
        .nesting = nesting,
        .cb = cb,
        .name = opts.name,
    };
    try batch.entries.append(batch.arena.allocator(), entry);
    gop.value_ptr.* = entry;
    return timer_id;
}

// Called when real user input (mouse, pointer, wheel, touch, keyboard) is
// dispatched to this frame. Keeps WebGL animation frames responsive during
// interactive gestures (e.g. MapLibre dragPan / scrollZoom) without unthrottling
// idle background render loops.
pub fn onUserInput(self: *Timers) void {
    self._raf_input_boost_until = lp.datetime.milliTimestamp(.boot) + 500;
    const pending = self._raf_throttled orelse return;
    self._raf_throttled = null;
    if (pending.expedited or pending.executed) return;
    pending.expedited = true;
    pending.scheduled_count += 1;
    pending.exec.js.scheduler.add(pending, RafBatch.run, 0, .{
        .name = pending.name,
        .kind = .animation_frame,
        .cut = pending.cut,
        .blocks_done = false,
        .finalizer = RafBatch.cancelled,
    }) catch {
        pending.scheduled_count -= 1;
        pending.expedited = false;
    };
}

// The scheduler was reset, which finalized every pending callback.
pub fn reset(self: *Timers) void {
    self._callbacks.clearRetainingCapacity();
    self._raf_callbacks.clearRetainingCapacity();
    self._raf_pending = null;
    self._raf_throttled = null;
    self._raf_input_boost_until = 0;
    self._repeating = 0;
}

// A worker's close(), once its scheduler was reset.
pub fn close(self: *Timers) void {
    self.reset();
    self._closed = true;
}

pub fn clear(self: *Timers, id: u32) void {
    if (self._callbacks.fetchRemove(id)) |sc| {
        if (sc.value.repeat_ms != null) {
            self._repeating -= 1;
        }
        sc.value.removed = true;
        return;
    }
    if (self._raf_callbacks.fetchRemove(id)) |entry| {
        entry.value.removed = true;
    }
}

// https://html.spec.whatwg.org/multipage/timers-and-user-prompts.html#dom-settimeout
// https://html.spec.whatwg.org/multipage/timers-and-user-prompts.html#timerhandler
// TimerHandler = Function or DOMString. Anything that isn't callable is
// converted to a string (WebIDL union conversion), so `setTimeout(undefined)`
// compiles the script "undefined". The string is compiled into an anonymous
// function body, e.g. `setTimeout("foo()", 100)`.
pub const LegacyHandler = union(enum) {
    function: js.Function.Global,
    string: js.Value,

    pub fn resolve(handler: LegacyHandler, exec: *js.Execution) !js.Function.Global {
        switch (handler) {
            .function => |fun| return fun,
            .string => |value| {
                // Value.toString() uses a Symbol's description; ToString throws.
                if (value.isSymbol()) {
                    return error.InvalidArgument;
                }
                const source = try value.toString();
                // In the timer's realm, which could be different than the caller's
                // when the method came from another window.
                var ls: js.Local.Scope = undefined;
                exec.js.localScope(&ls);
                defer ls.deinit();
                const fun = try ls.local.compileFunction(source, &.{}, &.{});
                return fun.persist();
            },
        }
    }
};

const ScheduleCallback = struct {
    // for debugging
    name: []const u8,

    // Timers._callbacks key
    timer_id: u31,

    // delay, in ms, to repeat. When null, removed after first invocation.
    repeat_ms: ?u32,

    // The nesting of this task. When it executes, this nesting will become
    // the Timer's _nesting_level so that any new timers will become nesting + 1
    nesting: u8,

    cb: js.Function.Global,

    mode: Mode,
    exec: *js.Execution,
    timers: *Timers,
    arena: *lp.Arena,
    removed: bool = false,
    params: []const js.Value.Global,

    fn cancelled(ptr: *anyopaque) void {
        var self: *ScheduleCallback = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    fn deinit(self: *ScheduleCallback) void {
        self.cb.release();
        for (self.params) |param| {
            param.release();
        }
        self.arena.release();
    }

    // An exception the callback doesn't catch is reported to the global, so
    // window's "error" event and onerror see it — the "report an exception"
    // step of the timer initialization steps and of running animation frame
    // and idle callbacks.
    fn invoke(self: *ScheduleCallback, local: *const js.Local, args: anytype, comptime context: []const u8) void {
        var try_catch: js.TryCatch = undefined;
        try_catch.init(local);
        defer try_catch.deinit();

        local.toLocal(self.cb).callRethrow(void, args) catch |err| {
            if (err == error.JsException or err == error.TryCatchRethrow) {
                if (try_catch.thrown()) |thrown| {
                    // reportException also counts the error on the page.
                    self.exec.reportException(thrown) catch |report_err| {
                        log.debug(.js, context ++ " report error", .{ .name = self.name, .err = report_err });
                    };
                    return;
                }
            }
            self.exec.page.recordJsError(err);
            log.debug(.js, context, .{ .name = self.name, .err = err });
        };
    }

    fn run(ptr: *anyopaque) !?u32 {
        const self: *ScheduleCallback = @ptrCast(@alignCast(ptr));
        if (self.removed) {
            self.deinit();
            return null;
        }

        var ls: js.Local.Scope = undefined;
        self.exec.js.localScope(&ls);
        defer ls.deinit();

        const timers = self.timers;
        const prev_nesting = timers._nesting_level;
        timers._nesting_level = self.nesting;
        defer timers._nesting_level = prev_nesting;

        const was_in_animation_frame = timers._in_animation_frame;
        timers._in_animation_frame = self.mode == .animation_frame;
        defer timers._in_animation_frame = was_in_animation_frame;

        switch (self.mode) {
            .idle => {
                const IdleDeadline = @import("IdleDeadline.zig");
                self.invoke(&ls.local, .{js.NoIdentity(IdleDeadline).fresh}, "idleCallback");
            },
            .animation_frame => {
                const now = switch (self.exec.js.global) {
                    .frame => |frame| frame.window._performance.now(),
                    .worker => |worker| worker._performance.now(),
                };
                self.invoke(&ls.local, .{now}, "RAF");
            },
            .normal => self.invoke(&ls.local, self.params, "timer"),
        }
        ls.local.runMicrotasks();

        if (self.repeat_ms) |ms| {
            // each repeat re-enters the timer initialization steps, so the
            // nesting level keeps growing and sub-4ms intervals get clamped.
            self.nesting = @min(self.nesting + 1, BLOCKING_NESTING + 1);
            if (self.nesting > CLAMP_NESTING and ms < CLAMP_MS) {
                return CLAMP_MS;
            }
            return ms;
        }
        defer self.deinit();
        _ = self.timers._callbacks.remove(self.timer_id);
        return null;
    }
};

const RafEntry = struct {
    timer_id: u31,
    nesting: u8,
    cb: js.Function.Global,
    name: []const u8,
    removed: bool = false,
};

// All requestAnimationFrame callbacks queued before one animation frame run
// back-to-back with a shared frame timestamp and per-callback microtask
// checkpoints (HTML §8.1.7.3), before yielding to timers or CDP.
const RafBatch = struct {
    exec: *js.Execution,
    timers: *Timers,
    arena: *lp.Arena,
    name: []const u8,
    cut: bool,
    blocks_done: bool,
    expedited: bool = false,
    executed: bool = false,
    callbacks_released: bool = false,
    scheduled_count: u8 = 1,
    entries: std.ArrayListUnmanaged(*RafEntry) = .empty,

    fn cancelled(ptr: *anyopaque) void {
        var self: *RafBatch = @ptrCast(@alignCast(ptr));
        self.releaseOne();
    }

    fn releaseOne(self: *RafBatch) void {
        self.scheduled_count -= 1;
        if (self.scheduled_count == 0) {
            self.deinit();
        }
    }

    fn releaseCallbacks(self: *RafBatch) void {
        if (self.callbacks_released) return;
        self.callbacks_released = true;
        for (self.entries.items) |entry| {
            entry.cb.release();
        }
    }

    fn deinit(self: *RafBatch) void {
        self.releaseCallbacks();
        self.arena.release();
    }

    fn invoke(self: *RafBatch, local: *const js.Local, entry: *const RafEntry, now: f64) void {
        var try_catch: js.TryCatch = undefined;
        try_catch.init(local);
        defer try_catch.deinit();

        local.toLocal(entry.cb).callRethrow(void, .{now}) catch |err| {
            if (err == error.JsException or err == error.TryCatchRethrow) {
                if (try_catch.thrown()) |thrown| {
                    self.exec.reportException(thrown) catch |report_err| {
                        log.debug(.js, "RAF report error", .{ .name = entry.name, .err = report_err });
                    };
                    return;
                }
            }
            self.exec.page.recordJsError(err);
            log.debug(.js, "RAF", .{ .name = entry.name, .err = err });
        };
    }

    fn run(ptr: *anyopaque) !?u32 {
        const self: *RafBatch = @ptrCast(@alignCast(ptr));
        defer self.releaseOne();
        if (self.executed) {
            return null;
        }
        self.executed = true;

        const timers = self.timers;
        if (timers._raf_pending == self) timers._raf_pending = null;
        if (timers._raf_throttled == self) timers._raf_throttled = null;
        defer self.releaseCallbacks();

        var has_live = false;
        for (self.entries.items) |entry| {
            if (!entry.removed) {
                has_live = true;
                break;
            }
        }
        if (!has_live) {
            return null;
        }

        var ls: js.Local.Scope = undefined;
        self.exec.js.localScope(&ls);
        defer ls.deinit();

        const now = switch (self.exec.js.global) {
            .frame => |frame| frame.window._performance.now(),
            .worker => |worker| worker._performance.now(),
        };

        const prev_nesting = timers._nesting_level;
        defer timers._nesting_level = prev_nesting;

        const was_in_animation_frame = timers._in_animation_frame;
        timers._in_animation_frame = true;
        defer timers._in_animation_frame = was_in_animation_frame;

        const resets = self.exec.js.scheduler.resets;
        for (self.entries.items) |entry| {
            if (self.exec.js.scheduler.resets != resets) {
                break;
            }
            if (entry.removed) {
                continue;
            }
            _ = timers._raf_callbacks.remove(entry.timer_id);
            timers._nesting_level = entry.nesting;
            self.invoke(&ls.local, entry, now);
            ls.local.runMicrotasks();
        }
        return null;
    }
};
