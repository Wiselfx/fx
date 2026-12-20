const std = @import("std");
const Allocator = std.mem.Allocator;
const definitions = @import("../core/config/configured_provider.zig");
const streams = @import("../core/agent/stream_provider.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const catalog = @import("../core/gateway/model_catalog.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const classifier = @import("../core/permissions/auto_classifier.zig");
const chat_completions = @import("chat_completions.zig");
const anthropic_messages = @import("anthropic_messages_protocol.zig");
const responses_protocol = @import("responses_protocol.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const types = @import("../core/shared/types.zig");

pub const default_model = "kimi-k3.1-pro";
pub const title_model = "deepseek-v4.1-flash-fast";
pub const env_key = "OPENCODE_API_KEY";

const Proto = enum { chat, responses, anthropic };

const Model = struct {
    id: []const u8,
    name: []const u8,
    proto: Proto,
    context_window: u32,
    max_tokens: u32,
    vision: bool,
    reasoning: bool,
    efforts: []const definitions.EffortLevel,
};

/// Snapshot of Pi's `opencode-go` catalog (models-store.json), limited to the
/// protocols fx's configured transport speaks: OpenCode Go routes each model
/// to its own endpoint family under `inference/go/`. Its Google and decision
/// (System One) models have no fx protocol yet and are left out.
const beam_contributor_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"low\"" }} } },
    .{ .name = "medium", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"medium\"" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"high\"" }} } },
    .{ .name = "xhigh", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"xhigh\"" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"max\"" }} } },
};

const claude_haiku_5_5_efforts = [_]definitions.EffortLevel{
    .{ .name = "xhigh", .fields = .{ .fields = &.{ .{ .key = "thinking", .value_json = "{\"type\":\"adaptive\"}" }, .{ .key = "output_config", .value_json = "{\"effort\":\"xhigh\"}" } } } },
    .{ .name = "max", .fields = .{ .fields = &.{ .{ .key = "thinking", .value_json = "{\"type\":\"adaptive\"}" }, .{ .key = "output_config", .value_json = "{\"effort\":\"max\"}" } } } },
};

const deepseek_v4_pro_efforts = [_]definitions.EffortLevel{
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\"}" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\"}" }} } },
};

const deepseek_v4_1_flash_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\"}" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\"}" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\"}" }} } },
};

const deepseek_v4_1_flash_fast_efforts = [_]definitions.EffortLevel{
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\"}" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\"}" }} } },
};

const glm_5_3_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"low\"" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"high\"" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"max\"" }} } },
};

const glm_5_3_flash_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"low\"" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"high\"" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"max\"" }} } },
};

const glm_5_4_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"low\"" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"high\"" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"max\"" }} } },
};

const gpt_5_6_luna_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"low\"}" }} } },
    .{ .name = "medium", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"medium\"}" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"high\"}" }} } },
    .{ .name = "xhigh", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"xhigh\"}" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"max\"}" }} } },
};

const gpt_6_luna_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"low\"}" }} } },
    .{ .name = "medium", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"medium\"}" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"high\"}" }} } },
    .{ .name = "xhigh", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"xhigh\"}" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"max\"}" }} } },
};

const grok_4_7_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"low\"}" }} } },
    .{ .name = "medium", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"medium\"}" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"high\"}" }} } },
    .{ .name = "xhigh", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"xhigh\"}" }} } },
};

const hy4_efforts = [_]definitions.EffortLevel{
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"high\"" }} } },
};

const hy4_flash_efforts = [_]definitions.EffortLevel{
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"high\"" }} } },
};

const kimi_k3_efforts = [_]definitions.EffortLevel{
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"max\"" }} } },
};

const kimi_k3_1_pro_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"low\"" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"high\"" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"max\"" }} } },
};

const minimax_m3_1_flash_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"low\"" }} } },
    .{ .name = "medium", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"medium\"" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"high\"" }} } },
    .{ .name = "xhigh", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"xhigh\"" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"max\"" }} } },
};

