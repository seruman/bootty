//! PTY (pseudo-terminal) management using openpty.
//! Handles spawning child processes with proper terminal setup.

const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;
const Allocator = std.mem.Allocator;
const Terminal = @import("terminal.zig").Terminal;
const vt_handler = @import("vt_handler.zig");

const log = std.log.scoped(.pty);

const c = switch (builtin.os.tag) {
    .macos => @cImport({
        @cInclude("sys/ioctl.h");
        @cInclude("sys/ioctl_compat.h");
        @cInclude("util.h");
        @cInclude("termios.h");
        @cInclude("unistd.h");
        @cInclude("signal.h");
    }),
    else => @cImport({
        @cInclude("sys/ioctl.h");
        @cInclude("pty.h");
        @cInclude("termios.h");
        @cInclude("unistd.h");
        @cInclude("signal.h");
    }),
};

const tiocsctty = c.TIOCSCTTY;
const tiocswinsz = c.TIOCSWINSZ;
const tiocgwinsz = c.TIOCGWINSZ;
const tiocgpgrp = c.TIOCGPGRP;

pub const winsize = c.winsize;

pub const Pty = struct {
    master_fd: posix.fd_t,
    slave_fd: posix.fd_t,
    child_pid: ?posix.pid_t = null,
    session_leader_pid: ?posix.pid_t = null,
    exit_status: ?u32 = null,
    rows: u16,
    cols: u16,
    slave_name: [128]u8 = [_]u8{0} ** 128,
    slave_name_len: usize = 0,

    /// Open a new PTY pair
    pub fn open(rows: u16, cols: u16) !Pty {
        var master_fd: c_int = undefined;
        var slave_fd: c_int = undefined;

        var ws: winsize = .{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };

        var name_buf: [128]u8 = undefined;
        if (c.openpty(&master_fd, &slave_fd, @ptrCast(&name_buf), null, @ptrCast(&ws)) < 0) {
            return error.OpenPtyFailed;
        }
        errdefer {
            posix.close(master_fd);
            posix.close(slave_fd);
        }

        // Set CLOEXEC on master fd - only slave should be inherited by child
        const flags = posix.fcntl(master_fd, posix.F.GETFD, 0) catch {
            return error.SetFlagsFailed;
        };
        _ = posix.fcntl(master_fd, posix.F.SETFD, flags | posix.FD_CLOEXEC) catch {
            return error.SetFlagsFailed;
        };

        const fl_flags = posix.fcntl(master_fd, posix.F.GETFL, 0) catch {
            return error.SetFlagsFailed;
        };
        var fl_o: posix.O = @bitCast(@as(u32, @intCast(fl_flags)));
        fl_o.NONBLOCK = true;
        _ = posix.fcntl(master_fd, posix.F.SETFL, @as(u32, @bitCast(fl_o))) catch {
            return error.SetFlagsFailed;
        };

        var attrs: c.termios = undefined;
        if (c.tcgetattr(master_fd, &attrs) != 0) {
            return error.OpenPtyFailed;
        }
        attrs.c_iflag |= c.IUTF8;
        if (c.tcsetattr(master_fd, c.TCSANOW, &attrs) != 0) {
            return error.OpenPtyFailed;
        }

        var slave_name: [128]u8 = [_]u8{0} ** 128;
        const name_len = std.mem.indexOfScalar(u8, name_buf[0..], 0) orelse name_buf.len;
        if (name_len > 0) {
            @memcpy(slave_name[0..name_len], name_buf[0..name_len]);
        }

        return .{
            .master_fd = master_fd,
            .slave_fd = slave_fd,
            .rows = rows,
            .cols = cols,
            .slave_name = slave_name,
            .slave_name_len = name_len,
        };
    }

    /// Spawn a command in this PTY
    pub fn spawn(self: *Pty, allocator: Allocator, argv: []const []const u8, cwd: ?[]const u8, extra_env: ?[]const []const u8) !void {
        if (argv.len == 0) return error.ExecFailed;
        if (argv.len > 63) return error.ExecFailed;

        // Prepare null-terminated argv BEFORE fork to avoid allocator issues in child
        var argv_z: [64:null]?[*:0]const u8 = undefined;
        var argv_bufs: [64][:0]const u8 = undefined;
        var argv_count: usize = 0;
        errdefer freeDupedZ(allocator, argv_bufs[0..argv_count]);

        for (argv) |arg| {
            argv_bufs[argv_count] = allocator.dupeZ(u8, arg) catch return error.ExecFailed;
            argv_z[argv_count] = argv_bufs[argv_count].ptr;
            argv_count += 1;
        }
        argv_z[argv_count] = null;

        var cwd_z: ?[:0]const u8 = null;
        errdefer if (cwd_z) |z| allocator.free(z);
        if (cwd) |dir| {
            cwd_z = allocator.dupeZ(u8, dir) catch return error.ExecFailed;
        }

        var env_z: [64]?[*:0]const u8 = undefined;
        var env_bufs: [64][:0]const u8 = undefined;
        var env_count: usize = 0;
        errdefer freeDupedZ(allocator, env_bufs[0..env_count]);
        if (extra_env) |env| {
            if (env.len > 64) return error.ExecFailed;
            for (env) |entry| {
                env_bufs[env_count] = allocator.dupeZ(u8, entry) catch return error.ExecFailed;
                env_z[env_count] = env_bufs[env_count].ptr;
                env_count += 1;
            }
        }

        const pid = posix.fork() catch return error.ForkFailed;

        if (pid == 0) {
            self.setupChild(&argv_z, argv_count, cwd_z, env_z[0..env_count]) catch |err| {
                log.err("child process setup failed: {}", .{err});
                posix.exit(1);
            };
            unreachable;
        } else {
            self.child_pid = pid;
            self.session_leader_pid = pid;

            // Close slave_fd in parent — matches portable_pty behavior.
            posix.close(self.slave_fd);
            self.slave_fd = -1;

            freeDupedZ(allocator, argv_bufs[0..argv_count]);
            freeDupedZ(allocator, env_bufs[0..env_count]);
            if (cwd_z) |z| allocator.free(z);
        }
    }

    inline fn freeDupedZ(allocator: Allocator, values: []const [:0]const u8) void {
        for (values) |value| allocator.free(value);
    }

    fn setupChild(self: *Pty, argv_z: *const [64:null]?[*:0]const u8, argc: usize, cwd_z: ?[:0]const u8, extra_env_z: []const ?[*:0]const u8) !void {
        if (c.setsid() < 0) return error.SetSidFailed;

        // Close inherited fds > 2 except slave_fd so daemon sockets or xev
        // dup'd watcher fds cannot leak into the child session.
        {
            const open_max = c.sysconf(c._SC_OPEN_MAX);
            const max_fd: c_int = if (open_max > 0 and open_max <= std.math.maxInt(c_int))
                @intCast(open_max)
            else
                1024;

            var fd: c_int = 3;
            while (fd < max_fd) : (fd += 1) {
                if (fd != self.slave_fd) _ = c.close(fd);
            }
        }

        try posix.dup2(self.slave_fd, posix.STDIN_FILENO);
        try posix.dup2(self.slave_fd, posix.STDOUT_FILENO);
        try posix.dup2(self.slave_fd, posix.STDERR_FILENO);
        if (self.slave_fd > 2) posix.close(self.slave_fd);

        // Set controlling terminal on stdin AFTER dup2
        switch (posix.errno(c.ioctl(posix.STDIN_FILENO, tiocsctty, @as(c_ulong, 0)))) {
            .SUCCESS => {},
            else => return error.IoctlFailed,
        }
        _ = c.tcsetpgrp(posix.STDIN_FILENO, c.getpid());

        resetChildSignals();

        if (cwd_z) |dir| posix.chdir(dir) catch return error.ChdirFailed;

        var env_buf: [256]?[*:0]const u8 = undefined;
        const env_count = buildChildEnv(&env_buf, extra_env_z);
        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(&env_buf);
        const err = posix.execvpeZ(argv_z[0].?, @ptrCast(argv_z[0..argc :null]), envp);
        log.err("execvpe failed: {}", .{err});
        _ = env_count;
        return error.ExecFailed;
    }

    /// Reset signal handlers and unblock all signals for the child process.
    fn resetChildSignals() void {
        var sa: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        const signals = [_]u6{
            posix.SIG.HUP,  posix.SIG.INT,  posix.SIG.QUIT,  posix.SIG.TERM,
            posix.SIG.CHLD, posix.SIG.PIPE, posix.SIG.WINCH, posix.SIG.ALRM,
        };
        for (signals) |sig| posix.sigaction(sig, &sa, null);

        var empty_cset: c.sigset_t = undefined;
        _ = c.sigemptyset(&empty_cset);
        _ = c.sigprocmask(c.SIG_SETMASK, &empty_cset, null);
    }

    /// Build child environment: copy parent env, replace TERM, add COLORTERM,
    /// then overlay any extra KEY=VALUE entries from the caller.
    fn buildChildEnv(env_buf: *[256]?[*:0]const u8, extra_env_z: []const ?[*:0]const u8) usize {
        var env_count: usize = 0;

        var i: usize = 0;
        while (std.c.environ[i]) |entry| : (i += 1) {
            if (env_count >= env_buf.len - 3 - extra_env_z.len) break;
            const entry_slice = std.mem.span(entry);
            // Skip TERM (we override it) and any keys that extra_env overrides
            if (std.mem.startsWith(u8, entry_slice, "TERM=")) continue;
            if (isOverriddenByZ(entry_slice, extra_env_z)) continue;
            env_buf[env_count] = entry;
            env_count += 1;
        }

        std.debug.assert(env_count + 3 + extra_env_z.len <= env_buf.len);
        env_buf[env_count] = "TERM=xterm-256color";
        env_count += 1;
        env_buf[env_count] = "COLORTERM=truecolor";
        env_count += 1;

        for (extra_env_z) |entry| {
            env_buf[env_count] = entry;
            env_count += 1;
        }

        env_buf[env_count] = null;
        return env_count;
    }

    /// Check if any entry in extra overrides the same key as parent_entry.
    fn isOverriddenByZ(parent_entry: []const u8, extra: []const ?[*:0]const u8) bool {
        const eq_pos = std.mem.indexOfScalar(u8, parent_entry, '=') orelse return false;
        const parent_key = parent_entry[0 .. eq_pos + 1]; // include '='
        for (extra) |e| {
            if (e) |entry| {
                const entry_slice = std.mem.span(entry);
                if (std.mem.startsWith(u8, entry_slice, parent_key)) return true;
            }
        }
        return false;
    }

    /// Resize the PTY
    pub fn resize(self: *Pty, rows: u16, cols: u16) !void {
        var ws: winsize = .{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };

        const ret = c.ioctl(self.master_fd, tiocswinsz, @as(?*anyopaque, @ptrCast(&ws)));
        if (ret < 0) return error.IoctlFailed;

        self.rows = rows;
        self.cols = cols;

        // Resize the slave separately because many terminal programs query window size from the
        // stdio side with TIOCGWINSZ. Updating the master keeps the kernel PTY state consistent,
        // but reopening the slave preserves direct stdin-side size probes such as `stty size`.
        if (self.slave_name_len > 0) {
            var name_z: [129]u8 = [_]u8{0} ** 129;
            @memcpy(name_z[0..self.slave_name_len], self.slave_name[0..self.slave_name_len]);
            name_z[self.slave_name_len] = 0;
            const slave_fd = posix.openZ(name_z[0..self.slave_name_len :0], .{ .ACCMODE = .RDWR }, 0) catch null;
            if (slave_fd) |fd| {
                _ = c.ioctl(fd, tiocswinsz, @as(?*anyopaque, @ptrCast(&ws)));
                posix.close(fd);
            }
        }

        self.notifyWindowChange();
    }

    /// Read from PTY master
    pub fn read(self: *Pty, buf: []u8) !usize {
        return posix.read(self.master_fd, buf);
    }

    /// Write all bytes to PTY master, looping on partial writes
    pub fn write(self: *Pty, data: []const u8) !void {
        var remaining = data;
        while (remaining.len > 0) {
            const n = try posix.write(self.master_fd, remaining);
            remaining = remaining[n..];
        }
    }

    /// Check if child process has exited
    pub fn hasExited(self: *Pty) bool {
        const pid = self.child_pid orelse return true;
        if (self.waitpidNohang(pid)) {
            log.info("Child {d} exited", .{pid});
            self.child_pid = null;
            if (!self.sessionStillControlsTty()) {
                self.session_leader_pid = null;
            }
            return true;
        }
        return false;
    }

    /// Get exit code from exit status (only valid after hasExited returns true)
    pub fn exitCode(self: *const Pty) ?u8 {
        const status = self.exit_status orelse return null;
        if (status & 0x7f == 0) {
            return @intCast((status >> 8) & 0xff);
        }
        const sig: u8 = @intCast(status & 0x7f);
        return sig +| 128;
    }

    const SignalOutcome = enum {
        signaled,
        not_found,
        failed,
    };

    /// Notify the current PTY foreground workload about a window-size change.
    pub fn notifyWindowChange(self: *Pty) void {
        _ = self.signalWindowChangeTargets();
    }

    /// Ask the session process tree to terminate. This is non-blocking so
    /// daemon request handlers can start teardown without sleeping.
    pub fn requestTerminate(self: *Pty) void {
        _ = self.signalSessionTargets(posix.SIG.TERM);
    }

    /// Escalate a pending shutdown to SIGKILL.
    pub fn requestKill(self: *Pty) void {
        _ = self.signalSessionTargets(posix.SIG.KILL);
    }

    /// Send an arbitrary signal to the live PTY foreground job and session
    /// leader fallback path.
    pub fn signal(self: *Pty, sig: u6) !void {
        switch (self.signalSessionTargets(sig)) {
            .signaled => {},
            .not_found => return error.ProcessNotFound,
            .failed => return error.SignalFailed,
        }
    }

    /// Kill the child process and wait for it to reap before closing fds.
    /// This is a synchronous fallback for direct PTY ownership; daemon-owned
    /// live sessions use requestTerminate/requestKill on the event loop.
    pub fn kill(self: *Pty) void {
        const pid = self.child_pid orelse return;

        if (self.signalSessionTargets(posix.SIG.TERM) == .not_found) {
            self.child_pid = null;
            return;
        }
        std.Thread.sleep(100 * std.time.ns_per_ms);
        if (self.waitpidNohang(pid)) {
            self.child_pid = null;
            return;
        }

        switch (self.signalSessionTargets(posix.SIG.KILL)) {
            .not_found => {
                self.child_pid = null;
                return;
            },
            .failed => return,
            .signaled => {},
        }
        self.waitpidBlocking(pid);
        self.child_pid = null;
    }

    fn signalSessionTargets(self: *Pty, sig: u6) SignalOutcome {
        const session_pgrp = self.sessionProcessGroup();
        const child_pid = self.child_pid;
        const fg_pgrp = self.foregroundProcessGroup();
        if (session_pgrp == null and child_pid == null and fg_pgrp == null) return .not_found;

        var sent = false;
        var saw_not_found = false;
        if (fg_pgrp) |pgrp| {
            recordSignalOutcome(signalProcessGroup(pgrp, sig), &sent, &saw_not_found);
        }
        if (session_pgrp) |pgrp| {
            if (fg_pgrp == null or fg_pgrp.? != pgrp) {
                recordSignalOutcome(signalProcessGroup(pgrp, sig), &sent, &saw_not_found);
            }
        }
        if (child_pid) |pid| {
            recordSignalOutcome(signalProcess(pid, sig), &sent, &saw_not_found);
        }

        if (sent) return .signaled;
        if (saw_not_found) return .not_found;
        return .failed;
    }

    fn signalWindowChangeTargets(self: *Pty) SignalOutcome {
        const fg_pgrp = self.foregroundProcessGroup();
        const session_pgrp = self.sessionProcessGroup();
        const child_pid = self.child_pid;
        if (fg_pgrp == null and session_pgrp == null and child_pid == null) return .not_found;

        var sent = false;
        var saw_not_found = false;
        if (fg_pgrp) |pgrp| {
            recordSignalOutcome(signalProcessGroup(pgrp, posix.SIG.WINCH), &sent, &saw_not_found);
        }
        if (session_pgrp) |pgrp| {
            if (fg_pgrp == null or fg_pgrp.? != pgrp) {
                recordSignalOutcome(signalProcessGroup(pgrp, posix.SIG.WINCH), &sent, &saw_not_found);
            }
        }
        if (child_pid) |pid| {
            recordSignalOutcome(signalProcess(pid, posix.SIG.WINCH), &sent, &saw_not_found);
        }

        if (sent) return .signaled;
        if (saw_not_found) return .not_found;
        return .failed;
    }

    fn sessionProcessGroup(self: *Pty) ?posix.pid_t {
        const leader_pid = self.session_leader_pid orelse return null;
        if (self.child_pid != null or self.sessionStillControlsTty()) {
            return leader_pid;
        }
        self.session_leader_pid = null;
        return null;
    }

    fn sessionStillControlsTty(self: *const Pty) bool {
        const leader_pid = self.session_leader_pid orelse return false;
        return self.controllingSessionId() == leader_pid;
    }

    fn controllingSessionId(self: *const Pty) ?posix.pid_t {
        if (self.master_fd < 0) return null;
        if (!@hasDecl(c, "TIOCGSID")) return null;

        var sid: c_int = 0;
        if (c.ioctl(self.master_fd, c.TIOCGSID, @as(?*anyopaque, @ptrCast(&sid))) != 0) {
            return null;
        }
        if (sid <= 0) return null;
        return sid;
    }

    fn foregroundProcessGroup(self: *const Pty) ?posix.pid_t {
        var master_pgrp: c_int = 0;
        if (self.master_fd < 0) return null;
        if (c.ioctl(self.master_fd, tiocgpgrp, @as(?*anyopaque, @ptrCast(&master_pgrp))) != 0) {
            return null;
        }
        if (master_pgrp <= 0) return null;
        return master_pgrp;
    }

    fn signalProcessGroup(pgrp: posix.pid_t, sig: u6) SignalOutcome {
        posix.kill(-pgrp, sig) catch |err| return switch (err) {
            error.ProcessNotFound => .not_found,
            else => .failed,
        };
        return .signaled;
    }

    fn signalProcess(pid: posix.pid_t, sig: u6) SignalOutcome {
        posix.kill(pid, sig) catch |err| return switch (err) {
            error.ProcessNotFound => .not_found,
            else => .failed,
        };
        return .signaled;
    }

    fn recordSignalOutcome(outcome: SignalOutcome, sent: *bool, saw_not_found: *bool) void {
        switch (outcome) {
            .signaled => sent.* = true,
            .not_found => saw_not_found.* = true,
            .failed => {},
        }
    }

    /// Non-blocking waitpid that handles EINTR/ECHILD correctly.
    /// Returns true if child exited (or was already reaped).
    fn waitpidNohang(self: *Pty, pid: posix.pid_t) bool {
        var status: c_int = undefined;
        while (true) {
            const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return false;
                    self.exit_status = @bitCast(status);
                    return true;
                },
                .INTR => continue,
                .CHILD => return true,
                else => return false,
            }
        }
    }

    /// Blocking waitpid that handles EINTR/ECHILD correctly.
    fn waitpidBlocking(self: *Pty, pid: posix.pid_t) void {
        var status: c_int = undefined;
        while (true) {
            const rc = std.c.waitpid(pid, &status, 0);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    self.exit_status = @bitCast(status);
                    return;
                },
                .INTR => continue,
                .CHILD => return,
                else => return,
            }
        }
    }

    /// Abandon PTY fds without waiting for the child to exit.
    pub fn abandonFds(self: *Pty) void {
        if (self.master_fd >= 0) {
            posix.close(self.master_fd);
            self.master_fd = -1;
        }
        if (self.slave_fd >= 0) {
            posix.close(self.slave_fd);
            self.slave_fd = -1;
        }
        self.session_leader_pid = null;
    }

    /// Abandon PTY ownership without waiting for the child to exit.
    pub fn abandon(self: *Pty) void {
        self.abandonFds();
        self.child_pid = null;
    }

    /// Close the PTY
    pub fn close(self: *Pty) void {
        self.kill();
        self.abandon();
    }

    /// Set non-blocking mode on master fd
    pub fn setNonBlocking(self: *Pty, non_blocking: bool) !void {
        const flags = try posix.fcntl(self.master_fd, posix.F.GETFL, 0);
        var fl_o: posix.O = @bitCast(@as(u32, @intCast(flags)));
        fl_o.NONBLOCK = non_blocking;
        _ = try posix.fcntl(self.master_fd, posix.F.SETFL, @as(u32, @bitCast(fl_o)));
    }
};

