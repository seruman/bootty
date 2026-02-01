//! Daemon server - listens on Unix socket, manages sessions.
//! Auto-starts on first client command, shuts down after idle timeout.

const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
const session_mod = @import("session.zig");
const SessionManager = session_mod.SessionManager;
const Session = session_mod.Session;
const protocol = @import("protocol.zig");
const screen_export = @import("export.zig");
const input = @import("input.zig");
const mvzr = @import("mvzr");
const log = std.log.scoped(.daemon);

pub const Daemon = struct {
    allocator: Allocator,
    sessions: SessionManager,
    socket_path: []const u8,
    pid_path: []const u8,
    server_fd: ?posix.socket_t = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    last_activity: i64 = 0,
    watch_threads: std.array_list.Managed(std.Thread) = undefined,

    const idle_timeout_secs = 300; // 5 minutes
    const max_request_size = 64 * 1024; // 64 KB
    const client_read_timeout_ms = 5000;
    const max_response_bytes = 512 * 1024; // 512 KB
    const screenshot_chunk_bytes = 64 * 1024;
    const resize_coalesce_ms = 25;

    pub fn init(allocator: Allocator) !Daemon {
        const socket_path = try getSocketPath(allocator);
        errdefer allocator.free(socket_path);
        const pid_path = try getPidPath(allocator);

        return .{
            .allocator = allocator,
            .sessions = SessionManager.init(allocator),
            .socket_path = socket_path,
            .pid_path = pid_path,
            .last_activity = std.time.timestamp(),
            .watch_threads = std.array_list.Managed(std.Thread).init(allocator),
        };
    }

    pub fn deinit(self: *Daemon) void {
        self.stop();
        // Join all watch threads before destroying sessions, so watch
        // threads don't access freed terminal memory.
        for (self.watch_threads.items) |t| t.join();
        self.watch_threads.deinit();
        self.sessions.deinit();
        self.allocator.free(self.socket_path);
        self.allocator.free(self.pid_path);
    }

    /// Start the daemon server
    pub fn start(self: *Daemon) !void {
        // Remove stale socket if exists
        std.fs.cwd().deleteFile(self.socket_path) catch |err| {
            if (err != error.FileNotFound)
                log.warn("Failed to remove stale socket: {}", .{err});
        };

        // Create socket
        const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
        errdefer posix.close(fd);

        // Bind to socket path
        var addr: posix.sockaddr.un = .{ .path = undefined };
        if (self.socket_path.len >= addr.path.len) return error.SocketPathTooLong;
        @memcpy(addr.path[0..self.socket_path.len], self.socket_path);
        addr.path[self.socket_path.len] = 0;

        try posix.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
        try posix.listen(fd, 10);

        self.server_fd = fd;
        self.running.store(true, .seq_cst);

        // Write PID file
        try self.writePidFile();

        std.log.info("Daemon listening on {s}", .{self.socket_path});
    }

    /// Main server loop
    pub fn run(self: *Daemon) !void {
        const fd = self.server_fd orelse return error.NotStarted;

        // Set non-blocking for timeout handling
        const flags = try posix.fcntl(fd, posix.F.GETFL, 0);
        const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
        _ = try posix.fcntl(fd, posix.F.SETFL, flags | @as(usize, nonblock));

        while (self.running.load(.seq_cst)) {
            // Check idle timeout
            if (self.sessions.count() == 0) {
                const now = std.time.timestamp();
                if (now - self.last_activity > idle_timeout_secs) {
                    std.log.info("Idle timeout, shutting down", .{});
                    break;
                }
            }

            // Clean up dead sessions (log when sessions are cleaned)
            const count_before = self.sessions.count();
            self.sessions.cleanupDead();
            const count_after = self.sessions.count();
            if (count_before != count_after) {
                std.log.info("Cleaned up {} dead sessions", .{count_before - count_after});
            }

            // Accept connection (non-blocking)
            var client_addr: posix.sockaddr.un = undefined;
            var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr.un);

            const client_fd = posix.accept(fd, @ptrCast(&client_addr), &addr_len, 0) catch |err| {
                if (err == error.WouldBlock) {
                    // No pending connections, sleep briefly
                    std.Thread.sleep(10 * std.time.ns_per_ms);
                    continue;
                }
                return err;
            };

            self.last_activity = std.time.timestamp();

            // Make client socket blocking for simpler handling
            const client_flags = posix.fcntl(client_fd, posix.F.GETFL, 0) catch {
                posix.close(client_fd);
                continue;
            };
            var client_fl_o: posix.O = @bitCast(@as(u32, @intCast(client_flags)));
            client_fl_o.NONBLOCK = false;
            _ = posix.fcntl(client_fd, posix.F.SETFL, @as(u32, @bitCast(client_fl_o))) catch {
                posix.close(client_fd);
                continue;
            };

            // Handle client in same thread (simple blocking approach).
            // handleClient returns true if the fd was handed off (e.g. to
            // a watch thread) and should NOT be closed here.
            const handed_off = self.handleClient(client_fd) catch |err| blk: {
                std.log.err("Client error: {}", .{err});
                break :blk false;
            };

            if (!handed_off) posix.close(client_fd);
        }
    }

    /// Handle a single client connection.
    /// Returns true if the fd was handed off (watch thread) and should not be closed.
    fn handleClient(self: *Daemon, fd: posix.socket_t) !bool {
        var buf: [max_request_size]u8 = undefined;
        const line = try self.readClientLine(fd, &buf);
        if (line.len == 0) return false;

        // Check if this is a watch command — needs special handling
        if (self.tryHandleWatch(fd, line)) return true;

        var response = self.handleRequest(line);
        defer self.freeResponse(&response);

        if (response.result) |result| {
            switch (result) {
                .screenshot => |screenshot| {
                    if (screenshot.content.len > max_response_bytes) {
                        try self.sendScreenshotStream(fd, response.id, screenshot);
                        return false;
                    }
                },
                else => {},
            }
        }

        try self.sendResponse(fd, response);
        return false;
    }

    /// Read a single JSON request line from the client into the provided buffer.
    fn readClientLine(self: *Daemon, fd: posix.socket_t, buf: *[max_request_size]u8) ![]const u8 {
        var total: usize = 0;
        const deadline = std.time.milliTimestamp() + client_read_timeout_ms;
        var poll_fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};

        while (total < buf.len) {
            const now = std.time.milliTimestamp();
            if (now >= deadline) {
                try self.sendErrorResponse(fd, "unknown", .timeout, "Request timeout");
                return error.ClientTimeout;
            }
            const remaining_ms: i32 = @intCast(@max(@as(i64, 1), deadline - now));
            const ready = try posix.poll(poll_fds[0..], remaining_ms);
            if (ready == 0) continue;
            const n = try posix.read(fd, buf[total..]);
            if (n == 0) break;
            total += n;
            if (std.mem.indexOfScalar(u8, buf[0..total], '\n')) |_| break;
        }

        if (total == 0) return "";

        if (std.mem.indexOfScalar(u8, buf[0..total], '\n') == null and total == buf.len) {
            try self.sendErrorResponse(fd, "unknown", .invalid_input, "Request too large");
            return error.RequestTooLarge;
        }

        const line_end = std.mem.indexOfScalar(u8, buf[0..total], '\n') orelse total;
        return buf[0..line_end];
    }

    /// Try to parse a watch command and spawn a watch thread.
    /// Returns true if the fd was handed off to the watch thread.
    fn tryHandleWatch(self: *Daemon, fd: posix.socket_t, line: []const u8) bool {
        const parsed = std.json.parseFromSlice(protocol.Request, self.allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch return false;
        defer parsed.deinit();

        const watch_params = switch (parsed.value.command) {
            .watch => |p| p,
            else => return false,
        };

        // Verify session exists before spawning thread
        var guard = self.sessions.resolve(watch_params.session) catch {
            self.sendErrorResponse(fd, parsed.value.id, .session_not_found, "Session not found") catch {};
            return false;
        };
        const session_ptr = guard.session;
        guard.deinit();

        // Send initial "subscribed" response
        const sub_response: protocol.Response = .{
            .id = parsed.value.id,
            .success = true,
            .result = .{ .ok = "Watching" },
        };
        self.sendResponse(fd, sub_response) catch return false;

        // Spawn watch thread — it owns the fd and will close it when done
        const ctx = self.allocator.create(WatchCtx) catch return false;
        ctx.* = .{
            .daemon = self,
            .fd = fd,
            .session = session_ptr,
        };

        const thread = std.Thread.spawn(.{}, watchThread, .{ctx}) catch {
            self.allocator.destroy(ctx);
            return false;
        };
        self.watch_threads.append(thread) catch {};

        return true;
    }

    fn sendResponse(self: *Daemon, fd: posix.socket_t, response: protocol.Response) !void {
        const response_json = protocol.serialize(self.allocator, response) catch |err| {
            std.log.err("Failed to serialize response: {}", .{err});
            return err;
        };
        defer self.allocator.free(response_json);

        try writeAll(fd, response_json);
        try writeAll(fd, "\n");
    }

    fn writeAll(fd: posix.socket_t, data: []const u8) !void {
        var written: usize = 0;
        while (written < data.len) {
            written += try posix.write(fd, data[written..]);
        }
    }

    fn sendErrorResponse(
        self: *Daemon,
        fd: posix.socket_t,
        id: []const u8,
        code: protocol.ErrorCode,
        message: []const u8,
    ) !void {
        const response: protocol.Response = .{
            .id = id,
            .success = false,
            .@"error" = .{ .code = code, .message = message },
        };
        try self.sendResponse(fd, response);
    }

    fn sendScreenshotStream(self: *Daemon, fd: posix.socket_t, id: []const u8, screenshot: protocol.Screenshot) !void {
        const begin: protocol.Response = .{
            .id = id,
            .success = true,
            .result = .{
                .screenshot_begin = .{
                    .format = screenshot.format,
                    .cols = screenshot.cols,
                    .rows = screenshot.rows,
                    .cursor = screenshot.cursor,
                    .total_bytes = @intCast(screenshot.content.len),
                },
            },
        };
        try self.sendResponse(fd, begin);

        var index: u32 = 0;
        var offset: usize = 0;
        while (offset < screenshot.content.len) {
            const next = @min(offset + screenshot_chunk_bytes, screenshot.content.len);
            const chunk: protocol.Response = .{
                .id = id,
                .success = true,
                .result = .{
                    .screenshot_chunk = .{
                        .index = index,
                        .data = screenshot.content[offset..next],
                    },
                },
            };
            try self.sendResponse(fd, chunk);
            index += 1;
            offset = next;
        }

        const end: protocol.Response = .{
            .id = id,
            .success = true,
            .result = .{
                .screenshot_end = .{
                    .chunks = index,
                    .total_bytes = @intCast(screenshot.content.len),
                },
            },
        };
        try self.sendResponse(fd, end);
    }

    /// Free dynamically allocated response data
    fn freeResponse(self: *Daemon, response: *protocol.Response) void {
        protocol.freeResponse(self.allocator, response);
    }

    /// Handle a parsed request
    fn handleRequest(self: *Daemon, json: []const u8) protocol.Response {
        const parsed = std.json.parseFromSlice(protocol.Request, self.allocator, json, .{
            .ignore_unknown_fields = true,
        }) catch {
            return .{
                .id = "unknown",
                .success = false,
                .@"error" = .{ .code = .invalid_input, .message = "Invalid JSON request" },
            };
        };
        defer parsed.deinit();

        const request = parsed.value;

        return switch (request.command) {
            .spawn => |params| self.handleSpawn(request.id, params),
            .send => |params| self.handleSend(request.id, params),
            .screenshot => |params| self.handleScreenshot(request.id, params),
            .resize => |params| self.handleResize(request.id, params),
            .wait => |params| self.handleWait(request.id, params),
            .scroll => |params| self.handleScroll(request.id, params),
            .kill => |params| self.handleClose(request.id, params),
            .info => |params| self.handleInfo(request.id, params),
            .signal => |params| self.handleSignal(request.id, params),
            .watch => errorResponse(request.id, .internal, "Watch handled elsewhere"),
            .list => self.handleList(request.id),
            .shutdown => self.handleShutdown(request.id),
        };
    }

    fn handleSpawn(self: *Daemon, id: []const u8, params: protocol.SpawnParams) protocol.Response {
        const command_list = self.buildSpawnCommand(params) orelse {
            return errorResponse(id, .spawn_failed, "Memory allocation failed");
        };
        defer command_list.deinit();

        const cols = params.cols orelse 80;
        const rows = params.rows orelse 24;

        if (cols == 0 or rows == 0) {
            return errorResponse(id, .invalid_input, "cols and rows must be non-zero");
        }

        const session_id = self.sessions.create(
            command_list.items,
            params.name,
            cols,
            rows,
            params.cwd,
            params.env,
        ) catch |err| {
            const msg = switch (err) {
                error.TooManySessions => "Too many sessions",
                error.DuplicateName => "Session name already exists",
                error.InvalidName => "Invalid session name (use alphanumeric, underscore, hyphen; max 64 chars)",
                else => "Failed to spawn session",
            };
            return errorResponse(id, .spawn_failed, msg);
        };

        return self.buildSpawnResponse(id, session_id, params, cols, rows);
    }

    /// Build the command list for spawning (shell + args).
    fn buildSpawnCommand(self: *Daemon, params: protocol.SpawnParams) ?std.array_list.Managed([]const u8) {
        const shell = params.shell orelse std.posix.getenv("SHELL") orelse "/bin/sh";
        var list = std.array_list.Managed([]const u8).init(self.allocator);

        list.append(shell) catch return null;

        if (params.args) |args| {
            for (args) |arg| {
                list.append(arg) catch {
                    list.deinit();
                    return null;
                };
            }
        } else {
            list.append("-i") catch {
                list.deinit();
                return null;
            };
        }
        return list;
    }

    /// Build the success response after session creation.
    fn buildSpawnResponse(
        self: *Daemon,
        id: []const u8,
        session_id: session_mod.SessionId,
        params: protocol.SpawnParams,
        cols: u16,
        rows: u16,
    ) protocol.Response {
        const id_str = session_id.toString();
        const id_copy = self.allocator.dupe(u8, &id_str) catch {
            return errorResponse(id, .internal, "Memory allocation failed");
        };
        const name_copy = if (params.name) |n| (self.allocator.dupe(u8, n) catch null) else null;
        const shell_copy = if (params.shell) |s| (self.allocator.dupe(u8, s) catch null) else null;

        return .{
            .id = id,
            .success = true,
            .result = .{ .session_created = .{
                .session_id = id_copy,
                .message = "Session created",
                .name = name_copy,
                .shell = shell_copy,
                .cols = cols,
                .rows = rows,
            } },
        };
    }

    fn handleSend(self: *Daemon, id: []const u8, params: protocol.SendParams) protocol.Response {
        var guard = self.sessions.resolve(params.session) catch {
            return errorResponse(id, .session_not_found, "Session not found");
        };
        defer guard.deinit();

        if (params.text) |text| {
            const encoded = input.encodeText(self.allocator, text) catch {
                return errorResponse(id, .internal, "Failed to encode text");
            };
            defer encoded.deinit(self.allocator);

            guard.session.pty.write(encoded.text) catch {
                return errorResponse(id, .internal, "Failed to write to PTY");
            };
        }

        if (params.keys) |keys| {
            guard.session.terminal_mutex.lock();
            var opts = input.KeyEncodeOptions.fromTerminal(&guard.session.terminal.inner);
            guard.session.terminal_mutex.unlock();
            // bootty is headless — there's no physical Option key, so when
            // a client sends Alt+<key> it means Alt, not macOS Option.
            opts.macos_option_as_alt = .true;
            var buf: [32]u8 = undefined;

            for (keys) |key| {
                if (input.encodeKey(key, opts, &buf)) |seq| {
                    guard.session.pty.write(seq) catch {
                        return errorResponse(id, .internal, "Failed to write to PTY");
                    };
                }
            }
        }

        if (params.mouse) |mouse| {
            return sendMouseEvent(id, guard.session, mouse);
        }

        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Input sent" },
        };
    }

    fn sendMouseEvent(id: []const u8, session: *Session, mouse: protocol.MouseEvent) protocol.Response {
        var buf: [32]u8 = undefined;
        const button: input.MouseButton = switch (mouse.button) {
            .left => .left,
            .right => .right,
            .middle => .middle,
            .scroll_up => .scroll_up,
            .scroll_down => .scroll_down,
        };

        const mods: input.Modifiers = if (mouse.modifiers) |m|
            .{ .shift = m.shift, .ctrl = m.ctrl, .alt = m.alt }
        else
            .{};

        if (input.encodeMouse(button, mouse.row, mouse.col, true, mods, .sgr, &buf)) |seq| {
            session.pty.write(seq) catch {
                return errorResponse(id, .internal, "Failed to write to PTY");
            };
        }

        // Scroll events are press-only, all others need a release.
        const is_scroll = mouse.button == .scroll_up or mouse.button == .scroll_down;
        if (!is_scroll) {
            const rel_row = mouse.end_row orelse mouse.row;
            const rel_col = mouse.end_col orelse mouse.col;
            if (input.encodeMouse(button, rel_row, rel_col, false, mods, .sgr, &buf)) |seq| {
                session.pty.write(seq) catch {
                    return errorResponse(id, .internal, "Failed to write to PTY");
                };
            }
        }

        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Input sent" },
        };
    }

    fn handleScreenshot(self: *Daemon, id: []const u8, params: protocol.ScreenshotParams) protocol.Response {
        // Brief sleep to let the background readThread process in-flight PTY data
        std.Thread.sleep(50 * std.time.ns_per_ms);

        var guard = self.sessions.resolve(params.session) catch {
            return errorResponse(id, .session_not_found, "Session not found");
        };
        defer guard.deinit();

        // Lock terminal mutex to prevent race with read thread
        guard.session.terminal_mutex.lock();
        defer guard.session.terminal_mutex.unlock();

        const screenshot = screen_export.exportScreen(
            self.allocator,
            &guard.session.terminal,
            params.format,
        ) catch {
            return errorResponse(id, .internal, "Failed to capture screenshot");
        };

        return .{
            .id = id,
            .success = true,
            .result = .{ .screenshot = screenshot },
        };
    }

    fn handleResize(self: *Daemon, id: []const u8, params: protocol.ResizeParams) protocol.Response {
        var guard = self.sessions.resolve(params.session) catch {
            return errorResponse(id, .session_not_found, "Session not found");
        };
        defer guard.deinit();

        const packed_size: u32 = (@as(u32, params.cols) << 16) | @as(u32, params.rows);
        guard.session.pending_resize.store(packed_size, .seq_cst);
        std.Thread.sleep(resize_coalesce_ms * std.time.ns_per_ms);

        const latest = guard.session.pending_resize.load(.seq_cst);
        const cols: u16 = @intCast(latest >> 16);
        const rows: u16 = @intCast(latest & 0xffff);

        if (cols == 0 or rows == 0) {
            return errorResponse(id, .invalid_input, "Invalid resize dimensions");
        }

        // Resize terminal emulator first (prepare the canvas), then PTY
        // (trigger SIGWINCH so the child redraws into the correctly-sized emulator)
        std.log.info("handleResize: cols={} rows={}", .{ cols, rows });
        const resize_result = resizeTerminal(guard.session, cols, rows);
        const in_band_size = resize_result.in_band_size orelse {
            return if (resize_result.already_sized)
                .{ .id = id, .success = true, .result = .{ .ok = "Resized" } }
            else
                errorResponse(id, .internal, "Failed to resize terminal");
        };

        guard.session.pty.resize(rows, cols) catch {
            return errorResponse(id, .internal, "Failed to resize PTY");
        };
        std.log.info("handleResize: PTY resized, readThread running={}", .{guard.session.running.load(.seq_cst)});

        if (in_band_size) {
            var buf: [64]u8 = undefined;
            const report = std.fmt.bufPrint(&buf, "\x1b[48;{};{};0;0t", .{ rows, cols }) catch null;
            if (report) |msg| {
                guard.session.pty.write(msg) catch |err| {
                    log.warn("Failed to send in-band size report: {}", .{err});
                };
            }
        }

        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Resized" },
        };
    }

    fn handleWait(self: *Daemon, id: []const u8, params: protocol.WaitParams) protocol.Response {
        const max_timeout_ms: u64 = 300_000; // 5 minutes
        const timeout_ms = @min(params.timeout_ms orelse 30000, max_timeout_ms);
        const start_time = std.time.milliTimestamp();
        const deadline = start_time + @as(i64, @intCast(timeout_ms));
        var regex: ?mvzr.Regex = null;

        if (params.regex) {
            regex = mvzr.Regex.compile(params.pattern) orelse {
                return errorResponse(id, .invalid_input, "Invalid regex pattern");
            };
        }

        while (std.time.milliTimestamp() < deadline) {
            // Scoped block to release guard before sleeping
            {
                var guard = self.sessions.resolve(params.session) catch {
                    return errorResponse(id, .session_not_found, "Session not found");
                };
                defer guard.deinit();

                // Lock terminal mutex to prevent race with read thread
                guard.session.terminal_mutex.lock();
                defer guard.session.terminal_mutex.unlock();

                const full_text = guard.session.terminal.plainText() catch {
                    return errorResponse(id, .internal, "Failed to get terminal text");
                };
                defer self.allocator.free(full_text);

                const text = if (params.row) |row|
                    extractRow(full_text, row)
                else
                    full_text;

                const match_result = self.matchWait(params, text, if (regex) |*r| r else null) catch {
                    return errorResponse(id, .internal, "Failed to match pattern");
                };

                if (match_result.found) {
                    const elapsed = @as(u64, @intCast(std.time.milliTimestamp() - start_time));
                    return .{
                        .id = id,
                        .success = true,
                        .result = .{
                            .wait = .{
                                .found = true,
                                .matched_text = match_result.text,
                                .elapsed_ms = elapsed,
                            },
                        },
                    };
                }
            } // Guard released here, before sleep

            std.Thread.sleep(100 * std.time.ns_per_ms);
        }

        const elapsed = @as(u64, @intCast(std.time.milliTimestamp() - start_time));
        return .{
            .id = id,
            .success = true,
            .result = .{
                .wait = .{
                    .found = false,
                    .elapsed_ms = elapsed,
                },
            },
        };
    }

    fn matchWait(
        self: *Daemon,
        params: protocol.WaitParams,
        text: []const u8,
        regex: ?*const mvzr.Regex,
    ) !struct { found: bool, text: ?[]const u8 } {
        if (regex) |re| {
            if (re.match(text)) |m| {
                const duped = self.allocator.dupe(u8, m.slice) catch {
                    return error.OutOfMemory;
                };
                return .{ .found = true, .text = duped };
            }
            return .{ .found = false, .text = null };
        }

        const found = std.mem.indexOf(u8, text, params.pattern) != null;
        return .{ .found = found, .text = null };
    }

    fn handleScroll(self: *Daemon, id: []const u8, params: protocol.ScrollParams) protocol.Response {
        // Limit scroll amount to prevent excessive requests
        const max_amount: u32 = 1000;
        if (params.amount > max_amount) {
            return errorResponse(id, .invalid_input, "Scroll amount exceeds maximum (1000)");
        }

        var guard = self.sessions.resolve(params.session) catch {
            return errorResponse(id, .session_not_found, "Session not found");
        };
        defer guard.deinit();

        // Get terminal size and scroll at center
        guard.session.terminal_mutex.lock();
        const cols = guard.session.terminal.cols;
        const rows = guard.session.terminal.rows;
        guard.session.terminal_mutex.unlock();
        const center_col: u16 = cols / 2;
        const center_row: u16 = rows / 2;

        const button: input.MouseButton = switch (params.direction) {
            .up => .scroll_up,
            .down => .scroll_down,
        };

        // Send scroll events
        var buf: [32]u8 = undefined;
        var i: u32 = 0;
        while (i < params.amount) : (i += 1) {
            if (input.encodeMouse(button, center_row, center_col, true, .{}, .sgr, &buf)) |seq| {
                guard.session.pty.write(seq) catch {
                    return errorResponse(id, .internal, "Failed to write to PTY");
                };
            }
        }

        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Scrolled" },
        };
    }

    fn handleClose(self: *Daemon, id: []const u8, params: protocol.CloseParams) protocol.Response {
        self.sessions.close(params.session) catch {
            return errorResponse(id, .session_not_found, "Session not found");
        };

        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Session closed" },
        };
    }

    fn handleSignal(self: *Daemon, id: []const u8, params: protocol.SignalParams) protocol.Response {
        const sig = parseSignal(params.signal) orelse {
            return errorResponse(id, .invalid_input, "Unknown signal");
        };

        var guard = self.sessions.resolve(params.session) catch {
            return errorResponse(id, .session_not_found, "Session not found");
        };
        defer guard.deinit();

        const pid = guard.session.pty.child_pid orelse {
            return errorResponse(id, .invalid_input, "Process not running");
        };

        posix.kill(pid, sig) catch {
            return errorResponse(id, .internal, "Failed to send signal");
        };

        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Signal sent" },
        };
    }

    fn handleInfo(self: *Daemon, id: []const u8, params: protocol.InfoParams) protocol.Response {
        const detail = self.sessions.getInfo(self.allocator, params.session) catch {
            return errorResponse(id, .session_not_found, "Session not found");
        };

        return .{
            .id = id,
            .success = true,
            .result = .{ .session_detail = detail },
        };
    }

    fn handleList(self: *Daemon, id: []const u8) protocol.Response {
        const infos = self.sessions.list(self.allocator) catch {
            return errorResponse(id, .internal, "Failed to list sessions");
        };

        return .{
            .id = id,
            .success = true,
            .result = .{ .sessions = infos },
        };
    }

    fn handleShutdown(self: *Daemon, id: []const u8) protocol.Response {
        self.running.store(false, .seq_cst);
        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Shutting down" },
        };
    }

    /// Stop the daemon
    pub fn stop(self: *Daemon) void {
        self.running.store(false, .seq_cst);

        if (self.server_fd) |fd| {
            posix.close(fd);
            self.server_fd = null;
        }

        // Clean up files
        std.fs.cwd().deleteFile(self.socket_path) catch |err| {
            if (err != error.FileNotFound)
                log.warn("Failed to remove socket: {}", .{err});
        };
        std.fs.cwd().deleteFile(self.pid_path) catch |err| {
            if (err != error.FileNotFound)
                log.warn("Failed to remove pid file: {}", .{err});
        };
    }

    fn writePidFile(self: *Daemon) !void {
        var buf: [16]u8 = undefined;
        const pid_str = try std.fmt.bufPrint(&buf, "{d}", .{std.c.getpid()});

        const file = try std.fs.cwd().createFile(self.pid_path, .{});
        defer file.close();
        try file.writeAll(pid_str);
    }
};

