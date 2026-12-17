//! A task list for multi-step work, matching @juicesharp/rpiv-todo: create,
//! update, list, get, delete, clear; batch create; dependencies with cycle
//! rejection; tombstones; subtasks; and a footer band that always shows it.
//!
//! The list lives in `core/tooling/todo_store.zig` so the footer can read it
//! without a tool call. It survives turns and compaction in one fx process but
//! not a restart.

const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const todo_store = @import("../core/tooling/todo_store.zig");

const Allocator = std.mem.Allocator;
const Status = todo_store.Status;
const Task = todo_store.Task;

pub const description =
    "Task list for multi-step work. action is required: create, update, list, get, delete or clear. " ++
    "create takes subject for one task, or tasks for several independent ones. update takes id and " ++
    "at least one of subject, description, active_form, status, owner, parent, add_blocked_by, " ++
    "remove_blocked_by. parent makes a subtask. status is one of pending, in_progress, completed, " ++
    "deleted; completed can only go to deleted. Keep exactly one task in_progress and mark it " ++
    "completed as soon as it is done. The list is on screen above the composer.";

const task_schema = model_tool_schema.ObjectSchemaSpec{
    .properties = &.{
        .{ .name = "subject", .json_type = .string, .description = "Short imperative name. Required." },
        .{ .name = "description", .json_type = .string, .description = "Long-form detail." },
        .{ .name = "active_form", .json_type = .string, .description = "Present-continuous label shown while in_progress." },
        .{ .name = "owner", .json_type = .string, .description = "Who the task belongs to." },
        .{ .name = "parent", .json_type = .integer, .description = "Id of the task this one is a step of." },
        .{ .name = "blocked_by", .json_type = .array, .shape = &.{ .array_values = .{ .json_type = .integer } }, .description = "Ids this task waits on." },
    },
    .required = &.{"subject"},
};

const schema = model_tool_schema.ObjectSchema.pack(.{
    .properties = &.{
        .{ .name = "action", .json_type = .string, .shape = &.{ .enum_values = &.{ "create", "update", "list", "get", "delete", "clear" } } },
        .{ .name = "id", .json_type = .integer },
        .{ .name = "subject", .json_type = .string },
        .{ .name = "description", .json_type = .string },
        .{ .name = "active_form", .json_type = .string },
        .{ .name = "owner", .json_type = .string },
        .{ .name = "parent", .json_type = .integer, .description = "Makes the created or updated task a subtask." },
        .{ .name = "status", .json_type = .string, .shape = &.{ .enum_values = &.{ "pending", "in_progress", "completed", "deleted" } } },
        .{ .name = "tasks", .json_type = .array, .shape = &.{ .array_objects = &task_schema }, .description = "Batch create. Items cannot depend on siblings." },
        .{ .name = "blocked_by", .json_type = .array, .shape = &.{ .array_values = .{ .json_type = .integer } }, .description = "create only: initial dependencies." },
        .{ .name = "add_blocked_by", .json_type = .array, .shape = &.{ .array_values = .{ .json_type = .integer } }, .description = "update only: additive." },
        .{ .name = "remove_blocked_by", .json_type = .array, .shape = &.{ .array_values = .{ .json_type = .integer } }, .description = "update only: additive." },
        .{ .name = "include_deleted", .json_type = .boolean, .description = "list only: include tombstones." },
    },
    .required = &.{"action"},
});

pub fn spec() tool_dispatch.Tool {
    return .{
        .name = "todo",
        .description = description,
        .model_schema = .{ .name = "todo", .description = description, .input_schema = schema },
        .executor_kind = .host,
        .activity_kind = .write,
        .requires_approval = false,
        .action_label = "Updating",
        .completed_action_label = "Updated",
        .label_arg_kind = .none,
        .label_arg_default = "todo",
        .permission_target_kind = .none,
        .decode = decode,
        .call = call,
        .reads_only_fn = readsOnly,
        .irreversible_fn = isIrreversible,
    };
}

const Input = struct {
    args_json: []u8,

    fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.args_json);
        self.* = .{ .args_json = &.{} };
    }
};

fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .args_json = try ctx.allocator.dupe(u8, args_json) };
    errdefer input.deinit(ctx.allocator);
    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

