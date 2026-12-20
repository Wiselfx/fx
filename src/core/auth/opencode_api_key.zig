const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const secret = @import("secret.zig");
const store_file = @import("store.zig");

const Allocator = std.mem.Allocator;

pub const max_key_file_bytes: usize = 8 * 1024;
const key_lock_name = "opencode-api-key.lock";

fn usesKeychain() bool {
    if (comptime host_target.is_wasm) return false;
    if (comptime builtin.is_test) return false;
    return native_keychain.mayUseKeychain();
}

pub const keychain_label = "macOS Keychain";
const profile_label = "profile file";

/// Names the store `save` writes to, for the success line.
pub fn backendLabel() []const u8 {
    return if (usesKeychain()) keychain_label else profile_label;
}

/// Lets the Keychain prompt for the key in its own process, so fx never holds
/// it. Returns false, without prompting, where `save` writes the profile file;
/// the caller then reads the key itself.
pub fn storeInteractive() host.SecretStoreWriteError!bool {
    if (comptime host_target.is_wasm) return false;
    if (!usesKeychain()) return false;
    native_keychain.storeOpencodeApiKeyInteractive() catch |err| return writeFailed("keychain_interactive", err);
    return true;
}

pub fn presence() host.SecretStorePresence {
    if (comptime host_target.is_wasm) return .missing;
    if (usesKeychain()) {
        return native_keychain.opencodeApiKeyPresence() catch .unavailable;
    }
    return presenceInProfile();
}

fn presenceInProfile() host.SecretStorePresence {
    const home = io_mod.homeDir() orelse return .unavailable;
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{}) catch
        return .unavailable;
    defer home_dir.close(io_mod.getIo());
    var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
        .follow_symlinks = false,
    }) catch |err| return if (err == error.FileNotFound) .missing else .unavailable;
    defer fx_dir.close(io_mod.getIo());
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var current = (store_file.open(fx_dir, profile_paths.opencode_api_key_file_name, keyPlace(&place_buffer), .secret) catch
        return .unavailable) orelse return .missing;
    defer current.file.close(io_mod.getIo());

    var read_buf: [512]u8 = undefined;
    defer std.crypto.secureZero(u8, &read_buf);
    var r = current.file.reader(io_mod.getIo(), &read_buf);
    var total_bytes: usize = 0;
    var has_non_whitespace = false;
    while (true) {
        var chunk: [256]u8 = undefined;
        defer std.crypto.secureZero(u8, &chunk);
        const n = r.interface.readSliceShort(&chunk) catch return .unavailable;
        total_bytes += n;
        if (total_bytes > max_key_file_bytes) return .unavailable;
        if (!has_non_whitespace and std.mem.trim(u8, chunk[0..n], " \t\r\n").len > 0) {
            has_non_whitespace = true;
        }
        if (n < chunk.len) break;
    }
    return if (has_non_whitespace) .present else .missing;
}

/// Caller owns the returned slice and must zero and free it with `secret.zeroAndFree`.
pub fn load(alloc: Allocator) host.SecretStoreLoadError!?[]u8 {
    if (comptime host_target.is_wasm) return null;
    if (usesKeychain()) {
        return native_keychain.loadOpencodeApiKey(alloc) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.KeychainItemNotFound => null,
            else => error.StoredKeyUnreadable,
        };
    }
    return loadFromProfile(alloc);
}

fn loadFromProfile(alloc: Allocator) host.SecretStoreLoadError!?[]u8 {
    const home = io_mod.homeDir() orelse {
        debug_trace.logf("opencode_api_key", "load failed step=home err=HomeNotSet", .{});
        return error.StoredKeyUnreadable;
    };
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| {
        debug_trace.logf("opencode_api_key", "load failed step=open_home err={t}", .{err});
        return error.StoredKeyUnreadable;
    };
    defer home_dir.close(io_mod.getIo());

    var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => {
            debug_trace.logf("opencode_api_key", "load failed step=open_profile err={t}", .{err});
            return error.StoredKeyUnreadable;
        },
    };
    defer fx_dir.close(io_mod.getIo());
    return loadFromDir(alloc, &fx_dir);
}

fn loadFromDir(alloc: Allocator, fx_dir: *std.Io.Dir) host.SecretStoreLoadError!?[]u8 {
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var wiping: secret.Wiping = .init(alloc);
    const bytes = (store_file.read(wiping.allocator(), fx_dir.*, profile_paths.opencode_api_key_file_name, keyPlace(&place_buffer), .secret, max_key_file_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CredentialFileRefused => {
            debug_trace.logf("opencode_api_key", "load failed step=permissions err=StoredKeyInsecure", .{});
            return error.StoredKeyInsecure;
        },
        else => {
            debug_trace.logf("opencode_api_key", "load failed step=read err={t}", .{err});
            return error.StoredKeyUnreadable;
        },
    }) orelse return null;
    var borrowed = false;
    defer if (!borrowed) secret.zeroAndFree(alloc, bytes);

    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed.len == bytes.len) {
        borrowed = true;
        return bytes;
    }
    return try alloc.dupe(u8, trimmed);
}