/// Resize terminal under lock. Returns whether in-band size reports are enabled.
/// On error: in_band_size is null and already_sized indicates no-op vs failure.
const ResizeResult = struct {
    in_band_size: ?bool,
    already_sized: bool,
};

fn resizeTerminal(s: *Session, cols: u16, rows: u16) ResizeResult {
    s.terminal_mutex.lock();
    defer s.terminal_mutex.unlock();

    if (cols == s.terminal.cols and rows == s.terminal.rows) {
        return .{ .in_band_size = null, .already_sized = true };
    }

    s.terminal.resize(cols, rows) catch {
        return .{ .in_band_size = null, .already_sized = false };
    };

    std.log.info("handleResize: terminal resized to {}x{}", .{ s.terminal.cols, s.terminal.rows });
    return .{
        .in_band_size = s.terminal.inner.modes.get(.in_band_size_reports),
        .already_sized = false,
    };
}

const WatchCtx = struct {
    daemon: *Daemon,
    fd: posix.socket_t,
    session: *Session,
};

/// Background thread that streams events to a watch client.
/// Polls session state every 200ms and sends output/exit events.
fn watchThread(ctx: *WatchCtx) void {
    defer {
        posix.close(ctx.fd);
        ctx.daemon.allocator.destroy(ctx);
    }

    var last_hash: u64 = 0;
    const id = "watch";

    while (ctx.daemon.running.load(.seq_cst) and ctx.session.running.load(.seq_cst)) {
        // Sleep in small increments so we notice shutdown quickly
        for (0..20) |_| {
            if (!ctx.daemon.running.load(.seq_cst)) return;
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }

        // Re-check after sleep before touching session data
        if (!ctx.daemon.running.load(.seq_cst)) return;
        if (!ctx.session.running.load(.seq_cst)) break;

        // Check for output changes
        const text = blk: {
            ctx.session.terminal_mutex.lock();
            defer ctx.session.terminal_mutex.unlock();
            break :blk ctx.session.terminal.plainText() catch continue;
        };
        defer ctx.daemon.allocator.free(text);

        const hash = std.hash.Wyhash.hash(0, text);
        if (hash != last_hash) {
            last_hash = hash;
            sendWatchEvent(ctx, id, .{
                .type = .output,
                .content = text,
            }) catch return;
        }
    }

    // Only access session if daemon is still running (session not freed)
    if (ctx.daemon.running.load(.seq_cst)) {
        const exit_code = ctx.session.pty.exitCode();
        sendWatchEvent(ctx, id, .{
            .type = .exit,
            .exit_code = exit_code,
        }) catch {};
    }
}

