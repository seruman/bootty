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
        if (self.tryConnect()) {
            return;
        }

        try self.startDaemon();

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
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const exe_path = std.fs.selfExePath(&path_buf) catch return error.DaemonStartFailed;
        path_buf[exe_path.len] = 0;
        const exe_path_z: [*:0]const u8 = @ptrCast(path_buf[0..exe_path.len :0]);

        const pid = posix.fork() catch return error.DaemonStartFailed;

        if (pid == 0) {
            _ = posix.setsid() catch |err| {
                std.debug.print("bootty: setsid failed: {}\n", .{err});
                posix.exit(1);
            };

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

            posix.close(0);
            posix.close(1);

            _ = posix.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch |err| {
                std.debug.print("bootty: open /dev/null failed: {}\n", .{err});
                posix.exit(1);
            };
            _ = posix.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch |err| {
                std.debug.print("bootty: open /dev/null failed: {}\n", .{err});
                posix.exit(1);
            };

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
    run_started: bool,
    run_done: std.atomic.Value(bool),
    run_joined: bool,
    run_err: ?anyerror,
    client_inst: Client,
    tmp: std.testing.TmpDir,
    runtime_dir: []const u8,
    runtime_dir_z: [:0]const u8,
    prev_xdg_runtime_dir_z: ?[:0]u8,
    socket_path: []const u8,
    socket_path_z: [:0]const u8,

    fn setup() !TestHarness {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const runtime_dir = try std.fmt.allocPrint(
            allocator,
            ".zig-cache/tmp/{s}",
            .{tmp.sub_path},
        );
        errdefer allocator.free(runtime_dir);
        const runtime_dir_z = try allocator.dupeZ(u8, runtime_dir);
        errdefer allocator.free(runtime_dir_z);

        const socket_path = try std.fmt.allocPrint(
            allocator,
            "{s}/bootty.sock",
            .{runtime_dir},
        );
        errdefer allocator.free(socket_path);
        const socket_path_z = try allocator.dupeZ(u8, socket_path);
        errdefer allocator.free(socket_path_z);

        const prev_xdg_runtime_dir_z = if (std.posix.getenv("XDG_RUNTIME_DIR")) |value|
            try allocator.dupeZ(u8, value)
        else
            null;
        errdefer if (prev_xdg_runtime_dir_z) |value| allocator.free(value);

        if (c.setenv("XDG_RUNTIME_DIR", runtime_dir_z.ptr, 1) != 0) {
            return error.EnvironmentFailure;
        }
        errdefer if (prev_xdg_runtime_dir_z) |prev| {
            _ = c.setenv("XDG_RUNTIME_DIR", prev.ptr, 1);
        } else {
            _ = c.unsetenv("XDG_RUNTIME_DIR");
        };

        if (c.setenv("BOOTTY_SOCKET", socket_path_z.ptr, 1) != 0) {
            return error.EnvironmentFailure;
        }
        errdefer _ = c.unsetenv("BOOTTY_SOCKET");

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
            .run_started = false,
            .run_done = std.atomic.Value(bool).init(false),
            .run_joined = false,
            .run_err = null,
            .client_inst = client_inst,
            .tmp = tmp,
            .runtime_dir = runtime_dir,
            .runtime_dir_z = runtime_dir_z,
            .prev_xdg_runtime_dir_z = prev_xdg_runtime_dir_z,
            .socket_path = socket_path,
            .socket_path_z = socket_path_z,
        };
    }

    /// Start the daemon run loop in a background thread.
    /// Must be called after setup() once the harness is in its final memory location.
    fn start(self: *TestHarness) !void {
        self.run_done.store(false, .seq_cst);
        self.run_err = null;
        const thread = try std.Thread.spawn(.{}, struct {
            fn run(ctx: *TestHarness) void {
                ctx.daemon_inst.run() catch |err| {
                    ctx.run_err = err;
                };
                ctx.run_done.store(true, .seq_cst);
            }
        }.run, .{self});
        self.run_thread = thread;
        self.run_started = true;
        self.run_joined = false;
    }

    fn teardown(self: *TestHarness) void {
        if (self.run_started and !self.run_done.load(.seq_cst)) {
            var shutdown_ctx: ShutdownRpcCtx = .{};
            const shutdown_thread = std.Thread.spawn(.{}, ShutdownRpcCtx.run, .{&shutdown_ctx}) catch {
                @panic("failed to spawn teardown shutdown helper");
            };
            waitForAtomicTrue(&shutdown_ctx.done, 3000) catch {
                @panic("teardown shutdown request did not finish");
            };
            shutdown_thread.join();
            if (shutdown_ctx.err) |err| {
                if (err != error.NotConnected) {
                    std.debug.panic("teardown shutdown request failed: {}", .{err});
                }
            }
            waitForAtomicTrue(&self.run_done, 3000) catch {
                @panic("daemon thread did not stop during teardown");
            };
        }
        if (self.run_started and !self.run_joined) {
            std.debug.assert(self.run_done.load(.seq_cst));
            self.run_thread.join();
            self.run_joined = true;
        }
        if (self.run_err) |err| {
            std.debug.panic("daemon thread failed: {}", .{err});
        }

        self.daemon_inst.stop();
        self.daemon_inst.deinit();
        self.client_inst.deinit();
        self.allocator.free(self.runtime_dir);
        self.allocator.free(self.runtime_dir_z);
        if (self.prev_xdg_runtime_dir_z) |prev| {
            _ = c.setenv("XDG_RUNTIME_DIR", prev.ptr, 1);
            self.allocator.free(prev);
        } else {
            _ = c.unsetenv("XDG_RUNTIME_DIR");
        }
        self.allocator.free(self.socket_path);
        self.allocator.free(self.socket_path_z);
        _ = c.unsetenv("BOOTTY_SOCKET");
        self.tmp.cleanup();
    }

    fn waitForRunDone(self: *const TestHarness, timeout_ms: i64) !void {
        try waitForAtomicTrue(&self.run_done, timeout_ms);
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

const PendingWaitCtx = struct {
    session: ?[]const u8,
    pattern: []const u8,
    timeout_ms: u64,
    request_sent: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    wait_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err: ?anyerror = null,
    success: bool = false,
    error_code: ?protocol.ErrorCode = null,
    found: bool = false,

    fn run(ctx: *PendingWaitCtx) void {
        defer ctx.wait_done.store(true, .seq_cst);

        var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
        defer {
            if (debug_allocator.deinit() == .leak and ctx.err == null) {
                ctx.err = error.MemoryLeakDetected;
            }
        }
        const allocator = debug_allocator.allocator();

        var client = Client.init(allocator) catch |err| {
            ctx.err = err;
            return;
        };
        defer client.deinit();

        if (!client.tryConnect()) {
            ctx.err = error.NotConnected;
            return;
        }
        const fd = client.fd orelse {
            ctx.err = error.NotConnected;
            return;
        };

        const req: protocol.Request = .{
            .id = "pending-wait-test",
            .command = .{ .wait = .{
                .session = ctx.session,
                .pattern = ctx.pattern,
                .regex = false,
                .timeout_ms = ctx.timeout_ms,
            } },
        };
        const json = protocol.serialize(allocator, req) catch |err| {
            ctx.err = err;
            return;
        };
        defer allocator.free(json);

        Client.writeAll(fd, json) catch |err| {
            ctx.err = err;
            return;
        };
        Client.writeAll(fd, "\n") catch |err| {
            ctx.err = err;
            return;
        };
        ctx.request_sent.store(true, .seq_cst);

        const line = client.readLine(fd) catch |err| {
            ctx.err = err;
            return;
        };
        defer allocator.free(line);

        var parsed = protocol.parseResponse(allocator, line) catch |err| {
            ctx.err = err;
            return;
        };
        defer parsed.deinit();

        if (!parsed.value.success) {
            ctx.error_code = if (parsed.value.@"error") |resp_err| resp_err.code else null;
            return;
        }
        if (parsed.value.result == null) {
            ctx.err = error.UnexpectedResponse;
            return;
        }

        ctx.success = true;
        switch (parsed.value.result.?) {
            .wait => |wait| ctx.found = wait.found,
            else => ctx.err = error.UnexpectedResponse,
        }
    }
};

const SendTextCtx = struct {
    session_id: []const u8,
    text: []const u8,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err: ?anyerror = null,

    fn run(ctx: *SendTextCtx) void {
        defer ctx.done.store(true, .seq_cst);

        var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
        defer {
            if (debug_allocator.deinit() == .leak and ctx.err == null) {
                ctx.err = error.MemoryLeakDetected;
            }
        }
        const allocator = debug_allocator.allocator();

        var client = Client.init(allocator) catch |err| {
            ctx.err = err;
            return;
        };
        defer client.deinit();

        var resp = client.sendText(ctx.session_id, ctx.text) catch |err| {
            ctx.err = err;
            return;
        };
        defer resp.deinit();

        if (!resp.value.success) {
            ctx.err = error.UnexpectedResponse;
        }
    }
};

const ResizeStormCtx = struct {
    session_id: []const u8,
    iterations: u32,
    started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err: ?anyerror = null,

    fn run(ctx: *ResizeStormCtx) void {
        defer ctx.done.store(true, .seq_cst);

        var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
        defer {
            if (debug_allocator.deinit() == .leak and ctx.err == null) {
                ctx.err = error.MemoryLeakDetected;
            }
        }
        const allocator = debug_allocator.allocator();

        var client = Client.init(allocator) catch |err| {
            ctx.err = err;
            return;
        };
        defer client.deinit();

        ctx.started.store(true, .seq_cst);
        var index: u32 = 0;
        while (index < ctx.iterations) : (index += 1) {
            const cols: u16 = @intCast(80 + @mod(index, 17));
            const rows: u16 = @intCast(24 + @mod(index, 9));
            var resp = client.resize(ctx.session_id, cols, rows) catch |err| {
                ctx.err = err;
                return;
            };
            if (!resp.value.success) {
                resp.deinit();
                ctx.err = error.UnexpectedResponse;
                return;
            }
            resp.deinit();
        }
    }
};

const HeldWaitCtx = struct {
    session_id: []const u8,
    pattern: []const u8,
    timeout_ms: u64,
    request_sent: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    close_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err: ?anyerror = null,

    fn run(ctx: *HeldWaitCtx) void {
        var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
        defer {
            if (debug_allocator.deinit() == .leak and ctx.err == null) {
                ctx.err = error.MemoryLeakDetected;
            }
        }
        const allocator = debug_allocator.allocator();

        var client = Client.init(allocator) catch |err| {
            ctx.err = err;
            return;
        };
        defer client.deinit();

        if (!client.tryConnect()) {
            ctx.err = error.NotConnected;
            return;
        }
        const fd = client.fd orelse {
            ctx.err = error.NotConnected;
            return;
        };

        const req: protocol.Request = .{
            .id = "held-wait-test",
            .command = .{ .wait = .{
                .session = ctx.session_id,
                .pattern = ctx.pattern,
                .regex = false,
                .timeout_ms = ctx.timeout_ms,
            } },
        };
        const json = protocol.serialize(allocator, req) catch |err| {
            ctx.err = err;
            return;
        };
        defer allocator.free(json);

        Client.writeAll(fd, json) catch |err| {
            ctx.err = err;
            return;
        };
        Client.writeAll(fd, "\n") catch |err| {
            ctx.err = err;
            return;
        };
        ctx.request_sent.store(true, .seq_cst);

        while (!ctx.close_requested.load(.seq_cst)) {
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
    }
};

const ShutdownWaitCtx = struct {
    session_id: []const u8,
    pattern: []const u8,
    timeout_ms: u64,
    request_sent: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    force_close_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    server_closed: bool = false,
    err: ?anyerror = null,

    fn run(ctx: *ShutdownWaitCtx) void {
        defer ctx.done.store(true, .seq_cst);

        var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
        defer {
            if (debug_allocator.deinit() == .leak and ctx.err == null) {
                ctx.err = error.MemoryLeakDetected;
            }
        }
        const allocator = debug_allocator.allocator();

        var client = Client.init(allocator) catch |err| {
            ctx.err = err;
            return;
        };
        defer client.deinit();

        if (!client.tryConnect()) {
            ctx.err = error.NotConnected;
            return;
        }
        const fd = client.fd orelse {
            ctx.err = error.NotConnected;
            return;
        };

        const req: protocol.Request = .{
            .id = "shutdown-wait-test",
            .command = .{ .wait = .{
                .session = ctx.session_id,
                .pattern = ctx.pattern,
                .regex = false,
                .timeout_ms = ctx.timeout_ms,
            } },
        };
        const json = protocol.serialize(allocator, req) catch |err| {
            ctx.err = err;
            return;
        };
        defer allocator.free(json);

        Client.writeAll(fd, json) catch |err| {
            ctx.err = err;
            return;
        };
        Client.writeAll(fd, "\n") catch |err| {
            ctx.err = err;
            return;
        };
        ctx.request_sent.store(true, .seq_cst);

        var poll_fds = [_]std.posix.pollfd{
            .{ .fd = fd, .events = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR, .revents = 0 },
        };
        var buf: [64]u8 = undefined;
        while (!ctx.force_close_requested.load(.seq_cst)) {
            const poll_result = std.posix.poll(&poll_fds, 100) catch |err| {
                ctx.err = err;
                return;
            };
            if (poll_result == 0) continue;

            const revents = poll_fds[0].revents;
            if ((revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) == 0) continue;

            const n = std.posix.read(fd, &buf) catch |err| {
                ctx.err = err;
                return;
            };
            if (n == 0) {
                ctx.server_closed = true;
                return;
            }
            ctx.err = error.UnexpectedResponse;
            return;
        }
    }
};

const ShutdownRpcCtx = struct {
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err: ?anyerror = null,

    fn run(ctx: *ShutdownRpcCtx) void {
        defer ctx.done.store(true, .seq_cst);

        var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
        defer {
            if (debug_allocator.deinit() == .leak and ctx.err == null) {
                ctx.err = error.MemoryLeakDetected;
            }
        }
        const allocator = debug_allocator.allocator();

        var client = Client.init(allocator) catch |err| {
            ctx.err = err;
            return;
        };
        defer client.deinit();

        var resp = client.shutdown() catch |err| {
            ctx.err = err;
            return;
        };
        resp.deinit();
    }
};

fn waitForAtomicTrue(flag: *const std.atomic.Value(bool), timeout_ms: i64) !void {
    const deadline = std.time.milliTimestamp() + timeout_ms;
    while (!flag.load(.seq_cst) and std.time.milliTimestamp() < deadline) {
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    try std.testing.expect(flag.load(.seq_cst));
}

fn waitForRequestSent(request_sent: *const std.atomic.Value(bool)) !void {
    try waitForAtomicTrue(request_sent, 3000);
}

fn waitForPendingWaitCountWithin(h: *const TestHarness, expected: u32, timeout_ms: i64) !void {
    const deadline = std.time.milliTimestamp() + timeout_ms;
    while (h.daemon_inst.pendingWaitCount() != expected and std.time.milliTimestamp() < deadline) {
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(expected, h.daemon_inst.pendingWaitCount());
}

fn waitForPendingWaitCount(h: *const TestHarness, expected: u32) !void {
    try waitForPendingWaitCountWithin(h, expected, 3000);
}

fn waitForPendingWait(h: *const TestHarness, ctx: *const PendingWaitCtx) !void {
    try waitForRequestSent(&ctx.request_sent);
    try waitForPendingWaitCount(h, 1);
}

fn waitForSessionGone(h: *TestHarness, session_id: []const u8, timeout_ms: i64) !void {
    const deadline = std.time.milliTimestamp() + timeout_ms;
    while (true) {
        var info_resp = try h.client_inst.sessionInfo(session_id);
        defer info_resp.deinit();

        if (!info_resp.value.success) {
            try std.testing.expectEqual(
                protocol.ErrorCode.session_not_found,
                info_resp.value.@"error".?.code,
            );
            return;
        }

        if (std.time.milliTimestamp() >= deadline) return error.SessionStillActive;
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
}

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

test "e2e wait does not block list" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("cat");
    defer h.allocator.free(sid);

    var ctx: PendingWaitCtx = .{
        .session = sid,
        .pattern = "__UNBLOCK_LIST__",
        .timeout_ms = 3000,
    };
    const wait_thread = try std.Thread.spawn(.{}, PendingWaitCtx.run, .{&ctx});
    var wait_joined = false;
    defer if (!wait_joined) wait_thread.join();

    try waitForPendingWait(&h, &ctx);

    var list_client = try Client.init(h.allocator);
    defer list_client.deinit();

    var timer = try std.time.Timer.start();
    var list_resp = try list_client.listSessions();
    defer list_resp.deinit();
    const elapsed_ms = timer.read() / std.time.ns_per_ms;

    try std.testing.expect(list_resp.value.success);
    try std.testing.expect(elapsed_ms < 1000);
    try std.testing.expect(!ctx.wait_done.load(.seq_cst));

    var unblock_resp = try h.client_inst.sendText(sid, "__UNBLOCK_LIST__");
    defer unblock_resp.deinit();
    try std.testing.expect(unblock_resp.value.success);

    wait_thread.join();
    wait_joined = true;
    if (ctx.err) |err| return err;
    try std.testing.expect(ctx.success);
    try std.testing.expect(ctx.found);
}

test "e2e wait does not block screenshot" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("printf ready; cat");
    defer h.allocator.free(sid);

    var ready_resp = try h.client_inst.wait(sid, "ready", false, 2000, null);
    defer ready_resp.deinit();
    try std.testing.expect(ready_resp.value.result.?.wait.found);

    var ctx: PendingWaitCtx = .{
        .session = sid,
        .pattern = "__UNBLOCK_SCREENSHOT__",
        .timeout_ms = 3000,
    };
    const wait_thread = try std.Thread.spawn(.{}, PendingWaitCtx.run, .{&ctx});
    var wait_joined = false;
    defer if (!wait_joined) wait_thread.join();

    try waitForPendingWait(&h, &ctx);

    var screenshot_client = try Client.init(h.allocator);
    defer screenshot_client.deinit();

    var timer = try std.time.Timer.start();
    var ss_resp = try screenshot_client.screenshot(sid, .text);
    defer ss_resp.deinit();
    const elapsed_ms = timer.read() / std.time.ns_per_ms;

    try std.testing.expect(ss_resp.value.success);
    try std.testing.expect(elapsed_ms < 1000);
    try std.testing.expect(!ctx.wait_done.load(.seq_cst));
    try std.testing.expect(std.mem.indexOf(u8, ss_resp.value.result.?.screenshot.content, "ready") != null);

    var unblock_resp = try h.client_inst.sendText(sid, "__UNBLOCK_SCREENSHOT__");
    defer unblock_resp.deinit();
    try std.testing.expect(unblock_resp.value.success);

    wait_thread.join();
    wait_joined = true;
    if (ctx.err) |err| return err;
    try std.testing.expect(ctx.success);
    try std.testing.expect(ctx.found);
}

test "e2e wait does not block kill" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("cat");
    defer h.allocator.free(sid);

    var ctx: PendingWaitCtx = .{
        .session = sid,
        .pattern = "__UNBLOCK_KILL__",
        .timeout_ms = 3000,
    };
    const wait_thread = try std.Thread.spawn(.{}, PendingWaitCtx.run, .{&ctx});
    var wait_joined = false;
    defer if (!wait_joined) wait_thread.join();

    try waitForPendingWait(&h, &ctx);

    var kill_client = try Client.init(h.allocator);
    defer kill_client.deinit();

    try std.testing.expect(!ctx.wait_done.load(.seq_cst));

    var timer = try std.time.Timer.start();
    var kill_resp = try kill_client.closeSession(sid);
    defer kill_resp.deinit();
    const elapsed_ms = timer.read() / std.time.ns_per_ms;

    try std.testing.expect(kill_resp.value.success);
    try std.testing.expect(elapsed_ms < 1000);

    wait_thread.join();
    wait_joined = true;
    if (ctx.err) |err| return err;
    try std.testing.expect(!ctx.success);
    try std.testing.expectEqual(@as(?protocol.ErrorCode, .session_not_found), ctx.error_code);
}

test "e2e second wait client is accepted while first waits" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid_one = try h.spawn("cat");
    defer h.allocator.free(sid_one);
    const sid_two = try h.spawn("cat");
    defer h.allocator.free(sid_two);

    var ctx_one: PendingWaitCtx = .{
        .session = sid_one,
        .pattern = "__UNBLOCK_ONE__",
        .timeout_ms = 3000,
    };
    const wait_thread_one = try std.Thread.spawn(.{}, PendingWaitCtx.run, .{&ctx_one});
    var joined_one = false;
    defer if (!joined_one) wait_thread_one.join();

    try waitForPendingWait(&h, &ctx_one);
    try std.testing.expect(!ctx_one.wait_done.load(.seq_cst));

    var ctx_two: PendingWaitCtx = .{
        .session = sid_two,
        .pattern = "__UNBLOCK_TWO__",
        .timeout_ms = 3000,
    };
    const wait_thread_two = try std.Thread.spawn(.{}, PendingWaitCtx.run, .{&ctx_two});
    var joined_two = false;
    defer if (!joined_two) wait_thread_two.join();

    try waitForRequestSent(&ctx_two.request_sent);
    try waitForPendingWaitCount(&h, 2);
    try std.testing.expect(!ctx_two.wait_done.load(.seq_cst));

    var send_one = try h.client_inst.sendText(sid_one, "__UNBLOCK_ONE__");
    defer send_one.deinit();
    try std.testing.expect(send_one.value.success);

    try waitForAtomicTrue(&ctx_one.wait_done, 3000);
    try std.testing.expect(!ctx_two.wait_done.load(.seq_cst));
    try waitForPendingWaitCount(&h, 1);

    var send_two = try h.client_inst.sendText(sid_two, "__UNBLOCK_TWO__");
    defer send_two.deinit();
    try std.testing.expect(send_two.value.success);

    wait_thread_one.join();
    joined_one = true;
    wait_thread_two.join();
    joined_two = true;

    if (ctx_one.err) |err| return err;
    if (ctx_two.err) |err| return err;
    try std.testing.expect(ctx_one.success and ctx_one.found);
    try std.testing.expect(ctx_two.success and ctx_two.found);
}

test "e2e two concurrent clients can both make progress" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid_one = try h.spawn("cat");
    defer h.allocator.free(sid_one);
    const sid_two = try h.spawn("cat");
    defer h.allocator.free(sid_two);

    var wait_one: PendingWaitCtx = .{
        .session = sid_one,
        .pattern = "__BOTH_PROGRESS_ONE__",
        .timeout_ms = 3000,
    };
    const wait_thread_one = try std.Thread.spawn(.{}, PendingWaitCtx.run, .{&wait_one});
    var joined_one = false;
    defer if (!joined_one) wait_thread_one.join();

    var wait_two: PendingWaitCtx = .{
        .session = sid_two,
        .pattern = "__BOTH_PROGRESS_TWO__",
        .timeout_ms = 3000,
    };
    const wait_thread_two = try std.Thread.spawn(.{}, PendingWaitCtx.run, .{&wait_two});
    var joined_two = false;
    defer if (!joined_two) wait_thread_two.join();

    try waitForRequestSent(&wait_one.request_sent);
    try waitForRequestSent(&wait_two.request_sent);
    try waitForPendingWaitCount(&h, 2);

    var send_one: SendTextCtx = .{
        .session_id = sid_one,
        .text = "__BOTH_PROGRESS_ONE__",
    };
    var send_two: SendTextCtx = .{
        .session_id = sid_two,
        .text = "__BOTH_PROGRESS_TWO__",
    };
    const send_thread_one = try std.Thread.spawn(.{}, SendTextCtx.run, .{&send_one});
    var send_joined_one = false;
    defer if (!send_joined_one) send_thread_one.join();
    const send_thread_two = try std.Thread.spawn(.{}, SendTextCtx.run, .{&send_two});
    var send_joined_two = false;
    defer if (!send_joined_two) send_thread_two.join();

    try waitForAtomicTrue(&send_one.done, 3000);
    try waitForAtomicTrue(&send_two.done, 3000);
    send_thread_one.join();
    send_joined_one = true;
    send_thread_two.join();
    send_joined_two = true;

    try waitForAtomicTrue(&wait_one.wait_done, 3000);
    try waitForAtomicTrue(&wait_two.wait_done, 3000);
    wait_thread_one.join();
    joined_one = true;
    wait_thread_two.join();
    joined_two = true;

    if (send_one.err) |err| return err;
    if (send_two.err) |err| return err;
    if (wait_one.err) |err| return err;
    if (wait_two.err) |err| return err;
    try std.testing.expect(wait_one.success and wait_one.found);
    try std.testing.expect(wait_two.success and wait_two.found);
}