const muse_ember_1_1_efforts = [_]definitions.EffortLevel{
    .{ .name = "minimal", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"minimal\"}" }} } },
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"low\"}" }} } },
    .{ .name = "medium", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"medium\"}" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"high\"}" }} } },
    .{ .name = "xhigh", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"xhigh\"}" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"max\"}" }} } },
};

const step_5_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"low\"" }} } },
    .{ .name = "medium", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"medium\"" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"high\"" }} } },
    .{ .name = "xhigh", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"xhigh\"" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning_effort", .value_json = "\"max\"" }} } },
};

const subq_savant_1_4_free_efforts = [_]definitions.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"low\"}" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"high\"}" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "reasoning", .value_json = "{\"effort\": \"max\"}" }} } },
};

const models = [_]Model{
    .{ .id = "beam-contributor", .name = "Beam Contributor", .proto = .chat, .context_window = 1048576, .max_tokens = 131072, .vision = false, .reasoning = true, .efforts = &beam_contributor_efforts },
    .{ .id = "claude-haiku-5-5", .name = "Claude Haiku 5.5", .proto = .anthropic, .context_window = 1000000, .max_tokens = 128000, .vision = true, .reasoning = true, .efforts = &claude_haiku_5_5_efforts },
    .{ .id = "deepseek-v4-pro", .name = "DeepSeek V4 Pro", .proto = .chat, .context_window = 1000000, .max_tokens = 384000, .vision = false, .reasoning = true, .efforts = &deepseek_v4_pro_efforts },
    .{ .id = "deepseek-v4.1-flash", .name = "DeepSeek V4.1 Flash 1214", .proto = .chat, .context_window = 1000000, .max_tokens = 384000, .vision = true, .reasoning = true, .efforts = &deepseek_v4_1_flash_efforts },
    .{ .id = "deepseek-v4.1-flash-fast", .name = "DeepSeek V4.1 Flash 1214 Fast", .proto = .chat, .context_window = 1000000, .max_tokens = 384000, .vision = true, .reasoning = true, .efforts = &deepseek_v4_1_flash_fast_efforts },
    .{ .id = "glm-5.3", .name = "GLM-5.3", .proto = .chat, .context_window = 1000000, .max_tokens = 131072, .vision = false, .reasoning = true, .efforts = &glm_5_3_efforts },
    .{ .id = "glm-5.3-flash", .name = "GLM-5.3-Flash", .proto = .chat, .context_window = 1000000, .max_tokens = 131072, .vision = true, .reasoning = true, .efforts = &glm_5_3_flash_efforts },
    .{ .id = "glm-5.4", .name = "GLM-5.4", .proto = .chat, .context_window = 1000000, .max_tokens = 131072, .vision = true, .reasoning = true, .efforts = &glm_5_4_efforts },
    .{ .id = "gpt-5.6-luna", .name = "GPT-5.6 Luna", .proto = .responses, .context_window = 1050000, .max_tokens = 128000, .vision = true, .reasoning = true, .efforts = &gpt_5_6_luna_efforts },
    .{ .id = "gpt-6-luna", .name = "GPT-6 Luna", .proto = .responses, .context_window = 1050000, .max_tokens = 128000, .vision = true, .reasoning = true, .efforts = &gpt_6_luna_efforts },
    .{ .id = "grok-4.7", .name = "Grok 4.7", .proto = .responses, .context_window = 500000, .max_tokens = 500000, .vision = true, .reasoning = true, .efforts = &grok_4_7_efforts },
    .{ .id = "hy4", .name = "Hy4", .proto = .chat, .context_window = 1048576, .max_tokens = 65536, .vision = true, .reasoning = true, .efforts = &hy4_efforts },
    .{ .id = "hy4-flash", .name = "Hy4 flash", .proto = .chat, .context_window = 1048576, .max_tokens = 65536, .vision = true, .reasoning = true, .efforts = &hy4_flash_efforts },
    .{ .id = "iceman-contributor-free", .name = "Iceman Contributor Free", .proto = .chat, .context_window = 1048576, .max_tokens = 131072, .vision = false, .reasoning = true, .efforts = &.{} },
    .{ .id = "kimi-k3", .name = "Kimi K3", .proto = .chat, .context_window = 1048576, .max_tokens = 1048576, .vision = true, .reasoning = true, .efforts = &kimi_k3_efforts },
    .{ .id = "kimi-k3.1-pro", .name = "Kimi K3.1 Pro", .proto = .chat, .context_window = 1048576, .max_tokens = 1048576, .vision = true, .reasoning = true, .efforts = &kimi_k3_1_pro_efforts },
    .{ .id = "longcat-2.5", .name = "LongCat-2.5", .proto = .chat, .context_window = 1000000, .max_tokens = 262144, .vision = true, .reasoning = true, .efforts = &.{} },
    .{ .id = "mimo-v2.6-flash", .name = "MiMo-V2.6-Flash", .proto = .chat, .context_window = 1048576, .max_tokens = 131072, .vision = true, .reasoning = true, .efforts = &.{} },
    .{ .id = "mimo-v2.6-pro", .name = "MiMo-V2.6-Pro", .proto = .chat, .context_window = 1048576, .max_tokens = 131072, .vision = true, .reasoning = true, .efforts = &.{} },
    .{ .id = "minimax-m3", .name = "MiniMax-M3", .proto = .anthropic, .context_window = 1000000, .max_tokens = 131072, .vision = true, .reasoning = true, .efforts = &.{} },
    .{ .id = "minimax-m3.1-flash", .name = "MiniMax M3.1 Flash", .proto = .chat, .context_window = 1000000, .max_tokens = 524288, .vision = true, .reasoning = true, .efforts = &minimax_m3_1_flash_efforts },
    .{ .id = "minimax-m4", .name = "MiniMax M4", .proto = .anthropic, .context_window = 1000000, .max_tokens = 262144, .vision = true, .reasoning = true, .efforts = &.{} },
    .{ .id = "muse-ember-1.1", .name = "Muse Ember 1.1", .proto = .responses, .context_window = 1048576, .max_tokens = 270000, .vision = true, .reasoning = true, .efforts = &muse_ember_1_1_efforts },
    .{ .id = "qwen3.7-plus", .name = "Qwen3.7 Plus", .proto = .anthropic, .context_window = 1000000, .max_tokens = 65536, .vision = true, .reasoning = true, .efforts = &.{} },
    .{ .id = "qwen3.8-flash", .name = "Qwen3.8 Flash", .proto = .anthropic, .context_window = 1000000, .max_tokens = 131072, .vision = true, .reasoning = true, .efforts = &.{} },
    .{ .id = "qwen3.8-max", .name = "Qwen3.8 Max", .proto = .anthropic, .context_window = 1000000, .max_tokens = 131072, .vision = true, .reasoning = true, .efforts = &.{} },
    .{ .id = "qwen4-max", .name = "Qwen4 Max", .proto = .anthropic, .context_window = 1000000, .max_tokens = 262144, .vision = true, .reasoning = true, .efforts = &.{} },
    .{ .id = "step-5", .name = "Step 5", .proto = .chat, .context_window = 1000000, .max_tokens = 65536, .vision = true, .reasoning = true, .efforts = &step_5_efforts },
    .{ .id = "subq-savant-1.4-free", .name = "SubQ Savant 1.4 Free", .proto = .responses, .context_window = 4194304, .max_tokens = 4194304, .vision = true, .reasoning = true, .efforts = &subq_savant_1_4_free_efforts },
};

