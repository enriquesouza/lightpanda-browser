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

const js = @import("../../../js/js.zig");
const PageGroup = @import("../../../PageGroup.zig");
const Factory = @import("../../../Factory.zig");

const Key = @import("Key.zig");
const Engine = @import("Engine.zig");
const IDBIndex = @import("IDBIndex.zig");
const IDBRequest = @import("IDBRequest.zig");
const IDBObjectStore = @import("IDBObjectStore.zig");
const IDBTransaction = @import("IDBTransaction.zig");
const IDBCursorWithValue = @import("IDBCursorWithValue.zig");

const log = lp.log;
const Execution = js.Execution;

const IDBCursor = @This();

_engine: *Engine,
_store: *IDBObjectStore,
_txn: *IDBTransaction,
_request: *IDBRequest,
_bounds: Engine.Bounds,
_direction: Direction,
_key_only: bool,
_source: Source,
_got_value: bool = false,

// null for an object-store cursor
_index_id: ?i64 = null,

// the JS value of this Cursor, pre-converted and cached as an optimization
// since this cursor will be the request value on every iteration.
_js: *js.GlobalSlot,

// Encoded current key; null before iteration and at the end. For an index cursor
// this is the index key; for an object store it equals the primary key.
_key: ?[]const u8 = null,

// Encoded primary (store) key. Equals _key for an object-store cursor.
_primary_key: ?[]const u8 = null,
// Current record's serialized value bytes (null when key-only or exhausted).
_value: ?[]const u8 = null,
// The deserialized JS value, cached so repeated `.value` reads return the same
// object (and observe mutations to it). Reuses a single GlobalSlot across
// repositions so long scans don't allocate thousands of slots on the txn arena.
_value_slot: ?*js.GlobalSlot = null,
_value_js_cached: bool = false,

// Backing storage for _key/_primary_key/_value, reused across positions so a
// long scan holds one record's worth of memory, not the whole traversal.
// Anything that must survive a reposition (update/delete/continue snapshots)
// is duped onto the transaction's arena instead.
_key_buf: std.ArrayList(u8) = .empty,
_pk_buf: std.ArrayList(u8) = .empty,
_val_buf: std.ArrayList(u8) = .empty,

// Records read ahead, as Blink does for a cursor that keeps moving by plain
// continue() (never in a versionchange transaction). Stale once
// `_txn._write_seq` advances.
_prefetch: ?Prefetch = null,
_prefetch_write_seq: u64 = 0,
// Plain continue() calls in a row, without a write in between.
_plain_continues: u32 = 0,

// Staged position for versionchange transactions (where seeks execute
// synchronously in submit() to stay ordered with createIndex/put, but JS must
// not observe the next record until the next success event is delivered).
// Reuses dedicated staging buffers swapped in beforeDeliver() so upgrade scans
// stay O(1) in arena memory and never copy or fail during delivery.
_pending_key_buf: std.ArrayList(u8) = .empty,
_pending_pk_buf: std.ArrayList(u8) = .empty,
_pending_val_buf: std.ArrayList(u8) = .empty,
_pending: ?Staged = null,

// Many cursors only want the first record or two, or delete as they go: these
// never read ahead.
const PREFETCH_AFTER = 3;
const PREFETCH_MIN = 8;
const PREFETCH_LIMIT = 64;

const Prefetch = struct {
    // Its own, so it's given back before the transaction is
    arena: *lp.Arena,
    batch: Engine.CursorBatch = .{},
    next: usize = 0,
};

const Staged = union(enum) {
    exhausted,
    record: struct {
        has_value: bool,
    },
};

pub const Direction = enum {
    next,
    nextunique,
    prev,
    prevunique,

    pub const js_enum_from_string = true;

    pub fn toString(self: Direction) []const u8 {
        return @tagName(self);
    }

    fn reverse(self: Direction) bool {
        return self == .prev or self == .prevunique;
    }

    fn unique(self: Direction) bool {
        return self == .nextunique or self == .prevunique;
    }
};