test "e2e resize storm keeps daemon responsive" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("cat");
    defer h.allocator.free(sid);

    var storm: ResizeStormCtx = .{
        .session_id = sid,
        .iterations = 64,
    };
    const storm_thread = try std.Thread.spawn(.{}, ResizeStormCtx.run, .{&storm});
    var storm_joined = false;
    defer if (!storm_joined) storm_thread.join();

    try waitForAtomicTrue(&storm.started, 3000);

    var probe_client = try Client.init(h.allocator);
    defer probe_client.deinit();

    var probe_index: usize = 0;
    while (probe_index < 8) : (probe_index += 1) {
        var timer = try std.time.Timer.start();
        var list_resp = try probe_client.listSessions();
        const elapsed_ms = timer.read() / std.time.ns_per_ms;

        try std.testing.expect(list_resp.value.success);
        try std.testing.expect(elapsed_ms < 1000);
        list_resp.deinit();
    }

    try waitForAtomicTrue(&storm.done, 3000);
    storm_thread.join();
    storm_joined = true;
    if (storm.err) |err| return err;

    var info_resp = try h.client_inst.sessionInfo(sid);
    defer info_resp.deinit();
    try std.testing.expect(info_resp.value.success);
}

test "e2e default wait binds to session at registration time" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid_one = try h.spawn("cat");
    defer h.allocator.free(sid_one);

    var ctx: PendingWaitCtx = .{
        .session = null,
        .pattern = "__DEFAULT_WAIT_BOUND__",
        .timeout_ms = 3000,
    };
    const wait_thread = try std.Thread.spawn(.{}, PendingWaitCtx.run, .{&ctx});
    var wait_joined = false;
    defer if (!wait_joined) wait_thread.join();

    try waitForPendingWait(&h, &ctx);

    const sid_two = try h.spawn("printf __DEFAULT_WAIT_BOUND__; cat");
    defer h.allocator.free(sid_two);

    var wait_two = try h.client_inst.wait(sid_two, "__DEFAULT_WAIT_BOUND__", false, 2000, null);
    defer wait_two.deinit();
    try std.testing.expect(wait_two.value.result.?.wait.found);
    try std.testing.expect(!ctx.wait_done.load(.seq_cst));
    try waitForPendingWaitCount(&h, 1);

    var unblock_resp = try h.client_inst.sendText(sid_one, "__DEFAULT_WAIT_BOUND__");
    defer unblock_resp.deinit();
    try std.testing.expect(unblock_resp.value.success);

    wait_thread.join();
    wait_joined = true;
    if (ctx.err) |err| return err;
    try std.testing.expect(ctx.success);
    try std.testing.expect(ctx.found);
}

