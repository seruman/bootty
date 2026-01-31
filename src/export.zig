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
