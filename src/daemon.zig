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
const xev = @import("xev");
const XevStream = xev.Stream(xev);
const log = std.log.scoped(.daemon);

pub const Daemon = struct {
    allocator: Allocator,
    sessions: SessionManager,
    socket_path: []const u8,
    pid_path: []const u8,
    server_fd: ?posix.socket_t = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    clients: std.AutoHashMap(posix.socket_t, *ClientConn),
    last_activity: i64 = 0,

    const idle_timeout_secs = 300; // 5 minutes
    const max_request_size = 64 * 1024; // 64 KB
    const client_read_timeout_ms = 5000;
    const client_write_timeout_ms = 5000;
    const max_response_bytes = 512 * 1024; // 512 KB
    const screenshot_chunk_bytes = 64 * 1024;
    const resize_coalesce_ms = 25;
    const loop_tick_ms = 10;
    const max_inflight_clients = 128;
    const wait_max_timeout_ms: u64 = 300_000;

    const ClientPhase = enum {
        reading,
        waiting,
        writing,
        closing,
    };

    const PendingWait = struct {
        id: []u8,
        session: ?[]u8,
        pattern: []u8,
        regex: bool,
        timeout_ms: u64,
        row: ?u16,
        start_time: i64,
        compiled: ?mvzr.Regex,

        fn deinit(self: *PendingWait, allocator: Allocator) void {
            allocator.free(self.id);
            if (self.session) |session| allocator.free(session);
            allocator.free(self.pattern);
        }
    };

    const ClientConn = struct {
        daemon: *Daemon,
        fd: posix.socket_t,
        stream: XevStream,
        read_completion: xev.Completion = .{},
        phase: ClientPhase = .reading,
        read_buf: [max_request_size]u8 = undefined,
        read_len: usize = 0,
        read_deadline: i64,
        write_buf: std.array_list.Managed(u8),
        write_pos: usize = 0,
        write_deadline: i64 = 0,
        pending_wait: ?PendingWait = null,

        fn init(daemon: *Daemon, fd: posix.socket_t) ClientConn {
            return .{
                .daemon = daemon,
                .fd = fd,
                .stream = XevStream.initFd(fd),
                .read_deadline = std.time.milliTimestamp() + client_read_timeout_ms,
                .write_buf = std.array_list.Managed(u8).init(daemon.allocator),
            };
        }

        fn deinit(self: *ClientConn) void {
            if (self.pending_wait) |*wait| wait.deinit(self.daemon.allocator);
            self.write_buf.deinit();
            self.stream.deinit();
            posix.close(self.fd);
        }
    };

    const AcceptContext = struct {
        daemon: *Daemon,
        loop: *xev.Loop,
    };

    pub fn init(allocator: Allocator) !Daemon {
        const socket_path = try getSocketPath(allocator);
        errdefer allocator.free(socket_path);
        const pid_path = try getPidPath(allocator);

        return .{
            .allocator = allocator,
            .sessions = SessionManager.init(allocator),
            .socket_path = socket_path,
            .pid_path = pid_path,
            .clients = std.AutoHashMap(posix.socket_t, *ClientConn).init(allocator),
            .last_activity = std.time.timestamp(),
        };
    }

    pub fn deinit(self: *Daemon) void {
        self.stop();
        self.closeAllClients();
        self.clients.deinit();
        self.sessions.deinit();
        self.allocator.free(self.socket_path);
        self.allocator.free(self.pid_path);
    }

    /// Start the daemon server.
    pub fn start(self: *Daemon) !void {
        std.fs.cwd().deleteFile(self.socket_path) catch |err| {
            if (err != error.FileNotFound)
                log.warn("Failed to remove stale socket: {}", .{err});
        };

        const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
        errdefer posix.close(fd);

        var addr: posix.sockaddr.un = .{ .path = undefined };
        if (self.socket_path.len >= addr.path.len) return error.SocketPathTooLong;
        @memcpy(addr.path[0..self.socket_path.len], self.socket_path);
        addr.path[self.socket_path.len] = 0;

        try posix.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
        try posix.listen(fd, 10);

        self.server_fd = fd;
        self.running.store(true, .seq_cst);
        try self.writePidFile();

        std.log.info("Daemon listening on {s}", .{self.socket_path});
    }

    /// Main server loop.
    /// Uses libxev for listener readiness and non-blocking client I/O.
    pub fn run(self: *Daemon) !void {
        const fd = self.server_fd orelse return error.NotStarted;
        try self.setSocketNonBlocking(fd, true);

        var loop = try xev.Loop.init(.{});
        defer loop.deinit();

        const listener = XevStream.initFd(fd);
        var accept_completion: xev.Completion = .{};
        var accept_ctx: AcceptContext = .{ .daemon = self, .loop = &loop };
        listener.poll(&loop, &accept_completion, .read, AcceptContext, &accept_ctx, onListenerReady);

        while (self.running.load(.seq_cst) or self.clients.count() > 0) {
            self.maintenanceTick();
            self.drivePendingWaits();
            self.driveClientWrites();
            self.handleReadTimeouts();
            self.cleanupClosedClients();
            try loop.run(.no_wait);
            std.Thread.sleep(loop_tick_ms * std.time.ns_per_ms);
        }

        self.closeAllClients();
    }

    fn onListenerReady(
        ctx: ?*AcceptContext,
        _: *xev.Loop,
        _: *xev.Completion,
        _: XevStream,
        result: xev.PollError!xev.PollEvent,
    ) xev.CallbackAction {
        const accept_ctx = ctx orelse return .rearm;
        if (!accept_ctx.daemon.running.load(.seq_cst)) return .disarm;

        _ = result catch |err| {
            log.err("Listener poll error: {}", .{err});
            return .rearm;
        };

        accept_ctx.daemon.acceptPendingClients(accept_ctx.loop);
        return .rearm;
    }

    fn maintenanceTick(self: *Daemon) void {
        if (self.sessions.count() == 0) {
            const now = std.time.timestamp();
            if (now - self.last_activity > idle_timeout_secs) {
                std.log.info("Idle timeout, shutting down", .{});
                self.running.store(false, .seq_cst);
                return;
            }
        }

        const count_before = self.sessions.count();
        self.sessions.cleanupDead();
        const count_after = self.sessions.count();
        if (count_before != count_after) {
            std.log.info("Cleaned up {} dead sessions", .{count_before - count_after});
        }
    }

    fn acceptPendingClients(self: *Daemon, loop: *xev.Loop) void {
        const fd = self.server_fd orelse return;

        while (true) {
            var client_addr: posix.sockaddr.un = undefined;
            var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr.un);
            const client_fd = posix.accept(fd, @ptrCast(&client_addr), &addr_len, 0) catch |err| {
                if (err != error.WouldBlock) log.err("Accept failed: {}", .{err});
                break;
            };

            self.last_activity = std.time.timestamp();
            self.addClient(loop, client_fd);
        }
    }

    fn addClient(self: *Daemon, loop: *xev.Loop, client_fd: posix.socket_t) void {
        if (self.clients.count() >= max_inflight_clients) {
            posix.close(client_fd);
            return;
        }

        self.setSocketNonBlocking(client_fd, true) catch {
            posix.close(client_fd);
            return;
        };

        const client = self.allocator.create(ClientConn) catch {
            posix.close(client_fd);
            return;
        };
        client.* = ClientConn.init(self, client_fd);

        self.clients.put(client_fd, client) catch {
            client.deinit();
            self.allocator.destroy(client);
            return;
        };

        self.armClientRead(loop, client);
    }

    fn armClientRead(self: *Daemon, loop: *xev.Loop, client: *ClientConn) void {
        _ = self;
        client.stream.poll(loop, &client.read_completion, .read, ClientConn, client, onClientReadable);
    }

    fn onClientReadable(
        client_opt: ?*ClientConn,
        loop: *xev.Loop,
        _: *xev.Completion,
        _: XevStream,
        result: xev.PollError!xev.PollEvent,
    ) xev.CallbackAction {
        const client = client_opt orelse return .disarm;
        const self = client.daemon;

        _ = result catch {
            self.markClientClosing(client);
            return .disarm;
        };

        const keep_reading = self.handleClientReadable(loop, client) catch {
            self.markClientClosing(client);
            return .disarm;
        };
        return if (keep_reading) .rearm else .disarm;
    }

    fn handleClientReadable(self: *Daemon, loop: *xev.Loop, client: *ClientConn) !bool {
        _ = loop;
        if (client.phase != .reading) return false;

        while (true) {
            if (std.mem.indexOfScalar(u8, client.read_buf[0..client.read_len], '\n')) |line_end| {
                try self.processClientRequest(client, client.read_buf[0..line_end]);
                return false;
            }

            if (client.read_len == client.read_buf.len) {
                try self.queueErrorForClient(client, "unknown", .invalid_input, "Request too large");
                self.beginClientWrite(client);
                return false;
            }

            const n = posix.read(client.fd, client.read_buf[client.read_len..]) catch |err| {
                if (err == error.WouldBlock) return true;
                return err;
            };
            if (n == 0) {
                self.markClientClosing(client);
                return false;
            }

            client.read_len += n;
            client.read_deadline = std.time.milliTimestamp() + client_read_timeout_ms;
        }
    }

    fn processClientRequest(self: *Daemon, client: *ClientConn, line: []const u8) !void {
        const parsed = std.json.parseFromSlice(protocol.Request, self.allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch {
            try self.queueErrorForClient(client, "unknown", .invalid_input, "Invalid JSON request");
            self.beginClientWrite(client);
            return;
        };
        defer parsed.deinit();

        const request = parsed.value;
        if (request.command == .wait) {
            try self.beginWait(client, request.id, request.command.wait);
            return;
        }

        var response = switch (request.command) {
            .spawn => |params| self.handleSpawn(request.id, params),
            .send => |params| self.handleSend(request.id, params),
            .screenshot => |params| self.handleScreenshot(request.id, params),
            .resize => |params| self.handleResize(request.id, params),
            .scroll => |params| self.handleScroll(request.id, params),
            .kill => |params| self.handleClose(request.id, params),
            .info => |params| self.handleInfo(request.id, params),
            .signal => |params| self.handleSignal(request.id, params),
            .list => self.handleList(request.id),
            .shutdown => self.handleShutdown(request.id),
            .wait => unreachable,
        };
        defer self.freeResponse(&response);

        try self.queueResponseForClient(client, response);
        self.beginClientWrite(client);
    }

    fn setSocketNonBlocking(self: *Daemon, fd: posix.socket_t, non_blocking: bool) !void {
        _ = self;
        const flags = try posix.fcntl(fd, posix.F.GETFL, 0);
        var fl_o: posix.O = @bitCast(@as(u32, @intCast(flags)));
        fl_o.NONBLOCK = non_blocking;
        _ = try posix.fcntl(fd, posix.F.SETFL, @as(u32, @bitCast(fl_o)));
    }

    fn beginClientWrite(self: *Daemon, client: *ClientConn) void {
        _ = self;
        client.phase = .writing;
        client.write_pos = 0;
        client.write_deadline = std.time.milliTimestamp() + client_write_timeout_ms;
    }

    fn beginWait(self: *Daemon, client: *ClientConn, id: []const u8, params: protocol.WaitParams) !void {
        const compiled: ?mvzr.Regex = if (params.regex)
            mvzr.Regex.compile(params.pattern) orelse {
                try self.queueErrorForClient(client, id, .invalid_input, "Invalid regex pattern");
                self.beginClientWrite(client);
                return;
            }
        else
            null;

        const pending: PendingWait = .{
            .id = try self.allocator.dupe(u8, id),
            .session = if (params.session) |session| try self.allocator.dupe(u8, session) else null,
            .pattern = try self.allocator.dupe(u8, params.pattern),
            .regex = params.regex,
            .timeout_ms = @min(params.timeout_ms orelse 30_000, wait_max_timeout_ms),
            .row = params.row,
            .start_time = std.time.milliTimestamp(),
            .compiled = compiled,
        };

        if (client.pending_wait) |*wait| wait.deinit(self.allocator);
        client.pending_wait = pending;
        client.phase = .waiting;
    }

    fn drivePendingWaits(self: *Daemon) void {
        var it = self.clients.valueIterator();
        while (it.next()) |client_ptr| {
            const client = client_ptr.*;
            if (client.phase != .waiting or client.pending_wait == null) continue;
            self.driveSingleWait(client);
        }
    }

    fn driveSingleWait(self: *Daemon, client: *ClientConn) void {
        const wait = &(client.pending_wait orelse return);
        const elapsed_ms: u64 = @intCast(std.time.milliTimestamp() - wait.start_time);

        var guard = self.sessions.resolve(wait.session) catch {
            self.queueErrorForClient(client, wait.id, .session_not_found, "Session not found") catch {
                self.markClientClosing(client);
                return;
            };
            self.finishWaitWithWrite(client);
            return;
        };
        defer guard.deinit();

        guard.session.terminal_mutex.lock();
        const full_text = guard.session.terminal.plainText() catch {
            guard.session.terminal_mutex.unlock();
            self.queueErrorForClient(client, wait.id, .internal, "Failed to get terminal text") catch {
                self.markClientClosing(client);
                return;
            };
            self.finishWaitWithWrite(client);
            return;
        };
        guard.session.terminal_mutex.unlock();
        defer self.allocator.free(full_text);

        const text = if (wait.row) |row| extractRow(full_text, row) else full_text;
        const params: protocol.WaitParams = .{
            .session = wait.session,
            .pattern = wait.pattern,
            .regex = wait.regex,
            .timeout_ms = wait.timeout_ms,
            .row = wait.row,
        };

        const match_result = self.matchWait(params, text, if (wait.compiled) |*r| r else null) catch {
            self.queueErrorForClient(client, wait.id, .internal, "Failed to match pattern") catch {
                self.markClientClosing(client);
                return;
            };
            self.finishWaitWithWrite(client);
            return;
        };

        if (match_result.found) {
            var response: protocol.Response = .{
                .id = wait.id,
                .success = true,
                .result = .{ .wait = .{
                    .found = true,
                    .matched_text = match_result.text,
                    .elapsed_ms = elapsed_ms,
                } },
            };
            defer protocol.freeResponse(self.allocator, &response);

            self.queueResponseForClient(client, response) catch {
                self.markClientClosing(client);
                return;
            };
            self.finishWaitWithWrite(client);
            return;
        }

        if (elapsed_ms < wait.timeout_ms) return;

        const timeout_response: protocol.Response = .{
            .id = wait.id,
            .success = true,
            .result = .{ .wait = .{
                .found = false,
                .elapsed_ms = elapsed_ms,
            } },
        };
        self.queueResponseForClient(client, timeout_response) catch {
            self.markClientClosing(client);
            return;
        };
        self.finishWaitWithWrite(client);
    }

    fn finishWaitWithWrite(self: *Daemon, client: *ClientConn) void {
        if (client.pending_wait) |*wait| wait.deinit(self.allocator);
        client.pending_wait = null;
        self.beginClientWrite(client);
    }

    fn driveClientWrites(self: *Daemon) void {
        var it = self.clients.valueIterator();
        while (it.next()) |client_ptr| {
            const client = client_ptr.*;
            if (client.phase != .writing) continue;
            self.driveSingleClientWrite(client);
        }
    }

    fn driveSingleClientWrite(self: *Daemon, client: *ClientConn) void {
        const now = std.time.milliTimestamp();
        if (now >= client.write_deadline) {
            self.markClientClosing(client);
            return;
        }

        while (client.write_pos < client.write_buf.items.len) {
            const n = posix.write(client.fd, client.write_buf.items[client.write_pos..]) catch |err| {
                if (err == error.WouldBlock) return;
                if (err == error.BrokenPipe or err == error.ConnectionResetByPeer) {
                    self.markClientClosing(client);
                    return;
                }
                self.markClientClosing(client);
                return;
            };
            if (n == 0) {
                self.markClientClosing(client);
                return;
            }

            client.write_pos += n;
            client.write_deadline = std.time.milliTimestamp() + client_write_timeout_ms;
        }

        self.markClientClosing(client);
    }

    fn handleReadTimeouts(self: *Daemon) void {
        const now = std.time.milliTimestamp();
        var it = self.clients.valueIterator();

        while (it.next()) |client_ptr| {
            const client = client_ptr.*;
            if (client.phase != .reading) continue;
            if (now < client.read_deadline) continue;

            self.queueErrorForClient(client, "unknown", .timeout, "Request timeout") catch {
                self.markClientClosing(client);
                continue;
            };
            self.beginClientWrite(client);
        }
    }

    fn queueResponseForClient(self: *Daemon, client: *ClientConn, response: protocol.Response) !void {
        if (response.result) |result| {
            switch (result) {
                .screenshot => |screenshot| {
                    if (screenshot.content.len > max_response_bytes) {
                        try self.queueScreenshotStreamForClient(client, response.id, screenshot);
                        return;
                    }
                },
                else => {},
            }
        }

        try self.queueSerializedResponse(client, response);
    }

    fn queueSerializedResponse(self: *Daemon, client: *ClientConn, response: protocol.Response) !void {
        const json = try protocol.serialize(self.allocator, response);
        defer self.allocator.free(json);

        try client.write_buf.appendSlice(json);
        try client.write_buf.append('\n');
    }

    fn queueErrorForClient(
        self: *Daemon,
        client: *ClientConn,
        id: []const u8,
        code: protocol.ErrorCode,
        message: []const u8,
    ) !void {
        const response: protocol.Response = .{
            .id = id,
            .success = false,
            .@"error" = .{ .code = code, .message = message },
        };
        try self.queueSerializedResponse(client, response);
    }

    fn queueScreenshotStreamForClient(
        self: *Daemon,
        client: *ClientConn,
        id: []const u8,
        screenshot: protocol.Screenshot,
    ) !void {
        const begin: protocol.Response = .{
            .id = id,
            .success = true,
            .result = .{ .screenshot_begin = .{
                .format = screenshot.format,
                .cols = screenshot.cols,
                .rows = screenshot.rows,
                .cursor = screenshot.cursor,
                .total_bytes = @intCast(screenshot.content.len),
            } },
        };
        try self.queueSerializedResponse(client, begin);

        var chunk_index: u32 = 0;
        var offset: usize = 0;
        while (offset < screenshot.content.len) {
            const next = @min(offset + screenshot_chunk_bytes, screenshot.content.len);
            const chunk: protocol.Response = .{
                .id = id,
                .success = true,
                .result = .{ .screenshot_chunk = .{
                    .index = chunk_index,
                    .data = screenshot.content[offset..next],
                } },
            };
            try self.queueSerializedResponse(client, chunk);
            chunk_index += 1;
            offset = next;
        }

        const end: protocol.Response = .{
            .id = id,
            .success = true,
            .result = .{ .screenshot_end = .{
                .chunks = chunk_index,
                .total_bytes = @intCast(screenshot.content.len),
            } },
        };
        try self.queueSerializedResponse(client, end);
    }

    fn markClientClosing(self: *Daemon, client: *ClientConn) void {
        _ = self;
        client.phase = .closing;
    }

    fn cleanupClosedClients(self: *Daemon) void {
        var to_remove = std.array_list.Managed(posix.socket_t).init(self.allocator);
        defer to_remove.deinit();

        var it = self.clients.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.phase == .closing) {
                to_remove.append(entry.key_ptr.*) catch break;
            }
        }

        for (to_remove.items) |fd| {
            if (self.clients.fetchRemove(fd)) |kv| {
                kv.value.deinit();
                self.allocator.destroy(kv.value);
            }
        }
    }

    fn closeAllClients(self: *Daemon) void {
        var it = self.clients.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.clients.clearRetainingCapacity();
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
            params.record_path,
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

            for (keys) |key_event| {
                const key_text = key_event.key orelse "";
                if (key_text.len == 0 and key_event.code == null) {
                    return errorResponse(id, .invalid_input, "Key event must include key or code");
                }

                const event: input.KeyEventInput = .{
                    .key = key_text,
                    .code = key_event.code,
                    .mods = .{
                        .shift = key_event.shiftKey,
                        .ctrl = key_event.ctrlKey,
                        .alt = key_event.altKey,
                        .super = key_event.metaKey,
                    },
                };

                if (input.encodeKeyEvent(event, opts, &buf)) |seq| {
                    guard.session.pty.write(seq) catch {
                        return errorResponse(id, .internal, "Failed to write to PTY");
                    };
                } else {
                    return errorResponse(id, .invalid_input, "Invalid key event");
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

    /// Stop the daemon.
    pub fn stop(self: *Daemon) void {
        self.running.store(false, .seq_cst);

        if (self.server_fd) |fd| {
            posix.close(fd);
            self.server_fd = null;
        }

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
    if (std.fmt.parseInt(u6, name, 10)) |sig| {
        return sig;
    } else |_| {}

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

/// Get the socket path for the daemon.
pub fn getSocketPath(allocator: Allocator) ![]const u8 {
    if (std.posix.getenv("BOOTTY_SOCKET")) |path| {
        return try allocator.dupe(u8, path);
    }

    if (std.posix.getenv("XDG_RUNTIME_DIR")) |runtime_dir| {
        return try std.fmt.allocPrint(allocator, "{s}/bootty.sock", .{runtime_dir});
    }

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

    try expect(@as(?u6, 15), parseSignal("15"));
    try expect(@as(?u6, 9), parseSignal("9"));

    try expect(@as(?u6, posix.SIG.TERM), parseSignal("TERM"));
    try expect(@as(?u6, posix.SIG.KILL), parseSignal("KILL"));
    try expect(@as(?u6, posix.SIG.HUP), parseSignal("HUP"));

    try expect(@as(?u6, posix.SIG.TERM), parseSignal("SIGTERM"));
    try expect(@as(?u6, posix.SIG.KILL), parseSignal("SIGKILL"));

    try expect(@as(?u6, posix.SIG.TERM), parseSignal("term"));
    try expect(@as(?u6, posix.SIG.HUP), parseSignal("SIGhup"));

    try expect(@as(?u6, null), parseSignal("BOGUS"));
    try expect(@as(?u6, null), parseSignal(""));
    try expect(@as(?u6, null), parseSignal("SIG"));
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