test "e2e closing session with active completions keeps daemon usable" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("cat");
    defer h.allocator.free(sid);

    var ctx: PendingWaitCtx = .{
        .session = sid,
        .pattern = "__TEARDOWN_ACTIVE_COMPLETION__",
        .timeout_ms = 3000,
    };
    const wait_thread = try std.Thread.spawn(.{}, PendingWaitCtx.run, .{&ctx});
    var wait_joined = false;
    defer if (!wait_joined) wait_thread.join();

    try waitForPendingWait(&h, &ctx);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
    try std.testing.expect(close_resp.value.success);

    wait_thread.join();
    wait_joined = true;
    if (ctx.err) |err| return err;
    try std.testing.expect(!ctx.success);
    try std.testing.expectEqual(@as(?protocol.ErrorCode, .session_not_found), ctx.error_code);
    try waitForSessionGone(&h, sid, 3000);

    const sid_two = try h.spawn("printf __POST_CLOSE_OK__; cat");
    defer h.allocator.free(sid_two);

    var wait_two = try h.client_inst.wait(sid_two, "__POST_CLOSE_OK__", false, 2000, null);
    defer wait_two.deinit();
    try std.testing.expect(wait_two.value.result.?.wait.found);
}

test "e2e closing wait client removes pending waiter" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("cat");
    defer h.allocator.free(sid);

    var ctx: HeldWaitCtx = .{
        .session_id = sid,
        .pattern = "__HELD_WAIT__",
        .timeout_ms = 30_000,
    };
    const wait_thread = try std.Thread.spawn(.{}, HeldWaitCtx.run, .{&ctx});
    var wait_joined = false;
    defer if (!wait_joined) wait_thread.join();

    try waitForRequestSent(&ctx.request_sent);
    try waitForPendingWaitCount(&h, 1);

    ctx.close_requested.store(true, .seq_cst);
    wait_thread.join();
    wait_joined = true;
    if (ctx.err) |err| return err;

    try waitForPendingWaitCountWithin(&h, 0, 1000);

    var list_client = try Client.init(h.allocator);
    defer list_client.deinit();
    var list_resp = try list_client.listSessions();
    defer list_resp.deinit();
    try std.testing.expect(list_resp.value.success);
}

