//! Asciicast v2 recorder — writes PTY output to a `.cast` file.
//! Format: https://docs.asciinema.org/manual/asciicast/v2/

const std = @import("std");

pub const Recorder = struct {
    file: std.fs.File,
    start_time: std.posix.timespec,
    allocator: std.mem.Allocator,
    pending: std.array_list.Managed(u8),
    failed: bool = false,

    const flush_threshold_bytes = 64 * 1024;

    pub fn init(allocator: std.mem.Allocator, path: []const u8, cols: u16, rows: u16, shell: ?[]const u8) !Recorder {
        const file = try std.fs.cwd().createFile(path, .{ .truncate = true });
        errdefer file.close();

        var buf: [512]u8 = undefined;
        var file_writer = file.writerStreaming(&buf);
        const writer = &file_writer.interface;
        const timestamp = std.time.timestamp();
        const env_shell = shell orelse (std.posix.getenv("SHELL") orelse "/bin/sh");
        const env_term = std.posix.getenv("TERM") orelse "xterm-256color";
        try writer.print(
            "{{\"version\": 2, \"width\": {d}, \"height\": {d}, \"timestamp\": {d}, \"env\": {{\"SHELL\": \"",
            .{ cols, rows, timestamp },
        );
        try jsonEscapeBytes(writer, env_shell);
        try writer.writeAll("\", \"TERM\": \"");
        try jsonEscapeBytes(writer, env_term);
        try writer.writeAll("\"}}\n");
        try writer.flush();

        return .{
            .file = file,
            .start_time = try std.posix.clock_gettime(.MONOTONIC),
            .allocator = allocator,
            .pending = std.array_list.Managed(u8).init(allocator),
        };
    }

    pub fn writeOutput(self: *Recorder, data: []const u8) void {
        if (self.failed) return;

        const now = std.posix.clock_gettime(.MONOTONIC) catch {
            self.disable();
            return;
        };
        const elapsed_ns: i128 = (@as(i128, now.sec) * std.time.ns_per_s + now.nsec) -
            (@as(i128, self.start_time.sec) * std.time.ns_per_s + self.start_time.nsec);
        const secs = @as(u64, @intCast(@divFloor(elapsed_ns, std.time.ns_per_s)));
        const frac_us = @as(u64, @intCast(@mod(elapsed_ns, std.time.ns_per_s))) / std.time.ns_per_us;

        var frac_buf: [6]u8 = undefined;
        const frac_str = formatFrac(frac_us, &frac_buf);

        var event = std.array_list.Managed(u8).init(self.allocator);
        defer event.deinit();
        var writer = event.writer();

        writer.print("[{d}.{s}, \"o\", \"", .{ secs, frac_str }) catch {
            self.disable();
            return;
        };
        jsonEscapeBytes(&writer, data) catch {
            self.disable();
            return;
        };
        writer.writeAll("\"]\n") catch {
            self.disable();
            return;
        };

        self.pending.appendSlice(event.items) catch {
            self.disable();
            return;
        };

        if (self.pending.items.len >= flush_threshold_bytes) {
            self.flushPending() catch self.disable();
        }
    }

    pub fn flush(self: *Recorder) void {
        if (!self.failed) {
            self.flushPending() catch self.disable();
        }
    }

    pub fn close(self: *Recorder) void {
        self.flush();
        self.pending.deinit();
        self.file.close();
    }

    fn flushPending(self: *Recorder) !void {
        if (self.pending.items.len == 0) return;
        try self.file.writeAll(self.pending.items);
        self.pending.clearRetainingCapacity();
    }

    fn disable(self: *Recorder) void {
        if (!self.failed) {
            std.log.warn("disabling recorder after write failure", .{});
        }
        self.failed = true;
        self.pending.clearRetainingCapacity();
    }

    fn formatFrac(frac_us: u64, out: *[6]u8) []const u8 {
        _ = std.fmt.bufPrint(out, "{d:0>6}", .{frac_us}) catch return "0";
        var end: usize = 6;
        while (end > 1 and out[end - 1] == '0') {
            end -= 1;
        }
        return out[0..end];
    }

    fn jsonEscapeBytes(writer: anytype, data: []const u8) !void {
        var index: usize = 0;
        while (index < data.len) {
            const byte = data[index];
            switch (byte) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0x08 => try writer.writeAll("\\b"),
                0x0C => try writer.writeAll("\\f"),
                else => {
                    if (byte < 0x20) {
                        try writer.print("\\u{x:0>4}", .{byte});
                    } else if (byte < 0x80) {
                        try writer.writeByte(byte);
                    } else if (std.unicode.utf8ByteSequenceLength(byte)) |len| {
                        if (index + len <= data.len and std.unicode.utf8ValidateSlice(data[index .. index + len])) {
                            try writer.writeAll(data[index .. index + len]);
                            index += len;
                            continue;
                        }
                        try writer.print("\\u00{x:0>2}", .{byte});
                    } else |_| {
                        try writer.print("\\u00{x:0>2}", .{byte});
                    }
                },
            }
            index += 1;
        }
    }
};