fn findModel(id: []const u8) ?*const Model {
    for (&models) |*model| {
        if (std.mem.eql(u8, model.id, id)) return model;
    }
    return null;
}

fn definitionFor(proto: Proto) *const definitions.Definition {
    return switch (proto) {
        .chat => &chat_definition,
        .responses => &responses_definition,
        .anthropic => &anthropic_definition,
    };
}

pub fn definitionForModel(id: []const u8) *const definitions.Definition {
    const model = findModel(id) orelse return &chat_definition;
    return definitionFor(model.proto);
}

const chat_definition: definitions.Definition = .{
    .id = "opencode-go",
    .protocol = .@"openai-chat-completions",
    .base_url = "https://opencode.ai/inference/go/openai/v1",
    .auth = .{ .bearer = env_key },
    .reviewer_model = title_model,
    .title_model = title_model,
    .model_metadata = &.{
        .{ .id = "beam-contributor", .reasoning_efforts = &beam_contributor_efforts },
        .{ .id = "deepseek-v4-pro", .reasoning_efforts = &deepseek_v4_pro_efforts },
        .{ .id = "deepseek-v4.1-flash", .reasoning_efforts = &deepseek_v4_1_flash_efforts },
        .{ .id = "deepseek-v4.1-flash-fast", .reasoning_efforts = &deepseek_v4_1_flash_fast_efforts },
        .{ .id = "glm-5.3", .reasoning_efforts = &glm_5_3_efforts },
        .{ .id = "glm-5.3-flash", .reasoning_efforts = &glm_5_3_flash_efforts },
        .{ .id = "glm-5.4", .reasoning_efforts = &glm_5_4_efforts },
        .{ .id = "hy4", .reasoning_efforts = &hy4_efforts },
        .{ .id = "hy4-flash", .reasoning_efforts = &hy4_flash_efforts },
        .{ .id = "kimi-k3", .reasoning_efforts = &kimi_k3_efforts },
        .{ .id = "kimi-k3.1-pro", .reasoning_efforts = &kimi_k3_1_pro_efforts },
        .{ .id = "minimax-m3.1-flash", .reasoning_efforts = &minimax_m3_1_flash_efforts },
        .{ .id = "step-5", .reasoning_efforts = &step_5_efforts },
    },
};

