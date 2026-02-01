//! Input encoding for terminal - keys, text, and mouse events.
//! Key encoding delegates to ghostty-vt for correct handling of all
//! terminal modes (kitty keyboard, modifyOtherKeys, application cursor, etc.).

const std = @import("std");

const ghostty = @import("ghostty-vt");
const Key = ghostty.input.Key;
const KeyEvent = ghostty.input.KeyEvent;
const KeyMods = ghostty.input.KeyMods;
pub const KeyEncodeOptions = ghostty.input.KeyEncodeOptions;

const log = std.log.scoped(.input);

/// Result of text encoding - tracks whether allocation occurred
pub const EncodeResult = struct {
    text: []const u8,
    owned: bool,

    /// Free the text if it was allocated
    pub fn deinit(self: EncodeResult, allocator: std.mem.Allocator) void {
        if (self.owned) {
            allocator.free(self.text);
        }
    }
};

/// Encode text for terminal input.
/// Converts \n to \r for proper terminal input (Enter sends \r).
/// Returns EncodeResult with owned=true if allocation occurred.
pub fn encodeText(allocator: std.mem.Allocator, text: []const u8) !EncodeResult {
    if (std.mem.indexOfScalar(u8, text, '\n') == null) {
        return .{ .text = text, .owned = false };
    }

    const result = try allocator.alloc(u8, text.len);
    for (text, 0..) |c, i| {
        result[i] = if (c == '\n') '\r' else c;
    }
    return .{ .text = result, .owned = true };
}

/// Encode a key string (e.g. "Enter", "Ctrl+C", "Up") using ghostty-vt's
/// encoder, which respects all active terminal modes.
/// Caller should obtain opts via KeyEncodeOptions.fromTerminal() while
/// holding the terminal lock, then pass them here.
pub fn encodeKey(
    key_str: []const u8,
    opts: KeyEncodeOptions,
    buf: []u8,
) ?[]const u8 {
    const parsed = parseKeyString(key_str) orelse return null;

    // utf8_buf must live on this stack frame because the KeyEvent's
    // utf8 slice points into it. We rebuild it here so the pointer
    // is valid when ghostty reads it during encoding.
    var utf8_buf: [4]u8 = undefined;
    var utf8: []const u8 = "";

    if (parsed.codepoint != 0) {
        const len = std.unicode.utf8Encode(parsed.codepoint, &utf8_buf) catch 0;
        if (len > 0) {
            utf8 = utf8_buf[0..len];
            if (parsed.mods.shift and parsed.codepoint >= 'a' and parsed.codepoint <= 'z') {
                utf8_buf[0] = @intCast(parsed.codepoint - 'a' + 'A');
            }
        }
    }

    const event: KeyEvent = .{
        .action = .press,
        .key = parsed.key,
        .mods = parsed.mods,
        .consumed_mods = if (parsed.mods.shift and parsed.codepoint >= 'a' and parsed.codepoint <= 'z')
            .{ .shift = true }
        else
            .{},
        .utf8 = utf8,
        .unshifted_codepoint = parsed.codepoint,
    };

    var writer: std.Io.Writer = .fixed(buf);
    ghostty.input.encodeKey(&writer, event, opts) catch |err| {
        log.warn("key encode failed: {}", .{err});
        return null;
    };

    const encoded = writer.buffered();
    if (encoded.len == 0) return null;
    return encoded;
}

/// Intermediate result from parsing a key string — no slices into
/// stack-local buffers, only value types.
const ParsedKey = struct {
    key: Key,
    mods: KeyMods,
    codepoint: u21,
};

/// Parse a key string like "Ctrl+Shift+A" or "Up" into components.
fn parseKeyString(combo: []const u8) ?ParsedKey {
    var shift = false;
    var ctrl = false;
    var alt = false;
    var key_part: []const u8 = combo;

    // Split on '+' to extract modifiers and key name
    var iter = std.mem.splitScalar(u8, combo, '+');
    var parts: [4][]const u8 = undefined;
    var part_count: usize = 0;

    while (iter.next()) |part| {
        if (part_count >= parts.len) return null;
        parts[part_count] = part;
        part_count += 1;
    }

    if (part_count == 0) return null;

    key_part = parts[part_count - 1];

    for (parts[0 .. part_count - 1]) |mod| {
        if (eqlIgnoreCase(mod, "Ctrl") or eqlIgnoreCase(mod, "Control")) {
            ctrl = true;
        } else if (eqlIgnoreCase(mod, "Alt") or eqlIgnoreCase(mod, "Meta")) {
            alt = true;
        } else if (eqlIgnoreCase(mod, "Shift")) {
            shift = true;
        }
    }

    const key_enum = mapNameToKey(key_part) orelse return null;

    return .{
        .key = key_enum,
        .mods = .{ .shift = shift, .ctrl = ctrl, .alt = alt },
        .codepoint = key_enum.codepoint() orelse 0,
    };
}