pub fn save(alloc: Allocator, value: []const u8) host.SecretStoreWriteError!void {
    if (comptime host_target.is_wasm) return error.StoredKeyWriteFailed;
    // A pasted key often carries a newline or spaces; loads trim the same way,
    // so a key that is only whitespace would save but never load.
    const key = std.mem.trim(u8, value, " \t\r\n");
    if (key.len == 0 or key.len > max_key_file_bytes) return error.StoredKeyWriteFailed;
    if (usesKeychain()) {
        native_keychain.storeOpencodeApiKey(key) catch |err| return switch (err) {
            error.KeychainValueUnsupported => writeFailedUnsupported("keychain", err),
            else => writeFailed("keychain", err),
        };
        return;
    }
    const home = io_mod.homeDir() orelse return writeFailed("home", error.HomeNotSet);
    var home_dir = io_mod.VerifiedDir{
        .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| {
            return writeFailed("open_home", err);
        },
    };
    defer home_dir.close();

    var fx_dir = io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName()) catch |err| {
        return writeFailed("open_profile", err);
    };
    defer fx_dir.close();

    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var held = store_file.lock(&fx_dir, profile_paths.opencode_api_key_file_name, keyPlace(&place_buffer), .secret, key_lock_name, store_file.lock_wait_ms) catch |err| return writeFailed("lock", err);
    defer held.release();
    held.save(alloc, key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return writeFailed("replace", err),
    };
}

pub fn delete(alloc: Allocator) host.SecretStoreWriteError!bool {
    if (comptime host_target.is_wasm) return false;
    if (usesKeychain()) {
        return native_keychain.deleteOpencodeApiKey(alloc) catch |err| return writeFailed("keychain_delete", err);
    }
    return deleteFromProfile();
}

fn deleteFromProfile() host.SecretStoreWriteError!bool {
    const home = io_mod.homeDir() orelse return writeFailed("home", error.HomeNotSet);
    var home_dir = io_mod.VerifiedDir{
        .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return writeFailed("open_home", err),
        },
    };
    defer home_dir.close();

    var fx_dir = io_mod.VerifiedDir{
        .dir = home_dir.dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return writeFailed("open_profile", err),
        },
    };
    defer fx_dir.close();

    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var held = store_file.lock(&fx_dir, profile_paths.opencode_api_key_file_name, keyPlace(&place_buffer), .secret, key_lock_name, store_file.lock_wait_ms) catch |err| return writeFailed("lock", err);
    defer held.release();
    return held.delete() catch |err| writeFailed("delete", err);
}

/// Where the profile file store keeps the key, as fx names it.
fn keyPlace(buffer: []u8) []const u8 {
    const home = io_mod.homeDir() orelse return profile_paths.opencode_api_key_file_name;
    return store_file.placeOf(buffer, home, &.{profile_paths.opencode_api_key_file_name});
}

/// Why fx does not read the OpenCode key file in the profile, with its place
/// and the fix, or null when it reads it or there is none. Written into
/// `buffer`, at least `store_file.fix_text_bytes`.
pub fn refusalText(buffer: []u8) ?[]const u8 {
    if (comptime host_target.is_wasm) return null;
    if (usesKeychain()) return null;
    const home = io_mod.homeDir() orelse return null;
    return store_file.refusalTextIn(buffer, home, profile_paths.opencode_api_key_file_name, .secret);
}

fn writeFailedUnsupported(step: []const u8, err: anyerror) host.SecretStoreWriteError {
    debug_trace.logf("opencode_api_key", "store refused step={s} err={s}", .{ step, @errorName(err) });
    return error.StoredKeyUnsupportedForKeychain;
}

fn writeFailed(step: []const u8, err: anyerror) host.SecretStoreWriteError {
    debug_trace.logf("opencode_api_key", "store failed step={s} err={s}", .{ step, @errorName(err) });
    return error.StoredKeyWriteFailed;
}

const TestEnv = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: []const u8) !*TestEnv {
        const self = try alloc.create(TestEnv);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();
        try self.map.put("HOME", home);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestEnv) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

test "opencode key saves trimmed, loads, checks presence, and deletes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try TestEnv.install(alloc, home);
    defer env.deinit();

    try std.testing.expectEqual(host.SecretStorePresence.missing, presence());
    try std.testing.expect((try load(alloc)) == null);
    try std.testing.expect(!(try delete(alloc)));
    try std.testing.expectError(error.StoredKeyWriteFailed, save(alloc, "  \n"));

    try save(alloc, "  sk-opencode-test\n");
    try std.testing.expectEqual(host.SecretStorePresence.present, presence());
    const stat = try tmp.dir.statFile(std.testing.io, ".fx/" ++ profile_paths.opencode_api_key_file_name, .{});
    try std.testing.expect(stat.permissions.toMode() & 0o777 == 0o600);

    const read_back = (try load(alloc)) orelse return error.TestUnexpectedMissingOpencodeKey;
    defer secret.zeroAndFree(alloc, read_back);
    try std.testing.expectEqualStrings("sk-opencode-test", read_back);

    try std.testing.expect(try delete(alloc));
    try std.testing.expectEqual(host.SecretStorePresence.missing, presence());
}
