//! PTY (pseudo-terminal) management using openpty.
//! Handles spawning child processes with proper terminal setup.

const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const log = std.log.scoped(.pty);

// Use cImport for proper libc integration
const c = switch (builtin.os.tag) {
    .macos => @cImport({
        @cInclude("sys/ioctl.h");
        @cInclude("util.h");
        @cInclude("termios.h");
        @cInclude("unistd.h");
    }),
    else => @cImport({
        @cInclude("sys/ioctl.h");
        @cInclude("pty.h");
        @cInclude("termios.h");
        @cInclude("unistd.h");
    }),
};

// Constants for ioctl - manually define for cross-compilation
const tiocsctty = if (builtin.os.tag == .macos) 536900705 else c.tiocsctty;
const tiocswinsz = if (builtin.os.tag == .macos) 2148037735 else c.tiocswinsz;

pub const winsize = c.winsize;

pub const Pty = struct {
    master_fd: posix.fd_t,
    slave_fd: posix.fd_t,
    child_pid: ?posix.pid_t = null,
    rows: u16,
    cols: u16,

    pub const Error = error{
        OpenPtyFailed,
        ForkFailed,
        ExecFailed,
        SetSidFailed,
        IoctlFailed,
        SetFlagsFailed,
        ChdirFailed,
    } || posix.OpenError || posix.UnexpectedError;

    /// Open a new PTY pair
    pub fn open(rows: u16, cols: u16) Error!Pty {
        var master_fd: c_int = undefined;
        var slave_fd: c_int = undefined;

        var ws = winsize{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };

        if (c.openpty(&master_fd, &slave_fd, null, null, @ptrCast(&ws)) < 0) {
            return Error.OpenPtyFailed;
        }
        errdefer {
            posix.close(master_fd);
            posix.close(slave_fd);
        }

        // Set CLOEXEC on master fd - only slave should be inherited by child
        const flags = posix.fcntl(master_fd, posix.F.GETFD, 0) catch {
            return Error.SetFlagsFailed;
        };
        _ = posix.fcntl(master_fd, posix.F.SETFD, flags | posix.FD_CLOEXEC) catch {
            return Error.SetFlagsFailed;
        };

        // Set non-blocking on master
        const fl_flags = posix.fcntl(master_fd, posix.F.GETFL, 0) catch {
            return Error.SetFlagsFailed;
        };
        var fl_o: posix.O = @bitCast(@as(u32, @intCast(fl_flags)));
        fl_o.NONBLOCK = true;
        _ = posix.fcntl(master_fd, posix.F.SETFL, @as(u32, @bitCast(fl_o))) catch {
            return Error.SetFlagsFailed;
        };

        // Enable UTF-8 mode
        var attrs: c.termios = undefined;
        if (c.tcgetattr(master_fd, &attrs) != 0) {
            return Error.OpenPtyFailed;
        }
        attrs.c_iflag |= c.IUTF8;
        if (c.tcsetattr(master_fd, c.TCSANOW, &attrs) != 0) {
            return Error.OpenPtyFailed;
        }

        return Pty{
            .master_fd = master_fd,
            .slave_fd = slave_fd,
            .rows = rows,
            .cols = cols,
        };
    }

    /// Spawn a command in this PTY
    pub fn spawn(self: *Pty, allocator: Allocator, argv: []const []const u8, cwd: ?[]const u8) Error!void {
        if (argv.len == 0) return Error.ExecFailed;
        if (argv.len > 63) return Error.ExecFailed;

        // Prepare null-terminated argv BEFORE fork to avoid allocator issues in child
        var argv_z: [64:null]?[*:0]const u8 = undefined;
        var argv_bufs: [64][:0]const u8 = undefined;

        for (argv, 0..) |arg, i| {
            argv_bufs[i] = allocator.dupeZ(u8, arg) catch return Error.ExecFailed;
            argv_z[i] = argv_bufs[i].ptr;
        }
        argv_z[argv.len] = null;

        // Also prepare cwd if specified
        var cwd_z: ?[:0]const u8 = null;
        if (cwd) |dir| {
            cwd_z = allocator.dupeZ(u8, dir) catch return Error.ExecFailed;
        }

        const pid = posix.fork() catch return Error.ForkFailed;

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
            // Close slave in parent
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

        // Create new session
        if (c.setsid() < 0) {
            return Error.SetSidFailed;
        }

        // Set controlling terminal
        switch (posix.errno(c.ioctl(self.slave_fd, tiocsctty, @as(c_ulong, 0)))) {
            .SUCCESS => {},
            else => return Error.IoctlFailed,
        }

        // On macOS, need to clear CLOEXEC on slave before dup2
        if (builtin.os.tag == .macos) {
            const fd_flags = try posix.fcntl(self.slave_fd, posix.F.GETFD, 0);
            if (fd_flags & posix.FD_CLOEXEC != 0) {
                _ = try posix.fcntl(self.slave_fd, posix.F.SETFD, fd_flags & ~@as(u32, posix.FD_CLOEXEC));
            }
        }

        // Dup slave to stdin/stdout/stderr
        try posix.dup2(self.slave_fd, posix.STDIN_FILENO);
        try posix.dup2(self.slave_fd, posix.STDOUT_FILENO);
        try posix.dup2(self.slave_fd, posix.STDERR_FILENO);

        if (self.slave_fd > 2) {
            posix.close(self.slave_fd);
        }
        posix.close(self.master_fd);

        // Change directory if specified
        if (cwd_z) |dir| {
            posix.chdir(dir) catch return Error.ChdirFailed;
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

        // Add TERM=xterm-ghostty (matches ghostty terminal)
        env_buf[env_count] = "TERM=xterm-ghostty";
        env_count += 1;
        env_buf[env_count] = null;

        // Execute with modified environment
        const err = posix.execveZ(argv_z[0].?, @ptrCast(argv_z[0..argc :null]), @ptrCast(&env_buf));
        log.err("execve failed: {}", .{err});
        return Error.ExecFailed;
    }

    /// Resize the PTY
    pub fn resize(self: *Pty, rows: u16, cols: u16) !void {
        self.rows = rows;
        self.cols = cols;

        var ws = winsize{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };

        if (c.ioctl(self.master_fd, tiocswinsz, @intFromPtr(&ws)) < 0) {
            return error.IoctlFailed;
        }
    }

    /// Read from PTY master
    pub fn read(self: *Pty, buf: []u8) !usize {
        return posix.read(self.master_fd, buf) catch |err| switch (err) {
            error.WouldBlock => return 0,
            else => return err,
        };
    }

    /// Write to PTY master
    pub fn write(self: *Pty, data: []const u8) !usize {
        return posix.write(self.master_fd, data);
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
            posix.kill(pid, posix.SIG.TERM) catch {};
            // Give it a moment, then force kill
            std.Thread.sleep(100 * std.time.ns_per_ms);
            posix.kill(pid, posix.SIG.KILL) catch {};
            _ = posix.waitpid(pid, 0);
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
