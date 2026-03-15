//! libxev wrapper that keeps backend selection out of bootty modules.
//!
//! Bootty code should import this module instead of importing `xev`
//! directly. That keeps backend choice and detection policy in one place,
//! so the daemon migration can stay portable.

const std = @import("std");
const xev = @import("xev").Dynamic;

pub const Loop = xev.Loop;
pub const Stream = xev.Stream;
pub const TCP = xev.TCP;
pub const Timer = xev.Timer;
pub const Completion = xev.Completion;
pub const WriteQueue = xev.WriteQueue;
pub const WriteRequest = xev.WriteRequest;
pub const ReadBuffer = xev.ReadBuffer;
pub const WriteBuffer = xev.WriteBuffer;
pub const ReadError = xev.ReadError;
pub const WriteError = xev.WriteError;
pub const AcceptError = xev.AcceptError;
pub const CloseError = xev.CloseError;
pub const CallbackAction = xev.CallbackAction;
pub const CompletionState = xev.CompletionState;

const MAX_SOURCE_FILE_BYTES = 256 * 1024;

/// Initialize the preferred libxev backend before creating loops or
/// watchers. On single-backend platforms, this is a no-op.
pub fn initBackend() !void {
    if (comptime @hasDecl(xev, "detect")) {
        try xev.detect();
    }
}

pub fn isTransientIoError(err: anyerror) bool {
    return err == error.Again or err == error.WouldBlock;
}

pub fn deleteCompletion(loop: *Loop, completion: *Completion) bool {
    if (comptime @hasDecl(xev, "superset")) {
        switch (xev.backend) {
            inline else => |tag| {
                const api = (comptime xev.superset(tag)).Api();
                if (!@hasDecl(api.Loop, "delete")) return false;
                @field(loop.backend, @tagName(tag)).delete(&@field(completion.value, @tagName(tag)));
                return true;
            },
        }
    }

    if (!@hasDecl(Loop, "delete")) return false;
    loop.delete(completion);
    return true;
}

fn assertCentralizedXevImport() !void {
    var src_dir = try std.fs.cwd().openDir("src", .{ .iterate = true });
    defer src_dir.close();

    var walker = try src_dir.walk(std.testing.allocator);
    defer walker.deinit();

    while (try walker.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        if (std.mem.eql(u8, entry.path, "xev_api.zig")) continue;

        const content = try src_dir.readFileAlloc(
            std.testing.allocator,
            entry.path,
            MAX_SOURCE_FILE_BYTES,
        );
        defer std.testing.allocator.free(content);

        if (std.mem.containsAtLeast(u8, content, 1, "@import(\"xev\")")) {
            std.debug.print("direct xev import found in src/{s}\n", .{entry.path});
            return error.DirectXevImportFound;
        }
    }
}

test "initBackend succeeds" {
    try initBackend();
}

test "xev imports stay centralized" {
    try assertCentralizedXevImport();
}
