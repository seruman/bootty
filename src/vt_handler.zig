//! VT Handler with terminal query response support.
//! Wraps ghostty-vt's readonly stream to intercept device queries
//! and send responses back to the PTY.

const std = @import("std");
const ghostty_vt = @import("ghostty-vt");

/// Write callback function type for sending responses back to PTY.
pub const WriteFn = *const fn (ctx: ?*anyopaque, data: []const u8) anyerror!void;

/// Handler that intercepts terminal queries and sends responses.
/// Delegates all other actions to the terminal.
pub const Handler = struct {
    terminal: *ghostty_vt.Terminal,
    write_fn: ?WriteFn = null,
    write_ctx: ?*anyopaque = null,

    pub fn init(terminal: *ghostty_vt.Terminal) Handler {
        return .{ .terminal = terminal };
    }

    pub fn deinit(self: *Handler) void {
        _ = self;
    }

    pub fn setWriteCallback(
        self: *Handler,
        ctx: ?*anyopaque,
        write_fn: WriteFn,
    ) void {
        self.write_ctx = ctx;
        self.write_fn = write_fn;
    }

    fn write(self: *Handler, data: []const u8) !void {
        if (self.write_fn) |func| {
            try func(self.write_ctx, data);
        }
    }

    /// Called by Stream for each parsed VT action.
    pub fn vt(
        self: *Handler,
        comptime action: ghostty_vt.StreamAction.Tag,
        value: ghostty_vt.StreamAction.Value(action),
    ) !void {
        switch (action) {
            .device_attributes => {
                switch (value) {
                    .primary => try self.write("\x1b[?1;2c"), // VT102 + advanced video
                    .secondary => try self.write("\x1b[>0;0;0c"), // Generic terminal
                    .tertiary => {},
                }
            },
            .device_status => {
                switch (value.request) {
                    .operating_status => try self.write("\x1b[0n"),
                    .cursor_position => {
                        const cursor = self.terminal.screens.active.cursor;
                        var buf: [32]u8 = undefined;
                        const resp = std.fmt.bufPrint(&buf, "\x1b[{};{}R", .{
                            cursor.y + 1,
                            cursor.x + 1,
                        }) catch return;
                        try self.write(resp);
                    },
                    else => {},
                }
            },
            // Delegate all other actions to readonly handler behavior
            .print => try self.terminal.print(value.cp),
            .print_repeat => try self.terminal.printRepeat(value),
            .backspace => self.terminal.backspace(),
            .carriage_return => self.terminal.carriageReturn(),
            .linefeed => try self.terminal.linefeed(),
            .index => try self.terminal.index(),
            .next_line => {
                try self.terminal.index();
                self.terminal.carriageReturn();
            },
            .reverse_index => self.terminal.reverseIndex(),
            .cursor_up => self.terminal.cursorUp(value.value),
            .cursor_down => self.terminal.cursorDown(value.value),
            .cursor_left => self.terminal.cursorLeft(value.value),
            .cursor_right => self.terminal.cursorRight(value.value),
            .cursor_pos => self.terminal.setCursorPos(value.row, value.col),
            .cursor_col => self.terminal.setCursorPos(self.terminal.screens.active.cursor.y + 1, value.value),
            .cursor_row => self.terminal.setCursorPos(value.value, self.terminal.screens.active.cursor.x + 1),
            .cursor_col_relative => self.terminal.setCursorPos(
                self.terminal.screens.active.cursor.y + 1,
                self.terminal.screens.active.cursor.x + 1 +| value.value,
            ),
            .cursor_row_relative => self.terminal.setCursorPos(
                self.terminal.screens.active.cursor.y + 1 +| value.value,
                self.terminal.screens.active.cursor.x + 1,
            ),
            .cursor_style => {
                const blink = switch (value) {
                    .default, .steady_block, .steady_bar, .steady_underline => false,
                    .blinking_block, .blinking_bar, .blinking_underline => true,
                };
                const style: ghostty_vt.CursorStyle = switch (value) {
                    .default, .blinking_block, .steady_block => .block,
                    .blinking_bar, .steady_bar => .bar,
                    .blinking_underline, .steady_underline => .underline,
                };
                self.terminal.modes.set(.cursor_blinking, blink);
                self.terminal.screens.active.cursor.cursor_style = style;
            },
            .erase_display_below => self.terminal.eraseDisplay(.below, value),
            .erase_display_above => self.terminal.eraseDisplay(.above, value),
            .erase_display_complete => self.terminal.eraseDisplay(.complete, value),
            .erase_display_scrollback => self.terminal.eraseDisplay(.scrollback, value),
            .erase_display_scroll_complete => self.terminal.eraseDisplay(.scroll_complete, value),
            .erase_line_right => self.terminal.eraseLine(.right, value),
            .erase_line_left => self.terminal.eraseLine(.left, value),
            .erase_line_complete => self.terminal.eraseLine(.complete, value),
            .erase_line_right_unless_pending_wrap => self.terminal.eraseLine(.right_unless_pending_wrap, value),
            .delete_chars => self.terminal.deleteChars(value),
            .erase_chars => self.terminal.eraseChars(value),
            .insert_lines => self.terminal.insertLines(value),
            .insert_blanks => self.terminal.insertBlanks(value),
            .delete_lines => self.terminal.deleteLines(value),
            .scroll_up => self.terminal.scrollUp(value),
            .scroll_down => self.terminal.scrollDown(value),
            .horizontal_tab => {
                for (0..value) |_| {
                    const x = self.terminal.screens.active.cursor.x;
                    try self.terminal.horizontalTab();
                    if (x == self.terminal.screens.active.cursor.x) break;
                }
            },
            .horizontal_tab_back => {
                for (0..value) |_| {
                    const x = self.terminal.screens.active.cursor.x;
                    try self.terminal.horizontalTabBack();
                    if (x == self.terminal.screens.active.cursor.x) break;
                }
            },
            .tab_clear_current => self.terminal.tabClear(.current),
            .tab_clear_all => self.terminal.tabClear(.all),
            .tab_set => self.terminal.tabSet(),
            .tab_reset => self.terminal.tabReset(),
            .set_mode => try self.setMode(value.mode, true),
            .reset_mode => try self.setMode(value.mode, false),
            .save_mode => self.terminal.modes.save(value.mode),
            .restore_mode => {
                const v = self.terminal.modes.restore(value.mode);
                try self.setMode(value.mode, v);
            },
            .top_and_bottom_margin => self.terminal.setTopAndBottomMargin(value.top_left, value.bottom_right),
            .left_and_right_margin => self.terminal.setLeftAndRightMargin(value.top_left, value.bottom_right),
            .left_and_right_margin_ambiguous => {
                if (self.terminal.modes.get(.enable_left_and_right_margin)) {
                    self.terminal.setLeftAndRightMargin(0, 0);
                } else {
                    self.terminal.saveCursor();
                }
            },
            .save_cursor => self.terminal.saveCursor(),
            .restore_cursor => try self.terminal.restoreCursor(),
            .invoke_charset => self.terminal.invokeCharset(value.bank, value.charset, value.locking),
            .configure_charset => self.terminal.configureCharset(value.slot, value.charset),
            .set_attribute => switch (value) {
                .unknown => {},
                else => self.terminal.setAttribute(value) catch {},
            },
            .protected_mode_off => self.terminal.setProtectedMode(.off),
            .protected_mode_iso => self.terminal.setProtectedMode(.iso),
            .protected_mode_dec => self.terminal.setProtectedMode(.dec),
            .mouse_shift_capture => self.terminal.flags.mouse_shift_capture = if (value) .true else .false,
            .kitty_keyboard_push => self.terminal.screens.active.kitty_keyboard.push(value.flags),
            .kitty_keyboard_pop => self.terminal.screens.active.kitty_keyboard.pop(@intCast(value)),
            .kitty_keyboard_set => self.terminal.screens.active.kitty_keyboard.set(.set, value.flags),
            .kitty_keyboard_set_or => self.terminal.screens.active.kitty_keyboard.set(.@"or", value.flags),
            .kitty_keyboard_set_not => self.terminal.screens.active.kitty_keyboard.set(.not, value.flags),
            .modify_key_format => {
                self.terminal.flags.modify_other_keys_2 = false;
                switch (value) {
                    .other_keys_numeric => self.terminal.flags.modify_other_keys_2 = true,
                    else => {},
                }
            },
            .active_status_display => self.terminal.status_display = value,
            .decaln => try self.terminal.decaln(),
            .full_reset => self.terminal.fullReset(),
            .start_hyperlink => try self.terminal.screens.active.startHyperlink(value.uri, value.id),
            .end_hyperlink => self.terminal.screens.active.endHyperlink(),
            .prompt_start => {
                self.terminal.screens.active.cursor.page_row.semantic_prompt = .prompt;
                self.terminal.flags.shell_redraws_prompt = value.redraw;
            },
            .prompt_continuation => self.terminal.screens.active.cursor.page_row.semantic_prompt = .prompt_continuation,
            .prompt_end => self.terminal.markSemanticPrompt(.input),
            .end_of_input => self.terminal.markSemanticPrompt(.command),
            .end_of_command => self.terminal.screens.active.cursor.page_row.semantic_prompt = .input,
            .mouse_shape => self.terminal.mouse_shape = value,
            // Ignore actions that don't modify terminal state and aren't queries we handle
            .bell,
            .enquiry,
            .request_mode,
            .request_mode_unknown,
            .size_report,
            .xtversion,
            .kitty_keyboard_query,
            .window_title,
            .report_pwd,
            .show_desktop_notification,
            .progress_report,
            .clipboard_contents,
            .title_push,
            .title_pop,
            .dcs_hook,
            .dcs_put,
            .dcs_unhook,
            .apc_start,
            .apc_end,
            .apc_put,
            .color_operation,
            .kitty_color_report,
            => {},
        }
    }

    fn setMode(self: *Handler, mode: ghostty_vt.Mode, enabled: bool) !void {
        self.terminal.modes.set(mode, enabled);

        switch (mode) {
            .autorepeat,
            .reverse_colors,
            => {},

            .origin => self.terminal.setCursorPos(1, 1),

            .enable_left_and_right_margin => if (!enabled) {
                self.terminal.scrolling_region.left = 0;
                self.terminal.scrolling_region.right = self.terminal.cols - 1;
            },

            .alt_screen_legacy => try self.terminal.switchScreenMode(.@"47", enabled),
            .alt_screen => try self.terminal.switchScreenMode(.@"1047", enabled),
            .alt_screen_save_cursor_clear_enter => try self.terminal.switchScreenMode(.@"1049", enabled),

            .save_cursor => if (enabled) {
                self.terminal.saveCursor();
            } else {
                try self.terminal.restoreCursor();
            },

            .enable_mode_3 => {},

            .@"132_column" => try self.terminal.deccolm(
                self.terminal.screens.active.alloc,
                if (enabled) .@"132_cols" else .@"80_cols",
            ),

            .synchronized_output,
            .linefeed,
            .in_band_size_reports,
            .focus_event,
            => {},

            .mouse_event_x10 => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .x10;
                } else {
                    self.terminal.flags.mouse_event = .none;
                }
            },
            .mouse_event_normal => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .normal;
                } else {
                    self.terminal.flags.mouse_event = .none;
                }
            },
            .mouse_event_button => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .button;
                } else {
                    self.terminal.flags.mouse_event = .none;
                }
            },
            .mouse_event_any => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .any;
                } else {
                    self.terminal.flags.mouse_event = .none;
                }
            },

            .mouse_format_utf8 => self.terminal.flags.mouse_format = if (enabled) .utf8 else .x10,
            .mouse_format_sgr => self.terminal.flags.mouse_format = if (enabled) .sgr else .x10,
            .mouse_format_urxvt => self.terminal.flags.mouse_format = if (enabled) .urxvt else .x10,
            .mouse_format_sgr_pixels => self.terminal.flags.mouse_format = if (enabled) .sgr_pixels else .x10,

            else => {},
        }
    }
};