// What this cursor iterates — used only by the `source` accessor.
const Source = union(enum) {
    store: *IDBObjectStore,
    index: *IDBIndex,
};

// How the next iterate() positions the cursor.
pub const Seek = union(enum) {
    first, // start of the range, in the iteration direction
    next, // strictly past the current position
    to: []const u8, // continue(key): first record at/after an index/store key
    to_primary: struct { key: []const u8, primary_key: []const u8 }, // continuePrimaryKey
};

fn startSentinel(reverse: bool) []const u8 {
    return if (reverse) Engine.Bounds.max_sentinel else Engine.Bounds.min_sentinel;
}

// Cursor over an object store.
pub fn init(store: *IDBObjectStore, bounds: Engine.Bounds, direction: Direction, key_only: bool, exec: *Execution) !*IDBRequest {
    return _init(store, store._txn, null, .{ .store = store }, bounds, direction, key_only, exec);
}

// Cursor over an index (key = index key, primaryKey = store key).
pub fn initIndex(index: *IDBIndex, bounds: Engine.Bounds, direction: Direction, key_only: bool, exec: *Execution) !*IDBRequest {
    const store = index._store;
    return _init(store, store._txn, index._index_id, .{ .index = index }, bounds, direction, key_only, exec);
}

fn _init(store: *IDBObjectStore, txn: *IDBTransaction, index_id: ?i64, source: Source, bounds: Engine.Bounds, direction: Direction, key_only: bool, exec: *Execution) !*IDBRequest {
    try txn.assertActive();

    const request = try txn.newRequest();
    const cursor_value = IDBCursor{
        ._engine = store._engine,
        ._store = store,
        ._txn = txn,
        ._request = request,
        ._bounds = bounds,
        ._direction = direction,
        ._key_only = key_only,
        ._index_id = index_id,
        ._js = undefined,
        ._source = source,
    };

    const local = exec.js.local.?;
    var self: *IDBCursor = undefined;
    var public: js.Value = undefined;
    if (key_only) {
        self = try txn._arena.create(IDBCursor);
        self.* = cursor_value;
        public = try local.zigValueToJs(self, .{});
    } else {
        const with_value = try Factory.chainedWithAllocator(txn._arena.allocator(), .{
            cursor_value,
            IDBCursorWithValue{ ._proto = undefined },
        });
        self = with_value._proto;
        public = try local.zigValueToJs(with_value, .{});
    }
    request._cursor = self;

    // Pre-converted and cached because it's the request value on every iteration,
    // avoiding the bridge's pointer -> js.Value lookup each time.
    self._js = try txn.persist(public);

    // The first seek runs in the drain (or immediately, for a versionchange txn),
    // not here — so the connection is only touched while the txn owns it.
    return request.submit(.{ .cursor_iterate = .{ .cursor = self, .seek = .first, .offset = 0 } }, exec);
}

pub fn acquireRef(self: *IDBCursor) void {
    self._txn.acquireRef();
}

pub fn releaseRef(self: *IDBCursor, group: *PageGroup) void {
    self._txn.releaseRef(group);
}

// Run the deferred seek, staging the positioned cursor (or null) on the request.
pub fn runIterate(self: *IDBCursor, seek: Seek, offset: u32) !void {
    self.iterate(seek, offset) catch |err| {
        log.warn(.storage, "idb cursor iterate", .{ .err = err, .sqlite = self._engine.lastError() });
        self._request.setError(err);
    };
}

// Called by IDBRequest.deliver right before a cursor's success handler runs.
pub fn beforeDeliver(self: *IDBCursor) void {
    if (self._pending) |pending| {
        self._pending = null;
        switch (pending) {
            .exhausted => {
                self.invalidateValue();
                self._key = null;
                self._primary_key = null;
                self._value = null;
                self._request.setNull();
            },
            .record => |rec| {
                self.invalidateValue();
                std.mem.swap(std.ArrayList(u8), &self._key_buf, &self._pending_key_buf);
                self._key = self._key_buf.items;
                if (self._index_id != null) {
                    std.mem.swap(std.ArrayList(u8), &self._pk_buf, &self._pending_pk_buf);
                    self._primary_key = self._pk_buf.items;
                } else {
                    self._primary_key = self._key;
                }
                if (rec.has_value) {
                    std.mem.swap(std.ArrayList(u8), &self._val_buf, &self._pending_val_buf);
                    self._value = self._val_buf.items;
                } else {
                    self._value = null;
                }
            },
        }
    }
    self._got_value = self._key != null;
}