/// Rejections carry the bare message in the text, prefixed `Error: `, so the
/// model sees a refusal rather than a result.
fn fail(out: *std.Io.Writer.Allocating, comptime fmt: []const u8, args: anytype) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    try write(out, "Error: " ++ fmt, args);
    return .{ .failure = try out.toOwnedSlice() };
}

fn write(out: *std.Io.Writer.Allocating, comptime fmt: []const u8, args: anytype) tool_dispatch.DispatchError!void {
    out.writer.print(fmt, args) catch return error.OutOfMemory;
}

fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, input.args_json, .{}) catch {
        return .{ .failure = try ctx.allocator.dupe(u8, "Error: todo arguments must be valid JSON") };
    };
    if (parsed != .object) {
        return .{ .failure = try ctx.allocator.dupe(u8, "Error: todo arguments must be an object") };
    }
    const args = parsed.object;
    const action = string(args, "action") orelse
        return .{ .failure = try ctx.allocator.dupe(u8, "Error: todo needs action: create, update, list, get, delete or clear") };

    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer out.deinit();

    todo_store.lock();
    defer todo_store.unlock();

    const refusal: ?tool_dispatch.ToolResult = if (std.mem.eql(u8, action, "create"))
        try createAction(&out, args)
    else if (std.mem.eql(u8, action, "update"))
        try updateAction(&out, args)
    else if (std.mem.eql(u8, action, "list"))
        try listAction(&out, args)
    else if (std.mem.eql(u8, action, "get"))
        try getAction(&out, args)
    else if (std.mem.eql(u8, action, "delete"))
        try deleteAction(&out, args)
    else if (std.mem.eql(u8, action, "clear"))
        try clearAction(&out)
    else
        try fail(&out, "unknown action", .{});
    if (refusal) |refused| return refused;
    return .{ .success = try out.toOwnedSlice() };
}

fn createAction(out: *std.Io.Writer.Allocating, args: std.json.ObjectMap) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const subject = string(args, "subject");
    const batch = args.get("tasks");
    if (subject != null and batch != null) return try fail(out, "create requires subject or tasks, not both", .{});
    if (subject == null and batch == null) return try fail(out, "subject required for create", .{});

    const parent = optionalId(args, "parent") catch return try fail(out, "parent must be a task id", .{});
    if (parent) |id| if (todo_store.find(id) == null) return try fail(out, "parent: #{d} not found", .{id});

    if (subject) |text| {
        if (text.len == 0) return try fail(out, "subject required for create", .{});
        const blocked = idList(args, "blocked_by") catch return try fail(out, "blocked_by must be an array of ids", .{});
        for (blocked) |dependency| {
            const found = todo_store.find(dependency) orelse return try fail(out, "blocked_by: #{d} not found", .{dependency});
            if (found.status == .deleted) return try fail(out, "blocked_by: #{d} is deleted", .{dependency});
        }
        const task = try appendTask(text, parent, blocked);
        // A single create takes the same fields a batch item does.
        if (string(args, "description")) |detail| try todo_store.setString(&task.description, detail);
        if (string(args, "active_form")) |label| try todo_store.setString(&task.active_form, label);
        if (string(args, "owner")) |owner| try todo_store.setString(&task.owner, owner);
        try write(out, "Created #{d}: {s} (pending)\n", .{ task.id, task.subject });
        return null;
    }

    const items = batch.?;
    if (items != .array) return try fail(out, "tasks must be an array", .{});
    if (items.array.items.len == 0) return try fail(out, "tasks must be non-empty", .{});
    for ([_][]const u8{ "description", "active_form", "owner", "blocked_by" }) |name| {
        if (args.get(name) != null) {
            return try fail(out, "create with tasks takes description, active_form, owner and blocked_by on each item, not at the top level", .{});
        }
    }
    // The ids this batch will assign. A batch item cannot wait on a sibling,
    // because that id does not exist until the batch commits.
    const first_id = todo_store.nextId();
    const last_id = first_id + @as(u32, @intCast(items.array.items.len));
    // Validate every item before writing one, so a bad batch changes nothing.
    for (items.array.items, 0..) |item, index| {
        if (item != .object) return try fail(out, "tasks[{d}]: must be an object", .{index});
        const item_subject = string(item.object, "subject") orelse
            return try fail(out, "tasks[{d}]: subject required for create", .{index});
        if (item_subject.len == 0) return try fail(out, "tasks[{d}]: subject required for create", .{index});
        const blocked = idList(item.object, "blocked_by") catch
            return try fail(out, "tasks[{d}]: blocked_by must be an array of ids", .{index});
        for (blocked) |dependency| {
            if (dependency >= first_id and dependency < last_id) {
                return try fail(out, "tasks[{d}]: blocked_by: #{d} is another item in this batch; create the prerequisite first, then the dependent with blocked_by", .{ index, dependency });
            }
            const found = todo_store.find(dependency) orelse
                return try fail(out, "tasks[{d}]: blocked_by: #{d} not found", .{ index, dependency });
            if (found.status == .deleted) return try fail(out, "tasks[{d}]: blocked_by: #{d} is deleted", .{ index, dependency });
        }
    }
    for (items.array.items) |item| {
        const item_parent = (optionalId(item.object, "parent") catch null) orelse parent;
        const blocked = idList(item.object, "blocked_by") catch &.{};
        const task = try appendTask(string(item.object, "subject").?, item_parent, blocked);
        if (string(item.object, "description")) |text| try todo_store.setString(&task.description, text);
        if (string(item.object, "active_form")) |text| try todo_store.setString(&task.active_form, text);
        if (string(item.object, "owner")) |text| try todo_store.setString(&task.owner, text);
        try write(out, "Created #{d}: {s} (pending)\n", .{ task.id, task.subject });
    }
    todo_store.rebuildDisplayLocked();
    return null;
}