/// Case-insensitive comparison for ASCII strings
fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Map bootty key names to ghostty Key enum values.
/// Supports common names used in terminal automation protocols.
fn mapNameToKey(name: []const u8) ?Key {
    // Single printable character -> letter/digit/punctuation key
    if (name.len == 1) {
        const c = name[0];
        return charToKey(c);
    }

    return key_name_map.get(name);
}

/// Map a single ASCII character to a ghostty Key
inline fn charToKey(c: u8) ?Key {
    return switch (c) {
        'a', 'A' => .key_a,
        'b', 'B' => .key_b,
        'c', 'C' => .key_c,
        'd', 'D' => .key_d,
        'e', 'E' => .key_e,
        'f', 'F' => .key_f,
        'g', 'G' => .key_g,
        'h', 'H' => .key_h,
        'i', 'I' => .key_i,
        'j', 'J' => .key_j,
        'k', 'K' => .key_k,
        'l', 'L' => .key_l,
        'm', 'M' => .key_m,
        'n', 'N' => .key_n,
        'o', 'O' => .key_o,
        'p', 'P' => .key_p,
        'q', 'Q' => .key_q,
        'r', 'R' => .key_r,
        's', 'S' => .key_s,
        't', 'T' => .key_t,
        'u', 'U' => .key_u,
        'v', 'V' => .key_v,
        'w', 'W' => .key_w,
        'x', 'X' => .key_x,
        'y', 'Y' => .key_y,
        'z', 'Z' => .key_z,
        '0' => .digit_0,
        '1' => .digit_1,
        '2' => .digit_2,
        '3' => .digit_3,
        '4' => .digit_4,
        '5' => .digit_5,
        '6' => .digit_6,
        '7' => .digit_7,
        '8' => .digit_8,
        '9' => .digit_9,
        '-' => .minus,
        '=' => .equal,
        '[' => .bracket_left,
        ']' => .bracket_right,
        '\\' => .backslash,
        ';' => .semicolon,
        '\'' => .quote,
        '`' => .backquote,
        ',' => .comma,
        '.' => .period,
        '/' => .slash,
        ' ' => .space,
        else => null,
    };
}

/// Named key string -> ghostty Key mapping
const key_name_map = std.StaticStringMap(Key).initComptime(.{
    // Navigation and editing
    .{ "Enter", .enter },
    .{ "Return", .enter },
    .{ "Tab", .tab },
    .{ "Backspace", .backspace },
    .{ "Escape", .escape },
    .{ "Esc", .escape },
    .{ "Space", .space },
    .{ "Delete", .delete },
    .{ "Insert", .insert },
    .{ "Home", .home },
    .{ "End", .end },
    .{ "PageUp", .page_up },
    .{ "PageDown", .page_down },
    // Arrow keys
    .{ "Up", .arrow_up },
    .{ "Down", .arrow_down },
    .{ "Left", .arrow_left },
    .{ "Right", .arrow_right },
    // Function keys
    .{ "F1", .f1 },
    .{ "F2", .f2 },
    .{ "F3", .f3 },
    .{ "F4", .f4 },
    .{ "F5", .f5 },
    .{ "F6", .f6 },
    .{ "F7", .f7 },
    .{ "F8", .f8 },
    .{ "F9", .f9 },
    .{ "F10", .f10 },
    .{ "F11", .f11 },
    .{ "F12", .f12 },
});

/// Encode mouse event to escape sequence
pub fn encodeMouse(
    button: MouseButton,
    row: u16,
    col: u16,
    press: bool,
    modifiers: Modifiers,
    format: MouseFormat,
    buf: []u8,
) ?[]const u8 {
    const base_cb: u8 = switch (button) {
        .left => 0,
        .middle => 1,
        .right => 2,
        .scroll_up => 64,
        .scroll_down => 65,
        .none => 3,
    };

    // Modifier bits per xterm spec: Shift=+4, Alt=+8, Ctrl=+16
    var cb = base_cb;
    if (modifiers.shift) cb += 4;
    if (modifiers.alt) cb += 8;
    if (modifiers.ctrl) cb += 16;

    switch (format) {
        .sgr => {
            const suffix: u8 = if (press) 'M' else 'm';
            const len = std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}{c}", .{
                cb,
                col + 1,
                row + 1,
                suffix,
            }) catch return null;
            return len;
        },
        .x10 => {
            if (buf.len < 6) return null;
            buf[0] = 0x1b;
            buf[1] = '[';
            buf[2] = 'M';
            buf[3] = 32 + cb;
            buf[4] = @intCast(@min(col + 33, 255));
            buf[5] = @intCast(@min(row + 33, 255));
            return buf[0..6];
        },
    }
}