pub fn @"continue"(self: *IDBCursor, key_arg: ?js.Value, exec: *Execution) !void {
    try self.assertIterable();

    // An explicit `undefined` is an absent optional argument, not a key.
    if (key_arg != null and !key_arg.?.isUndefined()) {
        const k = key_arg.?;
        // Key conversion (DataError) must run before the got-value flag is
        // cleared, so a failing continue() leaves the cursor re-iterable.
        const encoded = try Key.encodeValue(self._txn._arena.allocator(), k);
        // Key conversion may have executed user JS that moved/exhausted this
        // cursor, aborted the transaction, or deleted the source.
        try self.assertIterable();
        const current_key = self._key orelse return error.InvalidStateError;
        // The target must move past the current key in the iteration direction.
        const order = std.mem.order(u8, encoded, current_key);
        if (if (self._direction.reverse()) order != .lt else order != .gt) {
            return error.DataError;
        }
        self._got_value = false;
        try self.reiterate(.{ .to = encoded }, 0, exec);
    } else {
        self._got_value = false;
        try self.reiterate(.next, 0, exec);
    }
}

fn continuePrimaryKey(self: *IDBCursor, key_arg: js.Value, primary_key_arg: js.Value, exec: *Execution) !void {
    try self.assertActiveAndLive();
    // Only meaningful on an index cursor with a directed (non-unique) direction.
    if (self._index_id == null or self._direction.unique()) {
        return error.InvalidAccessError;
    }
    if (self._got_value == false) {
        return error.InvalidStateError;
    }

    const reverse = self._direction.reverse();
    // Key conversion (DataError) precedes clearing the got-value flag; see continue().
    const key = try Key.encodeValue(self._txn._arena.allocator(), key_arg);
    const primary_key = try Key.encodeValue(self._txn._arena.allocator(), primary_key_arg);
    try self.assertIterable();
    const current_key = self._key orelse return error.InvalidStateError;
    const current_pk = self._primary_key orelse return error.InvalidStateError;

    // The (key, primaryKey) pair must move past the current position.
    const ok = switch (std.mem.order(u8, key, current_key)) {
        .gt => !reverse,
        .lt => reverse,
        .eq => blk: {
            const pk_order = std.mem.order(u8, primary_key, current_pk);
            break :blk if (reverse) pk_order == .lt else pk_order == .gt;
        },
    };
    if (!ok) return error.DataError;

    self._got_value = false;
    try self.reiterate(.{ .to_primary = .{ .key = key, .primary_key = primary_key } }, 0, exec);
}

pub fn advance(self: *IDBCursor, count: u32, exec: *Execution) !void {
    if (count == 0) {
        return error.TypeError;
    }

    try self.assertIterable();
    self._got_value = false;
    // `count` records forward = skip count-1 past the immediate next.
    try self.reiterate(.next, count - 1, exec);
}

