//! JSON protocol for client-daemon communication.
//! Wire format: newline-delimited JSON over Unix socket.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Request from client to daemon
pub const Request = struct {
    id: []const u8,
    command: Command,
};

/// Commands supported by the daemon
pub const Command = union(enum) {
    spawn: SpawnParams,
    send: SendParams,
    screenshot: ScreenshotParams,
    resize: ResizeParams,
    wait: WaitParams,
    scroll: ScrollParams,
    kill: CloseParams,
    info: InfoParams,
    signal: SignalParams,
    watch: WatchParams,
    list: void,
    shutdown: void,
};

pub const SpawnParams = struct {
    shell: ?[]const u8 = null,
    args: ?[]const []const u8 = null,
    cols: ?u16 = null,
    rows: ?u16 = null,
    cwd: ?[]const u8 = null,
    name: ?[]const u8 = null,
    env: ?[]const []const u8 = null,
};

pub const SendParams = struct {
    session: ?[]const u8 = null,
    text: ?[]const u8 = null,
    keys: ?[]const []const u8 = null,
    mouse: ?MouseEvent = null,
};

pub const MouseEvent = struct {
    button: MouseButton,
    row: u16,
    col: u16,
    /// End position for drag operations. When set, sends press at (row,col)
    /// and release at (end_row,end_col).
    end_row: ?u16 = null,
    end_col: ?u16 = null,
    modifiers: ?Modifiers = null,
};

pub const MouseButton = enum {
    left,
    right,
    middle,
    scroll_up,
    scroll_down,
};

pub const Modifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
};

pub const ScreenshotParams = struct {
    session: ?[]const u8 = null,
    format: ScreenshotFormat = .text,
};

pub const ScreenshotFormat = enum {
    text,
    vt,
    html,
    json,
};

pub const ResizeParams = struct {
    session: ?[]const u8 = null,
    cols: u16,
    rows: u16,
};

pub const WaitParams = struct {
    session: ?[]const u8 = null,
    pattern: []const u8,
    regex: bool = false,
    timeout_ms: ?u64 = null,
    row: ?u16 = null,
};

pub const CloseParams = struct {
    session: ?[]const u8 = null,
};

pub const InfoParams = struct {
    session: ?[]const u8 = null,
};

pub const SignalParams = struct {
    session: ?[]const u8 = null,
    signal: []const u8,
};

pub const WatchParams = struct {
    session: ?[]const u8 = null,
};

pub const EventType = enum {
    output,
    exit,
};

pub const Event = struct {
    type: EventType,
    content: ?[]const u8 = null,
    exit_code: ?u8 = null,
};

pub const ScrollParams = struct {
    session: ?[]const u8 = null,
    direction: ScrollDirection,
    amount: u32 = 1,
};

pub const ScrollDirection = enum {
    up,
    down,
};

/// Response from daemon to client
pub const Response = struct {
    id: []const u8,
    success: bool,
    result: ?Result = null,
    @"error": ?Error = null,
};

pub const Result = union(enum) {
    session_created: SessionCreated,
    screenshot: Screenshot,
    screenshot_begin: ScreenshotBegin,
    screenshot_chunk: ScreenshotChunk,
    screenshot_end: ScreenshotEnd,
    sessions: []const SessionInfo,
    session_detail: SessionDetail,
    wait: WaitResult,
    event: Event,
    ok: []const u8,
};

pub const SessionCreated = struct {
    session_id: []const u8,
    message: []const u8,
    name: ?[]const u8 = null,
    shell: ?[]const u8 = null,
    cols: ?u16 = null,
    rows: ?u16 = null,
};

pub const Screenshot = struct {
    format: ScreenshotFormat,
    cols: u16,
    rows: u16,
    cursor: CursorPosition,
    content: []const u8,
};

pub const ScreenshotBegin = struct {
    format: ScreenshotFormat,
    cols: u16,
    rows: u16,
    cursor: CursorPosition,
    total_bytes: u64,
};

pub const ScreenshotChunk = struct {
    index: u32,
    data: []const u8,
};

pub const ScreenshotEnd = struct {
    chunks: u32,
    total_bytes: u64,
};

pub const CursorPosition = struct {
    row: u16,
    col: u16,
    visible: bool = true,
};

pub const SessionInfo = struct {
    id: []const u8,
    name: ?[]const u8,
    command: []const u8,
    created_at: i64,
    cols: u16,
    rows: u16,
};

pub const SessionDetail = struct {
    id: []const u8,
    name: ?[]const u8,
    command: []const u8,
    created_at: i64,
    cols: u16,
    rows: u16,
    pid: ?i32,
    alive: bool,
    cursor: CursorPosition,
    exit_code: ?u8 = null,
};

pub const WaitResult = struct {
    found: bool,
    /// Contains the matched text for regex matches only.
    /// For substring matches, this is null (caller already knows the pattern).
    matched_text: ?[]const u8 = null,
    elapsed_ms: u64,
};

pub const Error = struct {
    code: ErrorCode,
    message: []const u8,
};

pub const ErrorCode = enum {
    session_not_found,
    spawn_failed,
    invalid_input,
    timeout,
    internal,
    duplicate_name,
};

// JSON serialization helpers
pub fn serialize(allocator: Allocator, value: anytype) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();
    try list.writer().print("{f}", .{std.json.fmt(value, .{})});
    return list.toOwnedSlice();
}

pub fn parseRequest(allocator: Allocator, json_data: []const u8) !std.json.Parsed(Request) {
    return std.json.parseFromSlice(Request, allocator, json_data, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

pub fn parseResponse(allocator: Allocator, json_data: []const u8) !std.json.Parsed(Response) {
    return std.json.parseFromSlice(Response, allocator, json_data, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

pub fn freeResponse(allocator: Allocator, response: *Response) void {
    if (response.result) |result| {
        switch (result) {
            .session_created => |sc| {
                allocator.free(sc.session_id);
                if (sc.name) |n| allocator.free(n);
                if (sc.shell) |s| allocator.free(s);
            },
            .screenshot => |s| allocator.free(s.content),
            .screenshot_chunk => |chunk| allocator.free(chunk.data),
            .sessions => |sessions| {
                for (sessions) |s| {
                    allocator.free(s.id);
                    if (s.name) |n| allocator.free(n);
                    allocator.free(s.command);
                }
                allocator.free(sessions);
            },
            .session_detail => |sd| {
                allocator.free(sd.id);
                if (sd.name) |n| allocator.free(n);
                allocator.free(sd.command);
            },
            .wait => |w| {
                if (w.matched_text) |mt| allocator.free(mt);
            },
            .event => |ev| {
                if (ev.content) |c| allocator.free(c);
            },
            .ok, .screenshot_begin, .screenshot_end => {},
        }
    }
}

test "serialize request" {
    const allocator = std.testing.allocator;
    const req = Request{
        .id = "1",
        .command = .{ .spawn = .{ .shell = "/bin/bash" } },
    };
    const json_data = try serialize(allocator, req);
    defer allocator.free(json_data);
    try std.testing.expect(json_data.len > 0);
}