fn appendTask(subject: []const u8, parent: ?u32, blocked: []const u32) !*Task {
    const owned = try todo_store.dupe(subject);
    var deps: []u32 = &.{};
    if (blocked.len > 0) deps = try todo_store.alloc().dupe(u32, blocked);
    const task = todo_store.appendTask(.{ .id = todo_store.reserveId(), .subject = owned, .parent = parent, .blocked_by = deps }) catch |err| {
        if (deps.len > 0) todo_store.alloc().free(deps);
        return err;
    };
    return task;
}

fn updateAction(out: *std.Io.Writer.Allocating, args: std.json.ObjectMap) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const id = (optionalId(args, "id") catch null) orelse return try fail(out, "id required for update", .{});
    const task = todo_store.find(id) orelse return try fail(out, "#{d} not found", .{id});

    var changed = false;
    var dirty = false;
    if (string(args, "subject")) |text| {
        dirty = dirty or !std.mem.eql(u8, task.subject, text);
        todo_store.setSubject(task, text) catch return error.OutOfMemory;
        changed = true;
    }
    for ([_][]const u8{ "description", "active_form", "owner" }) |name| {
        if (args.get(name)) |value| {
            if (value == .null) {
                const current = fieldOf(task, name).*;
                dirty = dirty or current != null;
                todo_store.clearString(fieldOf(task, name));
            } else if (value == .string) {
                const current = fieldOf(task, name).*;
                dirty = dirty or current == null or !std.mem.eql(u8, current.?, value.string);
                todo_store.setString(fieldOf(task, name), value.string) catch return error.OutOfMemory;
            }
            changed = true;
        }
    }
    if (args.get("parent")) |value| {
        if (value == .null) {
            dirty = dirty or task.parent != null;
            task.parent = null;
        } else {
            const parent_id = optionalId(args, "parent") catch return try fail(out, "parent must be a task id", .{});
            if (parent_id) |parent| if (todo_store.find(parent) == null) return try fail(out, "parent: #{d} not found", .{parent});
            dirty = dirty or task.parent != parent_id;
            task.parent = parent_id;
        }
        changed = true;
    }

    var status_changed = false;
    if (string(args, "status")) |text| {
        const target = std.meta.stringToEnum(Status, text) orelse
            return try fail(out, "status must be pending, in_progress, completed or deleted", .{});
        dirty = dirty or target != task.status;
        if (target != task.status and !allowedTransition(task.status, target)) {
            return try fail(out, "illegal transition {s} -> {s}", .{ task.status.text(), target.text() });
        }
        status_changed = target != task.status;
        task.status = target;
        // Supplying a field is a mutable field, even when it names the status
        // the task already has: that call is a no-op, not a malformed one.
        changed = true;
    }

    if (args.get("add_blocked_by") != null) {
        const add = idList(args, "add_blocked_by") catch return try fail(out, "add_blocked_by must be an array of ids", .{});
        const outcome = try mergeDependencies(out, task, add);
        if (outcome.refusal) |refusal| return refusal;
        dirty = dirty or outcome.grew;
        changed = true;
    }
    if (args.get("remove_blocked_by") != null) {
        const remove = idList(args, "remove_blocked_by") catch return try fail(out, "remove_blocked_by must be an array of ids", .{});
        const before = task.blocked_by.len;
        removeDependencies(task, remove);
        dirty = dirty or task.blocked_by.len != before;
        changed = true;
    }

    if (!changed) {
        return try fail(out, "update requires at least one mutable field: subject, description, active_form, status, owner, parent, add_blocked_by or remove_blocked_by", .{});
    }
    if (!dirty) {
        // The same values again: say so instead of a fresh "Updated", so a
        // model that re-issues an update learns it was a no-op.
        todo_store.rebuildDisplayLocked();
        try write(out, "No change: #{d} already matches the requested values (status: {s})\n", .{ task.id, task.status.text() });
        return null;
    }
    todo_store.bumpRevision();
    todo_store.rebuildDisplayLocked();
    if (status_changed) {
        try write(out, "Updated #{d} ({s})\n", .{ task.id, task.status.text() });
    } else {
        try write(out, "Updated #{d}\n", .{task.id});
    }
    return null;
}

