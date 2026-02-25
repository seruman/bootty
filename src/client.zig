//! Client for communicating with the bootty daemon.
//! Auto-starts daemon if not running.

const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
const daemon = @import("daemon.zig");
const protocol = @import("protocol.zig");
const c = @cImport({
    @cInclude("stdlib.h");
});

pub const ParsedResponse = struct {
    value: protocol.Response,
    allocator: Allocator,
    parsed: ?std.json.Parsed(protocol.Response) = null,
    owns_id: bool = false,

    pub fn deinit(self: *ParsedResponse) void {
        if (self.parsed) |*p| {
            p.deinit();
        } else {
            if (self.owns_id) {
                self.allocator.free(self.value.id);
            }
            protocol.freeResponse(self.allocator, &self.value);
        }
    }
};

pub const Client = struct {
    allocator: Allocator,
    socket_path: []const u8,
    fd: ?posix.socket_t = null,
    read_buf: [max_response_line_bytes]u8 = undefined,
    read_len: usize = 0,
    read_pos: usize = 0,

    const connect_timeout_ms = 5000;
    const connect_retry_ms = 100;
    const max_response_line_bytes = 256 * 1024;

    pub fn init(allocator: Allocator) !Client {
        return .{
            .allocator = allocator,
            .socket_path = try daemon.getSocketPath(allocator),
        };
    }

    pub fn deinit(self: *Client) void {
        self.disconnect();
        self.allocator.free(self.socket_path);
    }

    /// Connect to daemon, starting it if necessary
    pub fn connect(self: *Client) !void {
        // Try to connect directly first
        if (self.tryConnect()) {
            return;
        }

        // Daemon not running, start it
        try self.startDaemon();

        // Wait for daemon to become available
        const start = std.time.milliTimestamp();
        while (std.time.milliTimestamp() - start < connect_timeout_ms) {
            if (self.tryConnect()) {
                return;
            }
            std.Thread.sleep(connect_retry_ms * std.time.ns_per_ms);
        }

        return error.DaemonStartFailed;
    }

    fn tryConnect(self: *Client) bool {
        const fd = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0) catch return false;

        var addr: posix.sockaddr.un = .{ .path = undefined };
        if (self.socket_path.len >= addr.path.len) return false;
        @memcpy(addr.path[0..self.socket_path.len], self.socket_path);
        addr.path[self.socket_path.len] = 0;

        posix.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)) catch {
            posix.close(fd);
            return false;
        };

        self.fd = fd;
        self.read_len = 0;
        self.read_pos = 0;
        return true;
    }

    fn startDaemon(self: *Client) !void {
        // Get path to current executable (null-terminated)
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const exe_path = std.fs.selfExePath(&path_buf) catch return error.DaemonStartFailed;
        path_buf[exe_path.len] = 0;
        const exe_path_z: [*:0]const u8 = @ptrCast(path_buf[0..exe_path.len :0]);

        // Fork and exec daemon
        const pid = posix.fork() catch return error.DaemonStartFailed;

        if (pid == 0) {
            // Child process - become daemon

            // Create new session
            _ = posix.setsid() catch |err| {
                std.debug.print("bootty: setsid failed: {}\n", .{err});
                posix.exit(1);
            };

            // Redirect stderr to log file
            if (daemon.getLogPath(self.allocator)) |log_path| {
                defer self.allocator.free(log_path);
                if (std.fs.cwd().createFile(log_path, .{ .truncate = false })) |log_file| {
                    log_file.seekFromEnd(0) catch {};
                    _ = posix.dup2(log_file.handle, 2) catch {};
                    log_file.close();
                } else |err| {
                    std.debug.print("bootty: failed to open log file '{s}': {}\n", .{ log_path, err });
                }
            } else |err| {
                std.debug.print("bootty: failed to get log path: {}\n", .{err});
            }

            // Close stdin/stdout
            posix.close(0);
            posix.close(1);

            // Open /dev/null for stdin/stdout
            _ = posix.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch |err| {
                std.debug.print("bootty: open /dev/null failed: {}\n", .{err});
                posix.exit(1);
            };
            _ = posix.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch |err| {
                std.debug.print("bootty: open /dev/null failed: {}\n", .{err});
                posix.exit(1);
            };

            // Exec daemon mode using execve with inherited environment
            const argv_arr = [_:null]?[*:0]const u8{
                exe_path_z,
                "daemon",
                null,
            };

            _ = std.c.execve(
                exe_path_z,
                @ptrCast(&argv_arr),
                @ptrCast(std.c.environ),
            );
            posix.exit(1);
        }

        // Parent continues
    }

    /// Disconnect from daemon
    pub fn disconnect(self: *Client) void {
        if (self.fd) |fd| {
            posix.close(fd);
            self.fd = null;
        }
        self.read_len = 0;
        self.read_pos = 0;
    }

    /// Send a request and wait for response.
    /// Retries once if we hit a stale/closing daemon connection.
    pub fn request(self: *Client, cmd: protocol.Command) !ParsedResponse {
        var attempt: u8 = 0;
        while (attempt < 2) : (attempt += 1) {
            return self.requestOnce(cmd) catch |err| switch (err) {
                error.NotConnected,
                error.EmptyResponse,
                error.ConnectionClosed,
                => {
                    self.disconnect();
                    self.connect() catch {
                        if (attempt == 1) return err;
                        continue;
                    };
                    if (attempt == 1) return err;
                    continue;
                },
                else => return err,
            };
        }
        return error.NotConnected;
    }

    fn requestOnce(self: *Client, cmd: protocol.Command) !ParsedResponse {
        self.disconnect();
        if (!self.tryConnect()) return error.NotConnected;
        const fd = self.fd orelse return error.NotConnected;

        var id_buf: [8]u8 = undefined;
        std.crypto.random.bytes(&id_buf);
        const hex_chars = "0123456789abcdef";
        var id_hex: [16]u8 = undefined;
        for (id_buf, 0..) |byte, i| {
            id_hex[i * 2] = hex_chars[byte >> 4];
            id_hex[i * 2 + 1] = hex_chars[byte & 0x0f];
        }

        const req: protocol.Request = .{ .id = &id_hex, .command = cmd };
        const json = try protocol.serialize(self.allocator, req);
        defer self.allocator.free(json);

        try writeAll(fd, json);
        try writeAll(fd, "\n");

        const response_timeout_ms = responseTimeoutMs(cmd);
        const first_line = try self.readLineWithTimeout(fd, response_timeout_ms);
        defer self.allocator.free(first_line);

        var parsed = try protocol.parseResponse(self.allocator, first_line);
        if (parsed.value.result) |result| {
            if (result == .screenshot_begin) {
                return self.reassembleScreenshot(fd, &parsed, response_timeout_ms);
            }
        }

        return .{
            .value = parsed.value,
            .allocator = self.allocator,
            .parsed = parsed,
            .owns_id = false,
        };
    }

    /// Reassemble a streamed screenshot from begin/chunk/end messages.
    fn reassembleScreenshot(
        self: *Client,
        fd: posix.socket_t,
        parsed: *std.json.Parsed(protocol.Response),
        timeout_ms: u64,
    ) !ParsedResponse {
        const begin = parsed.value.result.?.screenshot_begin;
        const id_copy = try self.allocator.dupe(u8, parsed.value.id);
        parsed.deinit();

        var content = std.array_list.Managed(u8).init(self.allocator);
        errdefer content.deinit();
        var chunk_count: u32 = 0;

        while (true) {
            const line = try self.readLineWithTimeout(fd, timeout_ms);
            defer self.allocator.free(line);

            var part = try protocol.parseResponse(self.allocator, line);
            defer part.deinit();

            if (part.value.result) |part_result| {
                switch (part_result) {
                    .screenshot_chunk => |chunk| {
                        try content.appendSlice(chunk.data);
                        chunk_count += 1;
                    },
                    .screenshot_end => |end| {
                        if (end.chunks != chunk_count or end.total_bytes != content.items.len) {
                            return error.StreamMismatch;
                        }
                        break;
                    },
                    else => return error.UnexpectedResponse,
                }
            } else {
                return error.UnexpectedResponse;
            }
        }

        return .{
            .value = .{
                .id = id_copy,
                .success = true,
                .result = .{ .screenshot = .{
                    .format = begin.format,
                    .cols = begin.cols,
                    .rows = begin.rows,
                    .cursor = begin.cursor,
                    .content = try content.toOwnedSlice(),
                } },
                .@"error" = null,
            },
            .allocator = self.allocator,
            .parsed = null,
            .owns_id = true,
        };
    }

    fn readLineWithTimeout(self: *Client, fd: posix.socket_t, timeout_ms: u64) ![]u8 {
        var line = std.array_list.Managed(u8).init(self.allocator);
        errdefer line.deinit();

        const deadline = std.time.milliTimestamp() + @as(i64, @intCast(timeout_ms));

        while (true) {
            if (self.read_pos < self.read_len) {
                const slice = self.read_buf[self.read_pos..self.read_len];
                if (std.mem.indexOfScalar(u8, slice, '\n')) |idx| {
                    try line.appendSlice(slice[0..idx]);
                    self.read_pos += idx + 1;
                    return line.toOwnedSlice();
                }
                try line.appendSlice(slice);
                self.read_pos = self.read_len;
                if (line.items.len > max_response_line_bytes) {
                    return error.ResponseTooLarge;
                }
            }

            try pollReadable(fd, deadline);
            const n = try posix.read(fd, self.read_buf[0..]);
            if (n == 0) break;
            self.read_len = n;
            self.read_pos = 0;
        }

        if (line.items.len == 0) return error.EmptyResponse;
        return line.toOwnedSlice();
    }

    fn pollReadable(fd: posix.socket_t, deadline: i64) !void {
        var poll_fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};

        while (true) {
            const now = std.time.milliTimestamp();
            if (now >= deadline) {
                return error.ResponseTimeout;
            }

            const remaining_ms: i32 = @intCast(@max(@as(i64, 1), deadline - now));
            const ready = try posix.poll(poll_fds[0..], remaining_ms);
            if (ready == 0) continue;

            const revents = poll_fds[0].revents;
            if ((revents & posix.POLL.IN) != 0) return;
            if ((revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0) {
                return error.ConnectionClosed;
            }
        }
    }

    fn responseTimeoutMs(cmd: protocol.Command) u64 {
        const default_timeout_ms: u64 = 30_000;
        const screenshot_timeout_ms: u64 = 60_000;
        const wait_max_timeout_ms: u64 = 300_000;
        const response_slack_ms: u64 = 5_000;

        return switch (cmd) {
            .wait => |params| @min(params.timeout_ms orelse default_timeout_ms, wait_max_timeout_ms) + response_slack_ms,
            .screenshot => screenshot_timeout_ms,
            else => default_timeout_ms,
        };
    }

    // Convenience methods for common operations

    pub fn spawn(
        self: *Client,
        shell: ?[]const u8,
        args: ?[]const []const u8,
        name: ?[]const u8,
        cols: ?u16,
        rows: ?u16,
        cwd: ?[]const u8,
        env: ?[]const []const u8,
        record_path: ?[]const u8,
    ) !ParsedResponse {
        return self.request(.{
            .spawn = .{
                .shell = shell,
                .args = args,
                .name = name,
                .cols = cols,
                .rows = rows,
                .cwd = cwd,
                .env = env,
                .record_path = record_path,
            },
        });
    }

    pub fn sendText(self: *Client, session: ?[]const u8, text: []const u8) !ParsedResponse {
        return self.request(.{
            .send = .{
                .session = session,
                .text = text,
            },
        });
    }

    pub fn sendKeys(self: *Client, session: ?[]const u8, keys: []const protocol.KeyEventParams) !ParsedResponse {
        return self.request(.{
            .send = .{
                .session = session,
                .keys = keys,
            },
        });
    }

    pub fn screenshot(self: *Client, session: ?[]const u8, format: protocol.ScreenshotFormat) !ParsedResponse {
        return self.request(.{
            .screenshot = .{
                .session = session,
                .format = format,
            },
        });
    }

    pub fn resize(self: *Client, session: ?[]const u8, cols: u16, rows: u16) !ParsedResponse {
        return self.request(.{
            .resize = .{
                .session = session,
                .cols = cols,
                .rows = rows,
            },
        });
    }

    pub fn wait(
        self: *Client,
        session: ?[]const u8,
        pattern: []const u8,
        regex: bool,
        timeout_ms: ?u64,
        row: ?u16,
    ) !ParsedResponse {
        return self.request(.{
            .wait = .{
                .session = session,
                .pattern = pattern,
                .regex = regex,
                .timeout_ms = timeout_ms,
                .row = row,
            },
        });
    }

    pub fn click(
        self: *Client,
        session: ?[]const u8,
        row: u16,
        col: u16,
        modifiers: ?protocol.Modifiers,
    ) !ParsedResponse {
        return self.request(.{
            .send = .{
                .session = session,
                .mouse = .{
                    .button = .left,
                    .row = row,
                    .col = col,
                    .modifiers = modifiers,
                },
            },
        });
    }

    pub fn scroll(
        self: *Client,
        session: ?[]const u8,
        direction: protocol.ScrollDirection,
        amount: u32,
    ) !ParsedResponse {
        return self.request(.{
            .scroll = .{
                .session = session,
                .direction = direction,
                .amount = amount,
            },
        });
    }

    pub fn closeSession(self: *Client, session: ?[]const u8) !ParsedResponse {
        return self.request(.{
            .kill = .{
                .session = session,
            },
        });
    }

    pub fn sendSignal(self: *Client, session: ?[]const u8, signal: []const u8) !ParsedResponse {
        return self.request(.{
            .signal = .{
                .session = session,
                .signal = signal,
            },
        });
    }

    pub fn sessionInfo(self: *Client, session: ?[]const u8) !ParsedResponse {
        return self.request(.{
            .info = .{
                .session = session,
            },
        });
    }

    pub fn listSessions(self: *Client) !ParsedResponse {
        return self.request(.{ .list = {} });
    }

    pub fn shutdown(self: *Client) !ParsedResponse {
        return self.request(.{ .shutdown = {} });
    }

    /// Write all bytes to fd, handling partial writes
    fn writeAll(fd: posix.socket_t, data: []const u8) !void {
        var written: usize = 0;
        while (written < data.len) {
            written += try posix.write(fd, data[written..]);
        }
    }
};

