//! A task list for multi-step work: create, list, get, update, delete, clear.
//!
//! The list belongs to the fx process, so it survives turns and compaction but
//! not a restart. State uses the page allocator because no request allocator
//! outlives a call.

const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");

const Allocator = std.mem.Allocator;

pub const description =
    "Task list for multi-step work. action is required: create, list, get, update, delete, clear. " ++
    "create needs subject; update, get and delete need id. Mark a step in_progress before starting it and completed as soon as it is done.";

const schema = model_tool_schema.ObjectSchema.pack(.{
    .properties = &.{
        .{ .name = "action", .json_type = .string, .shape = &.{ .enum_values = &.{ "create", "list", "get", "update", "delete", "clear" } } },
        .{ .name = "id", .json_type = .integer },
        .{ .name = "subject", .json_type = .string },
        .{ .name = "status", .json_type = .string, .shape = &.{ .enum_values = &.{ "pending", "in_progress", "completed" } } },
    },
    .required = &.{"action"},
});

pub fn spec() tool_dispatch.Tool {
    return .{
        .name = "todo",
        .description = description,
        .model_schema = .{ .name = "todo", .description = description, .input_schema = schema },
        .executor_kind = .host,
        .activity_kind = .read,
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
    return true;
}

fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

const Status = enum {
    pending,
    in_progress,
    completed,

    fn mark(self: Status) []const u8 {
        return switch (self) {
            .pending => " ",
            .in_progress => "~",
            .completed => "x",
        };
    }
};

const Task = struct {
    id: u32,
    subject: []u8,
    status: Status = .pending,
};

const state_alloc = std.heap.page_allocator;
var state_mutex: std.Io.Mutex = .init;
var tasks: std.ArrayListUnmanaged(Task) = .empty;
var next_id: u32 = 1;

fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, input.args_json, .{}) catch {
        return .{ .failure = try ctx.allocator.dupe(u8, "todo arguments must be valid JSON") };
    };
    if (parsed != .object) {
        return .{ .failure = try ctx.allocator.dupe(u8, "todo arguments must be an object") };
    }
    const args = parsed.object;
    const action = field(args, "action") orelse {
        return .{ .failure = try ctx.allocator.dupe(u8, "todo needs action: create, list, get, update, delete or clear") };
    };

    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer out.deinit();

    const io = io_mod.getIo();
    state_mutex.lockUncancelable(io);
    defer state_mutex.unlock(io);

    if (std.mem.eql(u8, action, "create")) {
        const subject = field(args, "subject") orelse return fail(&out, "create needs subject");
        const owned = try state_alloc.dupe(u8, subject);
        const id = next_id;
        next_id += 1;
        try tasks.append(state_alloc, .{ .id = id, .subject = owned });
        try writeTask(&out, tasks.items[tasks.items.len - 1]);
    } else if (std.mem.eql(u8, action, "list")) {
        if (tasks.items.len == 0) {
            try write(&out, "no tasks\n", .{});
        } else {
            for (tasks.items) |task| try writeTask(&out, task);
        }
    } else if (std.mem.eql(u8, action, "get")) {
        const id = fieldId(args) orelse return fail(&out, "get needs id");
        const task = find(id) orelse return fail(&out, "no task with that id");
        try writeTask(&out, task.*);
    } else if (std.mem.eql(u8, action, "update")) {
        const id = fieldId(args) orelse return fail(&out, "update needs id");
        const task = find(id) orelse return fail(&out, "no task with that id");
        if (field(args, "subject")) |subject| {
            state_alloc.free(task.subject);
            task.subject = try state_alloc.dupe(u8, subject);
        }
        if (field(args, "status")) |text| {
            task.status = std.meta.stringToEnum(Status, text) orelse
                return fail(&out, "status must be pending, in_progress or completed");
        }
        try writeTask(&out, task.*);
    } else if (std.mem.eql(u8, action, "delete")) {
        const id = fieldId(args) orelse return fail(&out, "delete needs id");
        var index: usize = 0;
        while (index < tasks.items.len) : (index += 1) {
            if (tasks.items[index].id != id) continue;
            state_alloc.free(tasks.items[index].subject);
            var move = index;
            while (move + 1 < tasks.items.len) : (move += 1) tasks.items[move] = tasks.items[move + 1];
            tasks.items.len -= 1;
            try write(&out, "deleted #{d}\n", .{id});
            return .{ .success = try out.toOwnedSlice() };
        }
        return fail(&out, "no task with that id");
    } else if (std.mem.eql(u8, action, "clear")) {
        for (tasks.items) |task| state_alloc.free(task.subject);
        tasks.items.len = 0;
        try write(&out, "cleared\n", .{});
    } else {
        return fail(&out, "unknown action");
    }
    return .{ .success = try out.toOwnedSlice() };
}

fn fail(out: *std.Io.Writer.Allocating, message: []const u8) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    try write(out, "{s}", .{message});
    return .{ .failure = try out.toOwnedSlice() };
}

/// The allocating writer's only failure is running out of memory.
fn write(out: *std.Io.Writer.Allocating, comptime fmt: []const u8, args: anytype) tool_dispatch.DispatchError!void {
    out.writer.print(fmt, args) catch return error.OutOfMemory;
}

fn writeTask(out: *std.Io.Writer.Allocating, task: Task) tool_dispatch.DispatchError!void {
    try write(out, "{d}. [{s}] {s}\n", .{ task.id, task.status.mark(), task.subject });
}

fn find(id: u32) ?*Task {
    for (tasks.items) |*task| {
        if (task.id == id) return task;
    }
    return null;
}

fn field(args: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = args.get(name) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn fieldId(args: std.json.ObjectMap) ?u32 {
    const value = args.get("id") orelse return null;
    if (value != .integer) return null;
    if (value.integer < 0 or value.integer > std.math.maxInt(u32)) return null;
    return @intCast(value.integer);
}
