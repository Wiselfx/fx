//! LEAN: the fork's tool set.
//!
//! Upstream files reference this module at one seam only: the registry in
//! `src/builtins/tools.zig`, behind the `lean` build option. Everything here is
//! new files, so a rebase onto upstream/main rarely has to resolve anything.
//!
//! The set is shell, ask_user_question, web_search (freeweb), web_fetch, and todo.
//! Each keeps upstream's executor, permission, and call code and replaces only
//! what the model reads: the description and the input schema.

const std = @import("std");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const freeweb = @import("freeweb.zig");
const todo = @import("todo.zig");

const Tool = tool_dispatch.Tool;
const ObjectSchema = model_tool_schema.ObjectSchema;

pub const count = 5;

const shell_description = "Run bash in the workspace. One call is one command; its output comes back.";
const question_description = "Ask the user one multiple-choice question when a decision blocks you.";
const fetch_description = "Read a URL.";

const shell_schema = ObjectSchema.pack(.{
    .properties = &.{
        .{ .name = "command", .json_type = .string },
        .{ .name = "cwd", .json_type = .string },
        .{ .name = "yield_time_ms", .json_type = .integer },
    },
    .required = &.{"command"},
});

const ask_option_schema = model_tool_schema.ObjectSchemaSpec{
    .properties = &.{
        .{ .name = "label", .json_type = .string },
    },
    .required = &.{"label"},
};

const ask_question_schema = model_tool_schema.ObjectSchemaSpec{
    .properties = &.{
        .{ .name = "question", .json_type = .string },
        .{ .name = "options", .json_type = .array, .shape = &.{ .array_objects = &ask_option_schema } },
    },
    .required = &.{ "question", "options" },
};

const ask_schema = ObjectSchema.pack(.{
    .properties = &.{
        .{ .name = "questions", .json_type = .array, .shape = &.{ .array_objects = &ask_question_schema } },
    },
    .required = &.{"questions"},
});

const fetch_schema = ObjectSchema.pack(.{
    .properties = &.{
        .{ .name = "url", .json_type = .string },
    },
    .required = &.{"url"},
});

const search_schema = ObjectSchema.pack(.{
    .properties = &.{
        .{ .name = "query", .json_type = .string },
    },
    .required = &.{"query"},
});

/// The lean tool set, in the order it is offered.
pub fn assemble(comptime base: []const Tool) [count]Tool {
    return .{
        respec(base, "shell", shell_description, shell_schema),
        respec(base, "ask_user_question", question_description, ask_schema),
        respec(base, "web_fetch", fetch_description, fetch_schema),
        webSearch(base),
        todo.spec(),
    };
}

fn baseTool(comptime base: []const Tool, comptime name: []const u8) Tool {
    for (base) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    @compileError("LEAN: no built-in tool named " ++ name);
}

fn respec(comptime base: []const Tool, comptime name: []const u8, description: []const u8, schema: ObjectSchema) Tool {
    var spec = baseTool(base, name);
    spec.description = description;
    spec.model_schema = .{ .name = name, .description = description, .input_schema = schema };
    return spec;
}

fn webSearch(comptime base: []const Tool) Tool {
    var spec = respec(base, "web_search", freeweb.help, search_schema);
    // freeweb runs here, as an ordinary tool, instead of at the provider.
    spec.provider_executed = false;
    spec.write_provider_advertisement_fn = null;
    spec.executor_kind = .host;
    spec.call = freeweb.call;
    return spec;
}