/// Test harness that sets up a daemon + client in a temp directory.
const TestHarness = struct {
    allocator: Allocator,
    daemon_inst: daemon.Daemon,
    run_thread: std.Thread,
    client_inst: Client,
    tmp: std.testing.TmpDir,
    socket_path: []const u8,
    socket_path_z: [:0]const u8,

    fn setup() !TestHarness {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const socket_path = try std.fmt.allocPrint(
            allocator,
            ".zig-cache/tmp/{s}/bootty.sock",
            .{tmp.sub_path},
        );
        errdefer allocator.free(socket_path);
        const socket_path_z = try allocator.dupeZ(u8, socket_path);
        errdefer allocator.free(socket_path_z);

        if (c.setenv("BOOTTY_SOCKET", socket_path_z.ptr, 1) != 0) {
            return error.EnvironmentFailure;
        }

        var d = try daemon.Daemon.init(allocator);
        errdefer d.deinit();
        try d.start();

        var client_inst = try Client.init(allocator);
        errdefer client_inst.deinit();
        try client_inst.connect();

        return .{
            .allocator = allocator,
            .daemon_inst = d,
            .run_thread = undefined,
            .client_inst = client_inst,
            .tmp = tmp,
            .socket_path = socket_path,
            .socket_path_z = socket_path_z,
        };
    }

    /// Start the daemon run loop in a background thread.
    /// Must be called after setup() once the harness is in its final memory location.
    fn start(self: *TestHarness) !void {
        self.run_thread = try std.Thread.spawn(.{}, struct {
            fn run(ctx: *daemon.Daemon) void {
                ctx.run() catch {};
            }
        }.run, .{&self.daemon_inst});
    }

    fn teardown(self: *TestHarness) void {
        // Send shutdown command and wait for daemon thread to finish cleanly
        if (self.client_inst.shutdown()) |_sd| {
            var sd = _sd;
            sd.deinit();
        } else |_| {}

        self.daemon_inst.stop();
        self.run_thread.join();
        self.daemon_inst.deinit();
        self.client_inst.deinit();
        self.allocator.free(self.socket_path);
        self.allocator.free(self.socket_path_z);
        _ = c.unsetenv("BOOTTY_SOCKET");
        self.tmp.cleanup();
    }

    /// Spawn a session and return a copy of the session id (caller must free).
    fn spawn(self: *TestHarness, cmd: []const u8) ![]u8 {
        return self.spawnNamed(null, cmd);
    }

    fn spawnNamed(self: *TestHarness, name: ?[]const u8, cmd: []const u8) ![]u8 {
        var resp = try self.client_inst.spawn(
            "/bin/sh",
            &[_][]const u8{ "-c", cmd },
            name,
            null,
            null,
            null,
            null,
            null,
        );
        defer resp.deinit();
        const sid = resp.value.result.?.session_created.session_id;
        return self.allocator.dupe(u8, sid);
    }
};

