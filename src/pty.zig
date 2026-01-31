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
    pub fn spawn(self: *Pty, allocator: Allocator, argv: []const []const u8, cwd: ?[]const u8) !void {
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

        // Also prepare cwd if specified
        var cwd_z: ?[:0]const u8 = null;
        if (cwd) |dir| {
            cwd_z = allocator.dupeZ(u8, dir) catch return error.ExecFailed;
        }

        const pid = posix.fork() catch {
            // Clean up allocated strings on fork failure
            for (0..argv.len) |i| {
                allocator.free(argv_bufs[i]);
            }
            if (cwd_z) |z| {
                allocator.free(z);
            }
            return error.ForkFailed;
        };

        if (pid == 0) {
            // Child process - no allocator use after this point
            self.setupChild(&argv_z, argv.len, cwd_z) catch |err| {
                log.err("child process setup failed: {}", .{err});
                posix.exit(1);
            };
            unreachable;
        } else {
            // Parent process
            self.child_pid = pid;

            // Close slave_fd in parent — matches portable_pty behavior.
            // The child has its own copy via dup2 to stdin/stdout/stderr.
            posix.close(self.slave_fd);
            self.slave_fd = -1;

            // Free the duplicated strings in parent (child has its own copy after fork)
            for (0..argv.len) |i| {
                allocator.free(argv_bufs[i]);
            }
            if (cwd_z) |z| {
                allocator.free(z);
            }
        }
    }

    fn setupChild(self: *Pty, argv_z: *const [64:null]?[*:0]const u8, argc: usize, cwd_z: ?[:0]const u8) !void {
        // Create new session — must happen before TIOCSCTTY
        if (c.setsid() < 0) {
            return error.SetSidFailed;
        }

        // Close ALL inherited fds > 2 except slave_fd.
        // This matches portable_pty's close_random_fds() and prevents
        // leaked daemon fds (epoll, Zig runtime pipes, etc.) from
        // interfering with the child's terminal session.
        // Use C close() since posix.close() panics on EBADF.
        {
            var fd: c_int = 3;
            while (fd < 256) : (fd += 1) {
                if (fd != self.slave_fd) {
                    _ = c.close(fd);
                }
            }
        }

        // Dup slave to stdin/stdout/stderr BEFORE TIOCSCTTY
        try posix.dup2(self.slave_fd, posix.STDIN_FILENO);
        try posix.dup2(self.slave_fd, posix.STDOUT_FILENO);
        try posix.dup2(self.slave_fd, posix.STDERR_FILENO);

        if (self.slave_fd > 2) {
            posix.close(self.slave_fd);
        }

        // Set controlling terminal on fd 0 (stdin) AFTER dup2.
        // This matches portable_pty which uses TIOCSCTTY(0) after
        // redirecting stdin to the slave fd. Using stdin (fd 0) instead
        // of the raw slave_fd ensures proper kernel association.
        switch (posix.errno(c.ioctl(posix.STDIN_FILENO, tiocsctty, @as(c_ulong, 0)))) {
            .SUCCESS => {},
            else => return error.IoctlFailed,
        }

        // Make this process group the foreground process group for the terminal.
        // This improves SIGWINCH delivery semantics for some applications.
        _ = c.tcsetpgrp(posix.STDIN_FILENO, c.getpid());

        // Reset signal handlers to default
        var sa: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(posix.SIG.HUP, &sa, null);
        posix.sigaction(posix.SIG.INT, &sa, null);
        posix.sigaction(posix.SIG.QUIT, &sa, null);
        posix.sigaction(posix.SIG.TERM, &sa, null);
        posix.sigaction(posix.SIG.CHLD, &sa, null);
        posix.sigaction(posix.SIG.PIPE, &sa, null);
        posix.sigaction(posix.SIG.WINCH, &sa, null);
        posix.sigaction(posix.SIG.ALRM, &sa, null);

        // Unblock all signals
        var empty_cset: c.sigset_t = undefined;
        _ = c.sigemptyset(&empty_cset);
        _ = c.sigprocmask(c.SIG_SETMASK, &empty_cset, null);

        // Change directory if specified
        if (cwd_z) |dir| {
            posix.chdir(dir) catch return error.ChdirFailed;
        }

        // Build environment with TERM set
        var env_buf: [256]?[*:0]const u8 = undefined;
        var env_count: usize = 0;

        // Copy parent environment, skipping existing TERM
        var i: usize = 0;
        while (std.c.environ[i]) |entry| : (i += 1) {
            if (env_count >= env_buf.len - 2) break; // Leave room for TERM + null
            // Skip existing TERM entries
            const entry_slice = std.mem.span(entry);
            if (!std.mem.startsWith(u8, entry_slice, "TERM=")) {
                env_buf[env_count] = entry;
                env_count += 1;
            }
        }

        // Add TERM=xterm-256color (widely supported, matches prise)
        env_buf[env_count] = "TERM=xterm-256color";
        env_count += 1;
        // Add COLORTERM=truecolor for true color support
        env_buf[env_count] = "COLORTERM=truecolor";
        env_count += 1;
        env_buf[env_count] = null;

        // Execute with modified environment (execvpeZ searches PATH)
        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(&env_buf);
        const err = posix.execvpeZ(argv_z[0].?, @ptrCast(argv_z[0..argc :null]), envp);
        log.err("execvpe failed: {}", .{err});
        return error.ExecFailed;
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
        if (self.child_pid) |pid| {
            const result = posix.waitpid(pid, std.c.W.NOHANG);
            if (result.pid != 0) {
                log.info("Child {d} exited with status {d}", .{ pid, result.status });
                self.child_pid = null;
                return true;
            }
            return false;
        }
        return true;
    }

    /// Kill the child process
    pub fn kill(self: *Pty) void {
        if (self.child_pid) |pid| {
            posix.kill(pid, posix.SIG.TERM) catch |err| {
                log.warn("Failed to send SIGTERM to {d}: {}", .{ pid, err });
            };
            // Give it a moment, then force kill
            std.Thread.sleep(100 * std.time.ns_per_ms);
            posix.kill(pid, posix.SIG.KILL) catch |err| {
                log.warn("Failed to send SIGKILL to {d}: {}", .{ pid, err });
            };
            // Use WNOHANG to avoid blocking if already reaped by cleanupDead
            const result = posix.waitpid(pid, std.c.W.NOHANG);
            if (result.pid == 0) {
                // Not yet exited, wait briefly
                std.Thread.sleep(50 * std.time.ns_per_ms);
                _ = posix.waitpid(pid, std.c.W.NOHANG);
            }
            self.child_pid = null;
        }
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

    try pty.spawn(allocator, &[_][]const u8{"cat"}, null);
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