fn sendWatchEvent(ctx: *WatchCtx, id: []const u8, event: protocol.Event) !void {
    const response: protocol.Response = .{
        .id = id,
        .success = true,
        .result = .{ .event = event },
    };
    const json = protocol.serialize(ctx.daemon.allocator, response) catch return error.SerializeFailed;
    defer ctx.daemon.allocator.free(json);

    Daemon.writeAll(ctx.fd, json) catch return error.WriteFailed;
    Daemon.writeAll(ctx.fd, "\n") catch return error.WriteFailed;
}

/// Extract a single row from newline-delimited terminal text (0-indexed).
fn extractRow(text: []const u8, row: u16) []const u8 {
    var current_row: u16 = 0;
    var line_start: usize = 0;

    for (text, 0..) |ch, idx| {
        if (ch == '\n') {
            if (current_row == row) return text[line_start..idx];
            current_row += 1;
            line_start = idx + 1;
        }
    }

    // Last line (no trailing newline)
    if (current_row == row) return text[line_start..];
    return "";
}

/// Comptime mapping of signal names to their POSIX signal numbers.
const signal_map = .{
    .{ "HUP", posix.SIG.HUP },     .{ "INT", posix.SIG.INT },
    .{ "QUIT", posix.SIG.QUIT },   .{ "KILL", posix.SIG.KILL },
    .{ "TERM", posix.SIG.TERM },   .{ "USR1", posix.SIG.USR1 },
    .{ "USR2", posix.SIG.USR2 },   .{ "CONT", posix.SIG.CONT },
    .{ "STOP", posix.SIG.STOP },   .{ "TSTP", posix.SIG.TSTP },
    .{ "WINCH", posix.SIG.WINCH }, .{ "PIPE", posix.SIG.PIPE },
    .{ "ALRM", posix.SIG.ALRM },   .{ "CHLD", posix.SIG.CHLD },
};