test "e2e spawn wait shutdown" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("printf ready; sleep 10");
    defer h.allocator.free(sid);

    var wait_resp = try h.client_inst.wait(sid, "ready", false, 2000, null);
    defer wait_resp.deinit();
    try std.testing.expect(wait_resp.value.result.?.wait.found);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e spawn shell shows prompt" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const env: []const []const u8 = &[_][]const u8{
        "PS1=__BOOTTY_PROMPT__",
    };
    var spawn_resp = try h.client_inst.spawn("/bin/sh", null, null, null, null, null, env, null);
    defer spawn_resp.deinit();
    const sid = try h.allocator.dupe(u8, spawn_resp.value.result.?.session_created.session_id);
    defer h.allocator.free(sid);

    var send_resp = try h.client_inst.sendText(sid, "\n");
    defer send_resp.deinit();
    try std.testing.expect(send_resp.value.success);

    var wait_resp = try h.client_inst.wait(sid, "__BOOTTY_PROMPT__", false, 2000, null);
    defer wait_resp.deinit();
    try std.testing.expect(wait_resp.value.result.?.wait.found);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e click sends press and release" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    // cat -v makes escape chars visible (ESC -> ^[)
    const sid = try h.spawn("cat -v");
    defer h.allocator.free(sid);

    var click_resp = try h.client_inst.click(sid, 5, 10, null);
    defer click_resp.deinit();
    try std.testing.expect(click_resp.value.success);

    std.Thread.sleep(200 * std.time.ns_per_ms);

    var ss_resp = try h.client_inst.screenshot(sid, .text);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;

    // SGR left-click at row=5,col=10 (1-indexed: row=6,col=11)
    try std.testing.expect(std.mem.indexOf(u8, content, "^[[<0;11;6M") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "^[[<0;11;6m") != null);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e scroll sends events" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("cat -v");
    defer h.allocator.free(sid);

    var scroll_resp = try h.client_inst.scroll(sid, .up, 2);
    defer scroll_resp.deinit();
    try std.testing.expect(scroll_resp.value.success);

    std.Thread.sleep(200 * std.time.ns_per_ms);

    var ss_resp = try h.client_inst.screenshot(sid, .text);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;

    // SGR scroll_up button code is 64
    try std.testing.expect(std.mem.indexOf(u8, content, "^[[<64;") != null);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e drag sends press and release at different positions" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("cat -v");
    defer h.allocator.free(sid);

    // Drag from (2,3) to (5,10)
    var drag_resp = try h.client_inst.request(.{
        .send = .{
            .session = sid,
            .mouse = .{
                .button = .left,
                .row = 2,
                .col = 3,
                .end_row = 5,
                .end_col = 10,
            },
        },
    });
    defer drag_resp.deinit();
    try std.testing.expect(drag_resp.value.success);

    std.Thread.sleep(200 * std.time.ns_per_ms);

    var ss_resp = try h.client_inst.screenshot(sid, .text);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;

    // Press at (2,3) → 1-indexed (3,4): ^[[<0;4;3M
    // Release at (5,10) → 1-indexed (6,11): ^[[<0;11;6m
    try std.testing.expect(std.mem.indexOf(u8, content, "^[[<0;4;3M") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "^[[<0;11;6m") != null);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e signal terminates process" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("sleep 300");
    defer h.allocator.free(sid);

    std.Thread.sleep(100 * std.time.ns_per_ms);

    // Verify process is alive first
    {
        var info_resp = try h.client_inst.sessionInfo(sid);
        defer info_resp.deinit();
        try std.testing.expect(info_resp.value.success);
        try std.testing.expect(info_resp.value.result.?.session_detail.alive);
    }

    var sig_resp = try h.client_inst.sendSignal(sid, "TERM");
    defer sig_resp.deinit();
    try std.testing.expect(sig_resp.value.success);

    // Wait for process to die, then check — the session may have been
    // cleaned up by the daemon, so "not found" also counts as success.
    std.Thread.sleep(500 * std.time.ns_per_ms);

    var info_resp = try h.client_inst.sessionInfo(sid);
    defer info_resp.deinit();
    if (info_resp.value.success) {
        // Session still exists — it should report dead
        try std.testing.expect(!info_resp.value.result.?.session_detail.alive);
    } else {
        // Session was already cleaned up — that's fine, process is dead
        try std.testing.expect(!info_resp.value.success);
    }
}

