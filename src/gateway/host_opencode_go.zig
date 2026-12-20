//! OpenCode Go model requests sent through a host transport, for runtimes
//! such as libfx whose network access belongs to the host. The request,
//! the routing, and the reply parsing are the CLI's own; only the HTTP
//! client differs. The host adds the API key, if any.
const std = @import("std");
const stream_provider = @import("../core/agent/stream_provider.zig");
const opencode_go = @import("opencode_go.zig");
const chat_completions = @import("chat_completions.zig");
const configured_responses = @import("configured_responses.zig");
const anthropic_messages = @import("anthropic_messages_protocol.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const host_stream = @import("host_stream_provider.zig");

const Allocator = std.mem.Allocator;

pub const Context = struct {
    transport: host_stream.Transport,
};

/// The context must outlive every stream started through the provider.
pub fn provider(context: *Context) stream_provider.Provider {
    return .{
        .context = context,
        .stream_fn = stream,
        .build_request_fn = buildRequest,
        .project_replay_fn = opencode_go.projectReplay,
        .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
        .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
        .fixed_efforts_fn = opencode_go.fixedEfforts,
    };
}

/// The fixed catalog only: the host adds the credential, and the table
/// needs no request of its own.
pub const model_catalog_provider = opencode_go.fixed_model_catalog_provider;

fn buildRequest(_: ?*anyopaque, alloc: Allocator, request: stream_provider.RequestData) anyerror![]u8 {
    return chat_completions.build_for(opencode_go.definitionForModel(request.model), alloc, request);
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    if (host_stream.deadlineExpired(request.deadline)) return error.Timeout;
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    // The engine never holds this provider's key; the host adds it.
    if (request.credential.credentialSource() != .host_managed) {
        return stream_provider.failResult(error.ConfiguredProviderCredentialRequired);
    }
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const transport = context.transport;
    const definition = opencode_go.definitionForModel(request.data().model);
    const payload = request.prepared_request_body orelse
        try chat_completions.build_for(definition, alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    const endpoint = try definition.request_url(alloc);
    defer alloc.free(endpoint);
    const session_id = sessionHeaderValue(request.session_id);
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "accept", .value = "text/event-stream" },
        .{ .name = "x-opencode-session", .value = session_id },
    };

    const opened = try host_stream.openPost(alloc, transport, request, endpoint, &headers, payload);
    defer transport.close(opened.handle);
    if (opened.status != .ok) {
        return host_stream.refusedFailure(alloc, opened, request, try host_stream.readErrorBody(alloc, transport, opened.handle, request));
    }

    var reader: host_stream.HostStreamReader = undefined;
    reader.init(transport, opened.handle, request.cancel_flag, request.deadline, request.cooperative_pulse);
    defer reader.deinit();
    const result = switch (definition.protocol) {
        .@"openai-chat-completions" => chat_completions.consume(alloc, &reader.interface, request, null, &.{}),
        .@"openai-responses" => configured_responses.consume_opencode(alloc, &reader.interface, request, null, &.{}),
        .@"anthropic-messages" => consumeMessages(alloc, &reader.interface, request),
    } catch |err| switch (err) {
        error.ReadFailed => return host_stream.readFailure(&reader, request.cancel_flag),
        else => return err,
    };
    switch (result) {
        .completed => |completed| host_stream.signalConsumed(transport, opened.handle, request, completed.completion),
        else => {},
    }
    return result;
}

fn consumeMessages(alloc: Allocator, reader: *std.Io.Reader, request: stream_provider.ModelRequest) !stream_provider.Result {
    var limits: anthropic_messages.Limits = .{};
    if (request.content_capture_limit) |limit| limits.content_bytes = @min(limit, limits.content_bytes);
    return anthropic_messages.consume_stream(alloc, reader, request.data(), limits, request.events, request.cancel_flag, null);
}

/// OpenCode Go requires the session header; side requests hold no session
/// id and send a fixed one, as the CLI transport does.
fn sessionHeaderValue(session_id: ?[]const u8) []const u8 {
    const fallback = "fx-opencode-go";
    const value = session_id orelse return fallback;
    if (value.len == 0) return fallback;
    for (value) |byte| {
        if (byte <= 0x20 or byte >= 0x7f) return fallback;
    }
    return value;
}

const FakeTransport = @import("host_transport_testing.zig").FakeTransport;

const chat_reply_sse =
    "data: {\"id\":\"chat-1\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"libfx on opencode-go\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

test "host opencode-go posts the CLI's chat request to the Go endpoint without credentials" {
    const alloc = std.testing.allocator;
    var fake = FakeTransport{ .model = "kimi-k3.1-pro", .responses = &.{.{ .status = 200, .body = chat_reply_sse }} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var result = try provider(&context).stream(alloc, fake.request(.host_managed));
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/openai/v1/chat/completions", fake.urls[0]);
    try std.testing.expect(std.mem.find(u8, fake.headers[0], "\"x-opencode-session\"") != null);
    try std.testing.expectEqualStrings("libfx on opencode-go", result.completed.completion.content.?);
    try std.testing.expectEqual(@as(usize, 1), fake.consumed);
    try std.testing.expectEqual(fake.calls, fake.closed);
}

test "host opencode-go routes anthropic models to the messages endpoint" {
    const alloc = std.testing.allocator;
    var fake = FakeTransport{ .model = "claude-haiku-5-5", .responses = &.{.{ .status = 200, .body = anthropic_reply_sse }} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var result = try provider(&context).stream(alloc, fake.request(.host_managed));
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/anthropic/messages", fake.urls[0]);
    try std.testing.expectEqualStrings("Ok.", result.completed.completion.content.?);
}

const anthropic_reply_sse =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-haiku-5-5\",\"content\":[],\"usage\":{\"input_tokens\":8,\"output_tokens\":0}}}\n\n" ++
    "event: content_block_start\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Ok\"}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\".\"}}\n\n" ++
    "event: content_block_stop\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":1,\"output_tokens\":3}}\n\n" ++
    "event: message_stop\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";
