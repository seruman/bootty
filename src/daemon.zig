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
const xev = @import("xev_api.zig");
const mvzr = @import("mvzr");
const log = std.log.scoped(.daemon);

pub const Daemon = struct {
    allocator: Allocator,
    sessions: SessionManager,
    socket_path: []const u8,
    pid_path: []const u8,
    server_fd: ?posix.socket_t = null,
    listener: ?xev.TCP = null,
    loop: xev.Loop,
    housekeeping_timer: xev.Timer,
    accept_completion: xev.Completion = .{},
    housekeeping_completion: xev.Completion = .{},

    // Owned by the daemon event loop thread. A connection lives in this list
    // from acceptCallback() until closeConnection(). Pending waits only borrow
    // a connection pointer, so closeConnection() must remove those waiters
    // before destroying the connection.
    connections: std.array_list.Managed(*ClientConnection),

    // Owned by the daemon event loop thread. Each watcher owns one in-flight
    // PTY read against a live Session and keeps that Session allocation alive
    // after detach until the final EOF/error callback marks it for destroy.
    pty_watchers: std.array_list.Managed(*PtyWatcher),

    // Owned by the daemon. Waiters are detached eagerly when their connection
    // closes, when the target session disappears, or when the wait resolves.
    // They resolve the session lazily by id instead of storing a session
    // pointer, so session teardown never depends on waiter lifetime.
    waiters: std.array_list.Managed(*PendingWait),

    // Child pids that outlived PTY ownership and still need waitpid() so the
    // daemon does not leave zombies behind after EOF/rebind or forced abandon.
    orphan_children: std.array_list.Managed(posix.pid_t),
    pending_wait_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    loop_thread_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    shutdown_requested: bool = false,
    last_activity: i64 = 0,

    const idle_timeout_secs = 300;
    const housekeeping_interval_ms = 50;
    const max_connections = 128;
    const max_waiters = 128;
    const max_request_size = 64 * 1024;
    const max_single_response_line_bytes = 256 * 1024;
    const screenshot_chunk_bytes = 16 * 1024;
    const pty_read_buffer_bytes = 4096;
    const session_close_grace_ms = 1000;
    const session_abandon_grace_ms = 1000;

    const ConnectionState = enum {
        reading,
        waiting,
        writing,
    };

    const ClientConnection = struct {
        // Borrowed back-reference. The daemon owns this struct while it is
        // present in Daemon.connections.
        daemon: *Daemon,
        fd: posix.socket_t,
        stream: xev.Stream,
        read_completion: xev.Completion = .{},
        write_queue: xev.WriteQueue = .{},
        write_request: xev.WriteRequest = undefined,
        request_buf: [max_request_size]u8 = undefined,
        request_len: usize = 0,
        response_buf: ?[]const u8 = null,
        response_buf_owned: bool = false,
        emergency_response_buf: [160]u8 = undefined,
        state: ConnectionState = .reading,

        // closeConnection() is the only destruction path. Read callbacks may
        // close eagerly when libxev has already handed control back to bootty.
        // Write callbacks instead mark pending_close and let housekeeping tear
        // the connection down after the callback returns to libxev.
        pending_close: bool = false,

        fn emergencyResponse(self: *ClientConnection) ?[]const u8 {
            const response: protocol.Response = .{
                .id = "unknown",
                .success = false,
                .@"error" = .{
                    .code = .internal,
                    .message = "Failed to build response buffer",
                },
            };

            var writer: std.Io.Writer = .fixed(&self.emergency_response_buf);
            writer.print("{f}\n", .{std.json.fmt(response, .{})}) catch return null;
            return writer.buffered();
        }
    };

    const PtyWatcher = struct {
        // Borrowed back-reference. The daemon owns this watcher while it is in
        // Daemon.pty_watchers. The watcher keeps its Session allocation alive
        // after the SessionManager detaches that session from lookup maps.
        daemon: *Daemon,
        session: *Session,
        stream: xev.Stream,
        read_completion: xev.Completion = .{},
        read_buf: [pty_read_buffer_bytes]u8 = undefined,
        closing: bool = false,
        read_finished: bool = false,
        force_kill_sent: bool = false,
        close_deadline_ms: i64 = 0,
        read_disarming: bool = false,
        abandon_on_destroy: bool = false,
        pending_destroy: bool = false,
    };

    const PendingWait = struct {
        // Borrowed connection pointer. The daemon removes all waits for a
        // connection before freeing it, so this never outlives the connection.
        connection: *ClientConnection,

        // Owned copies of request data. Session identity is stored as the
        // concrete session id chosen at registration time, so waits do not
        // drift when last_session changes and teardown never depends on a
        // live Session pointer.
        id: []u8,
        session: []u8,
        pattern: []u8,
        row: ?u16,
        regex: ?mvzr.Regex,
        start_time_ms: i64,
        deadline_ms: i64,

        fn deinit(self: *PendingWait, allocator: Allocator) void {
            allocator.free(self.id);
            allocator.free(self.session);
            allocator.free(self.pattern);
        }
    };

    pub fn init(allocator: Allocator) !Daemon {
        try xev.initBackend();

        const socket_path = try getSocketPath(allocator);
        errdefer allocator.free(socket_path);
        const pid_path = try getPidPath(allocator);
        errdefer allocator.free(pid_path);

        var loop = try xev.Loop.init(.{});
        errdefer loop.deinit();
        const housekeeping_timer = try xev.Timer.init();

        return .{
            .allocator = allocator,
            .sessions = SessionManager.init(allocator),
            .socket_path = socket_path,
            .pid_path = pid_path,
            .loop = loop,
            .housekeeping_timer = housekeeping_timer,
            .connections = std.array_list.Managed(*ClientConnection).init(allocator),
            .pty_watchers = std.array_list.Managed(*PtyWatcher).init(allocator),
            .waiters = std.array_list.Managed(*PendingWait).init(allocator),
            .orphan_children = std.array_list.Managed(posix.pid_t).init(allocator),
            .last_activity = std.time.timestamp(),
        };
    }

    pub fn deinit(self: *Daemon) void {
        self.stop();
        self.cleanupWaiters();
        self.cleanupConnections();
        self.cleanupPtyWatchers();
        self.launchDetachedOrphanReaper();
        self.connections.deinit();
        self.pty_watchers.deinit();
        self.waiters.deinit();
        self.orphan_children.deinit();
        self.housekeeping_timer.deinit();
        self.loop.deinit();
        self.sessions.deinit();
        self.allocator.free(self.socket_path);
        self.allocator.free(self.pid_path);
    }

    pub fn pendingWaitCount(self: *const Daemon) u32 {
        return self.pending_wait_count.load(.seq_cst);
    }

    /// Start the daemon server
    pub fn start(self: *Daemon) !void {
        std.fs.cwd().deleteFile(self.socket_path) catch |err| {
            if (err != error.FileNotFound)
                log.warn("Failed to remove stale socket: {}", .{err});
        };

        // Create a non-blocking listener so libxev can drive accepts.
        const fd = try posix.socket(
            posix.AF.UNIX,
            posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            0,
        );
        errdefer posix.close(fd);

        var addr: posix.sockaddr.un = .{ .path = undefined };
        if (self.socket_path.len >= addr.path.len) return error.SocketPathTooLong;
        @memcpy(addr.path[0..self.socket_path.len], self.socket_path);
        addr.path[self.socket_path.len] = 0;

        try posix.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
        try posix.listen(fd, 10);

        self.server_fd = fd;
        self.listener = xev.TCP.initFd(fd);
        self.running.store(true, .seq_cst);

        try self.writePidFile();

        std.log.info("Daemon listening on {s}", .{self.socket_path});
    }

    /// Main server loop.
    pub fn run(self: *Daemon) !void {
        _ = self.server_fd orelse return error.NotStarted;

        self.loop_thread_active.store(true, .seq_cst);
        defer self.loop_thread_active.store(false, .seq_cst);

        try self.armAccept();
        try self.armHousekeepingTimer();
        try self.loop.run(.until_done);

        // Once the loop stops, no further xev callbacks can touch connection or
        // waiter state. Tear them down here so explicit shutdown closes active
        // clients and sessions promptly instead of waiting for outer cleanup.
        self.cleanupWaiters();
        self.cleanupConnections();
        self.closeListener();
        self.cleanupRuntimeFiles();
        self.cleanupPtyWatchers();
        self.reapOrphanChildren();
        self.sessions.closeAll();
        self.launchDetachedOrphanReaper();
    }

    fn armAccept(self: *Daemon) !void {
        const listener = self.listener orelse return error.NotStarted;
        listener.accept(&self.loop, &self.accept_completion, Daemon, self, acceptCallback);
    }

    fn acceptCallback(
        self_opt: ?*Daemon,
        loop: *xev.Loop,
        _: *xev.Completion,
        result: xev.AcceptError!xev.TCP,
    ) xev.CallbackAction {
        const self = self_opt orelse return .disarm;
        defer {
            if (self.listener != null and self.running.load(.seq_cst)) {
                self.armAccept() catch |err| {
                    log.err("Failed to re-arm accept: {}", .{err});
                    self.running.store(false, .seq_cst);
                    loop.stop();
                };
            }
        }

        const client_tcp = result catch |err| {
            if (!xev.isTransientIoError(err)) log.err("Accept error: {}", .{err});
            return .disarm;
        };

        const client_fd = if (@hasField(@TypeOf(client_tcp), "fd"))
            client_tcp.fd
        else
            client_tcp.fd();
        self.last_activity = std.time.timestamp();

        const connection = self.createConnection(client_fd) catch |err| {
            log.err("Failed to allocate connection: {}", .{err});
            posix.close(client_fd);
            return .disarm;
        };
        self.startClientRead(loop, connection);
        return .disarm;
    }

    fn startClientRead(self: *Daemon, loop: *xev.Loop, connection: *ClientConnection) void {
        _ = self;
        connection.stream.read(
            loop,
            &connection.read_completion,
            .{ .slice = connection.request_buf[connection.request_len..] },
            ClientConnection,
            connection,
            clientReadCallback,
        );
    }

    fn clientReadCallback(
        connection_opt: ?*ClientConnection,
        loop: *xev.Loop,
        _: *xev.Completion,
        _: xev.Stream,
        _: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const connection = connection_opt orelse return .disarm;
        const self = connection.daemon;

        const index = self.findConnectionIndex(connection) orelse return .disarm;
        const n = result catch |err| {
            if (xev.isTransientIoError(err)) {
                self.startClientRead(loop, connection);
                return .disarm;
            }
            self.closeConnection(index);
            return .disarm;
        };
        if (n == 0) {
            self.closeConnection(index);
            return .disarm;
        }

        self.last_activity = std.time.timestamp();
        connection.request_len += n;
        self.handleConnectionRead(loop, index);
        return .disarm;
    }

    fn handleConnectionRead(self: *Daemon, loop: *xev.Loop, index: usize) void {
        const connection = self.connections.items[index];
        const buffer = connection.request_buf[0..connection.request_len];
        const line_end = std.mem.indexOfScalar(u8, buffer, '\n');

        if (line_end == null) {
            if (connection.request_len >= connection.request_buf.len) {
                self.enqueueErrorResponse(connection, "unknown", .invalid_input, "Request too large");
            } else {
                self.startClientRead(loop, connection);
            }
            return;
        }

        self.handleRequestLine(connection, buffer[0..line_end.?]);
    }

    fn handleRequestLine(self: *Daemon, connection: *ClientConnection, line: []const u8) void {
        var parsed = protocol.parseRequest(self.allocator, line) catch {
            self.enqueueErrorResponse(connection, "unknown", .invalid_input, "Invalid JSON request");
            return;
        };
        defer parsed.deinit();

        const request = parsed.value;
        if (self.shutdown_requested and request.command != .shutdown) {
            self.enqueueErrorResponse(connection, request.id, .internal, "Daemon is shutting down");
            return;
        }

        switch (request.command) {
            .wait => |params| {
                self.registerWait(connection, request.id, params);
                return;
            },
            else => {
                var response = self.dispatchCommand(request.id, request.command);
                defer self.freeResponse(&response);
                self.enqueueResponse(connection, response);
            },
        }
    }

    fn armHousekeepingTimer(self: *Daemon) !void {
        self.housekeeping_timer.run(
            &self.loop,
            &self.housekeeping_completion,
            housekeeping_interval_ms,
            Daemon,
            self,
            housekeepingCallback,
        );
    }

    fn housekeepingCallback(
        self_opt: ?*Daemon,
        loop: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const self = self_opt orelse return .disarm;
        _ = result catch |err| {
            log.err("Housekeeping timer error: {}", .{err});
            self.running.store(false, .seq_cst);
            loop.stop();
            return .disarm;
        };

        if (!self.running.load(.seq_cst)) {
            loop.stop();
            return .disarm;
        }

        self.closePendingConnections();
        self.progressClosingPtyWatchers();
        self.cleanupPendingPtyWatchers();
        self.reapOrphanChildren();
        if (!self.shutdown_requested) {
            self.processPendingWaiters();
        }

        if (self.shutdown_requested) {
            if (self.sessions.count() == 0 and !self.hasBlockingPtyWatchers()) {
                self.running.store(false, .seq_cst);
                loop.stop();
                return .disarm;
            }
        } else if (self.shouldIdleShutdown()) {
            self.running.store(false, .seq_cst);
            loop.stop();
            return .disarm;
        }

        self.armHousekeepingTimer() catch |err| {
            log.err("Failed to re-arm housekeeping timer: {}", .{err});
            self.running.store(false, .seq_cst);
            loop.stop();
        };
        return .disarm;
    }

    fn closePendingConnections(self: *Daemon) void {
        var index: usize = 0;
        while (index < self.connections.items.len) {
            if (self.connections.items[index].pending_close) {
                self.closeConnection(index);
                continue;
            }
            index += 1;
        }
    }

    fn shouldIdleShutdown(self: *Daemon) bool {
        if (self.sessions.count() != 0) return false;
        if (self.connections.items.len != 0) return false;
        if (self.hasBlockingPtyWatchers()) return false;
        if (self.waiters.items.len != 0) return false;
        return std.time.timestamp() - self.last_activity > idle_timeout_secs;
    }

    fn hasBlockingPtyWatchers(self: *const Daemon) bool {
        for (self.pty_watchers.items) |watcher| {
            if (!watcher.abandon_on_destroy and !watcher.pending_destroy) return true;
        }
        return false;
    }

    fn rememberOrphanChild(self: *Daemon, pid: ?posix.pid_t) void {
        const orphan_pid = pid orelse return;
        for (self.orphan_children.items) |existing| {
            if (existing == orphan_pid) return;
        }
        self.orphan_children.append(orphan_pid) catch {
            if (!launchDetachedReaperForPid(orphan_pid)) {
                log.warn("failed to track orphan child {d}; reaping synchronously", .{orphan_pid});
                waitForChildExit(orphan_pid);
            }
            return;
        };
    }

    fn reapOrphanChildren(self: *Daemon) void {
        var index: usize = 0;
        while (index < self.orphan_children.items.len) {
            switch (reapChildNoHang(self.orphan_children.items[index])) {
                .running, .failed => index += 1,
                .reaped => _ = self.orphan_children.swapRemove(index),
            }
        }
    }

    const ReapStatus = enum {
        running,
        reaped,
        failed,
    };

    const DetachedOrphanReaper = struct {
        pids: []posix.pid_t,

        fn run(ctx: *DetachedOrphanReaper) void {
            defer std.heap.c_allocator.free(ctx.pids);
            defer std.heap.c_allocator.destroy(ctx);

            for (ctx.pids) |pid| {
                waitForChildExit(pid);
            }
        }
    };

    fn reapChildNoHang(pid: posix.pid_t) ReapStatus {
        var status: c_int = undefined;
        while (true) {
            const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            switch (posix.errno(rc)) {
                .SUCCESS => return if (rc == 0) .running else .reaped,
                .INTR => continue,
                .CHILD => return .reaped,
                else => return .failed,
            }
        }
    }

    fn waitForChildExit(pid: posix.pid_t) void {
        var status: c_int = undefined;
        while (true) {
            const rc = std.c.waitpid(pid, &status, 0);
            switch (posix.errno(rc)) {
                .SUCCESS, .CHILD => return,
                .INTR => continue,
                else => return,
            }
        }
    }

    fn launchDetachedOrphanReaper(self: *Daemon) void {
        if (self.orphan_children.items.len == 0) return;

        const pids = std.heap.c_allocator.alloc(posix.pid_t, self.orphan_children.items.len) catch {
            for (self.orphan_children.items) |pid| waitForChildExit(pid);
            self.orphan_children.clearRetainingCapacity();
            return;
        };
        @memcpy(pids, self.orphan_children.items);
        self.orphan_children.clearRetainingCapacity();

        if (!launchDetachedReaperForPids(pids)) {
            for (pids) |pid| waitForChildExit(pid);
            std.heap.c_allocator.free(pids);
        }
    }

    fn launchDetachedReaperForPid(pid: posix.pid_t) bool {
        const pids = std.heap.c_allocator.alloc(posix.pid_t, 1) catch {
            log.warn("failed to allocate detached orphan reaper state for child {d}", .{pid});
            return false;
        };
        pids[0] = pid;
        if (launchDetachedReaperForPids(pids)) return true;
        std.heap.c_allocator.free(pids);
        return false;
    }

    fn launchDetachedReaperForPids(pids: []posix.pid_t) bool {
        const ctx = std.heap.c_allocator.create(DetachedOrphanReaper) catch {
            log.warn("failed to allocate detached orphan reaper context for {d} child(ren)", .{pids.len});
            return false;
        };
        ctx.* = .{ .pids = pids };

        const thread = std.Thread.spawn(.{}, DetachedOrphanReaper.run, .{ctx}) catch |err| {
            log.warn("failed to spawn detached orphan reaper: {}", .{err});
            std.heap.c_allocator.destroy(ctx);
            return false;
        };
        thread.detach();
        return true;
    }

    fn createConnection(self: *Daemon, fd: posix.socket_t) !*ClientConnection {
        if (self.connections.items.len >= max_connections) return error.TooManyConnections;

        const connection = try self.allocator.create(ClientConnection);
        errdefer self.allocator.destroy(connection);

        connection.* = .{
            .daemon = self,
            .fd = fd,
            .stream = xev.Stream.initFd(fd),
        };
        try self.connections.append(connection);
        return connection;
    }

    fn findConnectionIndex(self: *Daemon, connection: *ClientConnection) ?usize {
        for (self.connections.items, 0..) |candidate, index| {
            if (candidate == connection) return index;
        }
        return null;
    }

    fn startPtyWatcher(self: *Daemon, session: *Session) !void {
        const watcher = try self.allocator.create(PtyWatcher);
        errdefer self.allocator.destroy(watcher);

        watcher.* = .{
            .daemon = self,
            .session = session,
            .stream = xev.Stream.initFd(session.pty.master_fd),
        };
        session.watcher_owned = true;
        errdefer session.watcher_owned = false;
        try self.pty_watchers.append(watcher);
        self.armPtyRead(watcher);
    }

    fn armPtyRead(self: *Daemon, watcher: *PtyWatcher) void {
        watcher.stream.read(
            &self.loop,
            &watcher.read_completion,
            .{ .slice = &watcher.read_buf },
            PtyWatcher,
            watcher,
            ptyReadCallback,
        );
    }

    fn ptyReadCallback(
        watcher_opt: ?*PtyWatcher,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.Stream,
        _: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const watcher = watcher_opt orelse return .disarm;
        watcher.daemon.handlePtyRead(watcher, result);
        return .disarm;
    }

    fn handlePtyRead(self: *Daemon, watcher: *PtyWatcher, result: xev.ReadError!usize) void {
        const tearing_down = watcher.read_disarming or watcher.abandon_on_destroy;
        const n = result catch |err| {
            if (err == error.EOF) {
                self.finishPtyWatcherRead(watcher);
                return;
            }
            if (xev.isTransientIoError(err)) {
                if (tearing_down) {
                    self.finishPtyWatcherRead(watcher);
                } else {
                    self.armPtyRead(watcher);
                }
                return;
            }
            log.warn("PTY read error: {}", .{err});
            self.finishPtyWatcherRead(watcher);
            return;
        };
        if (n == 0) {
            self.finishPtyWatcherRead(watcher);
            return;
        }

        self.last_activity = std.time.timestamp();
        watcher.session.processPtyBytes(watcher.read_buf[0..n]);
        if (!self.shutdown_requested and !tearing_down) {
            self.processPendingWaitersForSession(watcher.session);
        }
        if (tearing_down) {
            self.finishPtyWatcherRead(watcher);
            return;
        }
        self.armPtyRead(watcher);
    }

    fn finishPtyWatcherRead(self: *Daemon, watcher: *PtyWatcher) void {
        watcher.read_finished = true;
        if (watcher.session.recorder) |*rec| {
            rec.flush();
        }
        self.detachSessionForWatcher(watcher);
        watcher.pending_destroy = true;
    }

    fn detachSessionForWatcher(self: *Daemon, watcher: *PtyWatcher) void {
        if (self.sessions.detachIfPresent(watcher.session) and !self.shutdown_requested) {
            self.processPendingWaiters();
        }
    }

    fn requestSessionClose(self: *Daemon, session: *Session) void {
        if (self.findPtyWatcherIndex(session)) |index| {
            const watcher = self.pty_watchers.items[index];
            if (!watcher.closing) {
                watcher.closing = true;
                watcher.close_deadline_ms = std.time.milliTimestamp() + session_close_grace_ms;
                watcher.session.pty.requestTerminate();
            }
            return;
        }
        session.deinit();
        self.allocator.destroy(session);
    }

    fn requestShutdownOfSessions(self: *Daemon) void {
        for (self.pty_watchers.items) |watcher| {
            self.requestSessionClose(watcher.session);
        }
    }

    fn processPendingWaitersForSession(self: *Daemon, session: *const Session) void {
        var index: usize = 0;
        while (index < self.waiters.items.len) {
            if (!waiterTargetsSession(self.waiters.items[index], session)) {
                index += 1;
                continue;
            }
            if (self.tryResolveWaiter(index)) continue;
            index += 1;
        }
    }

    fn waiterTargetsSession(waiter: *const PendingWait, session: *const Session) bool {
        const target = session_mod.SessionId.fromString(waiter.session) orelse return false;
        return target.eql(session.id);
    }

    fn findPtyWatcherIndex(self: *Daemon, session: *Session) ?usize {
        for (self.pty_watchers.items, 0..) |watcher, index| {
            if (watcher.session == session) return index;
        }
        return null;
    }

    fn progressClosingPtyWatchers(self: *Daemon) void {
        const now_ms = std.time.milliTimestamp();
        for (self.pty_watchers.items) |watcher| {
            if (watcher.pending_destroy) continue;
            if (watcher.read_disarming) {
                if (watcher.read_completion.state() != .dead) continue;
                log.warn("abandoning stuck PTY after kill grace", .{});
                self.detachSessionForWatcher(watcher);
                watcher.abandon_on_destroy = true;
                watcher.read_finished = true;
                watcher.session.pty.abandonFds();
                watcher.pending_destroy = true;
                continue;
            }
            if (watcher.abandon_on_destroy and watcher.read_completion.state() == .dead) {
                watcher.read_finished = true;
                watcher.pending_destroy = true;
                continue;
            }
            if (watcher.read_finished) {
                self.detachSessionForWatcher(watcher);
                watcher.pending_destroy = true;
                continue;
            }
            if (!watcher.closing or now_ms < watcher.close_deadline_ms) continue;
            if (!watcher.force_kill_sent) {
                watcher.session.pty.requestKill();
                watcher.force_kill_sent = true;
                watcher.close_deadline_ms = now_ms + session_abandon_grace_ms;
                continue;
            }
            if (watcher.abandon_on_destroy) continue;

            if (watcher.read_completion.state() != .dead and xev.deleteCompletion(&self.loop, &watcher.read_completion)) {
                watcher.read_disarming = true;
                continue;
            }

            log.warn("abandoning stuck PTY after kill grace", .{});
            self.detachSessionForWatcher(watcher);
            watcher.abandon_on_destroy = true;
            watcher.session.pty.abandonFds();
            if (watcher.read_completion.state() == .dead) {
                watcher.read_finished = true;
                watcher.pending_destroy = true;
            }
        }
    }

    fn cleanupPendingPtyWatchers(self: *Daemon) void {
        var index: usize = 0;
        while (index < self.pty_watchers.items.len) {
            if (self.pty_watchers.items[index].pending_destroy) {
                self.destroyPtyWatcher(index);
                continue;
            }
            index += 1;
        }
    }

    fn cleanupPtyWatchers(self: *Daemon) void {
        // PTY reads use plain xev.Stream.read operations with no thread-pool
        // work. Once run()/tick() has returned, libxev documents those
        // completions as safe to reclaim, so daemon shutdown can tear down any
        // remaining watchers directly here.
        while (self.pty_watchers.items.len > 0) {
            self.destroyPtyWatcher(self.pty_watchers.items.len - 1);
        }
    }

    fn destroyPtyWatcher(self: *Daemon, index: usize) void {
        const watcher = self.pty_watchers.swapRemove(index);
        const abandon = watcher.abandon_on_destroy or !watcher.session.pty.hasExited();

        _ = self.sessions.detachIfPresent(watcher.session);
        watcher.session.watcher_owned = false;
        if (abandon) {
            self.rememberOrphanChild(watcher.session.pty.child_pid);
            watcher.session.deinitAbandonPty();
        } else {
            watcher.session.deinit();
        }
        self.allocator.destroy(watcher.session);
        self.allocator.destroy(watcher);
    }

    fn cleanupConnections(self: *Daemon) void {
        while (self.connections.items.len > 0) {
            self.closeConnection(self.connections.items.len - 1);
        }
    }

    fn closeConnection(self: *Daemon, index: usize) void {
        const connection = self.connections.swapRemove(index);
        self.removeWaiterForConnection(connection);
        std.debug.assert(self.findConnectionIndex(connection) == null);
        if (connection.response_buf_owned) {
            if (connection.response_buf) |response_buf| self.allocator.free(response_buf);
        }
        posix.close(connection.fd);
        self.allocator.destroy(connection);
    }

    fn enqueueErrorResponse(
        self: *Daemon,
        connection: *ClientConnection,
        id: []const u8,
        code: protocol.ErrorCode,
        message: []const u8,
    ) void {
        const response: protocol.Response = .{
            .id = id,
            .success = false,
            .@"error" = .{ .code = code, .message = message },
        };
        self.enqueueResponse(connection, response);
    }

    fn enqueueResponse(self: *Daemon, connection: *ClientConnection, response: protocol.Response) void {
        const response_buf = self.buildResponseBuffer(response) catch |err| {
            log.err("Failed to build response buffer: {}", .{err});
            const emergency_response = connection.emergencyResponse() orelse {
                connection.pending_close = true;
                return;
            };
            self.queueResponseBuffer(connection, emergency_response, false);
            return;
        };

        self.queueResponseBuffer(connection, response_buf, true);
    }

    fn queueResponseBuffer(
        self: *Daemon,
        connection: *ClientConnection,
        response_buf: []const u8,
        owned: bool,
    ) void {
        std.debug.assert(connection.response_buf == null);
        connection.response_buf = response_buf;
        connection.response_buf_owned = owned;
        connection.state = .writing;
        connection.stream.queueWrite(
            &self.loop,
            &connection.write_queue,
            &connection.write_request,
            .{ .slice = response_buf },
            ClientConnection,
            connection,
            connectionWriteCallback,
        );
    }

    fn connectionWriteCallback(
        connection_opt: ?*ClientConnection,
        loop: *xev.Loop,
        _: *xev.Completion,
        _: xev.Stream,
        _: xev.WriteBuffer,
        result: xev.WriteError!usize,
    ) xev.CallbackAction {
        const connection = connection_opt orelse return .disarm;
        _ = result catch |err| {
            log.warn("Client write error: {}", .{err});
        };

        connection.pending_close = true;
        if (!connection.daemon.running.load(.seq_cst)) loop.stop();
        return .disarm;
    }

    fn buildResponseBuffer(self: *Daemon, response: protocol.Response) ![]u8 {
        var list = std.array_list.Managed(u8).init(self.allocator);
        errdefer list.deinit();

        if (response.result) |result| {
            if (result == .screenshot and try self.screenshotNeedsStreaming(response)) {
                try self.appendScreenshotStream(&list, response.id, result.screenshot);
                return list.toOwnedSlice();
            }
        }

        try self.appendResponseLine(&list, response);
        return list.toOwnedSlice();
    }

    fn screenshotNeedsStreaming(self: *Daemon, response: protocol.Response) !bool {
        const response_json = try protocol.serialize(self.allocator, response);
        defer self.allocator.free(response_json);

        return response_json.len + 1 > max_single_response_line_bytes;
    }

    fn appendResponseLine(
        self: *Daemon,
        list: *std.array_list.Managed(u8),
        response: protocol.Response,
    ) !void {
        const response_json = try protocol.serialize(self.allocator, response);
        defer self.allocator.free(response_json);

        try list.appendSlice(response_json);
        try list.append('\n');
    }

    fn appendScreenshotStream(
        self: *Daemon,
        list: *std.array_list.Managed(u8),
        id: []const u8,
        screenshot: protocol.Screenshot,
    ) !void {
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
        try self.appendResponseLine(list, begin);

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
            try self.appendResponseLine(list, chunk);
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
        try self.appendResponseLine(list, end);
    }

    /// Free dynamically allocated response data
    fn freeResponse(self: *Daemon, response: *protocol.Response) void {
        protocol.freeResponse(self.allocator, response);
    }

    fn cleanupWaiters(self: *Daemon) void {
        while (self.waiters.items.len > 0) {
            const waiter = self.waiters.pop().?;
            waiter.deinit(self.allocator);
            self.allocator.destroy(waiter);
        }
        self.pending_wait_count.store(0, .seq_cst);
    }

    fn removeWaiterForConnection(self: *Daemon, connection: *ClientConnection) void {
        var index: usize = 0;
        while (index < self.waiters.items.len) {
            if (self.waiters.items[index].connection == connection) {
                self.removeWaiter(index);
                continue;
            }
            index += 1;
        }
    }

    fn removeWaiter(self: *Daemon, index: usize) void {
        const waiter = self.waiters.swapRemove(index);
        std.debug.assert(self.pending_wait_count.load(.seq_cst) > 0);
        _ = self.pending_wait_count.fetchSub(1, .seq_cst);
        waiter.deinit(self.allocator);
        self.allocator.destroy(waiter);
    }

    fn registerWait(
        self: *Daemon,
        connection: *ClientConnection,
        id: []const u8,
        params: protocol.WaitParams,
    ) void {
        const max_timeout_ms: u64 = 300_000;
        const timeout_ms = @min(params.timeout_ms orelse 30000, max_timeout_ms);
        const regex = if (params.regex)
            mvzr.Regex.compile(params.pattern) orelse {
                self.enqueueErrorResponse(connection, id, .invalid_input, "Invalid regex pattern");
                return;
            }
        else
            null;

        if (self.waiters.items.len >= max_waiters) {
            self.enqueueErrorResponse(connection, id, .internal, "Too many pending waits");
            return;
        }

        self.registerWaitInternal(connection, id, params, regex, timeout_ms) catch |err| {
            switch (err) {
                error.SessionNotFound => self.enqueueErrorResponse(connection, id, .session_not_found, "Session not found"),
                else => self.enqueueErrorResponse(connection, id, .internal, "Failed to register wait"),
            }
        };
    }

    fn registerWaitInternal(
        self: *Daemon,
        connection: *ClientConnection,
        id: []const u8,
        params: protocol.WaitParams,
        regex: ?mvzr.Regex,
        timeout_ms: u64,
    ) !void {
        var guard = self.sessions.resolve(params.session) catch return error.SessionNotFound;
        defer guard.deinit();

        const waiter_id = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(waiter_id);

        const session_id = guard.session.id.toString();
        const waiter_session = try self.allocator.dupe(u8, &session_id);
        errdefer self.allocator.free(waiter_session);

        const waiter_pattern = try self.allocator.dupe(u8, params.pattern);
        errdefer self.allocator.free(waiter_pattern);

        const waiter = try self.allocator.create(PendingWait);
        errdefer self.allocator.destroy(waiter);

        waiter.* = .{
            .connection = connection,
            .id = waiter_id,
            .session = waiter_session,
            .pattern = waiter_pattern,
            .row = params.row,
            .regex = regex,
            .start_time_ms = std.time.milliTimestamp(),
            .deadline_ms = std.time.milliTimestamp() + @as(i64, @intCast(timeout_ms)),
        };
        errdefer waiter.deinit(self.allocator);
        try self.waiters.append(waiter);
        _ = self.pending_wait_count.fetchAdd(1, .seq_cst);
        connection.state = .waiting;
    }

    fn processPendingWaiters(self: *Daemon) void {
        var index: usize = 0;
        while (index < self.waiters.items.len) {
            if (self.tryResolveWaiter(index)) continue;
            index += 1;
        }
    }

    fn connectionAlive(connection: *ClientConnection) bool {
        _ = posix.send(connection.fd, "", posix.MSG.NOSIGNAL) catch {
            return false;
        };
        return true;
    }

    fn tryResolveWaiter(self: *Daemon, index: usize) bool {
        const waiter = self.waiters.items[index];
        if (!connectionAlive(waiter.connection)) {
            if (self.findConnectionIndex(waiter.connection)) |connection_index| {
                self.closeConnection(connection_index);
            }
            return true;
        }
        if (std.time.milliTimestamp() >= waiter.deadline_ms) {
            const elapsed_ms = @as(u64, @intCast(waiter.deadline_ms - waiter.start_time_ms));
            var response: protocol.Response = .{
                .id = waiter.id,
                .success = true,
                .result = .{ .wait = .{ .found = false, .elapsed_ms = elapsed_ms } },
            };
            defer self.freeResponse(&response);
            self.enqueueResponse(waiter.connection, response);
            self.removeWaiter(index);
            return true;
        }

        var guard = self.sessions.resolve(waiter.session) catch {
            self.enqueueErrorResponse(waiter.connection, waiter.id, .session_not_found, "Session not found");
            self.removeWaiter(index);
            return true;
        };
        defer guard.deinit();

        const full_text = blk: {
            guard.session.terminal_mutex.lock();
            defer guard.session.terminal_mutex.unlock();

            break :blk guard.session.terminal.plainText() catch {
                self.enqueueErrorResponse(waiter.connection, waiter.id, .internal, "Failed to get terminal text");
                self.removeWaiter(index);
                return true;
            };
        };
        defer self.allocator.free(full_text);

        const text = if (waiter.row) |row| extractRow(full_text, row) else full_text;
        const params: protocol.WaitParams = .{ .pattern = waiter.pattern };
        const match_result = self.matchWait(params, text, if (waiter.regex) |*regex| regex else null) catch {
            self.enqueueErrorResponse(waiter.connection, waiter.id, .internal, "Failed to match pattern");
            self.removeWaiter(index);
            return true;
        };
        if (!match_result.found) return false;

        const elapsed_ms = @as(u64, @intCast(std.time.milliTimestamp() - waiter.start_time_ms));
        var response: protocol.Response = .{
            .id = waiter.id,
            .success = true,
            .result = .{ .wait = .{
                .found = true,
                .matched_text = match_result.text,
                .elapsed_ms = elapsed_ms,
            } },
        };
        defer self.freeResponse(&response);
        self.enqueueResponse(waiter.connection, response);
        self.removeWaiter(index);
        return true;
    }

    fn dispatchCommand(self: *Daemon, id: []const u8, command: protocol.Command) protocol.Response {
        return switch (command) {
            .spawn => |params| self.handleSpawn(id, params),
            .send => |params| self.handleSend(id, params),
            .screenshot => |params| self.handleScreenshot(id, params),
            .resize => |params| self.handleResize(id, params),
            .wait => unreachable, // handled asynchronously in handleRequestLine
            .scroll => |params| self.handleScroll(id, params),
            .kill => |params| self.handleClose(id, params),
            .info => |params| self.handleInfo(id, params),
            .signal => |params| self.handleSignal(id, params),
            .list => self.handleList(id),
            .shutdown => self.handleShutdown(id),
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

        const created = self.sessions.create(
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
        self.startPtyWatcher(created.session) catch {
            _ = self.sessions.detachIfPresent(created.session);
            created.session.deinit();
            self.allocator.destroy(created.session);
            return errorResponse(id, .spawn_failed, "Failed to start PTY watcher");
        };

        const response = self.buildSpawnResponse(id, created.id, params, cols, rows);
        if (!response.success) {
            self.requestSessionClose(created.session);
        }
        return response;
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
        var name_copy: ?[]u8 = null;
        var shell_copy: ?[]u8 = null;
        var success = false;
        defer if (!success) {
            self.allocator.free(id_copy);
            if (name_copy) |name| self.allocator.free(name);
            if (shell_copy) |shell| self.allocator.free(shell);
        };

        if (params.name) |name| {
            name_copy = self.allocator.dupe(u8, name) catch {
                return errorResponse(id, .internal, "Memory allocation failed");
            };
        }
        if (params.shell) |shell| {
            shell_copy = self.allocator.dupe(u8, shell) catch {
                return errorResponse(id, .internal, "Memory allocation failed");
            };
        }

        success = true;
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

        const send_payload = self.buildSendPayload(guard.session, params) catch |err| {
            return switch (err) {
                error.InvalidKeyEvent => errorResponse(id, .invalid_input, "Invalid key event"),
                error.MissingKeyEventData => errorResponse(id, .invalid_input, "Key event must include key or code"),
                error.MouseEncodeFailed => errorResponse(id, .internal, "Failed to encode mouse event"),
                else => errorResponse(id, .internal, "Failed to encode input"),
            };
        };
        defer self.allocator.free(send_payload);

        if (send_payload.len != 0) {
            guard.session.pty.write(send_payload) catch {
                return errorResponse(id, .internal, "Failed to write to PTY");
            };
        }

        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Input sent" },
        };
    }

    fn buildSendPayload(self: *Daemon, session: *Session, params: protocol.SendParams) ![]u8 {
        var payload = std.array_list.Managed(u8).init(self.allocator);
        errdefer payload.deinit();

        if (params.text) |text| {
            try appendSendText(self.allocator, &payload, text);
        }
        if (params.keys) |keys| {
            try appendSendKeys(session, &payload, keys);
        }
        if (params.mouse) |mouse| {
            try appendSendMouse(&payload, mouse);
        }

        return payload.toOwnedSlice();
    }

    fn appendSendText(
        allocator: Allocator,
        payload: *std.array_list.Managed(u8),
        text: []const u8,
    ) !void {
        const encoded = try input.encodeText(allocator, text);
        defer encoded.deinit(allocator);
        try payload.appendSlice(encoded.text);
    }

    fn appendSendKeys(
        session: *Session,
        payload: *std.array_list.Managed(u8),
        keys: []const protocol.KeyEventParams,
    ) !void {
        session.terminal_mutex.lock();
        defer session.terminal_mutex.unlock();

        var opts = input.KeyEncodeOptions.fromTerminal(&session.terminal.inner);
        // bootty is headless — there's no physical Option key, so when a
        // client sends Alt+<key> it means Alt, not macOS Option.
        opts.macos_option_as_alt = .true;

        var buf: [32]u8 = undefined;
        for (keys) |key_event| {
            const key_text = key_event.key orelse "";
            if (key_text.len == 0 and key_event.code == null) {
                return error.MissingKeyEventData;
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
            const seq = input.encodeKeyEvent(event, opts, &buf) orelse {
                return error.InvalidKeyEvent;
            };
            try payload.appendSlice(seq);
        }
    }

    fn appendSendMouse(payload: *std.array_list.Managed(u8), mouse: protocol.MouseEvent) !void {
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

        const press_seq = input.encodeMouse(button, mouse.row, mouse.col, true, mods, .sgr, &buf) orelse {
            return error.MouseEncodeFailed;
        };
        try payload.appendSlice(press_seq);

        const is_scroll = mouse.button == .scroll_up or mouse.button == .scroll_down;
        if (!is_scroll) {
            const rel_row = mouse.end_row orelse mouse.row;
            const rel_col = mouse.end_col orelse mouse.col;
            const release_seq = input.encodeMouse(button, rel_row, rel_col, false, mods, .sgr, &buf) orelse {
                return error.MouseEncodeFailed;
            };
            try payload.appendSlice(release_seq);
        }
    }

    fn handleScreenshot(self: *Daemon, id: []const u8, params: protocol.ScreenshotParams) protocol.Response {
        // Capture the terminal state that bootty has already processed.
        // This path does not wait for newly written PTY output to arrive.
        var guard = self.sessions.resolve(params.session) catch {
            return errorResponse(id, .session_not_found, "Session not found");
        };
        defer guard.deinit();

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

        const cols = params.cols;
        const rows = params.rows;
        if (cols == 0 or rows == 0) {
            return errorResponse(id, .invalid_input, "Invalid resize dimensions");
        }

        // Apply resizes immediately in request order. Rapid bursts converge on
        // the last resize the daemon processes without adding fixed sleeps.
        std.log.info("handleResize: cols={} rows={}", .{ cols, rows });
        const resize_result = applyResize(guard.session, cols, rows);
        const in_band_size = resize_result.in_band_size orelse {
            return if (resize_result.already_sized)
                .{ .id = id, .success = true, .result = .{ .ok = "Resized" } }
            else
                errorResponse(id, .internal, "Failed to resize terminal");
        };

        if (in_band_size) {
            var buf: [64]u8 = undefined;
            const report = std.fmt.bufPrint(&buf, "\x1b[48;{};{};0;0t", .{ rows, cols }) catch {
                return errorResponse(id, .internal, "Failed to build in-band size report");
            };
            guard.session.pty.write(report) catch {
                return errorResponse(id, .internal, "Failed to send in-band size report");
            };
        }

        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Resized" },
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
        const max_amount: u32 = 1000;
        if (params.amount > max_amount) {
            return errorResponse(id, .invalid_input, "Scroll amount exceeds maximum (1000)");
        }

        var guard = self.sessions.resolve(params.session) catch {
            return errorResponse(id, .session_not_found, "Session not found");
        };
        defer guard.deinit();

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

        var buf: [32]u8 = undefined;
        var i: u32 = 0;
        while (i < params.amount) : (i += 1) {
            const seq = input.encodeMouse(button, center_row, center_col, true, .{}, .sgr, &buf) orelse {
                return errorResponse(id, .internal, "Failed to encode scroll event");
            };
            guard.session.pty.write(seq) catch {
                return errorResponse(id, .internal, "Failed to write to PTY");
            };
        }

        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Scrolled" },
        };
    }

    fn handleClose(self: *Daemon, id: []const u8, params: protocol.CloseParams) protocol.Response {
        var guard = self.sessions.resolve(params.session) catch {
            return errorResponse(id, .session_not_found, "Session not found");
        };
        defer guard.deinit();

        self.requestSessionClose(guard.session);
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

        guard.session.pty.signal(sig) catch |err| {
            return switch (err) {
                error.ProcessNotFound => errorResponse(id, .invalid_input, "Process not running"),
                else => errorResponse(id, .internal, "Failed to send signal"),
            };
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
        self.shutdown_requested = true;
        self.requestShutdownOfSessions();
        self.closeListener();
        self.cleanupRuntimeFiles();
        return .{
            .id = id,
            .success = true,
            .result = .{ .ok = "Shutting down" },
        };
    }

    /// Stop the daemon.
    /// External callers must only use this after the loop thread has exited.
    /// Live shutdown is driven from inside the loop via handleShutdown().
    pub fn stop(self: *Daemon) void {
        std.debug.assert(!self.loop_thread_active.load(.seq_cst));
        _ = self.running.swap(false, .seq_cst);
        self.closeListener();
        self.cleanupRuntimeFiles();
    }

    fn closeListener(self: *Daemon) void {
        if (self.server_fd) |fd| {
            posix.close(fd);
            self.server_fd = null;
            self.listener = null;
        }
    }

    fn cleanupRuntimeFiles(self: *Daemon) void {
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

/// Resize terminal and PTY as one session transition.
/// On error: in_band_size is null and already_sized indicates no-op vs failure.
const ResizeResult = struct {
    in_band_size: ?bool,
    already_sized: bool,
};

fn applyResize(s: *Session, cols: u16, rows: u16) ResizeResult {
    s.terminal_mutex.lock();
    defer s.terminal_mutex.unlock();

    const terminal_sized = cols == s.terminal.cols and rows == s.terminal.rows;
    const pty_sized = cols == s.pty.cols and rows == s.pty.rows;
    if (terminal_sized and pty_sized) {
        return .{ .in_band_size = null, .already_sized = true };
    }

    const old_cols = s.terminal.cols;
    const old_rows = s.terminal.rows;
    if (!terminal_sized) {
        s.terminal.resize(cols, rows) catch {
            return .{ .in_band_size = null, .already_sized = false };
        };
    }

    const in_band_size = s.terminal.inner.modes.get(.in_band_size_reports);
    s.pty.resize(rows, cols) catch {
        if (!terminal_sized) {
            s.terminal.resize(old_cols, old_rows) catch |err| {
                log.err("Failed to roll back terminal size after PTY resize error: {}", .{err});
            };
        }
        return .{ .in_band_size = null, .already_sized = false };
    };

    std.log.info("handleResize: terminal resized to {}x{}", .{ s.terminal.cols, s.terminal.rows });
    return .{
        .in_band_size = in_band_size,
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

/// Get the socket path for the daemon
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

test "emergency response encodes internal error" {
    var connection: Daemon.ClientConnection = .{
        .daemon = undefined,
        .fd = -1,
        .stream = undefined,
    };

    const line = connection.emergencyResponse() orelse return error.TestUnexpectedResult;
    const json = std.mem.trimRight(u8, line, "\n");
    var parsed = try protocol.parseResponse(std.testing.allocator, json);
    defer parsed.deinit();

    try std.testing.expect(!parsed.value.success);
    try std.testing.expect(parsed.value.@"error" != null);
    try std.testing.expectEqual(protocol.ErrorCode.internal, parsed.value.@"error".?.code);
    try std.testing.expectEqualStrings("Failed to build response buffer", parsed.value.@"error".?.message);
}

test "stuck PTY watcher stops blocking shutdown after abandon grace" {
    const allocator = std.testing.allocator;

    var daemon_inst = try Daemon.init(allocator);
    defer daemon_inst.deinit();

    const session = try allocator.create(Session);
    errdefer allocator.destroy(session);
    session.* = .{
        .id = session_mod.SessionId.generate(),
        .name = null,
        .command = "",
        .created_at = 0,
        .terminal = undefined,
        .pty = .{
            .master_fd = -1,
            .slave_fd = -1,
            .rows = 24,
            .cols = 80,
            .slave_name = [_]u8{0} ** 128,
            .slave_name_len = 0,
        },
        .allocator = allocator,
    };

    const watcher = try allocator.create(Daemon.PtyWatcher);
    errdefer allocator.destroy(watcher);
    watcher.* = .{
        .daemon = &daemon_inst,
        .session = session,
        .stream = undefined,
        .closing = true,
        .force_kill_sent = true,
        .close_deadline_ms = std.time.milliTimestamp() - 1,
    };
    try daemon_inst.pty_watchers.append(watcher);

    daemon_inst.progressClosingPtyWatchers();

    try std.testing.expect(watcher.abandon_on_destroy);
    try std.testing.expect(!daemon_inst.hasBlockingPtyWatchers());

    _ = daemon_inst.pty_watchers.swapRemove(0);
    allocator.destroy(watcher);
    allocator.destroy(session);
}

pub fn isDaemonRunning(allocator: Allocator) bool {
    const pid_path = getPidPath(allocator) catch return false;
    defer allocator.free(pid_path);

    const file = std.fs.cwd().openFile(pid_path, .{}) catch return false;
    defer file.close();

    var buf: [16]u8 = undefined;
    const len = file.readAll(&buf) catch return false;

    const pid = std.fmt.parseInt(posix.pid_t, buf[0..len], 10) catch return false;

    const result = posix.kill(pid, 0);
    return result != error.ProcessNotFound;
}