fn fieldOf(task: *Task, name: []const u8) *?[]u8 {
    if (std.mem.eql(u8, name, "description")) return &task.description;
    if (std.mem.eql(u8, name, "active_form")) return &task.active_form;
    return &task.owner;
}

fn allowedTransition(from: Status, to: Status) bool {
    return switch (from) {
        .pending => to == .in_progress or to == .completed or to == .deleted,
        .in_progress => to == .pending or to == .completed or to == .deleted,
        .completed => to == .deleted,
        .deleted => false,
    };
}

fn mergeDependencies(
    out: *std.Io.Writer.Allocating,
    task: *Task,
    add: []const u32,
) tool_dispatch.DispatchError!MergeOutcome {
    var outcome: MergeOutcome = .{};
    for (add) |dependency| {
        if (dependency == task.id) return .{ .refusal = try fail(out, "cannot block #{d} on itself", .{task.id}) };
        const found = todo_store.find(dependency) orelse return .{ .refusal = try fail(out, "add_blocked_by: #{d} not found", .{dependency}) };
        if (found.status == .deleted) return .{ .refusal = try fail(out, "add_blocked_by: #{d} is deleted", .{dependency}) };
        if (std.mem.indexOfScalar(u32, task.blocked_by, dependency) != null) continue;
        var wider = todo_store.alloc().alloc(u32, task.blocked_by.len + 1) catch return error.OutOfMemory;
        @memcpy(wider[0..task.blocked_by.len], task.blocked_by);
        wider[task.blocked_by.len] = dependency;
        const previous = task.blocked_by;
        task.blocked_by = wider;
        if (closesCycle(task.id)) {
            task.blocked_by = previous;
            todo_store.alloc().free(wider);
            return .{ .refusal = try fail(out, "add_blocked_by would create a cycle in the blockedBy graph", .{}) };
        }
        if (previous.len > 0) todo_store.alloc().free(previous);
        outcome.grew = true;
    }
    return outcome;
}

const MergeOutcome = struct {
    refusal: ?tool_dispatch.ToolResult = null,
    grew: bool = false,
};

fn removeDependencies(task: *Task, remove: []const u32) void {
    var kept: usize = 0;
    for (task.blocked_by) |dependency| {
        if (std.mem.indexOfScalar(u32, remove, dependency) != null) continue;
        task.blocked_by[kept] = dependency;
        kept += 1;
    }
    task.blocked_by = task.blocked_by[0..kept];
}

/// True when `start` already reaches the task at `id` by following blocked_by.
fn closesCycle(start: u32) bool {
    return reaches(start, start, 0);
}

fn reaches(id: u32, target: u32, depth: usize) bool {
    if (depth > 64) return true;
    const task = todo_store.find(id) orelse return false;
    for (task.blocked_by) |dependency| {
        if (dependency == target) return true;
        if (reaches(dependency, target, depth + 1)) return true;
    }
    return false;
}

