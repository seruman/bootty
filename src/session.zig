//! Session management - maps session IDs to Terminal + PTY pairs.
//! Thread-safe session storage with lifecycle management.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Terminal = @import("terminal.zig").Terminal;
const Pty = @import("pty.zig").Pty;
const protocol = @import("protocol.zig");
const vt_handler = @import("vt_handler.zig");
const Recorder = @import("recorder.zig").Recorder;

pub const Session = struct {
    id: SessionId,
    name: ?[]const u8,
    command: []const u8,
    created_at: i64,
    terminal: Terminal,
    pty: Pty,
    allocator: Allocator,
    exit_code: ?u8 = null,
    recorder: ?Recorder = null,

    // Background reader thread state
    read_thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    terminal_mutex: std.Thread.Mutex = .{},
    pending_resize: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    // Persistent VT parser state (survives across reads so split escape
    // sequences are handled correctly)
    vt_stream: ?vt_handler.Stream = null,
    write_ctx: ?WriteCtx = null,

    pub const WriteCtx = struct {
        pty: *Pty,

        fn writeToPty(ctx: ?*anyopaque, data: []const u8) anyerror!void {
            const self: *WriteCtx = @ptrCast(@alignCast(ctx));
            self.pty.write(data) catch |err| {
                std.log.err("PTY write error: {}", .{err});
            };
        }
    };

    /// Initialize the persistent VT stream. Must be called after the
    /// Session struct fields (terminal, pty) are fully set up.
    pub fn initStream(self: *Session) void {
        self.write_ctx = WriteCtx{ .pty = &self.pty };
        var handler = vt_handler.Handler.init(&self.terminal.inner);
        handler.setWriteCallback(&self.write_ctx.?, WriteCtx.writeToPty);
        self.vt_stream = vt_handler.Stream.initAlloc(self.allocator, handler);
    }

    pub fn deinit(self: *Session) void {
        // Stop the read thread
        self.running.store(false, .seq_cst);
        if (self.read_thread) |thread| {
            thread.join();
        }

        if (self.recorder) |*rec| {
            rec.close();
        }

        if (self.vt_stream) |*s| s.deinit();
        self.terminal.deinit();
        self.pty.close();
        if (self.name) |n| self.allocator.free(n);
        self.allocator.free(self.command);
    }

    /// Start the background PTY reader thread
    pub fn startReader(self: *Session) !void {
        self.read_thread = try std.Thread.spawn(.{}, readThread, .{self});
    }

    /// Background thread that reads from PTY and processes VT sequences.
    /// Uses the persistent vt_stream so parse state survives across reads
    /// (split escape sequences are handled correctly).
    fn readThread(self: *Session) void {
        std.log.info("readThread started for session", .{});

        var buffer: [4096]u8 = undefined;
        var poll_fds = [_]std.posix.pollfd{
            .{ .fd = self.pty.master_fd, .events = std.posix.POLL.IN, .revents = 0 },
        };

        var poll_count: u64 = 0;
        while (self.running.load(.seq_cst)) {
            const poll_result = std.posix.poll(&poll_fds, 100) catch |err| {
                std.log.err("readThread poll error: {} — RESTARTING poll", .{err});
                continue;
            };
            poll_count += 1;

            if (poll_result == 0) {
                if (poll_count % 50 == 0) {
                    std.log.info("readThread heartbeat: alive, poll_count={}, fd={}", .{ poll_count, poll_fds[0].fd });
                }
                continue;
            }

            if (!self.handlePollEvents(poll_fds[0].revents)) break;
            self.drainPty(&buffer);
        }

        std.log.info("readThread exiting: running flag cleared", .{});
    }

    /// Check poll revents for fatal conditions. Returns false if thread should exit.
    fn handlePollEvents(self: *Session, revents: i16) bool {
        if (revents & std.posix.POLL.ERR != 0 or revents & std.posix.POLL.NVAL != 0) {
            std.log.info("readThread exiting: poll returned ERR/NVAL (revents=0x{x})", .{revents});
            self.running.store(false, .seq_cst);
            return false;
        }
        if (revents & std.posix.POLL.HUP != 0) {
            std.log.info("readThread exiting: POLLHUP (child process closed)", .{});
            self.running.store(false, .seq_cst);
            return false;
        }
        return true;
    }

    /// Drain all available PTY data and feed it through the VT parser.
    fn drainPty(self: *Session, buffer: *[4096]u8) void {
        while (true) {
            const n = self.pty.read(buffer) catch |err| {
                if (err == error.WouldBlock) break;
                std.log.err("readThread read error: {}", .{err});
                self.running.store(false, .seq_cst);
                break;
            };
            if (n == 0) {
                std.log.info("readThread exiting: read returned 0 (EOF)", .{});
                self.running.store(false, .seq_cst);
                break;
            }

            if (self.recorder) |*rec| {
                rec.writeOutput(buffer[0..n]);
            }

            std.log.info("PTY read {} bytes", .{n});
            {
                self.terminal_mutex.lock();
                defer self.terminal_mutex.unlock();
                self.vt_stream.?.nextSlice(buffer[0..n]) catch |err| {
                    std.log.err("VT parse error: {}", .{err});
                };
            }
            std.log.debug("PTY processed, cursor at: ({},{})", .{
                self.terminal.inner.screens.active.cursor.y,
                self.terminal.inner.screens.active.cursor.x,
            });
        }
    }
};

