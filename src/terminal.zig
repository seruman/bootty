//! Terminal emulation wrapper using ghostty-vt.
//! Provides screen state management and export functionality.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ghostty_vt = @import("ghostty-vt");
const vt_handler = @import("vt_handler.zig");

pub const TerminalOptions = struct {
    cols: u16 = 80,
    rows: u16 = 24,
};

/// Write callback function type for sending responses back to PTY.
pub const TerminalWriteFn = vt_handler.WriteFn;

pub const Terminal = struct {
    inner: ghostty_vt.Terminal,
    allocator: Allocator,
    cols: u16,
    rows: u16,

    pub fn init(allocator: Allocator, opts: TerminalOptions) !Terminal {
        const inner = try ghostty_vt.Terminal.init(allocator, .{
            .cols = opts.cols,
            .rows = opts.rows,
        });

        return .{
            .inner = inner,
            .allocator = allocator,
            .cols = opts.cols,
            .rows = opts.rows,
        };
    }

    pub fn deinit(self: *Terminal) void {
        self.inner.deinit(self.allocator);
    }

    /// Feed raw bytes from PTY output into the terminal.
    /// If write_fn is provided, terminal query responses (DA1, DSR, etc.)
    /// will be sent back through that callback.
    pub fn feed(
        self: *Terminal,
        data: []const u8,
        write_fn: ?TerminalWriteFn,
        write_ctx: ?*anyopaque,
    ) !void {
        var handler = vt_handler.Handler.init(&self.inner);
        if (write_fn) |wfn| {
            handler.setWriteCallback(write_ctx, wfn);
        }

        var stream = vt_handler.Stream.initAlloc(self.allocator, handler);
        defer stream.deinit();

        try stream.nextSlice(data);
    }

    /// Resize the terminal
    pub fn resize(self: *Terminal, cols: u16, rows: u16) !void {
        try self.inner.resize(self.allocator, cols, rows);
        self.inner.modes.set(.synchronized_output, false);
        self.cols = cols;
        self.rows = rows;
    }

    /// Get plain text content of the screen using ghostty's formatter
    pub fn plainText(self: *Terminal) ![]u8 {
        const formatter: ghostty_vt.formatter.TerminalFormatter = .init(&self.inner, .{
            .emit = .plain,
            .palette = &self.inner.colors.palette.current,
        });

        var output = std.array_list.Managed(u8).init(self.allocator);
        errdefer output.deinit();

        try output.writer().print("{f}", .{formatter});

        return output.toOwnedSlice();
    }

    /// Get VT/ANSI escape sequence output (preserves colors)
    pub fn toVt(self: *Terminal) ![]u8 {
        const formatter: ghostty_vt.formatter.TerminalFormatter = .{
            .terminal = &self.inner,
            .opts = .{
                .emit = .vt,
                .palette = &self.inner.colors.palette.current,
            },
            .content = .{ .selection = null },
            // Don't emit palette (OSC 4) or mode changes - they corrupt the host terminal
            .extra = .none,
            .pin_map = null,
        };

        var output = std.array_list.Managed(u8).init(self.allocator);
        errdefer output.deinit();

        try output.writer().print("{f}", .{formatter});
        // Reset SGR so colors don't bleed into the host terminal
        try output.appendSlice("\x1b[0m");

        return output.toOwnedSlice();
    }

    /// Get cursor position (0-indexed)
    pub fn cursorPosition(self: *Terminal) struct { row: u16, col: u16 } {
        const cursor = self.inner.screens.active.cursor;
        return .{
            .row = @intCast(cursor.y),
            .col = @intCast(cursor.x),
        };
    }

    /// Check if cursor is visible
    pub fn cursorVisible(self: *Terminal) bool {
        return self.inner.modes.get(.cursor_visible);
    }

    /// Get HTML export using ghostty's formatter
    pub fn toHtml(self: *Terminal) ![]u8 {
        const formatter: ghostty_vt.formatter.TerminalFormatter = .init(&self.inner, .{
            .emit = .html,
            .palette = &self.inner.colors.palette.current,
        });

        var output = std.array_list.Managed(u8).init(self.allocator);
        errdefer output.deinit();

        try output.writer().print("{f}", .{formatter});

        return output.toOwnedSlice();
    }

    /// Check application cursor mode (DECCKM)
    /// When true, arrow keys should send SS3 sequences
    pub fn applicationCursorMode(self: *Terminal) bool {
        return self.inner.modes.get(.cursor_keys);
    }

    /// Check if bracketed paste mode is enabled
    pub fn bracketedPasteMode(self: *Terminal) bool {
        return self.inner.modes.get(.bracketed_paste);
    }
};

test "terminal init" {
    const allocator = std.testing.allocator;
    var term = try Terminal.init(allocator, .{ .cols = 80, .rows = 24 });
    defer term.deinit();
    try std.testing.expectEqual(@as(u16, 80), term.cols);
    try std.testing.expectEqual(@as(u16, 24), term.rows);
}