test "e2e shutdown succeeds with active waits and sessions" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("cat");
    defer h.allocator.free(sid);

    var ctx_one: ShutdownWaitCtx = .{
        .session_id = sid,
        .pattern = "__SHUTDOWN_ONE__",
        .timeout_ms = 30_000,
    };
    const wait_thread_one = try std.Thread.spawn(.{}, ShutdownWaitCtx.run, .{&ctx_one});
    var joined_one = false;
    defer if (!joined_one) wait_thread_one.join();

    try waitForRequestSent(&ctx_one.request_sent);
    try waitForPendingWaitCount(&h, 1);

    var ctx_two: ShutdownWaitCtx = .{
        .session_id = sid,
        .pattern = "__SHUTDOWN_TWO__",
        .timeout_ms = 30_000,
    };
    const wait_thread_two = try std.Thread.spawn(.{}, ShutdownWaitCtx.run, .{&ctx_two});
    var joined_two = false;
    defer if (!joined_two) wait_thread_two.join();

    try waitForRequestSent(&ctx_two.request_sent);
    try waitForPendingWaitCount(&h, 2);

    var shutdown_client = try Client.init(h.allocator);
    defer shutdown_client.deinit();

    var timer = try std.time.Timer.start();
    var shutdown_resp = try shutdown_client.shutdown();
    defer shutdown_resp.deinit();
    const elapsed_ms = timer.read() / std.time.ns_per_ms;

    try std.testing.expect(shutdown_resp.value.success);
    try std.testing.expect(elapsed_ms < 1000);

    var post_shutdown_client = try Client.init(h.allocator);
    defer post_shutdown_client.deinit();
    try std.testing.expect(!post_shutdown_client.tryConnect());

    try h.waitForRunDone(3000);
    try waitForPendingWaitCountWithin(&h, 0, 1000);
    try std.testing.expectEqual(@as(u32, 0), h.daemon_inst.sessions.count());

    waitForAtomicTrue(&ctx_one.done, 1000) catch |err| {
        ctx_one.force_close_requested.store(true, .seq_cst);
        ctx_two.force_close_requested.store(true, .seq_cst);
        wait_thread_one.join();
        joined_one = true;
        wait_thread_two.join();
        joined_two = true;
        return err;
    };
    waitForAtomicTrue(&ctx_two.done, 1000) catch |err| {
        ctx_one.force_close_requested.store(true, .seq_cst);
        ctx_two.force_close_requested.store(true, .seq_cst);
        wait_thread_one.join();
        joined_one = true;
        wait_thread_two.join();
        joined_two = true;
        return err;
    };

    wait_thread_one.join();
    joined_one = true;
    wait_thread_two.join();
    joined_two = true;

    if (ctx_one.err) |err| return err;
    if (ctx_two.err) |err| return err;
    try std.testing.expect(ctx_one.server_closed);
    try std.testing.expect(ctx_two.server_closed);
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

    {
        var info_resp = try h.client_inst.sessionInfo(sid);
        defer info_resp.deinit();
        try std.testing.expect(info_resp.value.success);
        try std.testing.expect(info_resp.value.result.?.session_detail.alive);
    }

    var sig_resp = try h.client_inst.sendSignal(sid, "TERM");
    defer sig_resp.deinit();
    try std.testing.expect(sig_resp.value.success);

    std.Thread.sleep(500 * std.time.ns_per_ms);

    var info_resp = try h.client_inst.sessionInfo(sid);
    defer info_resp.deinit();
    if (info_resp.value.success) {
        try std.testing.expect(!info_resp.value.result.?.session_detail.alive);
    } else {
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

test "e2e resize burst converges to final dimensions" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("sleep 300");
    defer h.allocator.free(sid);

    const sizes = [_]struct { cols: u16, rows: u16 }{
        .{ .cols = 81, .rows = 25 },
        .{ .cols = 100, .rows = 30 },
        .{ .cols = 140, .rows = 45 },
        .{ .cols = 96, .rows = 28 },
    };

    for (sizes) |size| {
        var resize_resp = try h.client_inst.resize(sid, size.cols, size.rows);
        try std.testing.expect(resize_resp.value.success);
        resize_resp.deinit();
    }

    var info_resp = try h.client_inst.sessionInfo(sid);
    defer info_resp.deinit();
    const detail = info_resp.value.result.?.session_detail;
    try std.testing.expectEqual(sizes[sizes.len - 1].cols, detail.cols);
    try std.testing.expectEqual(sizes[sizes.len - 1].rows, detail.rows);

    var close_resp = try h.client_inst.closeSession(sid);
    defer close_resp.deinit();
}