test "recorder writes valid asciicast v2" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/test.cast",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(path);

    {
        var rec = try Recorder.init(std.testing.allocator, path, 80, 24, "/bin/bash");
        rec.writeOutput("hello\r\n");
        rec.writeOutput("\x1b[31mred\x1b[0m");
        rec.close();
    }

    const content = try std.fs.cwd().readFileAlloc(std.testing.allocator, path, 1024 * 1024);
    defer std.testing.allocator.free(content);

    var lines = std.mem.splitScalar(u8, content, '\n');
    const header = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, header, "{\"version\": 2,"));
    try std.testing.expect(std.mem.indexOf(u8, header, "\"width\": 80") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"height\": 24") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"SHELL\": \"/bin/bash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"TERM\":") != null);

    const line2 = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, line2, "["));
    try std.testing.expect(std.mem.indexOf(u8, line2, "\"o\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line2, "000000,") == null);

    const line3 = lines.next().?;
    try std.testing.expect(std.mem.indexOf(u8, line3, "\\u001b") != null);
}

test "formatFrac strips trailing zeros" {
    var buf: [6]u8 = undefined;
    try std.testing.expectEqualStrings("15474", Recorder.formatFrac(154740, &buf));
    try std.testing.expectEqualStrings("003", Recorder.formatFrac(3000, &buf));
    try std.testing.expectEqualStrings("1", Recorder.formatFrac(100000, &buf));
    try std.testing.expectEqualStrings("0", Recorder.formatFrac(0, &buf));
    try std.testing.expectEqualStrings("123456", Recorder.formatFrac(123456, &buf));
    try std.testing.expectEqualStrings("00001", Recorder.formatFrac(10, &buf));
}

test "recorder escapes invalid utf8 bytes" {
    var escaped = std.array_list.Managed(u8).init(std.testing.allocator);
    defer escaped.deinit();

    var writer = escaped.writer();
    try Recorder.jsonEscapeBytes(&writer, "ok\xff\xc3\x28€");

    try std.testing.expectEqualStrings("ok\\u00ff\\u00c3(€", escaped.items);
}

test "recorder disables cleanly on event assembly failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/failing.cast",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(path);

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var rec = try Recorder.init(failing_allocator.allocator(), path, 80, 24, "/bin/bash");
    rec.writeOutput("hello");
    try std.testing.expect(rec.failed);
    rec.close();

    const content = try std.fs.cwd().readFileAlloc(std.testing.allocator, path, 1024 * 1024);
    defer std.testing.allocator.free(content);
    try std.testing.expect(std.mem.endsWith(u8, content, "}\n"));
    try std.testing.expect(std.mem.indexOf(u8, content, "[") == null);
}
