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
    /// Reconnects automatically since the daemon handles one request
    /// per connection.
    pub fn request(self: *Client, cmd: protocol.Command) !ParsedResponse {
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

        const first_line = try self.readLine(fd);
        defer self.allocator.free(first_line);

        var parsed = try protocol.parseResponse(self.allocator, first_line);
        if (parsed.value.result) |result| {
            if (result == .screenshot_begin) {
                return self.reassembleScreenshot(fd, &parsed);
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
    fn reassembleScreenshot(self: *Client, fd: posix.socket_t, parsed: *std.json.Parsed(protocol.Response)) !ParsedResponse {
        const begin = parsed.value.result.?.screenshot_begin;
        const id_copy = try self.allocator.dupe(u8, parsed.value.id);
        parsed.deinit();

        var content = std.array_list.Managed(u8).init(self.allocator);
        errdefer content.deinit();
        var chunk_count: u32 = 0;

        while (true) {
            const line = try self.readLine(fd);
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

    fn readLine(self: *Client, fd: posix.socket_t) ![]u8 {
        var line = std.array_list.Managed(u8).init(self.allocator);
        errdefer line.deinit();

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

            const n = try posix.read(fd, self.read_buf[0..]);
            if (n == 0) break;
            self.read_len = n;
            self.read_pos = 0;
        }

        if (line.items.len == 0) return error.EmptyResponse;
        return line.toOwnedSlice();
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

    pub fn sendKeys(self: *Client, session: ?[]const u8, keys: []const []const u8) !ParsedResponse {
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

    /// Start watching a session. Sends the watch request and reads the
    /// initial "Watching" response. After this, call readEvent() in a
    /// loop to receive streaming events.
    pub fn watch(self: *Client, session: ?[]const u8) !ParsedResponse {
        return self.request(.{
            .watch = .{
                .session = session,
            },
        });
    }

    /// Read the next event from a watch stream. The client must have
    /// an active connection (from a prior watch() call). Returns null
    /// when the connection is closed.
    pub fn readEvent(self: *Client) !?std.json.Parsed(protocol.Response) {
        const fd = self.fd orelse return null;
        const line = self.readLine(fd) catch return null;
        defer self.allocator.free(line);
        if (line.len == 0) return null;
        return try protocol.parseResponse(self.allocator, line);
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

test "e2e spawn wait shutdown" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const socket_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/bootty.sock", .{tmp.sub_path});
    defer allocator.free(socket_path);
    const socket_path_z = try allocator.dupeZ(u8, socket_path);
    defer allocator.free(socket_path_z);

    if (c.setenv("BOOTTY_SOCKET", socket_path_z.ptr, 1) != 0) {
        return error.EnvironmentFailure;
    }
    defer _ = c.unsetenv("BOOTTY_SOCKET");

    var d = try daemon.Daemon.init(allocator);
    defer d.deinit();
    try d.start();

    const run_thread = try std.Thread.spawn(.{}, struct {
        fn run(ctx: *daemon.Daemon) void {
            ctx.run() catch |err| {
                std.debug.print("daemon run failed: {}\n", .{err});
            };
        }
    }.run, .{&d});
    defer {
        d.stop();
        run_thread.join();
    }

    var client = try Client.init(allocator);
    defer client.deinit();
    try client.connect();

    var spawn_resp = try client.spawn("/bin/sh", &[_][]const u8{ "-c", "printf ready; sleep 10" }, null, null, null, null, null);
    defer spawn_resp.deinit();

    const session_id = spawn_resp.value.result.?.session_created.session_id;
    const session_copy = try allocator.dupe(u8, session_id);
    defer allocator.free(session_copy);

    var wait_resp = try client.wait(session_copy, "ready", false, 2000, null);
    defer wait_resp.deinit();

    try std.testing.expect(wait_resp.value.result.?.wait.found);

    var close_resp = try client.closeSession(session_copy);
    defer close_resp.deinit();
    var shutdown_resp = try client.shutdown();
    defer shutdown_resp.deinit();
}

test "e2e click sends press and release" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const socket_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/bootty.sock", .{tmp.sub_path});
    defer allocator.free(socket_path);
    const socket_path_z = try allocator.dupeZ(u8, socket_path);
    defer allocator.free(socket_path_z);

    if (c.setenv("BOOTTY_SOCKET", socket_path_z.ptr, 1) != 0) {
        return error.EnvironmentFailure;
    }
    defer _ = c.unsetenv("BOOTTY_SOCKET");

    var d = try daemon.Daemon.init(allocator);
    defer d.deinit();
    try d.start();

    const run_thread = try std.Thread.spawn(.{}, struct {
        fn run(ctx: *daemon.Daemon) void {
            ctx.run() catch |err| {
                std.debug.print("daemon run failed: {}\n", .{err});
            };
        }
    }.run, .{&d});
    defer {
        d.stop();
        run_thread.join();
    }

    var client_inst = try Client.init(allocator);
    defer client_inst.deinit();
    try client_inst.connect();

    // cat -v makes escape chars visible (ESC -> ^[) so we can assert
    // on the SGR mouse sequences in the screenshot.
    var spawn_resp = try client_inst.spawn("/bin/sh", &[_][]const u8{ "-c", "cat -v" }, null, null, null, null, null);
    defer spawn_resp.deinit();

    const session_id = spawn_resp.value.result.?.session_created.session_id;
    const session_copy = try allocator.dupe(u8, session_id);
    defer allocator.free(session_copy);

    var click_resp = try client_inst.click(session_copy, 5, 10, null);
    defer click_resp.deinit();
    try std.testing.expect(click_resp.value.success);

    std.Thread.sleep(200 * std.time.ns_per_ms);

    var ss_resp = try client_inst.screenshot(session_copy, .text);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;

    // SGR left-click at row=5,col=10 (1-indexed: row=6,col=11).
    // Press ends with 'M', release ends with 'm'.
    const has_press = std.mem.indexOf(u8, content, "^[[<0;11;6M") != null;
    const has_release = std.mem.indexOf(u8, content, "^[[<0;11;6m") != null;

    if (!has_press) {
        std.debug.print("FAIL: click press sequence not found in screenshot:\n{s}\n", .{content});
    }
    if (!has_release) {
        std.debug.print("FAIL: click release sequence not found in screenshot:\n{s}\n", .{content});
    }

    try std.testing.expect(has_press);
    try std.testing.expect(has_release);

    var close_resp = try client_inst.closeSession(session_copy);
    defer close_resp.deinit();
    var shutdown_resp = try client_inst.shutdown();
    defer shutdown_resp.deinit();
}

test "e2e scroll sends events" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const socket_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/bootty.sock", .{tmp.sub_path});
    defer allocator.free(socket_path);
    const socket_path_z = try allocator.dupeZ(u8, socket_path);
    defer allocator.free(socket_path_z);

    if (c.setenv("BOOTTY_SOCKET", socket_path_z.ptr, 1) != 0) {
        return error.EnvironmentFailure;
    }
    defer _ = c.unsetenv("BOOTTY_SOCKET");

    var d = try daemon.Daemon.init(allocator);
    defer d.deinit();
    try d.start();

    const run_thread = try std.Thread.spawn(.{}, struct {
        fn run(ctx: *daemon.Daemon) void {
            ctx.run() catch |err| {
                std.debug.print("daemon run failed: {}\n", .{err});
            };
        }
    }.run, .{&d});
    defer {
        d.stop();
        run_thread.join();
    }

    var client_inst = try Client.init(allocator);
    defer client_inst.deinit();
    try client_inst.connect();

    var spawn_resp = try client_inst.spawn("/bin/sh", &[_][]const u8{ "-c", "cat -v" }, null, null, null, null, null);
    defer spawn_resp.deinit();

    const session_id = spawn_resp.value.result.?.session_created.session_id;
    const session_copy = try allocator.dupe(u8, session_id);
    defer allocator.free(session_copy);

    var scroll_resp = try client_inst.scroll(session_copy, .up, 2);
    defer scroll_resp.deinit();
    try std.testing.expect(scroll_resp.value.success);

    std.Thread.sleep(200 * std.time.ns_per_ms);

    var ss_resp = try client_inst.screenshot(session_copy, .text);
    defer ss_resp.deinit();
    const content = ss_resp.value.result.?.screenshot.content;

    // SGR scroll_up button code is 64, sent at center of terminal.
    const has_scroll = std.mem.indexOf(u8, content, "^[[<64;") != null;

    if (!has_scroll) {
        std.debug.print("FAIL: scroll sequence not found in screenshot:\n{s}\n", .{content});
    }

    try std.testing.expect(has_scroll);

    var close_resp = try client_inst.closeSession(session_copy);
    defer close_resp.deinit();
    var shutdown_resp = try client_inst.shutdown();
    defer shutdown_resp.deinit();
}