test "e2e named sessions resolve by name" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawnNamed("editor", "sleep 300");
    defer h.allocator.free(sid);

    var info_resp = try h.client_inst.sessionInfo("editor");
    defer info_resp.deinit();
    try std.testing.expect(info_resp.value.success);
    try std.testing.expectEqualStrings("editor", info_resp.value.result.?.session_detail.name.?);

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

test "e2e invalid compound send does not partially deliver text" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("cat");
    defer h.allocator.free(sid);

    var send_resp = try h.client_inst.request(.{
        .send = .{
            .session = sid,
            .text = "bootty-partial-send-check",
            .keys = &[_]protocol.KeyEventParams{
                .{ .key = "" },
            },
        },
    });
    defer send_resp.deinit();
    try std.testing.expect(!send_resp.value.success);
    try std.testing.expectEqual(protocol.ErrorCode.invalid_input, send_resp.value.@"error".?.code);

    var wait_resp = try h.client_inst.wait(sid, "bootty-partial-send-check", false, 250, null);
    defer wait_resp.deinit();
    try std.testing.expect(wait_resp.value.success);
    try std.testing.expect(!wait_resp.value.result.?.wait.found);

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

    {
        var info_resp = try h.client_inst.sessionInfo("victim");
        defer info_resp.deinit();
        try std.testing.expect(info_resp.value.success);
        try std.testing.expect(info_resp.value.result.?.session_detail.alive);
    }

    var kill_resp = try h.client_inst.closeSession("victim");
    defer kill_resp.deinit();
    try std.testing.expect(kill_resp.value.success);

    std.Thread.sleep(300 * std.time.ns_per_ms);

    var info_resp = try h.client_inst.sessionInfo("victim");
    defer info_resp.deinit();
    try std.testing.expect(!info_resp.value.success);
}

