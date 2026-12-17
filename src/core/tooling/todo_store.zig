//! The process-wide task list. The `todo` tool mutates it; the footer reads it
//! every frame, so the list is on screen without a tool call.
//!
//! State uses the page allocator because no request allocator outlives a call.
//! Readers take the same mutex, and every mutation rebuilds the display lines
//! while it holds the lock, so a frame never sees half an update.
//!
//! The lines are built here rather than in the footer so the layout (order,
//! indent, what is hidden) is the same everywhere it could be shown, and so the
//! store owns the one place that decides what fits. The footer owns only the
//! styling, chosen from `LineKind`.

const std = @import("std");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

/// Rows the footer will ever draw, heading and overflow row included.
pub const max_display_lines: usize = 10;
pub const max_display_line_bytes: usize = 200;
/// Columns a subtask's line is indented by.
pub const subtask_indent: usize = 2;

pub const Status = enum {
    pending,
    in_progress,
    completed,
    deleted,

    pub fn text(self: Status) []const u8 {
        return @tagName(self);
    }

    /// One glyph per state, in the width of a terminal cell: a hollow mark for
    /// work not started, a solid arrow for the one in flight, a tick for done.
    pub fn mark(self: Status) []const u8 {
        return switch (self) {
            .pending => "\u{00b7}",
            .in_progress => "\u{25b8}",
            .completed => "\u{2713}",
            .deleted => "\u{2717}",
        };
    }
};

/// What a display line is. The footer picks the style; the store never names one.
pub const LineKind = enum { header, in_progress, pending, completed, overflow };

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
var display_kinds: [max_display_lines]LineKind = undefined;
var display_count: usize = 0;

/// A copy of the display lines, taken under the lock. The bytes live here, so
/// the lines stay readable after the lock is released and a wakeup mints none.
pub const Snapshot = struct {
    bytes: [max_display_lines][max_display_line_bytes]u8 = undefined,
    views: [max_display_lines][]const u8 = @splat(""),
    kinds: [max_display_lines]LineKind = @splat(.pending),
    count: usize = 0,

    pub fn lines(self: *const Snapshot) []const []const u8 {
        return self.views[0..self.count];
    }

    pub fn lineKinds(self: *const Snapshot) []const LineKind {
        return self.kinds[0..self.count];
    }

    pub fn isEmpty(self: *const Snapshot) bool {
        return self.count == 0;
    }
};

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

pub fn appendTask(task: Task) !*Task {
    try items.append(state_alloc, task);
    bumpRevision();
    rebuildDisplayLocked();
    return &items.items[items.items.len - 1];
}

/// The heading's text: the counts, so the panel says how far along it is
/// without a second line.
fn writeHeading(line: []u8, done: usize, total: usize) []const u8 {
    return std.fmt.bufPrint(line, "\u{2022} Todos {d}/{d}", .{ done, total }) catch "Todos";
}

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
    pushLine(.header, writeHeading(&heading, done, total));

    // One row below the heading may become the overflow count, so a task row
    // is only given away when there is something left to report.
    const room = max_display_lines - 1;
    var drawn: usize = 0;
    var hidden: usize = 0;
    for (items.items) |task| {
        if (task.parent != null or task.status == .deleted) continue;
        if (drawn >= room) {
            hidden += 1;
            hidden += countChildren(task.id, .deleted);
            continue;
        }
        pushTaskLine(task, false);
        drawn += 1;
        for (items.items) |child| {
            if (child.parent != task.id or child.status == .deleted) continue;
                if (drawn >= room) {
                hidden += 1;
                continue;
            }
            pushTaskLine(child, true);
            drawn += 1;
        }
    }
    if (hidden == 0) return;

    // The count takes the last task row rather than adding one, so the panel
    // never grows past its budget.
    if (drawn > 0) {
        drawn -= 1;
        display_count -= 1;
    }
    var overflow: [max_display_line_bytes]u8 = undefined;
    const rendered = std.fmt.bufPrint(
        &overflow,
        "\u{2026} {d} more {s}",
        .{ hidden + 1, if (hidden + 1 == 1) "task" else "tasks" },
    ) catch "\u{2026} more";
    pushLine(.overflow, rendered);
}

/// Children of a deleted parent stay off the list, so they count as hidden
/// only when their parent is drawn.
fn countChildren(parent: u32, of: Status) usize {
    var count: usize = 0;
    for (items.items) |task| {
        if (task.parent != parent) continue;
        if (task.status == of) count += 1;
    }
    return count;
}

fn pushTaskLine(task: Task, subtask: bool) void {
    var line: [max_display_line_bytes]u8 = undefined;
    // An in-progress task reads as what is being done, not as the infinitive
    // it was written with.
    const label = if (task.status == .in_progress) (task.active_form orelse task.subject) else task.subject;
    const indent: []const u8 = if (subtask) "  " else "";
    var written: []const u8 = std.fmt.bufPrint(
        &line,
        "{s}{s} {s}",
        .{ indent, task.status.mark(), label },
    ) catch label;
    if (task.blocked_by.len > 0) {
        // One arrow to the blocker is enough on a row this narrow; the full
        // set stays in `list`, where there is room for it.
        var tail: [max_display_line_bytes]u8 = undefined;
        written = std.fmt.bufPrint(
            &tail,
            "{s} \u{2190} #{d}{s}",
            .{ written, task.blocked_by[0], if (task.blocked_by.len > 1) "+" else "" },
        ) catch written;
    }
    pushLine(kindOf(task.status), written);
}

fn kindOf(status: Status) LineKind {
    return switch (status) {
        .in_progress => .in_progress,
        .completed => .completed,
        else => .pending,
    };
}

fn pushLine(kind: LineKind, text: []const u8) void {
    if (display_count >= max_display_lines) return;
    const slot = &display_buf[display_count];
    const kept = text[0..@min(text.len, slot.len)];
    @memcpy(slot[0..kept.len], kept);
    display_kinds[display_count] = kind;
    display_views[display_count] = slot[0..kept.len];
    display_count += 1;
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
        into.kinds[index] = display_kinds[index];
    }
}
