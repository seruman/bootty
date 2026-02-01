//! PTY (pseudo-terminal) management using openpty.
//! Handles spawning child processes with proper terminal setup.

const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;
const Allocator = std.mem.Allocator;
const Terminal = @import("terminal.zig").Terminal;
const vt_handler = @import("vt_handler.zig");

const log = std.log.scoped(.pty);

// Use cImport for proper libc integration
const c = switch (builtin.os.tag) {
    .macos => @cImport({
        @cInclude("sys/ioctl.h");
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

// Constants for ioctl
const tiocsctty = c.TIOCSCTTY;
const tiocswinsz = c.TIOCSWINSZ;
const tiocgwinsz = c.TIOCGWINSZ;
const tiocgpgrp = c.TIOCGPGRP;

pub const winsize = c.winsize;

pub const Pty = struct {
    master_fd: posix.fd_t,
    slave_fd: posix.fd_t,
    child_pid: ?posix.pid_t = null,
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

        // Set non-blocking on master
        const fl_flags = posix.fcntl(master_fd, posix.F.GETFL, 0) catch {
            return error.SetFlagsFailed;
        };
        var fl_o: posix.O = @bitCast(@as(u32, @intCast(fl_flags)));
        fl_o.NONBLOCK = true;
        _ = posix.fcntl(master_fd, posix.F.SETFL, @as(u32, @bitCast(fl_o))) catch {
            return error.SetFlagsFailed;
        };

        // Enable UTF-8 mode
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

        for (argv, 0..) |arg, i| {
            argv_bufs[i] = allocator.dupeZ(u8, arg) catch return error.ExecFailed;
            argv_z[i] = argv_bufs[i].ptr;
        }
        argv_z[argv.len] = null;

        // Prepare null-terminated cwd
        var cwd_z: ?[:0]const u8 = null;
        if (cwd) |dir| {
            cwd_z = allocator.dupeZ(u8, dir) catch return error.ExecFailed;
        }

        // Prepare null-terminated extra env entries
        var env_z: [64]?[*:0]const u8 = undefined;
        var env_bufs: [64][:0]const u8 = undefined;
        const env_count = if (extra_env) |env| blk: {
            if (env.len > 64) return error.ExecFailed;
            for (env, 0..) |entry, i| {
                env_bufs[i] = allocator.dupeZ(u8, entry) catch return error.ExecFailed;
                env_z[i] = env_bufs[i].ptr;
            }
            break :blk env.len;
        } else 0;

        const pid = posix.fork() catch {
            for (0..argv.len) |i| allocator.free(argv_bufs[i]);
            for (0..env_count) |i| allocator.free(env_bufs[i]);
            if (cwd_z) |z| allocator.free(z);
            return error.ForkFailed;
        };

        if (pid == 0) {
            // Child process - no allocator use after this point
            self.setupChild(&argv_z, argv.len, cwd_z, env_z[0..env_count]) catch |err| {
                log.err("child process setup failed: {}", .{err});
                posix.exit(1);
            };
            unreachable;
        } else {
            // Parent process
            self.child_pid = pid;

            // Close slave_fd in parent — matches portable_pty behavior.
            posix.close(self.slave_fd);
            self.slave_fd = -1;

            // Free the duplicated strings in parent (child has its own copy after fork)
            for (0..argv.len) |i| allocator.free(argv_bufs[i]);
            for (0..env_count) |i| allocator.free(env_bufs[i]);
            if (cwd_z) |z| allocator.free(z);
        }
    }

    fn setupChild(self: *Pty, argv_z: *const [64:null]?[*:0]const u8, argc: usize, cwd_z: ?[:0]const u8, extra_env_z: []const ?[*:0]const u8) !void {
        if (c.setsid() < 0) return error.SetSidFailed;

        // Close ALL inherited fds > 2 except slave_fd to prevent
        // leaked daemon fds from interfering with the child session.
        {
            var fd: c_int = 3;
            while (fd < 256) : (fd += 1) {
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

        // Append extra env entries (null-terminated, prepared before fork)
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
        self.rows = rows;
        self.cols = cols;

        var ws: winsize = .{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };

        // Resize master PTY.
        const ret = c.ioctl(self.master_fd, tiocswinsz, @as(?*anyopaque, @ptrCast(&ws)));
        if (ret < 0) return error.IoctlFailed;

        var master_pgrp: c_int = 0;
        if (c.ioctl(self.master_fd, tiocgpgrp, @as(?*anyopaque, @ptrCast(&master_pgrp))) != 0) {
            master_pgrp = 0;
        }

        // Resize slave PTY so applications reading from stdin see the new size.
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

        if (master_pgrp > 0) {
            _ = c.kill(-master_pgrp, c.SIGWINCH);
        } else if (self.child_pid) |pid| {
            _ = c.kill(-pid, c.SIGWINCH);
            _ = c.kill(pid, c.SIGWINCH);
        }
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
            return true;
        }
        return false;
    }

    /// Get exit code from exit status (only valid after hasExited returns true)
    pub fn exitCode(self: *const Pty) ?u8 {
        const status = self.exit_status orelse return null;
        // Extract exit code: bits 8-15 for normal exit
        if (status & 0x7f == 0) {
            return @intCast((status >> 8) & 0xff);
        }
        // Killed by signal: return 128 + signal
        const sig: u8 = @intCast(status & 0x7f);
        return sig +| 128;
    }

    /// Kill the child process.
    /// Safe to call even if the child was already reaped by readThread's
    /// hasExited() — uses raw waitpid to handle ECHILD gracefully.
    pub fn kill(self: *Pty) void {
        const pid = self.child_pid orelse return;

        // Try graceful shutdown first
        posix.kill(pid, posix.SIG.TERM) catch {
            // Process may already be dead — that's fine
            self.child_pid = null;
            return;
        };

        // Check if it exited after SIGTERM
        std.Thread.sleep(100 * std.time.ns_per_ms);
        if (self.waitpidNohang(pid)) {
            self.child_pid = null;
            return;
        }

        // Force kill
        posix.kill(pid, posix.SIG.KILL) catch {
            self.child_pid = null;
            return;
        };
        self.waitpidBlocking(pid);
        self.child_pid = null;
    }

    /// Non-blocking waitpid that handles ECHILD (already reaped).
    /// Returns true if child exited (or was already reaped).
    fn waitpidNohang(self: *Pty, pid: posix.pid_t) bool {
        var status: c_int = undefined;
        const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (rc > 0) {
            self.exit_status = @bitCast(status);
            return true;
        }
        if (rc < 0) return true; // ECHILD — already reaped
        return false; // rc == 0 — still running
    }

    /// Blocking waitpid that handles ECHILD (already reaped).
    fn waitpidBlocking(self: *Pty, pid: posix.pid_t) void {
        var status: c_int = undefined;
        const rc = std.c.waitpid(pid, &status, 0);
        if (rc > 0) {
            self.exit_status = @bitCast(status);
        }
        // rc < 0 (ECHILD) means already reaped — that's fine
    }

    /// Close the PTY
    pub fn close(self: *Pty) void {
        self.kill();
        if (self.master_fd >= 0) {
            posix.close(self.master_fd);
            self.master_fd = -1;
        }
        if (self.slave_fd >= 0) {
            posix.close(self.slave_fd);
            self.slave_fd = -1;
        }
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