test "e2e info returns session details" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawnNamed("mytest", "sleep 300");
    defer h.allocator.free(sid);

    std.Thread.sleep(100 * std.time.ns_per_ms);

    var info_resp = try h.client_inst.sessionInfo(sid);
    defer info_resp.deinit();
    try std.testing.expect(info_resp.value.success);

    const detail = info_resp.value.result.?.session_detail;
    try std.testing.expectEqualStrings("mytest", detail.name.?);
    try std.testing.expect(detail.alive);
    try std.testing.expect(detail.pid != null);
    try std.testing.expectEqual(@as(u16, 80), detail.cols);
    try std.testing.expectEqual(@as(u16, 24), detail.rows);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e resize changes terminal dimensions" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("sleep 300");
    defer h.allocator.free(sid);

    var resize_resp = try h.client_inst.resize(sid, 120, 40);
    defer resize_resp.deinit();
    try std.testing.expect(resize_resp.value.success);

    std.Thread.sleep(100 * std.time.ns_per_ms);

    var info_resp = try h.client_inst.sessionInfo(sid);
    defer info_resp.deinit();
    const detail = info_resp.value.result.?.session_detail;
    try std.testing.expectEqual(@as(u16, 120), detail.cols);
    try std.testing.expectEqual(@as(u16, 40), detail.rows);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e named sessions resolve by name" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawnNamed("editor", "sleep 300");
    defer h.allocator.free(sid);

    // Resolve by name instead of UUID
    var info_resp = try h.client_inst.sessionInfo("editor");
    defer info_resp.deinit();
    try std.testing.expect(info_resp.value.success);
    try std.testing.expectEqualStrings("editor", info_resp.value.result.?.session_detail.name.?);

    // Duplicate name should fail
    var dup_resp = try h.client_inst.spawn("/bin/sh", &[_][]const u8{ "-c", "sleep 1" }, "editor", null, null, null, null, null);
    defer dup_resp.deinit();
    try std.testing.expect(!dup_resp.value.success);

    var close_resp = try h.client_inst.closeSession("editor");
    defer close_resp.deinit();
}