fn listAction(out: *std.Io.Writer.Allocating, args: std.json.ObjectMap) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const filter = if (string(args, "status")) |text| std.meta.stringToEnum(Status, text) else null;
    const include_deleted = boolean(args, "include_deleted") orelse false;
    var shown: usize = 0;
    for (todo_store.list().items) |task| {
        if (task.status == .deleted and !include_deleted) continue;
        if (filter) |want| if (task.status != want) continue;
        try writeTask(out, task);
        shown += 1;
    }
    if (shown == 0) try write(out, "No tasks\n", .{});
    return null;
}

fn getAction(out: *std.Io.Writer.Allocating, args: std.json.ObjectMap) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const id = (optionalId(args, "id") catch null) orelse return try fail(out, "id required for get", .{});
    const task = todo_store.find(id) orelse return try fail(out, "#{d} not found", .{id});
    try writeTask(out, task.*);
    var blocked: usize = 0;
    for (todo_store.list().items) |other| {
        if (std.mem.indexOfScalar(u32, other.blocked_by, id) == null) continue;
        try write(out, "  blocks: #{d}\n", .{other.id});
        blocked += 1;
    }
    if (blocked == 0) try write(out, "  blocks: none\n", .{});
    return null;
}

fn deleteAction(out: *std.Io.Writer.Allocating, args: std.json.ObjectMap) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const id = (optionalId(args, "id") catch null) orelse return try fail(out, "id required for delete", .{});
    const task = todo_store.find(id) orelse return try fail(out, "#{d} not found", .{id});
    if (task.status == .deleted) return try fail(out, "#{d} is already deleted", .{id});
    task.status = .deleted;
    todo_store.bumpRevision();
    todo_store.rebuildDisplayLocked();
    try write(out, "Deleted #{d}: {s}\n", .{ task.id, task.subject });
    return null;
}

fn clearAction(out: *std.Io.Writer.Allocating) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const count = todo_store.list().items.len;
    for (todo_store.list().items) |*task| todo_store.freeTask(task);
    todo_store.list().clearRetainingCapacity();
    todo_store.resetCounter();
    todo_store.bumpRevision();
    todo_store.rebuildDisplayLocked();
    try write(out, "Cleared {d} tasks\n", .{count});
    return null;
}

fn writeTask(out: *std.Io.Writer.Allocating, task: Task) tool_dispatch.DispatchError!void {
    try write(out, "[{s}] #{d} {s}", .{ task.status.text(), task.id, task.subject });
    if (task.status == .in_progress) if (task.active_form) |label| try write(out, " ({s})", .{label});
    if (task.parent) |parent| try write(out, " ^#{d}", .{parent});
    if (task.blocked_by.len > 0) {
        try write(out, " blocked_by:", .{});
        for (task.blocked_by) |dependency| try write(out, " #{d}", .{dependency});
    }
    try write(out, "\n", .{});
}

fn string(args: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = args.get(name) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn boolean(args: std.json.ObjectMap, name: []const u8) ?bool {
    const value = args.get(name) orelse return null;
    if (value != .bool) return null;
    return value.bool;
}

fn optionalId(args: std.json.ObjectMap, name: []const u8) !?u32 {
    const value = args.get(name) orelse return null;
    if (value != .integer) return error.InvalidId;
    if (value.integer < 0 or value.integer > std.math.maxInt(u32)) return error.InvalidId;
    return @intCast(value.integer);
}

var id_scratch: [64]u32 = undefined;

/// At most 64 ids, which the caller copies before the next call. Dependencies
/// beyond that count are refused rather than truncated.
fn idList(args: std.json.ObjectMap, name: []const u8) ![]const u32 {
    const value = args.get(name) orelse return &.{};
    if (value != .array) return error.InvalidIds;
    if (value.array.items.len > id_scratch.len) return error.InvalidIds;
    for (value.array.items, 0..) |entry, index| {
        if (entry != .integer) return error.InvalidIds;
        if (entry.integer < 0 or entry.integer > std.math.maxInt(u32)) return error.InvalidIds;
        id_scratch[index] = @intCast(entry.integer);
    }
    return id_scratch[0..value.array.items.len];
}
