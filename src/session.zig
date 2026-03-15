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
    // Session objects are owned by SessionManager while present in its maps.
    // The daemon owns the PTY read watcher for each live session and keeps the
    // backing Session allocation alive after detach until the watcher finishes
    // draining the PTY and destroys the session.
    id: SessionId,
    name: ?[]const u8,
    command: []const u8,
    created_at: i64,
    terminal: Terminal,
    pty: Pty,
    allocator: Allocator,
    exit_code: ?u8 = null,
    recorder: ?Recorder = null,

    // Set by the daemon while a libxev PTY watcher owns the live read path for
    // this session. Direct-destroy SessionManager helpers assert this is false
    // so live daemon sessions cannot bypass watcher-managed teardown.
    watcher_owned: bool = false,
    terminal_mutex: std.Thread.Mutex = .{},

    // Persistent VT parser state (survives across callbacks so split escape
    // sequences are handled correctly)
    vt_stream: ?vt_handler.Stream = null,
    write_ctx: ?WriteCtx = null,

    // Protected by SessionManager.mutex. Once closing becomes true, the session
    // is detached from the manager maps and destroyed only after ref_count
    // reaches zero.
    ref_count: usize = 0,
    closing: bool = false,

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
        self.deinitWithPtyMode(.graceful);
    }

    pub fn deinitAbandonPty(self: *Session) void {
        self.deinitWithPtyMode(.abandon);
    }

    fn deinitWithPtyMode(self: *Session, mode: enum { graceful, abandon }) void {
        if (self.recorder) |*rec| {
            rec.close();
        }

        if (self.vt_stream) |*s| s.deinit();
        self.terminal.deinit();
        switch (mode) {
            .graceful => {
                // Daemon-owned live sessions must already have drained or
                // detached before they reach the synchronous PTY fallback.
                std.debug.assert(self.pty.master_fd < 0 or self.pty.child_pid == null);
                self.pty.close();
            },
            .abandon => self.pty.abandon(),
        }
        if (self.name) |n| self.allocator.free(n);
        self.allocator.free(self.command);
    }

    /// Feed one PTY byte chunk through the persistent parser. The daemon PTY
    /// watcher calls this from xev read callbacks so parser and recorder state
    /// stay identical to the old reader-thread path.
    pub fn processPtyBytes(self: *Session, data: []const u8) void {
        if (self.recorder) |*rec| {
            rec.writeOutput(data);
        }

        self.terminal_mutex.lock();
        defer self.terminal_mutex.unlock();
        std.debug.assert(self.vt_stream != null);

        self.vt_stream.?.nextSlice(data) catch |err| {
            std.log.err("VT parse error: {}", .{err});
        };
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

/// Guard that keeps a session alive after lookup without holding the manager
/// lock for the full request. The SessionManager must outlive every guard.
/// Caller must call deinit() to release the ref.
pub const SessionGuard = struct {
    session: *Session,
    manager: *SessionManager,

    pub fn deinit(self: *SessionGuard) void {
        self.manager.mutex.lock();
        defer self.manager.mutex.unlock();

        std.debug.assert(self.session.ref_count > 0);
        self.session.ref_count -= 1;
        if (self.session.closing and self.session.ref_count == 0) {
            self.manager.cond.signal();
        }
    }
};

pub const SessionManager = struct {
    sessions: std.AutoHashMap(SessionId, *Session),
    names: std.StringHashMap(SessionId),
    allocator: Allocator,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    last_session: ?SessionId = null,

    pub const CreateResult = struct {
        id: SessionId,
        session: *Session,
    };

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
        self.closeAll();

        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(self.sessions.count() == 0);
        std.debug.assert(self.names.count() == 0);

        self.sessions.deinit();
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
    ) !CreateResult {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.sessions.count() >= max_sessions) {
            return error.TooManySessions;
        }
        if (name) |n| {
            if (!isValidName(n)) return error.InvalidName;
            if (self.names.contains(n)) return error.DuplicateName;
        }

        const session = try self.initSession(command, name, cols, rows, cwd, env, record_path);
        errdefer self.allocator.destroy(session);

        session.initStream();
        try self.registerSession(session.id, session, name);
        return .{ .id = session.id, .session = session };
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
            recorder = Recorder.init(self.allocator, rp, cols, rows, shell) catch |err| {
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
    /// Returns a guard that keeps the session alive without holding the manager
    /// mutex across the full request handler.
    pub fn resolve(self: *SessionManager, identifier: ?[]const u8) !SessionGuard {
        self.mutex.lock();
        errdefer self.mutex.unlock();

        const session = try self.resolveUnlocked(identifier);
        if (session.closing) return error.SessionNotFound;

        session.ref_count += 1;
        self.mutex.unlock();
        return .{ .session = session, .manager = self };
    }

    /// Get the number of active sessions (thread-safe)
    pub fn count(self: *SessionManager) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.sessions.count();
    }

    /// Detach a session from the manager and return it to the caller. The
    /// caller becomes responsible for eventually calling deinit() and destroy().
    pub fn take(self: *SessionManager, identifier: ?[]const u8) !*Session {
        self.mutex.lock();
        errdefer self.mutex.unlock();

        const session = try self.resolveUnlocked(identifier);
        self.detachSessionLocked(session);
        while (session.ref_count != 0) {
            self.cond.wait(&self.mutex);
        }
        self.mutex.unlock();
        return session;
    }

    /// Detach a specific session pointer if it is still managed.
    pub fn detachIfPresent(self: *SessionManager, session: *Session) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        const managed = self.sessions.get(session.id) orelse return false;
        if (managed != session or session.closing) return false;

        self.detachSessionLocked(session);
        while (session.ref_count != 0) {
            self.cond.wait(&self.mutex);
        }
        return true;
    }

    /// Close a session.
    pub fn close(self: *SessionManager, identifier: ?[]const u8) !void {
        const session = try self.take(identifier);
        assertDirectDestroySafe(session);
        session.deinit();
        self.allocator.destroy(session);
    }

    /// Close every session managed by this instance.
    pub fn closeAll(self: *SessionManager) void {
        self.mutex.lock();

        var closing = std.array_list.Managed(*Session).init(self.allocator);
        defer closing.deinit();

        var it = self.sessions.valueIterator();
        while (it.next()) |session_ptr| {
            closing.append(session_ptr.*) catch continue;
        }

        for (closing.items) |session| {
            self.detachSessionLocked(session);
            while (session.ref_count != 0) {
                self.cond.wait(&self.mutex);
            }
        }
        self.mutex.unlock();

        for (closing.items) |session| {
            assertDirectDestroySafe(session);
            session.deinit();
            self.allocator.destroy(session);
        }
    }

    fn detachSessionLocked(self: *SessionManager, session: *Session) void {
        const id = session.id;
        std.debug.assert(!session.closing);
        session.closing = true;

        if (session.name) |n| {
            if (self.names.fetchRemove(n)) |kv| {
                self.allocator.free(kv.key);
            }
        }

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

    /// Get detailed info for a single session.
    pub fn getInfo(self: *SessionManager, allocator: Allocator, identifier: ?[]const u8) !protocol.SessionDetail {
        var guard = try self.resolve(identifier);
        defer guard.deinit();

        const session = guard.session;
        const id_str = session.id.toString();

        session.terminal_mutex.lock();
        const cols = session.terminal.cols;
        const rows = session.terminal.rows;
        const cursor_y = session.terminal.inner.screens.active.cursor.y;
        const cursor_x = session.terminal.inner.screens.active.cursor.x;
        session.terminal_mutex.unlock();

        const alive = !session.pty.hasExited();
        const recording = session.recorder != null;
        const recording_failed = if (session.recorder) |*rec| rec.failed else false;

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
            .recording = recording,
            .recording_failed = recording_failed,
        };
    }

    /// List all sessions.
    pub fn list(self: *SessionManager, allocator: Allocator) ![]protocol.SessionInfo {
        var guards = std.array_list.Managed(SessionGuard).init(allocator);
        defer {
            for (guards.items) |*guard| guard.deinit();
            guards.deinit();
        }
        try guards.ensureTotalCapacity(max_sessions);

        self.mutex.lock();
        var locked = true;
        defer if (locked) self.mutex.unlock();

        var it = self.sessions.valueIterator();
        while (it.next()) |session_ptr| {
            const session = session_ptr.*;
            if (session.closing) continue;

            session.ref_count += 1;
            guards.appendAssumeCapacity(.{ .session = session, .manager = self });
        }
        locked = false;
        self.mutex.unlock();

        const infos = try allocator.alloc(protocol.SessionInfo, guards.items.len);
        var i: usize = 0;
        errdefer freeSessionInfos(allocator, infos[0..i]);

        for (guards.items) |guard| {
            infos[i] = try cloneSessionInfo(allocator, guard.session);
            i += 1;
        }
        return infos;
    }

    /// Clean up dead sessions.
    pub fn cleanupDead(self: *SessionManager) void {
        self.mutex.lock();

        var dead = std.array_list.Managed(*Session).init(self.allocator);
        defer dead.deinit();

        var it = self.sessions.valueIterator();
        while (it.next()) |session_ptr| {
            if (session_ptr.*.watcher_owned) continue;
            if (session_ptr.*.pty.hasExited()) {
                dead.append(session_ptr.*) catch continue;
            }
        }

        for (dead.items) |session| {
            self.detachSessionLocked(session);
            while (session.ref_count != 0) {
                self.cond.wait(&self.mutex);
            }
        }
        self.mutex.unlock();

        for (dead.items) |session| {
            assertDirectDestroySafe(session);
            session.deinit();
            self.allocator.destroy(session);
        }
    }
};