pub const MouseButton = enum {
    left,
    middle,
    right,
    scroll_up,
    scroll_down,
    none,
};

pub const MouseFormat = enum {
    x10,
    sgr,
};

pub const Modifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
};

test "encode ctrl+c via ghostty" {
    var buf: [32]u8 = undefined;
    const result = encodeKey("Ctrl+C", KeyEncodeOptions.default, &buf);
    try std.testing.expect(result != null);
    try std.testing.expectEqualSlices(u8, "\x03", result.?);
}

test "encode enter via ghostty" {
    var buf: [32]u8 = undefined;
    const result = encodeKey("Enter", KeyEncodeOptions.default, &buf);
    try std.testing.expect(result != null);
    try std.testing.expectEqualSlices(u8, "\r", result.?);
}

test "encode arrow keys normal vs application mode" {
    var buf: [32]u8 = undefined;

    // Normal mode (default)
    const normal = encodeKey("Up", KeyEncodeOptions.default, &buf);
    try std.testing.expect(normal != null);
    try std.testing.expectEqualSlices(u8, "\x1b[A", normal.?);

    // Application cursor mode
    var app_opts = KeyEncodeOptions.default;
    app_opts.cursor_key_application = true;

    const app = encodeKey("Up", app_opts, &buf);
    try std.testing.expect(app != null);
    try std.testing.expectEqualSlices(u8, "\x1bOA", app.?);
}

test "encode text newline conversion" {
    const allocator = std.testing.allocator;

    // No newlines - should not allocate
    const no_nl = try encodeText(allocator, "hello");
    defer no_nl.deinit(allocator);
    try std.testing.expect(!no_nl.owned);
    try std.testing.expectEqualSlices(u8, "hello", no_nl.text);

    // With newlines - should allocate and convert
    const with_nl = try encodeText(allocator, "line1\nline2\n");
    defer with_nl.deinit(allocator);
    try std.testing.expect(with_nl.owned);
    try std.testing.expectEqualSlices(u8, "line1\rline2\r", with_nl.text);
}

test "encode mouse SGR left click" {
    var buf: [64]u8 = undefined;
    const result = encodeMouse(.left, 5, 10, true, .{}, .sgr, &buf);
    try std.testing.expect(result != null);
    // SGR format: \x1b[<Cb;Col;RowM (1-indexed)
    try std.testing.expectEqualSlices(u8, "\x1b[<0;11;6M", result.?);
}

test "encode mouse SGR release" {
    var buf: [64]u8 = undefined;
    const result = encodeMouse(.left, 0, 0, false, .{}, .sgr, &buf);
    try std.testing.expect(result != null);
    try std.testing.expectEqualSlices(u8, "\x1b[<0;1;1m", result.?);
}

test "encode mouse SGR right click with modifiers" {
    var buf: [64]u8 = undefined;
    const result = encodeMouse(.right, 3, 7, true, .{ .shift = true, .ctrl = true }, .sgr, &buf);
    try std.testing.expect(result != null);
    // right=2, +shift(4)+ctrl(16) = 22
    try std.testing.expectEqualSlices(u8, "\x1b[<22;8;4M", result.?);
}

test "encode mouse SGR scroll up" {
    var buf: [64]u8 = undefined;
    const result = encodeMouse(.scroll_up, 10, 20, true, .{}, .sgr, &buf);
    try std.testing.expect(result != null);
    try std.testing.expectEqualSlices(u8, "\x1b[<64;21;11M", result.?);
}

test "encode mouse X10 left click" {
    var buf: [64]u8 = undefined;
    const result = encodeMouse(.left, 0, 0, true, .{}, .x10, &buf);
    try std.testing.expect(result != null);
    // X10: \x1b[M then (32+cb) (col+33) (row+33)
    try std.testing.expectEqualSlices(u8, "\x1b[M\x20\x21\x21", result.?);
}

test "encode mouse X10 with alt modifier" {
    var buf: [64]u8 = undefined;
    const result = encodeMouse(.left, 5, 10, true, .{ .alt = true }, .x10, &buf);
    try std.testing.expect(result != null);
    // left=0, +alt(8) = 8; col=10+33=43, row=5+33=38
    try std.testing.expectEqualSlices(u8, "\x1b[M\x28\x2b\x26", result.?);
}