test "pty open" {
    var pty = try Pty.open(24, 80);
    defer pty.close();
    try std.testing.expect(pty.master_fd >= 0);
}

test "pty in-band size report reaches child" {
    const allocator = std.testing.allocator;

    var pty = try Pty.open(24, 80);
    defer pty.close();

    try pty.spawn(allocator, &[_][]const u8{"cat"}, null, null);
    std.Thread.sleep(50 * std.time.ns_per_ms);

    const report = "\x1b[48;40;120;0;0t";
    var payload: [report.len + 1]u8 = undefined;
    @memcpy(payload[0..report.len], report);
    payload[report.len] = '\n';
    try pty.write(&payload);

    var output = std.array_list.Managed(u8).init(allocator);
    defer output.deinit();

    const deadline = std.time.milliTimestamp() + 1500;
    var buf: [512]u8 = undefined;
    while (std.time.milliTimestamp() < deadline) {
        const n = pty.read(&buf) catch |err| {
            if (err == error.WouldBlock) {
                std.Thread.sleep(10 * std.time.ns_per_ms);
                continue;
            }
            return err;
        };
        if (n == 0) break;
        try output.appendSlice(buf[0..n]);
        if (std.mem.indexOf(u8, output.items, report) != null) break;
    }

    try std.testing.expect(std.mem.indexOf(u8, output.items, report) != null);
}