pub const SessionId = struct {
    bytes: [16]u8,

    pub fn generate() SessionId {
        var bytes: [16]u8 = undefined;
        std.crypto.random.bytes(&bytes);
        return .{ .bytes = bytes };
    }

    pub fn toString(self: *const SessionId) [36]u8 {
        var buf: [36]u8 = undefined;
        const hex = "0123456789abcdef";

        var out_idx: usize = 0;
        for (self.bytes, 0..) |byte, i| {
            if (i == 4 or i == 6 or i == 8 or i == 10) {
                buf[out_idx] = '-';
                out_idx += 1;
            }
            buf[out_idx] = hex[byte >> 4];
            buf[out_idx + 1] = hex[byte & 0x0f];
            out_idx += 2;
        }

        return buf;
    }

    pub fn fromString(s: []const u8) ?SessionId {
        if (s.len != 36) return null;

        var bytes: [16]u8 = undefined;
        var byte_idx: usize = 0;
        var i: usize = 0;

        while (i < s.len and byte_idx < 16) {
            if (s[i] == '-') {
                i += 1;
                continue;
            }

            if (i + 1 >= s.len) return null;

            const high = hexDigit(s[i]) orelse return null;
            const low = hexDigit(s[i + 1]) orelse return null;
            bytes[byte_idx] = (@as(u8, high) << 4) | @as(u8, low);
            byte_idx += 1;
            i += 2;
        }

        if (byte_idx != 16) return null;
        return .{ .bytes = bytes };
    }

    fn hexDigit(c: u8) ?u4 {
        return switch (c) {
            '0'...'9' => @intCast(c - '0'),
            'a'...'f' => @intCast(c - 'a' + 10),
            'A'...'F' => @intCast(c - 'A' + 10),
            else => null,
        };
    }

    pub fn eql(self: SessionId, other: SessionId) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }
};

/// Guard that holds the session manager lock while providing access to a session.
/// Caller must call deinit() or use `defer guard.deinit()` to release the lock.
pub const SessionGuard = struct {
    session: *Session,
    manager: *SessionManager,

    pub fn deinit(self: *SessionGuard) void {
        self.manager.mutex.unlock();
    }
};