/// Stream type parameterized with our Handler.
pub const Stream = ghostty_vt.Stream(Handler);

test "handler responds to DA1 query" {
    const allocator = std.testing.allocator;

    var terminal = try ghostty_vt.Terminal.init(allocator, .{ .cols = 80, .rows = 24 });
    defer terminal.deinit(allocator);

    var response_buf: [64]u8 = undefined;
    var response_len: usize = 0;

    const TestCtx = struct {
        buf: *[64]u8,
        len: *usize,

        fn writeFn(ctx_ptr: ?*anyopaque, data: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            @memcpy(self.buf[self.len.*..][0..data.len], data);
            self.len.* += data.len;
        }
    };

    var test_ctx = TestCtx{ .buf = &response_buf, .len = &response_len };

    var handler = Handler.init(&terminal);
    handler.setWriteCallback(&test_ctx, TestCtx.writeFn);

    var stream = Stream.init(handler);
    defer stream.deinit();

    // Send DA1 query
    try stream.nextSlice("\x1b[c");

    try std.testing.expectEqualStrings("\x1b[?1;2c", response_buf[0..response_len]);
}

test "handler responds to cursor position query" {
    const allocator = std.testing.allocator;

    var terminal = try ghostty_vt.Terminal.init(allocator, .{ .cols = 80, .rows = 24 });
    defer terminal.deinit(allocator);

    // Move cursor to position
    terminal.setCursorPos(5, 10);

    var response_buf: [64]u8 = undefined;
    var response_len: usize = 0;

    const TestCtx = struct {
        buf: *[64]u8,
        len: *usize,

        fn writeFn(ctx_ptr: ?*anyopaque, data: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            @memcpy(self.buf[self.len.*..][0..data.len], data);
            self.len.* += data.len;
        }
    };

    var test_ctx = TestCtx{ .buf = &response_buf, .len = &response_len };

    var handler = Handler.init(&terminal);
    handler.setWriteCallback(&test_ctx, TestCtx.writeFn);

    var stream = Stream.init(handler);
    defer stream.deinit();

    // Send cursor position query (DSR 6)
    try stream.nextSlice("\x1b[6n");

    try std.testing.expectEqualStrings("\x1b[5;10R", response_buf[0..response_len]);
}