/// Parse a signal name (e.g. "TERM", "SIGTERM") or number (e.g. "15") into a signal value.
fn parseSignal(name: []const u8) ?u6 {
    // Try numeric first
    if (std.fmt.parseInt(u6, name, 10)) |sig| {
        return sig;
    } else |_| {}

    // Strip optional "SIG" prefix and match against comptime map
    const bare = if (std.mem.startsWith(u8, name, "SIG")) name[3..] else name;

    inline for (signal_map) |entry| {
        if (std.ascii.eqlIgnoreCase(bare, entry[0])) return entry[1];
    }

    return null;
}

fn errorResponse(id: []const u8, code: protocol.ErrorCode, message: []const u8) protocol.Response {
    return .{
        .id = id,
        .success = false,
        .@"error" = .{ .code = code, .message = message },
    };
}

/// Get the socket path for the daemon
pub fn getSocketPath(allocator: Allocator) ![]const u8 {
    // Check environment variable first
    if (std.posix.getenv("BOOTTY_SOCKET")) |path| {
        return try allocator.dupe(u8, path);
    }

    // Use XDG_RUNTIME_DIR if available
    if (std.posix.getenv("XDG_RUNTIME_DIR")) |runtime_dir| {
        return try std.fmt.allocPrint(allocator, "{s}/bootty.sock", .{runtime_dir});
    }

    // Fall back to /tmp
    return allocator.dupe(u8, "/tmp/bootty.sock");
}

