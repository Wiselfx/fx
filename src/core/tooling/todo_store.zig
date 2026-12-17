//! The process-wide task list. The `todo` tool mutates it; the footer reads it
//! every frame, so the list is on screen without a tool call.
//!
//! State uses the page allocator because no request allocator outlives a call.
//! Readers take the same mutex, and every mutation rebuilds the display lines
//! while it holds the lock, so a frame never sees half an update.

const std = @import("std");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const max_display_lines: usize = 10;
pub const max_display_line_bytes: usize = 160;

pub const Status = enum {
    pending,
    in_progress,
    completed,
    deleted,

    pub fn text(self: Status) []const u8 {
        return @tagName(self);
    }

    pub fn mark(self: Status) []const u8 {
        return switch (self) {
            .pending => " ",
            .in_progress => "~",
            .completed => "x",
            .deleted => "-",
        };
    }
};

pub const Task = struct {
    id: u32,
    subject: []u8,
    description: ?[]u8 = null,
    active_form: ?[]u8 = null,
    owner: ?[]u8 = null,
    status: Status = .pending,
    /// The parent of a subtask; null for a top-level task.
    parent: ?u32 = null,
    blocked_by: []u32 = &.{},
};

const state_alloc = std.heap.page_allocator;
var mutex: std.Io.Mutex = .init;
var items: std.ArrayListUnmanaged(Task) = .empty;
var next_id: u32 = 1;
var revision: u64 = 0;

var display_buf: [max_display_lines][max_display_line_bytes]u8 = undefined;
var display_views: [max_display_lines][]const u8 = undefined;
var display_count: usize = 0;

/// A copy of the display lines, taken under the lock. The bytes live here, so
/// the lines stay readable after the lock is released and a wakeup mints none.
pub const Snapshot = struct {
    bytes: [max_display_lines][max_display_line_bytes]u8 = undefined,
    views: [max_display_lines][]const u8 = @splat(""),
    count: usize = 0,

    pub fn lines(self: *const Snapshot) []const []const u8 {
        return self.views[0..self.count];
    }

    pub fn isEmpty(self: *const Snapshot) bool {
        return self.count == 0;
    }
};

/// The lock, so a caller can read and mutate the list as one step. Every
/// mutation must call `rebuildDisplayLocked` before it unlocks.
pub fn lock() void {
    mutex.lockUncancelable(io_mod.getIo());
}

pub fn unlock() void {
    mutex.unlock(io_mod.getIo());
}

pub fn list() *std.ArrayListUnmanaged(Task) {
    return &items;
}

pub fn alloc() Allocator {
    return state_alloc;
}

pub fn appendTask(task: Task) !*Task {
    try items.append(state_alloc, task);
    bumpRevision();
    rebuildDisplayLocked();
    return &items.items[items.items.len - 1];
}

pub fn setDependencies(task: *Task, ids: []const u32) !void {
    const owned = try state_alloc.dupe(u32, ids);
    if (task.blocked_by.len > 0) state_alloc.free(task.blocked_by);
    task.blocked_by = owned;
}

pub fn bumpRevision() void {
    revision +%= 1;
}

pub fn revisionCount() u64 {
    return revision;
}

pub fn nextId() u32 {
    return next_id;
}

pub fn reserveId() u32 {
    const id = next_id;
    next_id += 1;
    return id;
}

pub fn resetCounter() void {
    next_id = 1;
}

pub fn find(id: u32) ?*Task {
    for (items.items) |*task| {
        if (task.id == id) return task;
    }
    return null;
}

pub fn freeTask(task: *Task) void {
    state_alloc.free(task.subject);
    if (task.description) |text| state_alloc.free(text);
    if (task.active_form) |text| state_alloc.free(text);
    if (task.owner) |text| state_alloc.free(text);
    if (task.blocked_by.len > 0) state_alloc.free(task.blocked_by);
    task.* = undefined;
}

pub fn dupe(text: []const u8) ![]u8 {
    return state_alloc.dupe(u8, text);
}

pub fn dupeOptional(text: ?[]const u8) !?[]u8 {
    const value = text orelse return null;
    return try state_alloc.dupe(u8, value);
}

pub fn setSubject(task: *Task, text: []const u8) !void {
    const owned = try state_alloc.dupe(u8, text);
    state_alloc.free(task.subject);
    task.subject = owned;
}

pub fn setString(field: *?[]u8, text: []const u8) !void {
    if (field.*) |old| state_alloc.free(old);
    field.* = try state_alloc.dupe(u8, text);
}

pub fn clearString(field: *?[]u8) void {
    if (field.*) |old| state_alloc.free(old);
    field.* = null;
}

/// The lines the footer draws: a heading and one line per visible task, each
/// with its status mark and, under a parent, an indent. Deleted tasks and
/// children of a deleted parent are left out. The first line is the heading,
/// and it carries the completed and total counts.
pub fn rebuildDisplayLocked() void {
    display_count = 0;
    var done: usize = 0;
    var total: usize = 0;
    for (items.items) |task| {
        if (task.status == .deleted) continue;
        total += 1;
        if (task.status == .completed) done += 1;
    }
    if (total == 0) return;

    var heading: [max_display_line_bytes]u8 = undefined;
    const text = std.fmt.bufPrint(&heading, "Todos ({d}/{d})", .{ done, total }) catch "Todos";
    display_views[display_count] = pushLine(text);
    display_count += 1;

    for (items.items) |task| {
        if (display_count >= max_display_lines) break;
        if (task.status == .deleted) continue;
        // A subtask under a deleted parent is not work any more, so it leaves
        // the list with the parent that hid it.
        if (task.parent) |parent| {
            const found = find(parent) orelse continue;
            if (found.status == .deleted) continue;
        }
        var line: [max_display_line_bytes]u8 = undefined;
        const indent: []const u8 = if (task.parent != null) "  " else "";
        const label = if (task.status == .in_progress) (task.active_form orelse task.subject) else task.subject;
        const rendered = std.fmt.bufPrint(&line, "{s}[{s}] {s}", .{ indent, task.status.mark(), label }) catch label;
        display_views[display_count] = pushLine(rendered);
        display_count += 1;
    }
}

fn pushLine(text: []const u8) []const u8 {
    const slot = &display_buf[display_count];
    const kept = text[0..@min(text.len, slot.len)];
    @memcpy(slot[0..kept.len], kept);
    return slot[0..kept.len];
}

/// The current display lines. Valid until the next mutation, so a caller
/// copies or paints before it unlocks.
pub fn displayLines() []const []const u8 {
    return display_views[0..display_count];
}

pub fn displayLineCount() usize {
    return display_count;
}

/// Copies the current lines into `into`, under the lock. Cheap: at most
/// `max_display_lines` short lines.
pub fn snapshot(into: *Snapshot) void {
    lock();
    defer unlock();
    into.count = display_count;
    for (0..display_count) |index| {
        const line = display_views[index];
        @memcpy(into.bytes[index][0..line.len], line);
        into.views[index] = into.bytes[index][0..line.len];
    }
}
