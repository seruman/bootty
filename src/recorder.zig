//! Asciicast v2 recorder — writes PTY output to a `.cast` file.
//! Format: https://docs.asciinema.org/manual/asciicast/v2/

const std = @import("std");

pub const Recorder = struct {
    file: std.fs.File,
    start_time: std.posix.timespec,

    pub fn init(path: []const u8, cols: u16, rows: u16, shell: ?[]const u8) !Recorder {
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
        };
    }

    pub fn writeOutput(self: *Recorder, data: []const u8) void {
        const now = std.posix.clock_gettime(.MONOTONIC) catch return;
        const elapsed_ns: i128 = (@as(i128, now.sec) * std.time.ns_per_s + now.nsec) -
            (@as(i128, self.start_time.sec) * std.time.ns_per_s + self.start_time.nsec);
        const secs = @as(u64, @intCast(@divFloor(elapsed_ns, std.time.ns_per_s)));
        const frac_us = @as(u64, @intCast(@mod(elapsed_ns, std.time.ns_per_s))) / std.time.ns_per_us;

        var buf: [8192]u8 = undefined;
        var file_writer = self.file.writerStreaming(&buf);
        const writer = &file_writer.interface;

        var frac_buf: [6]u8 = undefined;
        const frac_str = formatFrac(frac_us, &frac_buf);

        writer.print("[{d}.{s}, \"o\", \"", .{ secs, frac_str }) catch return;
        jsonEscapeBytes(writer, data) catch return;
        writer.writeAll("\"]\n") catch return;
        writer.flush() catch return;
    }

    pub fn close(self: *Recorder) void {
        self.file.close();
    }

    fn formatFrac(frac_us: u64, out: *[6]u8) []const u8 {
        _ = std.fmt.bufPrint(out, "{d:0>6}", .{frac_us}) catch return "0";
        var end: usize = 6;
        while (end > 1 and out[end - 1] == '0') {
            end -= 1;
        }
        return out[0..end];
    }

    fn jsonEscapeBytes(writer: *std.Io.Writer, data: []const u8) !void {
        for (data) |byte| {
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
                    } else {
                        try writer.writeByte(byte);
                    }
                },
            }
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
        var rec = try Recorder.init(path, 80, 24, "/bin/bash");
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