const responses_definition: definitions.Definition = .{
    .id = "opencode-go",
    .protocol = .@"openai-responses",
    .base_url = "https://opencode.ai/inference/go/openai/v1",
    .auth = .{ .bearer = env_key },
    .reviewer_model = title_model,
    .title_model = title_model,
    .model_metadata = &.{
        .{ .id = "gpt-5.6-luna", .reasoning_efforts = &gpt_5_6_luna_efforts },
        .{ .id = "gpt-6-luna", .reasoning_efforts = &gpt_6_luna_efforts },
        .{ .id = "grok-4.7", .reasoning_efforts = &grok_4_7_efforts },
        .{ .id = "muse-ember-1.1", .reasoning_efforts = &muse_ember_1_1_efforts },
        .{ .id = "subq-savant-1.4-free", .reasoning_efforts = &subq_savant_1_4_free_efforts },
    },
};

const anthropic_definition: definitions.Definition = .{
    .id = "opencode-go",
    .protocol = .@"anthropic-messages",
    .base_url = "https://opencode.ai/inference/go/anthropic/v1",
    .auth = .{ .bearer = env_key },
    .reviewer_model = title_model,
    .title_model = title_model,
    .model_metadata = &.{
        .{ .id = "claude-haiku-5-5", .reasoning_efforts = &claude_haiku_5_5_efforts },
    },
};

fn stream(raw: ?*anyopaque, alloc: Allocator, request: streams.ModelRequest) !streams.Result {
    _ = raw;
    const adapter = chat_completions.bundle(definitionForModel(request.data().model)).agent_stream.?;
    return adapter.stream_fn(adapter.context, alloc, request);
}

fn build(raw: ?*anyopaque, alloc: Allocator, request: streams.RequestData) ![]u8 {
    _ = raw;
    return chat_completions.build_for(definitionForModel(request.model), alloc, request);
}