pub const SessionManager = struct {
    sessions: std.AutoHashMap(SessionId, *Session),
    names: std.StringHashMap(SessionId),
    allocator: Allocator,
    mutex: std.Thread.Mutex = .{},
    last_session: ?SessionId = null,

    const max_sessions = 100;

    pub fn init(allocator: Allocator) SessionManager {
        return .{
            .sessions = std.AutoHashMap(SessionId, *Session).init(allocator),
            .names = std.StringHashMap(SessionId).init(allocator),
            .allocator = allocator,
            .last_session = null,
        };
    }

    pub fn deinit(self: *SessionManager) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var it = self.sessions.valueIterator();
        while (it.next()) |session_ptr| {
            session_ptr.*.deinit();
            self.allocator.destroy(session_ptr.*);
        }

        self.sessions.deinit();

        var name_it = self.names.keyIterator();
        while (name_it.next()) |key_ptr| {
            self.allocator.free(key_ptr.*);
        }
        self.names.deinit();
    }

    /// Create a new session
    pub fn create(
        self: *SessionManager,
        command: []const []const u8,
        name: ?[]const u8,
        cols: u16,
        rows: u16,
        cwd: ?[]const u8,
        env: ?[]const []const u8,
        record_path: ?[]const u8,
    ) !SessionId {
        self.mutex.lock();
        defer self.mutex.unlock();

        // Check limits
        if (self.sessions.count() >= max_sessions) {
            return error.TooManySessions;
        }

        // Validate and check for duplicate name
        if (name) |n| {
            if (!isValidName(n)) return error.InvalidName;
            if (self.names.contains(n)) return error.DuplicateName;
        }

        const session = try self.initSession(command, name, cols, rows, cwd, env, record_path);
        errdefer self.allocator.destroy(session);

        const id = session.id;
        try self.registerSession(id, session, name);

        // Initialize persistent VT stream, then start reader thread
        session.initStream();
        try session.startReader();

        return id;
    }

    /// Allocate and initialize a session with PTY and terminal.
    fn initSession(
        self: *SessionManager,
        command: []const []const u8,
        name: ?[]const u8,
        cols: u16,
        rows: u16,
        cwd: ?[]const u8,
        env: ?[]const []const u8,
        record_path: ?[]const u8,
    ) !*Session {
        var pty = try Pty.open(rows, cols);
        errdefer pty.close();

        try pty.spawn(self.allocator, command, cwd, env);
        try pty.setNonBlocking(true);

        var terminal = try Terminal.init(self.allocator, .{ .cols = cols, .rows = rows });
        errdefer terminal.deinit();

        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);

        const session_name = if (name) |n| try self.allocator.dupe(u8, n) else null;
        errdefer if (session_name) |n| self.allocator.free(n);
        const session_command = try std.mem.join(self.allocator, " ", command);
        errdefer self.allocator.free(session_command);

        var recorder: ?Recorder = null;
        if (record_path) |rp| {
            const shell = if (command.len > 0) command[0] else null;
            recorder = Recorder.init(rp, cols, rows, shell) catch |err| {
                std.log.err("Failed to open recording file '{s}': {}", .{ rp, err });
                return err;
            };
        }
        errdefer if (recorder) |*rec| rec.close();

        session.* = .{
            .id = SessionId.generate(),
            .name = session_name,
            .command = session_command,
            .created_at = std.time.timestamp(),
            .terminal = terminal,
            .pty = pty,
            .allocator = self.allocator,
            .recorder = recorder,
        };
        return session;
    }

    /// Register a session in the sessions and names maps.
    fn registerSession(self: *SessionManager, id: SessionId, session: *Session, name: ?[]const u8) !void {
        try self.sessions.put(id, session);
        errdefer _ = self.sessions.remove(id);

        if (name) |n| {
            const name_key = try self.allocator.dupe(u8, n);
            errdefer self.allocator.free(name_key);
            try self.names.put(name_key, id);
        }
        errdefer if (name) |n| {
            if (self.names.fetchRemove(n)) |kv| {
                self.allocator.free(kv.key);
            }
        };

        const prev_last = self.last_session;
        self.last_session = id;
        errdefer self.last_session = prev_last;
    }

    /// Resolve a session by identifier.
    /// Returns a guard that holds the mutex lock - caller must call guard.deinit()
    /// or use `defer guard.deinit()` to release the lock.
    pub fn resolve(self: *SessionManager, identifier: ?[]const u8) !SessionGuard {
        self.mutex.lock();
        errdefer self.mutex.unlock();

        const id = if (identifier) |ident| blk: {
            // Try as UUID first
            if (SessionId.fromString(ident)) |uuid| {
                break :blk uuid;
            }
            // Try as name
            if (self.names.get(ident)) |uuid| {
                break :blk uuid;
            }
            return error.SessionNotFound;
        } else blk: {
            // Use last active session if available
            if (self.last_session) |last_id| {
                if (self.sessions.contains(last_id)) {
                    break :blk last_id;
                }
            }
            // No identifier - try "default" name
            if (self.names.get("default")) |uuid| {
                break :blk uuid;
            }
            // Or return first session
            var it = self.sessions.keyIterator();
            if (it.next()) |key| {
                break :blk key.*;
            }
            return error.SessionNotFound;
        };

        const session = self.sessions.get(id) orelse return error.SessionNotFound;
        return .{ .session = session, .manager = self };
    }

    /// Get the number of active sessions (thread-safe)
    pub fn count(self: *SessionManager) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sessions.count();
    }

    /// Close a session
    pub fn close(self: *SessionManager, identifier: ?[]const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const session = try self.resolveUnlocked(identifier);
        const id = session.id;

        // Remove from names map and free the duplicated key
        if (session.name) |n| {
            if (self.names.fetchRemove(n)) |kv| {
                self.allocator.free(kv.key);
            }
        }

        // Remove from sessions
        _ = self.sessions.remove(id);

        if (self.last_session) |last_id| {
            if (last_id.eql(id)) {
                self.last_session = null;
                var it = self.sessions.keyIterator();
                if (it.next()) |key| {
                    self.last_session = key.*;
                }
            }
        }

        // Cleanup
        session.deinit();
        self.allocator.destroy(session);
    }

    fn resolveUnlocked(self: *SessionManager, identifier: ?[]const u8) !*Session {
        const id = if (identifier) |ident| blk: {
            if (SessionId.fromString(ident)) |uuid| {
                break :blk uuid;
            }
            if (self.names.get(ident)) |uuid| {
                break :blk uuid;
            }
            return error.SessionNotFound;
        } else blk: {
            if (self.last_session) |last_id| {
                if (self.sessions.contains(last_id)) {
                    break :blk last_id;
                }
            }
            if (self.names.get("default")) |uuid| {
                break :blk uuid;
            }
            var it = self.sessions.keyIterator();
            if (it.next()) |key| {
                break :blk key.*;
            }
            return error.SessionNotFound;
        };

        return self.sessions.get(id) orelse error.SessionNotFound;
    }

    /// Get detailed info for a single session
    pub fn getInfo(self: *SessionManager, allocator: Allocator, identifier: ?[]const u8) !protocol.SessionDetail {
        self.mutex.lock();
        defer self.mutex.unlock();

        const session = try self.resolveUnlocked(identifier);
        const id_str = session.id.toString();

        session.terminal_mutex.lock();
        const cols = session.terminal.cols;
        const rows = session.terminal.rows;
        const cursor_y = session.terminal.inner.screens.active.cursor.y;
        const cursor_x = session.terminal.inner.screens.active.cursor.x;
        session.terminal_mutex.unlock();

        const alive = !session.pty.hasExited();

        return .{
            .id = try allocator.dupe(u8, &id_str),
            .name = if (session.name) |n| try allocator.dupe(u8, n) else null,
            .command = try allocator.dupe(u8, session.command),
            .created_at = session.created_at,
            .cols = cols,
            .rows = rows,
            .pid = session.pty.child_pid,
            .alive = alive,
            .cursor = .{
                .row = @intCast(cursor_y),
                .col = @intCast(cursor_x),
            },
            .exit_code = session.pty.exitCode(),
        };
    }

    /// List all sessions
    pub fn list(self: *SessionManager, allocator: Allocator) ![]protocol.SessionInfo {
        self.mutex.lock();
        defer self.mutex.unlock();

        var infos = try allocator.alloc(protocol.SessionInfo, self.sessions.count());
        var i: usize = 0;

        var it = self.sessions.valueIterator();
        while (it.next()) |session_ptr| {
            const session = session_ptr.*;
            const id_str = session.id.toString();

            // Lock terminal_mutex to read cols/rows safely (may be mid-resize)
            session.terminal_mutex.lock();
            const cols = session.terminal.cols;
            const rows = session.terminal.rows;
            session.terminal_mutex.unlock();

            infos[i] = .{
                .id = try allocator.dupe(u8, &id_str),
                .name = if (session.name) |n| try allocator.dupe(u8, n) else null,
                .command = try allocator.dupe(u8, session.command),
                .created_at = session.created_at,
                .cols = cols,
                .rows = rows,
            };
            i += 1;
        }

        return infos;
    }

    /// Clean up dead sessions
    pub fn cleanupDead(self: *SessionManager) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var dead = std.array_list.Managed(SessionId).init(self.allocator);
        defer dead.deinit();

        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.pty.hasExited()) {
                dead.append(entry.key_ptr.*) catch continue;
            }
        }

        for (dead.items) |id| {
            if (self.sessions.get(id)) |session| {
                if (session.name) |n| {
                    if (self.names.fetchRemove(n)) |kv| {
                        self.allocator.free(kv.key);
                    }
                }
                session.deinit();
                self.allocator.destroy(session);
            }
            _ = self.sessions.remove(id);
        }

        if (self.last_session) |last_id| {
            if (!self.sessions.contains(last_id)) {
                self.last_session = null;
                var first_it = self.sessions.keyIterator();
                if (first_it.next()) |key| {
                    self.last_session = key.*;
                }
            }
        }
    }
};