pub fn update(self: *IDBCursor, value: js.Value, exec: *Execution) !*IDBRequest {
    try self.assertCanUpdate();

    // The record sits at the primary (store) key, even for an index cursor.
    const current_key = self._primary_key orelse return error.InvalidStateError;

    // Structured-clone the value now, synchronously: an unserializable value must
    // throw DataCloneError from update() itself, not fail later in the drain. The
    // stored clone also decouples the record from any later mutation of the arg.
    const serialized = blk: {
        self._txn._cloning = true;
        defer self._txn._cloning = false;
        break :blk value.serialize() catch return error.TryCatchRethrow;
    };
    const clone = try self._txn.holdClone(serialized);
    errdefer self._txn.releaseClone(clone);

    // For an in-line store, the cloned value's own key must match the record's key.
    if (self._store._key_path) |kp| {
        const cloned = try js.Value.deserialize(exec.js.local.?, self._txn.cloneBytes(clone));
        const extracted = (try Key.extractKeyPath(exec.js.local.?, cloned, kp)) orelse return error.DataError;
        const encoded = try Key.encodeValue(exec.call_arena, extracted);
        if (!std.mem.eql(u8, encoded, current_key)) {
            return error.DataError;
        }
    }

    // Snapshot the record key onto the transaction arena: the write runs in the
    // drain, by which point a `continue` could have moved the cursor's live
    // position (and reused its key buffer).
    const key = try self._txn._arena.dupe(u8, current_key);
    const request = try self._txn.newRequest();
    return request.submit(.{ .cursor_update = .{ .cursor = self, .key = key, .value = clone } }, exec);
}

pub fn runUpdate(self: *IDBCursor, request: *IDBRequest, key: []const u8, clone: usize, exec: *Execution) !void {
    defer self._txn.releaseClone(clone);
    self._store.writeAt(key, self._txn.cloneBytes(clone), exec) catch |err| {
        log.warn(.storage, "idb cursor update", .{ .err = err, .sqlite = self._engine.lastError() });
        request.setError(err);
        return;
    };
    try request.setValue(try Key.decodeToJs(self._txn._request_arena.allocator(), exec.js.local.?, key));
}

pub fn delete(self: *IDBCursor, exec: *Execution) !*IDBRequest {
    try self.assertCanUpdate();

    // Snapshot the record key (see update): the delete runs later, in the drain.
    const current_key = self._primary_key orelse return error.InvalidStateError;
    const key = try self._txn._arena.dupe(u8, current_key);
    const request = try self._txn.newRequest();
    return request.submit(.{ .cursor_delete = .{ .cursor = self, .key = key } }, exec);
}

pub fn runDelete(self: *IDBCursor, request: *IDBRequest, key: []const u8) !void {
    self._store.deleteAt(key) catch |err| {
        log.warn(.storage, "idb cursor delete", .{ .err = err, .sqlite = self._engine.lastError() });
        request.setError(err);
    };
}

pub fn getKey(self: *const IDBCursor, exec: *Execution) !?js.Value {
    const encoded = self._key orelse return null;
    return try Key.decodeToJs(exec.call_arena, exec.js.local.?, encoded);
}

fn getPrimaryKey(self: *const IDBCursor, exec: *Execution) !?js.Value {
    const encoded = self._primary_key orelse return null;
    return try Key.decodeToJs(exec.call_arena, exec.js.local.?, encoded);
}

fn getDirection(self: *const IDBCursor) Direction {
    return self._direction;
}

// The bridge converts the active union variant (the IDBObjectStore/IDBIndex).
fn getSource(self: *const IDBCursor) Source {
    return self._source;
}

// Seek the next record and stage it as the request result.
fn iterate(self: *IDBCursor, seek: Seek, offset: u32) !void {
    const plain = seek == .next and offset == 0;
    if (plain and self._prefetch_write_seq == self._txn._write_seq) {
        self._plain_continues +|= 1;
        if (self._prefetch) |*prefetch| {
            const records = prefetch.batch.records.items;
            if (prefetch.next < records.len) {
                try self.position(records[prefetch.next], prefetch.batch.bytes.items);
                prefetch.next += 1;
                return;
            }
            if (prefetch.batch.at_end) {
                return self.exhaust();
            }
        }
    } else {
        self._plain_continues = 0;
        self.dropPrefetch();
    }
    self._prefetch_write_seq = self._txn._write_seq;

    if (self._plain_continues < PREFETCH_AFTER or self._txn.getMode() == .versionchange) {
        var batch: Engine.CursorBatch = .{};
        try self.readBatch(self._txn._request_arena.allocator(), &batch, seek, 1, offset);
        if (batch.records.items.len == 0) {
            return self.exhaust();
        }
        return self.position(batch.records.items[0], batch.bytes.items);
    }

    const limit: u32 = if (self._prefetch) |*prefetch|
        @min(PREFETCH_LIMIT, @as(u32, @intCast(prefetch.batch.records.items.len)) * 2)
    else
        PREFETCH_MIN;
    if (self._prefetch == null) {
        const exec = self._txn._exec.get() orelse return error.InvalidStateError;
        self._prefetch = .{ .arena = try exec.getArena("IDBCursor.prefetch") };
    }
    const prefetch = &self._prefetch.?;
    errdefer self.dropPrefetch();
    prefetch.batch.clear();
    prefetch.next = 1;
    try self.readBatch(prefetch.arena.allocator(), &prefetch.batch, seek, limit, 0);
    if (prefetch.batch.records.items.len == 0) {
        return self.exhaust();
    }
    try self.position(prefetch.batch.records.items[0], prefetch.batch.bytes.items);
}