/// Replay parts are protocol-shaped and carry the model that made them, so
/// the projection follows that model's route.
pub fn projectReplay(alloc: Allocator, replay: ?types.ProviderReplay, calls: []const types.ToolCall, text: bool, reasoning: bool) !?types.ProviderReplay {
    const known = replay orelse return null;
    const model = findModel(known.source.model) orelse return chat_completions.project_replay(alloc, replay, calls, text, reasoning);
    return switch (model.proto) {
        .chat => chat_completions.project_replay(alloc, replay, calls, text, reasoning),
        .responses => responses_protocol.selectReplayParts(alloc, replay, calls, text, reasoning),
        .anthropic => anthropic_messages.project_replay(alloc, replay, calls, text, reasoning),
    };
}

pub fn fixedEfforts(_: ?*anyopaque, model_id: []const u8) model_capabilities.ReasoningEffortOptions {
    const model = findModel(model_id) orelse return .{};
    var options: model_capabilities.ReasoningEffortOptions = .{};
    for (model.efforts) |level| {
        if (options.len >= options.values.len) break;
        options.values[options.len] = types.ReasoningEffort.parse(level.name) orelse continue;
        options.len += 1;
    }
    return options;
}

pub fn lookupCapabilities(model_id: []const u8) model_capabilities.Capabilities {
    const model = findModel(model_id) orelse return .{};
    return .{
        .supports_reasoning = model.reasoning,
        .reasoning_efforts = fixedEfforts(null, model_id),
        .catalog_listed = true,
        .supports_tool_use = true,
        .supports_vision = model.vision,
        .context_window = model.context_window,
        .max_output_tokens = model.max_tokens,
    };
}

fn review(_: ?*anyopaque, alloc: Allocator, input: classifier.ProviderInput, request: classifier.ReviewRequest) !classifier.ParseOutcome {
    const model_id = if (input.reviewer_model.len > 0) input.reviewer_model else title_model;
    const reviewer = chat_completions.bundle(definitionForModel(model_id)).permission_reviewer.?;
    return reviewer.review_fn(reviewer.context, alloc, input, request);
}

fn catalogEntries(alloc: Allocator) Allocator.Error!std.ArrayList(catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(catalog.ModelCatalogEntry) = .empty;
    errdefer catalog.freeModelCatalog(alloc, &entries);
    try entries.ensureTotalCapacity(alloc, models.len);
    for (models) |model| {
        const id = try alloc.dupe(u8, model.id);
        errdefer alloc.free(id);
        const name = try alloc.dupe(u8, model.name);
        errdefer alloc.free(name);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
        errdefer efforts.deinit(alloc);
        try efforts.ensureTotalCapacity(alloc, model.efforts.len);
        for (model.efforts) |effort| {
            if (types.ReasoningEffort.parse(effort.name)) |level| efforts.appendAssumeCapacity(level);
        }
        entries.appendAssumeCapacity(.{
            .id = id,
            .name = name,
            .model_type = model_type,
            .has_tool_use = true,
            .has_reasoning = model.reasoning,
            .reasoning_efforts = efforts,
            .has_vision = model.vision,
            .context_window = model.context_window,
            .max_tokens = model.max_tokens,
        });
    }
    for (entries.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.id, default_model) and index != 0) {
            std.mem.swap(catalog.ModelCatalogEntry, &entries.items[0], &entries.items[index]);
            break;
        }
    }
    return entries;
}

fn fetchCatalog(_: ?*anyopaque, alloc: Allocator, _: catalog.FetchInput) Allocator.Error!catalog.ProviderResult {
    return .{ .catalog = try catalogEntries(alloc) };
}