/// Validate session name: non-empty, max 64 chars, alphanumeric + underscore/hyphen.
fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return true;
}

test "session name validation" {
    try std.testing.expect(isValidName("my-session"));
    try std.testing.expect(isValidName("test_123"));
    try std.testing.expect(isValidName("a"));
    try std.testing.expect(!isValidName(""));
    try std.testing.expect(!isValidName("has space"));
    try std.testing.expect(!isValidName("has.dot"));
    try std.testing.expect(!isValidName("a" ** 65));
}

test "session id" {
    const id = SessionId.generate();
    const str = id.toString();
    const parsed = SessionId.fromString(&str);
    try std.testing.expect(parsed != null);
    try std.testing.expect(parsed.?.eql(id));
}

/// Create a minimal session for testing (no PTY/process spawning)
fn createTestSession(allocator: Allocator, name: ?[]const u8) !struct { id: SessionId, session: *Session } {
    const id = SessionId.generate();
    const session = try allocator.create(Session);
    session.* = .{
        .id = id,
        .name = if (name) |n| try allocator.dupe(u8, n) else null,
        .command = try allocator.dupe(u8, "test"),
        .created_at = 0,
        .terminal = try @import("terminal.zig").Terminal.init(allocator, .{}),
        .pty = Pty{ .master_fd = -1, .slave_fd = -1, .rows = 24, .cols = 80 },
        .allocator = allocator,
    };
    session.running.store(false, .seq_cst);
    return .{ .id = id, .session = session };
}

