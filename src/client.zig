//! Client for communicating with the bootty daemon.
//! Auto-starts daemon if not running.

const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
const daemon = @import("daemon.zig");
const protocol = @import("protocol.zig");

pub const Client = struct {
    allocator: Allocator,
    socket_path: []const u8,
    fd: ?posix.socket_t = null,

    const CONNECT_TIMEOUT_MS = 5000;
    const CONNECT_RETRY_MS = 100;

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
        // Try to connect directly first
        if (self.tryConnect()) {
            return;
        }

        // Daemon not running, start it
        try self.startDaemon();

        // Wait for daemon to become available
        const start = std.time.milliTimestamp();
        while (std.time.milliTimestamp() - start < CONNECT_TIMEOUT_MS) {
            if (self.tryConnect()) {
                return;
            }
            std.Thread.sleep(CONNECT_RETRY_MS * std.time.ns_per_ms);
        }

        return error.DaemonStartFailed;
    }

    fn tryConnect(self: *Client) bool {
        const fd = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0) catch return false;

        var addr: posix.sockaddr.un = .{ .path = undefined };
        const path_len = @min(self.socket_path.len, addr.path.len - 1);
        @memcpy(addr.path[0..path_len], self.socket_path[0..path_len]);
        addr.path[path_len] = 0;

        posix.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)) catch {
            posix.close(fd);
            return false;
        };

        self.fd = fd;
        return true;
    }

    fn startDaemon(self: *Client) !void {
        _ = self;

        // Get path to current executable (null-terminated)
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const exe_path = std.fs.selfExePath(&path_buf) catch return error.DaemonStartFailed;
        path_buf[exe_path.len] = 0;
        const exe_path_z: [*:0]const u8 = @ptrCast(path_buf[0..exe_path.len :0]);

        // Fork and exec daemon
        const pid = posix.fork() catch return error.DaemonStartFailed;

        if (pid == 0) {
            // Child process - become daemon

            // Create new session
            _ = posix.setsid() catch {};

            // Close standard file descriptors
            posix.close(0);
            posix.close(1);
            posix.close(2);

            // Open /dev/null for stdin, log file for stdout/stderr
            _ = posix.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch {};
            _ = posix.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch {};
            _ = posix.open("/tmp/bootty-debug.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch {
                _ = posix.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0) catch {};
            };

            // Exec daemon mode using execve with inherited environment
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

        // Parent continues
    }

    /// Disconnect from daemon
    pub fn disconnect(self: *Client) void {
        if (self.fd) |fd| {
            posix.close(fd);
            self.fd = null;
        }
    }

    pub const ParsedResponse = std.json.Parsed(protocol.Response);

    /// Send a request and wait for response
    pub fn request(self: *Client, cmd: protocol.Command) !ParsedResponse {
        const fd = self.fd orelse return error.NotConnected;

        // Generate request ID
        var id_buf: [8]u8 = undefined;
        std.crypto.random.bytes(&id_buf);
        const hex_chars = "0123456789abcdef";
        var id_hex: [16]u8 = undefined;
        for (id_buf, 0..) |byte, i| {
            id_hex[i * 2] = hex_chars[byte >> 4];
            id_hex[i * 2 + 1] = hex_chars[byte & 0x0f];
        }

        const req = protocol.Request{
            .id = &id_hex,
            .command = cmd,
        };

        // Serialize request
        const json = try protocol.serialize(self.allocator, req);
        defer self.allocator.free(json);

        // Send request (loop to handle partial writes)
        try writeAll(fd, json);
        try writeAll(fd, "\n");

        // Read response
        var buf: [1024 * 1024]u8 = undefined;
        var total: usize = 0;

        while (total < buf.len) {
            const n = try posix.read(fd, buf[total..]);
            if (n == 0) break;
            total += n;

            if (std.mem.indexOfScalar(u8, buf[0..total], '\n')) |_| {
                break;
            }
        }

        if (total == 0) return error.EmptyResponse;

        // Check for buffer overflow - response too large to fit
        if (total == buf.len and std.mem.indexOfScalar(u8, buf[0..total], '\n') == null) {
            return error.ResponseTooLarge;
        }

        const line_end = std.mem.indexOfScalar(u8, buf[0..total], '\n') orelse total;

        // Parse response
        return try protocol.parseResponse(self.allocator, buf[0..line_end]);
    }

    // Convenience methods for common operations

    pub fn spawn(
        self: *Client,
        shell: ?[]const u8,
        args: ?[]const []const u8,
        name: ?[]const u8,
        cols: ?u16,
        rows: ?u16,
        cwd: ?[]const u8,
    ) !ParsedResponse {
        return self.request(.{
            .spawn = .{
                .shell = shell,
                .args = args,
                .name = name,
                .cols = cols,
                .rows = rows,
                .cwd = cwd,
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

    pub fn sendKeys(self: *Client, session: ?[]const u8, keys: []const []const u8) !ParsedResponse {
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
    ) !ParsedResponse {
        return self.request(.{
            .wait = .{
                .session = session,
                .pattern = pattern,
                .regex = regex,
                .timeout_ms = timeout_ms,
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
            .close = .{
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