/// Gives back what was read ahead: the transaction settled, or the records
/// can't be used anymore.
pub fn dropPrefetch(self: *IDBCursor) void {
    const prefetch = self._prefetch orelse return;
    self._prefetch = null;
    prefetch.arena.release();
}

fn readBatch(self: *IDBCursor, alloc: std.mem.Allocator, batch: *Engine.CursorBatch, seek: Seek, limit: u32, offset: u32) !void {
    const reverse = self._direction.reverse();
    const store_id = self._store._store_id;
    if (self._index_id) |index_id| {
        const unique = self._direction.unique();
        const from_key, const from_pk, const pk_inclusive = switch (seek) {
            .first => .{ startSentinel(reverse), startSentinel(reverse), false },
            // A unique direction moves past every record of the current key:
            // the far sentinel makes the same-key branch of the seek unmatchable.
            .next => .{ self._key.?, if (unique) startSentinel(!reverse) else self._primary_key.?, false },
            .to => |t| .{ t, startSentinel(reverse), false },
            .to_primary => |tp| .{ tp.key, tp.primary_key, true },
        };
        return self._engine.indexCursorSeekBatch(
            alloc,
            batch,
            store_id,
            index_id,
            self._bounds,
            reverse,
            unique,
            from_key,
            from_pk,
            pk_inclusive,
            !self._key_only,
            limit,
            offset,
        );
    }

    const from_inclusive, const from_key = switch (seek) {
        .first => .{ true, startSentinel(reverse) },
        .next => .{ false, self._key.? },
        .to => |t| .{ true, t },
        .to_primary => return error.InvalidAccessError,
    };
    return self._engine.cursorSeekBatch(
        alloc,
        batch,
        store_id,
        self._bounds,
        reverse,
        from_inclusive,
        from_key,
        limit,
        offset,
        !self._key_only,
    );
}

// Re-arm the cursor's existing request with its next seek and requeue it. Called by
// continue/advance from within a success handler; the drain loop picks the requeued
// request up in the same pass (a versionchange cursor runs it now).
fn reiterate(self: *IDBCursor, seek: Seek, offset: u32, exec: *Execution) !void {
    _ = try self._request.submit(.{ .cursor_iterate = .{ .cursor = self, .seek = seek, .offset = offset } }, exec);
}

fn position(self: *IDBCursor, record: Engine.CursorBatch.Record, bytes: []const u8) !void {
    const key = record.key.of(bytes);
    const primary_key = record.primary_key.of(bytes);
    const value: ?[]const u8 = if (record.value) |v| v.of(bytes) else null;
    if (self._txn.getMode() == .versionchange) {
        const alloc = self._txn._arena.allocator();
        self._pending_key_buf.clearRetainingCapacity();
        try self._pending_key_buf.appendSlice(alloc, key);
        if (self._index_id != null) {
            self._pending_pk_buf.clearRetainingCapacity();
            try self._pending_pk_buf.appendSlice(alloc, primary_key);
        }
        if (value) |v| {
            self._pending_val_buf.clearRetainingCapacity();
            try self._pending_val_buf.appendSlice(alloc, v);
        }
        self._pending = .{ .record = .{ .has_value = value != null } };
        self._request.setValueGlobal(self._js);
        return;
    }
    try self.applyPosition(key, primary_key, value);
    self._request.setValueGlobal(self._js);
}