test "resolve by UUID" {
    const allocator = std.testing.allocator;
    var mgr = SessionManager.init(allocator);
    defer mgr.deinit();

    const t = try createTestSession(allocator, null);
    try mgr.sessions.put(t.id, t.session);

    const id_str = t.id.toString();
    var guard = try mgr.resolve(&id_str);
    try std.testing.expect(guard.session.id.eql(t.id));
    guard.deinit();
}

test "resolve by name" {
    const allocator = std.testing.allocator;
    var mgr = SessionManager.init(allocator);
    defer mgr.deinit();

    const t = try createTestSession(allocator, "mytest");
    try mgr.sessions.put(t.id, t.session);
    try mgr.names.put(try allocator.dupe(u8, "mytest"), t.id);

    var guard = try mgr.resolve("mytest");
    try std.testing.expect(guard.session.id.eql(t.id));
    guard.deinit();
}

test "resolve null uses last session" {
    const allocator = std.testing.allocator;
    var mgr = SessionManager.init(allocator);
    defer mgr.deinit();

    const t = try createTestSession(allocator, null);
    try mgr.sessions.put(t.id, t.session);
    mgr.last_session = t.id;

    var guard = try mgr.resolve(null);
    try std.testing.expect(guard.session.id.eql(t.id));
    guard.deinit();
}

test "resolve null falls back to first session" {
    const allocator = std.testing.allocator;
    var mgr = SessionManager.init(allocator);
    defer mgr.deinit();

    const t = try createTestSession(allocator, null);
    try mgr.sessions.put(t.id, t.session);

    var guard = try mgr.resolve(null);
    try std.testing.expect(guard.session.id.eql(t.id));
    guard.deinit();
}

test "resolve null with no sessions returns error" {
    const allocator = std.testing.allocator;
    var mgr = SessionManager.init(allocator);
    defer mgr.deinit();

    const result = mgr.resolve(null);
    try std.testing.expectError(error.SessionNotFound, result);
}

test "resolve unknown name returns error" {
    const allocator = std.testing.allocator;
    var mgr = SessionManager.init(allocator);
    defer mgr.deinit();

    const result = mgr.resolve("nonexistent");
    try std.testing.expectError(error.SessionNotFound, result);
}

test "cleanupDead removes exited sessions" {
    const allocator = std.testing.allocator;
    var mgr = SessionManager.init(allocator);
    defer mgr.deinit();

    // Create two sessions — both have child_pid=null so hasExited() returns true
    const t1 = try createTestSession(allocator, "sess1");
    try mgr.sessions.put(t1.id, t1.session);
    try mgr.names.put(try allocator.dupe(u8, "sess1"), t1.id);
    mgr.last_session = t1.id;

    const t2 = try createTestSession(allocator, "sess2");
    try mgr.sessions.put(t2.id, t2.session);
    try mgr.names.put(try allocator.dupe(u8, "sess2"), t2.id);

    try std.testing.expectEqual(@as(u32, 2), mgr.sessions.count());

    // Both sessions are "dead" (child_pid = null)
    mgr.cleanupDead();

    // All sessions should be removed
    try std.testing.expectEqual(@as(u32, 0), mgr.sessions.count());
    try std.testing.expectEqual(@as(u32, 0), mgr.names.count());
    try std.testing.expect(mgr.last_session == null);
}

test "cleanupDead updates last_session" {
    const allocator = std.testing.allocator;
    var mgr = SessionManager.init(allocator);
    defer mgr.deinit();

    // Create one dead session set as last_session
    const t = try createTestSession(allocator, null);
    try mgr.sessions.put(t.id, t.session);
    mgr.last_session = t.id;

    mgr.cleanupDead();

    // Dead session cleaned, last_session should be null (no remaining sessions)
    try std.testing.expect(mgr.last_session == null);
    try std.testing.expectEqual(@as(u32, 0), mgr.sessions.count());
}