test "e2e PTY EOF cleans up session" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const record_path = try std.fmt.allocPrint(
        h.allocator,
        ".zig-cache/tmp/{s}/eof.cast",
        .{h.tmp.sub_path},
    );
    defer h.allocator.free(record_path);

    var spawn_resp = try h.client_inst.spawn(
        "/bin/sh",
        &[_][]const u8{ "-c", "printf 'EOFDONE'" },
        null,
        null,
        null,
        null,
        null,
        record_path,
    );
    defer spawn_resp.deinit();
    const sid = try h.allocator.dupe(u8, spawn_resp.value.result.?.session_created.session_id);
    defer h.allocator.free(sid);

    try waitForSessionGone(&h, sid, 3000);
    try std.testing.expectEqual(@as(u32, 0), h.daemon_inst.sessions.count());

    const content = try std.fs.cwd().readFileAlloc(h.allocator, record_path, 1024 * 1024);
    defer h.allocator.free(content);
    try std.testing.expect(std.mem.indexOf(u8, content, "EOFDONE") != null);
}

test "e2e PTY EOF removes session after stdio rebind" {
    var h = try TestHarness.setup();
    defer h.teardown();
    try h.start();

    const sid = try h.spawn("exec </dev/null >/dev/null 2>&1; sleep 1");
    defer h.allocator.free(sid);

    try waitForSessionGone(&h, sid, 3000);
    try std.testing.expectEqual(@as(u32, 0), h.daemon_inst.sessions.count());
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

    var info_resp = try h.client_inst.sessionInfo(sid);
    defer info_resp.deinit();
    try std.testing.expect(info_resp.value.success);
    try std.testing.expect(info_resp.value.result.?.session_detail.recording);
    try std.testing.expect(!info_resp.value.result.?.session_detail.recording_failed);

    var list_resp = try h.client_inst.listSessions();
    defer list_resp.deinit();
    try std.testing.expect(list_resp.value.success);
    var saw_recording = false;
    for (list_resp.value.result.?.sessions) |session_info| {
        if (std.mem.eql(u8, session_info.id, sid)) {
            saw_recording = true;
            try std.testing.expect(session_info.recording);
            try std.testing.expect(!session_info.recording_failed);
        }
    }
    try std.testing.expect(saw_recording);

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
