//! Screen export functionality - text, HTML, and JSON formats.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Terminal = @import("terminal.zig").Terminal;
const protocol = @import("protocol.zig");

/// Export terminal screen to the specified format
pub fn exportScreen(
    allocator: Allocator,
    terminal: *Terminal,
    format: protocol.ScreenshotFormat,
) !protocol.Screenshot {
    const cursor = terminal.cursorPosition();
    const cursor_visible = terminal.cursorVisible();

    const content = switch (format) {
        .text => try terminal.plainText(),
        .vt => try terminal.toVt(),
        .html => try terminal.toHtml(),
        .json => try exportJson(allocator, terminal),
    };

    return .{
        .format = format,
        .cols = terminal.cols,
        .rows = terminal.rows,
        .cursor = .{
            .row = cursor.row,
            .col = cursor.col,
            .visible = cursor_visible,
        },
        .content = content,
    };
}

/// Export terminal state as JSON
fn exportJson(allocator: Allocator, terminal: *Terminal) ![]u8 {
    const text = try terminal.plainText();
    defer allocator.free(text);

    const cursor = terminal.cursorPosition();

    const state = .{
        .cols = terminal.cols,
        .rows = terminal.rows,
        .cursor = .{
            .row = cursor.row,
            .col = cursor.col,
            .visible = terminal.cursorVisible(),
        },
        .text = text,
        .app_cursor_mode = terminal.applicationCursorMode(),
        .bracketed_paste = terminal.bracketedPasteMode(),
    };

    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();
    try list.writer().print("{f}", .{std.json.fmt(state, .{})});
    return list.toOwnedSlice();
}

/// Format plain text with cursor indicator for display
pub fn formatTextWithCursor(
    allocator: Allocator,
    text: []const u8,
    cursor_row: u16,
    cursor_col: u16,
    cols: u16,
    rows: u16,
) ![]u8 {
    var output = std.array_list.Managed(u8).init(allocator);
    errdefer output.deinit();

    var lines = std.mem.splitSequence(u8, text, "\n");
    var row: u16 = 0;

    while (lines.next()) |line| : (row += 1) {
        if (row >= rows) break;

        // Pad line to full width
        var col: u16 = 0;
        for (line) |c| {
            if (col >= cols) break;
            if (row == cursor_row and col == cursor_col) {
                try output.append('[');
                try output.append(c);
                try output.append(']');
            } else {
                try output.append(c);
            }
            col += 1;
        }

        // If cursor is past end of line content
        if (row == cursor_row and cursor_col >= col and cursor_col < cols) {
            while (col < cursor_col) : (col += 1) {
                try output.append(' ');
            }
            try output.appendSlice("[_]");
        }

        try output.append('\n');
    }

    return output.toOwnedSlice();
}

const ghostty_vt = @import("ghostty-vt");

test "formatTextWithCursor at line start" {
    const allocator = std.testing.allocator;
    const result = try formatTextWithCursor(allocator, "hello\nworld\n", 0, 0, 80, 24);
    defer allocator.free(result);
    // First char of first line should be bracketed
    try std.testing.expect(std.mem.startsWith(u8, result, "[h]ello\n"));
}

test "formatTextWithCursor past end of line" {
    const allocator = std.testing.allocator;
    const result = try formatTextWithCursor(allocator, "hi\n", 0, 5, 80, 24);
    defer allocator.free(result);
    // Should pad with spaces then show [_]
    try std.testing.expect(std.mem.startsWith(u8, result, "hi   [_]\n"));
}

test "formatTextWithCursor on second row" {
    const allocator = std.testing.allocator;
    const result = try formatTextWithCursor(allocator, "aaa\nbbb\n", 1, 1, 80, 24);
    defer allocator.free(result);
    // Second line: first char normal, second bracketed
    try std.testing.expect(std.mem.indexOf(u8, result, "b[b]b") != null);
}

test "export text format" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, .{ .cols = 40, .rows = 5 });
    defer terminal.deinit();

    // Feed some text into the terminal via ghostty's internal API
    var handler = ghostty_vt.Stream(ghostty_vt.Terminal.ScreenHandler).init(.{
        .t = &terminal.inner,
    });
    try handler.nextSlice("Hello, bootty!");

    const screenshot = try exportScreen(allocator, &terminal, .text);
    defer allocator.free(screenshot.content);

    try std.testing.expect(std.mem.indexOf(u8, screenshot.content, "Hello, bootty!") != null);
    try std.testing.expectEqual(@as(u16, 40), screenshot.cols);
    try std.testing.expectEqual(@as(u16, 5), screenshot.rows);
}

test "export vt format contains escape sequences" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, .{ .cols = 40, .rows = 5 });
    defer terminal.deinit();

    // Feed colored text
    var handler = ghostty_vt.Stream(ghostty_vt.Terminal.ScreenHandler).init(.{
        .t = &terminal.inner,
    });
    try handler.nextSlice("\x1b[31mRed text\x1b[0m");

    const screenshot = try exportScreen(allocator, &terminal, .vt);
    defer allocator.free(screenshot.content);

    // VT output should contain escape sequences and end with reset
    try std.testing.expect(std.mem.indexOf(u8, screenshot.content, "Red text") != null);
    try std.testing.expect(std.mem.endsWith(u8, screenshot.content, "\x1b[0m"));
}

test "export html format contains markup" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, .{ .cols = 40, .rows = 5 });
    defer terminal.deinit();

    var handler = ghostty_vt.Stream(ghostty_vt.Terminal.ScreenHandler).init(.{
        .t = &terminal.inner,
    });
    try handler.nextSlice("Test output");

    const screenshot = try exportScreen(allocator, &terminal, .html);
    defer allocator.free(screenshot.content);

    // HTML output should contain the text
    try std.testing.expect(std.mem.indexOf(u8, screenshot.content, "Test output") != null);
}

test "export json format is valid JSON" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, .{ .cols = 40, .rows = 5 });
    defer terminal.deinit();

    var handler = ghostty_vt.Stream(ghostty_vt.Terminal.ScreenHandler).init(.{
        .t = &terminal.inner,
    });
    try handler.nextSlice("json test");

    const screenshot = try exportScreen(allocator, &terminal, .json);
    defer allocator.free(screenshot.content);

    // Should parse as valid JSON
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, screenshot.content, .{});
    defer parsed.deinit();

    // Should have expected fields
    try std.testing.expect(parsed.value.object.contains("cols"));
    try std.testing.expect(parsed.value.object.contains("rows"));
    try std.testing.expect(parsed.value.object.contains("cursor"));
    try std.testing.expect(parsed.value.object.contains("text"));
}