test "reaped child clears stale session leader fallback" {
    const allocator = std.testing.allocator;

    var pty = try Pty.open(24, 80);
    defer pty.abandon();

    try pty.spawn(allocator, &[_][]const u8{ "/bin/sh", "-c", "exit 0" }, null, null);

    const deadline = std.time.milliTimestamp() + 2000;
    while (!pty.hasExited() and std.time.milliTimestamp() < deadline) {
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }

    try std.testing.expectEqual(@as(?posix.pid_t, null), pty.child_pid);
    try std.testing.expectEqual(@as(?posix.pid_t, null), pty.session_leader_pid);
}

test "vt in-band size report on enable" {
    const allocator = std.testing.allocator;

    var term = try Terminal.init(allocator, .{ .cols = 80, .rows = 24 });
    defer term.deinit();

    var output = std.array_list.Managed(u8).init(allocator);
    defer output.deinit();

    var handler = vt_handler.Handler.init(&term.inner);
    handler.setWriteCallback(&output, struct {
        fn write(ctx: ?*anyopaque, data: []const u8) anyerror!void {
            const out: *std.array_list.Managed(u8) = @ptrCast(@alignCast(ctx));
            try out.appendSlice(data);
        }
    }.write);

    var stream = vt_handler.Stream.initAlloc(allocator, handler);
    defer stream.deinit();

    try stream.nextSlice("\x1b[?2048h");

    try std.testing.expect(std.mem.indexOf(u8, output.items, "\x1b[48;24;80;0;0t") != null);
}
