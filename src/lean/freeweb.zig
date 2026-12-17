//! web_search through the local freeweb CLI, so the tool needs no gateway
//! backend and no API key.

const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const process_group = @import("../core/shared/process_group.zig");
const search_args = @import("../tools/web/search_args.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");

/// The command's own usage line, which is also the tool's description.
pub const help = "freeweb <query> [--engine=exa,keenable,anysearch,duckduckgo,startpage] [--limit=N] [--recency=day|week|month|year] [--json]";

const max_stdout_bytes = 1 << 20;
const max_stderr_bytes = 64 * 1024;

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(search_args.Input);
    const result = process_group.run(ctx.allocator, io_mod.getIo(), .{
        .argv = &.{ "freeweb", input.query, "--json" },
        .stdout_limit = .limited(max_stdout_bytes),
        .stderr_limit = .limited(max_stderr_bytes),
    }) catch |err| {
        return .{ .failure = try ctx.allocator.print("freeweb could not run: {s}", .{@errorName(err)}) };
    };
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            return .{ .failure = try ctx.allocator.print("freeweb exited {d}: {s}", .{ code, std.mem.trim(u8, result.stderr, " \t\r\n") }) };
        },
        else => return .{ .failure = try ctx.allocator.dupe(u8, "freeweb was stopped") },
    }
    return .{ .success = try format(ctx.allocator, result.stdout) };
}

/// The sources as short lines; anything unexpected passes through as printed.
fn format(alloc: std.mem.Allocator, printed: []const u8) std.mem.Allocator.Error![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, printed, .{}) catch return alloc.dupe(u8, printed);
    defer parsed.deinit();
    if (parsed.value != .object) return alloc.dupe(u8, printed);
    const sources = parsed.value.object.get("sources") orelse return alloc.dupe(u8, printed);
    if (sources != .array) return alloc.dupe(u8, printed);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (sources.array.items) |source| {
        if (source != .object) continue;
        try write(&out, "• {s}\n  {s}\n", .{
            text(source.object.get("title")),
            text(source.object.get("url")),
        });
        const snippet = text(source.object.get("snippet"));
        if (snippet.len > 0) try write(&out, "  {s}\n", .{snippet});
    }
    if (out.written().len == 0) {
        out.deinit();
        return alloc.dupe(u8, printed);
    }
    return out.toOwnedSlice();
}

fn text(value: ?std.json.Value) []const u8 {
    const v = value orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

/// The allocating writer's only failure is running out of memory.
fn write(out: *std.Io.Writer.Allocating, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!void {
    out.writer.print(fmt, args) catch return error.OutOfMemory;
}