/// Get the PID file path
pub fn getPidPath(allocator: Allocator) ![]const u8 {
    if (std.posix.getenv("XDG_RUNTIME_DIR")) |runtime_dir| {
        return try std.fmt.allocPrint(allocator, "{s}/bootty.pid", .{runtime_dir});
    }
    return allocator.dupe(u8, "/tmp/bootty.pid");
}

/// Get the log file path
pub fn getLogPath(allocator: Allocator) ![]const u8 {
    if (std.posix.getenv("BOOTTY_LOG_PATH")) |path| {
        return try allocator.dupe(u8, path);
    }
    if (std.posix.getenv("XDG_RUNTIME_DIR")) |runtime_dir| {
        return try std.fmt.allocPrint(allocator, "{s}/bootty.log", .{runtime_dir});
    }
    return allocator.dupe(u8, "/tmp/bootty.log");
}

test "parseSignal handles numeric, named, prefixed, case-insensitive, and unknown" {
    const expect = std.testing.expectEqual;

    // Numeric
    try expect(@as(?u6, 15), parseSignal("15"));
    try expect(@as(?u6, 9), parseSignal("9"));

    // Named
    try expect(@as(?u6, posix.SIG.TERM), parseSignal("TERM"));
    try expect(@as(?u6, posix.SIG.KILL), parseSignal("KILL"));
    try expect(@as(?u6, posix.SIG.HUP), parseSignal("HUP"));

    // SIG prefix
    try expect(@as(?u6, posix.SIG.TERM), parseSignal("SIGTERM"));
    try expect(@as(?u6, posix.SIG.KILL), parseSignal("SIGKILL"));

    // Case insensitive
    try expect(@as(?u6, posix.SIG.TERM), parseSignal("term"));
    try expect(@as(?u6, posix.SIG.HUP), parseSignal("SIGhup"));

    // Unknown / invalid
    try expect(@as(?u6, null), parseSignal("BOGUS"));
    try expect(@as(?u6, null), parseSignal(""));
    try expect(@as(?u6, null), parseSignal("SIG"));
    // u6 max is 63, "99" overflows
    try expect(@as(?u6, null), parseSignal("99"));
}

/// Check if daemon is running
pub fn isDaemonRunning(allocator: Allocator) bool {
    const pid_path = getPidPath(allocator) catch return false;
    defer allocator.free(pid_path);

    const file = std.fs.cwd().openFile(pid_path, .{}) catch return false;
    defer file.close();

    var buf: [16]u8 = undefined;
    const len = file.readAll(&buf) catch return false;

    const pid = std.fmt.parseInt(posix.pid_t, buf[0..len], 10) catch return false;

    // Check if process exists
    const result = posix.kill(pid, 0);
    return result != error.ProcessNotFound;
}