fn assertDirectDestroySafe(session: *const Session) void {
    std.debug.assert(!session.watcher_owned);
    std.debug.assert(session.pty.master_fd < 0 or session.pty.child_pid == null);
}

fn cloneSessionInfo(allocator: Allocator, session: *Session) !protocol.SessionInfo {
    const id_str = session.id.toString();
    const id = try allocator.dupe(u8, &id_str);
    errdefer allocator.free(id);

    const name = if (session.name) |n| try allocator.dupe(u8, n) else null;
    errdefer if (name) |n| allocator.free(n);

    const command = try allocator.dupe(u8, session.command);
    errdefer allocator.free(command);

    session.terminal_mutex.lock();
    defer session.terminal_mutex.unlock();

    return .{
        .id = id,
        .name = name,
        .command = command,
        .created_at = session.created_at,
        .cols = session.terminal.cols,
        .rows = session.terminal.rows,
        .recording = session.recorder != null,
        .recording_failed = if (session.recorder) |*rec| rec.failed else false,
    };
}

fn freeSessionInfos(allocator: Allocator, infos: []const protocol.SessionInfo) void {
    for (infos) |info| {
        allocator.free(info.id);
        if (info.name) |name| allocator.free(name);
        allocator.free(info.command);
    }
}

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
    return .{ .id = id, .session = session };
}

test "split escape sequences survive multiple PTY chunks" {
    const allocator = std.testing.allocator;
    const t = try createTestSession(allocator, null);
    defer {
        t.session.deinit();
        allocator.destroy(t.session);
    }

    t.session.initStream();
    t.session.processPtyBytes("stale");
    t.session.processPtyBytes("\x1b[");
    t.session.processPtyBytes("2J\x1b[");
    t.session.processPtyBytes("Hfresh");

    t.session.terminal_mutex.lock();
    const plain_text = try t.session.terminal.plainText();
    t.session.terminal_mutex.unlock();
    defer allocator.free(plain_text);

    try std.testing.expect(std.mem.indexOf(u8, plain_text, "fresh") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_text, "stale") == null);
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

test "resolve guard releases manager mutex" {
    const allocator = std.testing.allocator;
    var mgr = SessionManager.init(allocator);
    defer mgr.deinit();

    const t = try createTestSession(allocator, null);
    try mgr.sessions.put(t.id, t.session);

    var guard = try mgr.resolve(null);
    defer guard.deinit();

    try std.testing.expect(mgr.mutex.tryLock());
    mgr.mutex.unlock();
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