fn applyPosition(self: *IDBCursor, key: []const u8, primary_key: []const u8, value: ?[]const u8) !void {
    const arena = self._txn._arena;
    self.invalidateValue();

    self._key_buf.clearRetainingCapacity();
    try self._key_buf.appendSlice(arena.allocator(), key);
    self._key = self._key_buf.items;

    self._pk_buf.clearRetainingCapacity();
    try self._pk_buf.appendSlice(arena.allocator(), primary_key);
    self._primary_key = self._pk_buf.items;

    if (value) |v| {
        self._val_buf.clearRetainingCapacity();
        try self._val_buf.appendSlice(arena.allocator(), v);
        self._value = self._val_buf.items;
    } else {
        self._value = null;
    }
}

fn exhaust(self: *IDBCursor) void {
    self.dropPrefetch();
    if (self._txn.getMode() == .versionchange) {
        self._pending = .exhausted;
        return;
    }
    self.invalidateValue();
    self._key = null;
    self._primary_key = null;
    self._value = null;
    self._request.setNull();
}

// Drop any cached `.value` object; the next read re-deserializes at the new
// position. The persisted slot is reset (unpinning the old JS object) and
// kept for reuse so long scans only allocate one GlobalSlot.
fn invalidateValue(self: *IDBCursor) void {
    if (self._value_js_cached) {
        if (self._value_slot) |slot| {
            slot.reset();
        }
        self._value_js_cached = false;
    }
}

// The deserialized current value, created on first read and cached so repeated
// `.value` accesses return the same JS object (see IDBCursorWithValue.getValue).
pub fn getValueJs(self: *IDBCursor, exec: *Execution) !?js.Value {
    const bytes = self._value orelse return null;
    const local = exec.js.local.?;
    if (self._value_js_cached) {
        return self._value_slot.?.local(local);
    }
    const value = try js.Value.deserialize(local, bytes);
    if (self._value_slot) |slot| {
        slot.resetTo(value);
    } else {
        self._value_slot = try self._txn.persist(value);
    }
    self._value_js_cached = true;
    return value;
}

// Spec order: transaction active, then source deleted, then got value.
fn assertIterable(self: *IDBCursor) !void {
    try self.assertActiveAndLive();
    if (self._got_value == false) {
        return error.InvalidStateError;
    }
}

fn assertActiveAndLive(self: *IDBCursor) !void {
    try self._txn.assertActive();
    const deleted = switch (self._source) {
        .store => |store| store._deleted,
        .index => |idx| idx._deleted or idx._store._deleted,
    };
    if (deleted) {
        return error.InvalidStateError;
    }
}

fn assertCanUpdate(self: *IDBCursor) !void {
    try self._txn.assertActive();

    if (self._txn._mode == .readonly) {
        return error.ReadOnlyError;
    }
    if (self._store._deleted) {
        return error.InvalidStateError;
    }
    if (self._got_value == false) {
        return error.InvalidStateError;
    }
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(IDBCursor);

    pub const Meta = struct {
        pub const name = "IDBCursor";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const key = bridge.accessor(IDBCursor.getKey, null, .{ .null_as_undefined = true });
    pub const primaryKey = bridge.accessor(IDBCursor.getPrimaryKey, null, .{ .null_as_undefined = true });
    pub const direction = bridge.accessor(IDBCursor.getDirection, null, .{});
    pub const source = bridge.accessor(IDBCursor.getSource, null, .{});
    pub const @"continue" = bridge.function(IDBCursor.@"continue", .{});
    pub const continuePrimaryKey = bridge.function(IDBCursor.continuePrimaryKey, .{});
    pub const advance = bridge.function(IDBCursor.advance, .{});
    pub const update = bridge.function(IDBCursor.update, .{});
    pub const delete = bridge.function(IDBCursor.delete, .{});
};
