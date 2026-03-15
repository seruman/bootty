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
    record_path: ?[]const u8 = null,
};

pub const KeyEventParams = struct {
    key: ?[]const u8 = null,
    code: ?[]const u8 = null,
    shiftKey: bool = false,
    ctrlKey: bool = false,
    altKey: bool = false,
    metaKey: bool = false,
};

pub const SendParams = struct {
    session: ?[]const u8 = null,
    text: ?[]const u8 = null,
    keys: ?[]const KeyEventParams = null,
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
    recording: bool = false,
    recording_failed: bool = false,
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
    recording: bool = false,
    recording_failed: bool = false,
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

pub fn serialize(allocator: Allocator, value: anytype) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();
    try list.writer().print("{f}", .{std.json.fmt(value, .{})});
    return list.toOwnedSlice();
}

pub fn parseRequest(allocator: Allocator, json_data: []const u8) !std.json.Parsed(Request) {
    return std.json.parseFromSlice(Request, allocator, json_data, .{
        .ignore_unknown_fields = false,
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

test "request round-trip: spawn" {
    const allocator = std.testing.allocator;
    const req = Request{
        .id = "test-1",
        .command = .{ .spawn = .{
            .shell = "/bin/zsh",
            .name = "editor",
            .cols = 120,
            .rows = 40,
            .cwd = "/tmp",
        } },
    };
    const json = try serialize(allocator, req);
    defer allocator.free(json);

    var parsed = try parseRequest(allocator, json);
    defer parsed.deinit();

    try std.testing.expectEqualStrings("test-1", parsed.value.id);
    const sp = parsed.value.command.spawn;
    try std.testing.expectEqualStrings("/bin/zsh", sp.shell.?);
    try std.testing.expectEqualStrings("editor", sp.name.?);
    try std.testing.expectEqual(@as(u16, 120), sp.cols.?);
    try std.testing.expectEqual(@as(u16, 40), sp.rows.?);
}

test "request round-trip: send text" {
    const allocator = std.testing.allocator;
    const json = try serialize(allocator, Request{
        .id = "t2",
        .command = .{ .send = .{ .text = "hello\n", .session = "abc" } },
    });
    defer allocator.free(json);

    var parsed = try parseRequest(allocator, json);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("hello\n", parsed.value.command.send.text.?);
    try std.testing.expectEqualStrings("abc", parsed.value.command.send.session.?);
}

test "request round-trip: send keys" {
    const allocator = std.testing.allocator;
    const json = try serialize(allocator, Request{
        .id = "t2-keys",
        .command = .{ .send = .{ .session = "abc", .keys = &.{
            .{ .key = ":" },
            .{ .key = "", .code = "Enter" },
            .{ .key = "c", .ctrlKey = true },
        } } },
    });
    defer allocator.free(json);

    var parsed = try parseRequest(allocator, json);
    defer parsed.deinit();

    const keys = parsed.value.command.send.keys.?;
    try std.testing.expectEqualStrings(":", keys[0].key.?);
    try std.testing.expect(keys[0].code == null);
    try std.testing.expectEqualStrings("Enter", keys[1].code.?);
    try std.testing.expectEqualStrings("", keys[1].key.?);
    try std.testing.expect(keys[2].ctrlKey);
}

test "request round-trip: wait with regex and row" {
    const allocator = std.testing.allocator;
    const json = try serialize(allocator, Request{
        .id = "t3",
        .command = .{ .wait = .{
            .pattern = "error|warn",
            .regex = true,
            .timeout_ms = 5000,
            .row = 3,
        } },
    });
    defer allocator.free(json);

    var parsed = try parseRequest(allocator, json);
    defer parsed.deinit();
    const w = parsed.value.command.wait;
    try std.testing.expectEqualStrings("error|warn", w.pattern);
    try std.testing.expect(w.regex);
    try std.testing.expectEqual(@as(u64, 5000), w.timeout_ms.?);
    try std.testing.expectEqual(@as(u16, 3), w.row.?);
}

test "request round-trip: mouse click with modifiers" {
    const allocator = std.testing.allocator;
    const json = try serialize(allocator, Request{
        .id = "t4",
        .command = .{ .send = .{ .mouse = .{
            .button = .right,
            .row = 5,
            .col = 10,
            .modifiers = .{ .shift = true, .ctrl = true },
        } } },
    });
    defer allocator.free(json);

    var parsed = try parseRequest(allocator, json);
    defer parsed.deinit();
    const m = parsed.value.command.send.mouse.?;
    try std.testing.expectEqual(MouseButton.right, m.button);
    try std.testing.expectEqual(@as(u16, 5), m.row);
    try std.testing.expectEqual(@as(u16, 10), m.col);
    try std.testing.expect(m.modifiers.?.shift);
    try std.testing.expect(m.modifiers.?.ctrl);
    try std.testing.expect(!m.modifiers.?.alt);
}

test "request round-trip: signal and scroll" {
    const allocator = std.testing.allocator;

    const sig_json = try serialize(allocator, Request{
        .id = "t5",
        .command = .{ .signal = .{ .signal = "TERM", .session = "ed" } },
    });
    defer allocator.free(sig_json);
    var sig_parsed = try parseRequest(allocator, sig_json);
    defer sig_parsed.deinit();
    try std.testing.expectEqualStrings("TERM", sig_parsed.value.command.signal.signal);

    const scroll_json = try serialize(allocator, Request{
        .id = "t6",
        .command = .{ .scroll = .{ .direction = .down, .amount = 5 } },
    });
    defer allocator.free(scroll_json);
    var scroll_parsed = try parseRequest(allocator, scroll_json);
    defer scroll_parsed.deinit();
    try std.testing.expectEqual(ScrollDirection.down, scroll_parsed.value.command.scroll.direction);
    try std.testing.expectEqual(@as(u32, 5), scroll_parsed.value.command.scroll.amount);
}

test "request rejects unknown fields" {
    const allocator = std.testing.allocator;
    const json =
        \\{"id":"t7","command":{"spawn":{"cols":80,"rows":24,"bogus":true}}}
    ;

    try std.testing.expectError(error.UnknownField, parseRequest(allocator, json));
}

test "response round-trip: session_created" {
    const allocator = std.testing.allocator;
    const json = try serialize(allocator, Response{
        .id = "r1",
        .success = true,
        .result = .{ .session_created = .{
            .session_id = "abc-123",
            .message = "Session created",
            .name = "editor",
            .shell = "/bin/zsh",
            .cols = 80,
            .rows = 24,
        } },
    });
    defer allocator.free(json);

    var parsed = try parseResponse(allocator, json);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.success);
    const sc = parsed.value.result.?.session_created;
    try std.testing.expectEqualStrings("abc-123", sc.session_id);
    try std.testing.expectEqualStrings("editor", sc.name.?);
    try std.testing.expectEqual(@as(u16, 80), sc.cols.?);
}

test "response round-trip: session detail recording state" {
    const allocator = std.testing.allocator;
    const json = try serialize(allocator, Response{
        .id = "r-detail",
        .success = true,
        .result = .{ .session_detail = .{
            .id = "abc-123",
            .name = "editor",
            .command = "vim",
            .created_at = 123,
            .cols = 80,
            .rows = 24,
            .pid = 42,
            .alive = true,
            .cursor = .{ .row = 1, .col = 2 },
            .recording = true,
            .recording_failed = true,
        } },
    });
    defer allocator.free(json);

    var parsed = try parseResponse(allocator, json);
    defer parsed.deinit();
    const detail = parsed.value.result.?.session_detail;
    try std.testing.expect(detail.recording);
    try std.testing.expect(detail.recording_failed);
    try std.testing.expectEqualStrings("vim", detail.command);
}

test "response round-trip: error" {
    const allocator = std.testing.allocator;
    const json = try serialize(allocator, Response{
        .id = "r2",
        .success = false,
        .@"error" = .{ .code = .session_not_found, .message = "Session not found" },
    });
    defer allocator.free(json);

    var parsed = try parseResponse(allocator, json);
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.success);
    try std.testing.expectEqualStrings("Session not found", parsed.value.@"error".?.message);
    try std.testing.expectEqual(ErrorCode.session_not_found, parsed.value.@"error".?.code);
}

test "response round-trip: wait result" {
    const allocator = std.testing.allocator;
    const json = try serialize(allocator, Response{
        .id = "r3",
        .success = true,
        .result = .{ .wait = .{ .found = true, .elapsed_ms = 150 } },
    });
    defer allocator.free(json);

    var parsed = try parseResponse(allocator, json);
    defer parsed.deinit();
    const w = parsed.value.result.?.wait;
    try std.testing.expect(w.found);
    try std.testing.expectEqual(@as(u64, 150), w.elapsed_ms);
}