test "e2e type sends text to terminal" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("cat");
    defer h.allocator.free(sid);

    var type_resp = try h.client_inst.sendText(sid, "hello world");
    defer type_resp.deinit();
    try std.testing.expect(type_resp.value.success);

    std.Thread.sleep(200 * std.time.ns_per_ms);

    var ss_resp = try h.client_inst.screenshot(sid, .text);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;
    try std.testing.expect(std.mem.indexOf(u8, content, "hello world") != null);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e key sends key presses" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    // cat -v makes control chars visible (e.g. ^A for Ctrl+A)
    const sid = try h.spawn("cat -v");
    defer h.allocator.free(sid);

    // Send Ctrl+A (harmless — doesn't kill process like Ctrl+C), ":", and Enter
    var key_resp = try h.client_inst.sendKeys(sid, &[_]protocol.KeyEventParams{
        .{ .key = "a", .ctrlKey = true },
        .{ .key = ":" },
        .{ .key = "", .code = "Enter" },
    });
    defer key_resp.deinit();
    try std.testing.expect(key_resp.value.success);

    std.Thread.sleep(200 * std.time.ns_per_ms);

    var ss_resp = try h.client_inst.screenshot(sid, .text);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;

    // cat -v renders Ctrl+A as ^A and echoes ':'
    try std.testing.expect(std.mem.indexOf(u8, content, "^A") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, ":") != null);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e key enter submits line" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("printf READY; read -r line; printf DONE; sleep 5");
    defer h.allocator.free(sid);

    var key_resp = try h.client_inst.sendKeys(sid, &[_]protocol.KeyEventParams{
        .{ .key = "", .code = "Enter" },
    });
    defer key_resp.deinit();
    try std.testing.expect(key_resp.value.success);

    var wait_resp = try h.client_inst.wait(sid, "DONE", false, 2000, null);
    defer wait_resp.deinit();
    try std.testing.expect(wait_resp.value.result.?.wait.found);

    var ss_resp = try h.client_inst.screenshot(sid, .text);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;
    try std.testing.expect(std.mem.indexOf(u8, content, "READY") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "DONE") != null);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e key alt uses esc prefix when enabled" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("printf '\\033[?1036hALTREADY'; cat -v");
    defer h.allocator.free(sid);

    var ready_resp = try h.client_inst.wait(sid, "ALTREADY", false, 2000, null);
    defer ready_resp.deinit();
    try std.testing.expect(ready_resp.value.result.?.wait.found);

    var key_resp = try h.client_inst.sendKeys(sid, &[_]protocol.KeyEventParams{
        .{ .key = "x", .altKey = true },
    });
    defer key_resp.deinit();
    try std.testing.expect(key_resp.value.success);

    std.Thread.sleep(200 * std.time.ns_per_ms);

    var ss_resp = try h.client_inst.screenshot(sid, .text);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;
    try std.testing.expect(std.mem.indexOf(u8, content, "^[x") != null);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e screenshot text matches golden file" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("printf 'hello\\nworld'; sleep 10");
    defer h.allocator.free(sid);

    var wait_resp = try h.client_inst.wait(sid, "world", false, 2000, null);
    defer wait_resp.deinit();
    try std.testing.expect(wait_resp.value.result.?.wait.found);

    var ss_resp = try h.client_inst.screenshot(sid, .text);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;

    const golden = @embedFile("testdata/screenshot.text");
    try std.testing.expectEqualStrings(golden, content);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e screenshot html matches golden file" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("printf 'hello\\nworld'; sleep 10");
    defer h.allocator.free(sid);

    var wait_resp = try h.client_inst.wait(sid, "world", false, 2000, null);
    defer wait_resp.deinit();
    try std.testing.expect(wait_resp.value.result.?.wait.found);

    var ss_resp = try h.client_inst.screenshot(sid, .html);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;

    const golden = @embedFile("testdata/screenshot.html");
    try std.testing.expectEqualStrings(golden, content);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e screenshot json matches golden file" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("printf 'hello\\nworld'; sleep 10");
    defer h.allocator.free(sid);

    var wait_resp = try h.client_inst.wait(sid, "world", false, 2000, null);
    defer wait_resp.deinit();
    try std.testing.expect(wait_resp.value.result.?.wait.found);

    var ss_resp = try h.client_inst.screenshot(sid, .json);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;

    const golden = @embedFile("testdata/screenshot.json");
    try std.testing.expectEqualStrings(golden, content);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e screenshot vt matches golden file" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("printf 'hello\\nworld'; sleep 10");
    defer h.allocator.free(sid);

    var wait_resp = try h.client_inst.wait(sid, "world", false, 2000, null);
    defer wait_resp.deinit();
    try std.testing.expect(wait_resp.value.result.?.wait.found);

    var ss_resp = try h.client_inst.screenshot(sid, .vt);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;

    const golden = @embedFile("testdata/screenshot.vt");
    try std.testing.expectEqualStrings(golden, content);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e list returns active sessions" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid1 = try h.spawnNamed("alpha", "sleep 300");
    defer h.allocator.free(sid1);
    const sid2 = try h.spawnNamed("beta", "sleep 300");
    defer h.allocator.free(sid2);

    var list_resp = try h.client_inst.listSessions();
    defer list_resp.deinit();
    try std.testing.expect(list_resp.value.success);

    const sessions = list_resp.value.result.?.sessions;
    try std.testing.expectEqual(@as(usize, 2), sessions.len);

    // Verify both names appear (order may vary)
    var found_alpha = false;
    var found_beta = false;
    for (sessions) |s| {
        if (s.name) |name| {
            if (std.mem.eql(u8, name, "alpha")) found_alpha = true;
            if (std.mem.eql(u8, name, "beta")) found_beta = true;
        }
    }
    try std.testing.expect(found_alpha);
    try std.testing.expect(found_beta);

    var close1 = try h.client_inst.closeSession("alpha");
    defer close1.deinit();
    var close2 = try h.client_inst.closeSession("beta");
    defer close2.deinit();
}