/// The fixed table only, for hosts such as libfx that own the network and
/// hold no credential of their own.
pub const fixed_model_catalog_provider: catalog.Provider = .{
    .fetch_fn = fetchCatalog,
    .lookup_capabilities_fn = lookupCapabilitiesAdapter,
    .provider_id = .opencode_go,
    .shows_display_names = true,
};

fn fetchCliCatalog(_: ?*anyopaque, alloc: Allocator, input: gateway_provider.CliModelCatalogInput) gateway_provider.CliModelCatalogResult {
    const access = catalog.AccessMetadata.init(input.access);
    var entries = catalogEntries(alloc) catch return resourceExhausted(access);
    const ids = catalog.projectModelIds(alloc, entries.items) catch {
        catalog.freeModelCatalog(alloc, &entries);
        return resourceExhausted(access);
    };
    return .{ .loaded = .{
        .ids = ids,
        .entries = entries,
        .provenance = .{ .access = access },
        .built_in = true,
    } };
}

fn resourceExhausted(access: catalog.AccessMetadata) gateway_provider.CliModelCatalogResult {
    return .{ .failure = .{
        .access = access,
        .anonymous_fallback_used = false,
        .failure = .{ .category = .resource_exhausted },
    } };
}

pub const bundle_capabilities: provider_set.Bundle.Capabilities = .{};

pub const bundle: provider_set.Bundle = .{
    .title_model = title_model,
    .fallback_model_capabilities_fn = lookupCapabilities,
    .agent_stream = .{
        .stream_fn = stream,
        .build_request_fn = build,
        .project_replay_fn = projectReplay,
        .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
        .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
        .fixed_efforts_fn = fixedEfforts,
    },
    .cli_model_catalog = .{ .fetch_fn = fetchCliCatalog },
    .model_catalog = .{
        .fetch_fn = fetchCatalog,
        .lookup_capabilities_fn = lookupCapabilitiesAdapter,
        .provider_id = .opencode_go,
        .shows_display_names = true,
    },
    .permission_reviewer = .{ .review_fn = review },
};

fn lookupCapabilitiesAdapter(_: ?*anyopaque, model_id: []const u8) model_capabilities.Capabilities {
    return lookupCapabilities(model_id);
}

test "opencode-go routes each model to its protocol definition" {
    try std.testing.expectEqual(definitions.Protocol.@"openai-chat-completions", definitionForModel("kimi-k3.1-pro").protocol);
    try std.testing.expectEqual(definitions.Protocol.@"anthropic-messages", definitionForModel("claude-haiku-5-5").protocol);
    try std.testing.expectEqual(definitions.Protocol.@"openai-responses", definitionForModel("muse-ember-1.1").protocol);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/anthropic/v1", definitionForModel("minimax-m4").base_url);
    try std.testing.expect(findModel("gemini-4-argon") == null);
}

test "opencode-go definitions build requests without a configured binding" {
    const alloc = std.testing.allocator;
    const request: streams.RequestData = .{
        .model = "kimi-k3.1-pro",
        .instructions = &.{.{ .role = .system, .content = "instructions" }},
        .messages = &.{.{ .role = .user, .content = "hi" }},
        .tool_choice = .auto,
        .provider_options = .{},
    };
    const payload = try build(null, alloc, request);
    defer alloc.free(payload);
    try std.testing.expect(std.mem.find(u8, payload, "kimi-k3.1-pro") != null);
}

test "opencode-go catalog carries owned entries and capabilities" {
    const alloc = std.testing.allocator;
    var entries = try catalogEntries(alloc);
    defer catalog.freeModelCatalog(alloc, &entries);
    try std.testing.expectEqual(models.len, entries.items.len);
    try std.testing.expectEqualStrings(default_model, entries.items[0].id);
    const caps = lookupCapabilities("kimi-k3.1-pro");
    try std.testing.expect(caps.supports_tool_use);
    try std.testing.expectEqual(@as(?u32, 1048576), caps.context_window);
    try std.testing.expect(lookupCapabilities("unknown-model").context_window == null);
}