test "e2e kill closes session" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawnNamed("victim", "sleep 300");
    defer h.allocator.free(sid);

    // Verify it exists
    {
        var info_resp = try h.client_inst.sessionInfo("victim");
        defer info_resp.deinit();
        try std.testing.expect(info_resp.value.success);
        try std.testing.expect(info_resp.value.result.?.session_detail.alive);
    }

    // Kill it
    var kill_resp = try h.client_inst.closeSession("victim");
    defer kill_resp.deinit();
    try std.testing.expect(kill_resp.value.success);

    // Wait for cleanup
    std.Thread.sleep(300 * std.time.ns_per_ms);

    // Should be gone — info returns failure
    var info_resp = try h.client_inst.sessionInfo("victim");
    defer info_resp.deinit();
    try std.testing.expect(!info_resp.value.success);
}

test "e2e record produces valid asciicast v2 file" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const record_path = try std.fmt.allocPrint(
        h.allocator,
        ".zig-cache/tmp/{s}/recording.cast",
        .{h.tmp.sub_path},
    );
    defer h.allocator.free(record_path);

    var spawn_resp = try h.client_inst.spawn(
        "/bin/sh",
        &[_][]const u8{ "-c", "printf 'CASTTEST'; sleep 10" },
        null,
        null,
        null,
        null,
        null,
        record_path,
    );
    defer spawn_resp.deinit();
    try std.testing.expect(spawn_resp.value.success);
    const sid = try h.allocator.dupe(u8, spawn_resp.value.result.?.session_created.session_id);
    defer h.allocator.free(sid);

    var wait_resp = try h.client_inst.wait(sid, "CASTTEST", false, 2000, null);
    defer wait_resp.deinit();
    try std.testing.expect(wait_resp.value.result.?.wait.found);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
    try std.testing.expect(close_resp.value.success);

    std.Thread.sleep(300 * std.time.ns_per_ms);

    const content = try std.fs.cwd().readFileAlloc(h.allocator, record_path, 1024 * 1024);
    defer h.allocator.free(content);

    var lines = std.mem.splitScalar(u8, content, '\n');
    const header = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, header, "{\"version\": 2,"));
    try std.testing.expect(std.mem.indexOf(u8, header, "\"width\": 80") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"height\": 24") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"SHELL\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"TERM\":") != null);

    var found_output = false;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "[") and
            std.mem.indexOf(u8, line, "\"o\"") != null and
            std.mem.indexOf(u8, line, "CASTTEST") != null)
        {
            found_output = true;
            break;
        }
    }
    try std.testing.expect(found_output);
}
