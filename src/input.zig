//! Input encoding for terminal - keys, text, and mouse events.
//! Handles proper escape sequence generation for various key combinations.

const std = @import("std");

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
    // No newlines, return as-is (not owned)
    if (std.mem.indexOfScalar(u8, text, '\n') == null) {
        return .{ .text = text, .owned = false };
    }

    // Convert \n to \r for terminal input
    const result = try allocator.alloc(u8, text.len);
    for (text, 0..) |c, i| {
        result[i] = if (c == '\n') '\r' else c;
    }
    return .{ .text = result, .owned = true };
}

/// Encode a key name to escape sequence
pub fn encodeKey(key: []const u8, app_cursor: bool) ?[]const u8 {
    // Named keys
    if (std.mem.eql(u8, key, "Enter") or std.mem.eql(u8, key, "Return")) {
        return "\r";
    }
    if (std.mem.eql(u8, key, "Tab")) {
        return "\t";
    }
    if (std.mem.eql(u8, key, "Escape") or std.mem.eql(u8, key, "Esc")) {
        return "\x1b";
    }
    if (std.mem.eql(u8, key, "Backspace")) {
        return "\x7f";
    }
    if (std.mem.eql(u8, key, "Delete")) {
        return "\x1b[3~";
    }
    if (std.mem.eql(u8, key, "Space")) {
        return " ";
    }

    // Arrow keys - depend on application cursor mode
    if (std.mem.eql(u8, key, "Up")) {
        return if (app_cursor) "\x1bOA" else "\x1b[A";
    }
    if (std.mem.eql(u8, key, "Down")) {
        return if (app_cursor) "\x1bOB" else "\x1b[B";
    }
    if (std.mem.eql(u8, key, "Right")) {
        return if (app_cursor) "\x1bOC" else "\x1b[C";
    }
    if (std.mem.eql(u8, key, "Left")) {
        return if (app_cursor) "\x1bOD" else "\x1b[D";
    }

    // Navigation keys
    if (std.mem.eql(u8, key, "Home")) {
        return if (app_cursor) "\x1bOH" else "\x1b[H";
    }
    if (std.mem.eql(u8, key, "End")) {
        return if (app_cursor) "\x1bOF" else "\x1b[F";
    }
    if (std.mem.eql(u8, key, "PageUp")) {
        return "\x1b[5~";
    }
    if (std.mem.eql(u8, key, "PageDown")) {
        return "\x1b[6~";
    }
    if (std.mem.eql(u8, key, "Insert")) {
        return "\x1b[2~";
    }

    // Function keys
    if (std.mem.eql(u8, key, "F1")) return "\x1bOP";
    if (std.mem.eql(u8, key, "F2")) return "\x1bOQ";
    if (std.mem.eql(u8, key, "F3")) return "\x1bOR";
    if (std.mem.eql(u8, key, "F4")) return "\x1bOS";
    if (std.mem.eql(u8, key, "F5")) return "\x1b[15~";
    if (std.mem.eql(u8, key, "F6")) return "\x1b[17~";
    if (std.mem.eql(u8, key, "F7")) return "\x1b[18~";
    if (std.mem.eql(u8, key, "F8")) return "\x1b[19~";
    if (std.mem.eql(u8, key, "F9")) return "\x1b[20~";
    if (std.mem.eql(u8, key, "F10")) return "\x1b[21~";
    if (std.mem.eql(u8, key, "F11")) return "\x1b[23~";
    if (std.mem.eql(u8, key, "F12")) return "\x1b[24~";

    return null;
}

/// Parse and encode a key combo like "Ctrl+C" or "Alt+Enter"
pub fn encodeKeyCombo(combo: []const u8, app_cursor: bool, buf: []u8) ?[]const u8 {
    var shift = false;
    var ctrl = false;
    var alt = false;
    var key_part: []const u8 = combo;

    // Parse modifiers
    var iter = std.mem.splitSequence(u8, combo, "+");
    var parts: [4][]const u8 = undefined;
    var part_count: usize = 0;

    while (iter.next()) |part| {
        if (part_count >= parts.len) return null;
        parts[part_count] = part;
        part_count += 1;
    }

    if (part_count == 0) return null;

    // Last part is the key, rest are modifiers
    key_part = parts[part_count - 1];

    for (parts[0 .. part_count - 1]) |mod| {
        if (std.ascii.eqlIgnoreCase(mod, "Ctrl") or std.ascii.eqlIgnoreCase(mod, "Control")) {
            ctrl = true;
        } else if (std.ascii.eqlIgnoreCase(mod, "Alt") or std.ascii.eqlIgnoreCase(mod, "Meta")) {
            alt = true;
        } else if (std.ascii.eqlIgnoreCase(mod, "Shift")) {
            shift = true;
        }
    }

    // Handle Ctrl+letter combinations
    if (ctrl and key_part.len == 1) {
        const c = std.ascii.toLower(key_part[0]);
        if (c >= 'a' and c <= 'z') {
            if (alt) {
                // Alt+Ctrl+letter: ESC + control code
                buf[0] = 0x1b;
                buf[1] = c - 'a' + 1;
                return buf[0..2];
            } else {
                // Ctrl+letter: control code
                buf[0] = c - 'a' + 1;
                return buf[0..1];
            }
        }
    }

    // Handle special Ctrl combinations
    if (ctrl) {
        if (std.mem.eql(u8, key_part, "[")) {
            buf[0] = 0x1b;
            return buf[0..1];
        }
        if (std.mem.eql(u8, key_part, "\\")) {
            buf[0] = 0x1c;
            return buf[0..1];
        }
        if (std.mem.eql(u8, key_part, "]")) {
            buf[0] = 0x1d;
            return buf[0..1];
        }
        if (std.mem.eql(u8, key_part, "^")) {
            buf[0] = 0x1e;
            return buf[0..1];
        }
        if (std.mem.eql(u8, key_part, "_")) {
            buf[0] = 0x1f;
            return buf[0..1];
        }
        if (std.mem.eql(u8, key_part, "Space")) {
            buf[0] = 0x00;
            return buf[0..1];
        }
    }

    // Try encoding as a named key
    if (encodeKey(key_part, app_cursor)) |seq| {
        if (alt) {
            // Alt+key: prepend ESC
            buf[0] = 0x1b;
            @memcpy(buf[1 .. 1 + seq.len], seq);
            return buf[0 .. 1 + seq.len];
        } else if (shift or ctrl) {
            // Modified function/arrow keys use CSI with modifier parameter
            return encodeModifiedKey(key_part, shift, ctrl, alt, app_cursor, buf);
        }
        return seq;
    }

    // Single character with Alt
    if (key_part.len == 1 and alt) {
        buf[0] = 0x1b;
        buf[1] = if (shift) std.ascii.toUpper(key_part[0]) else key_part[0];
        return buf[0..2];
    }

    return null;
}

/// Encode a key with modifiers (for arrow keys, function keys, etc.)
fn encodeModifiedKey(
    key: []const u8,
    shift: bool,
    ctrl: bool,
    alt: bool,
    app_cursor: bool,
    buf: []u8,
) ?[]const u8 {
    _ = app_cursor;

    // Calculate modifier parameter (CSI ... ; <mod> <final>)
    // mod = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0)
    var mod: u8 = 1;
    if (shift) mod += 1;
    if (alt) mod += 2;
    if (ctrl) mod += 4;

    const mod_str = std.fmt.bufPrint(buf[0..3], "{d}", .{mod}) catch return null;
    const mod_len = mod_str.len;

    // Arrow keys with modifiers: CSI 1 ; <mod> <A/B/C/D>
    if (std.mem.eql(u8, key, "Up")) {
        return writeCsiMod(buf, "1", mod_len, 'A');
    }
    if (std.mem.eql(u8, key, "Down")) {
        return writeCsiMod(buf, "1", mod_len, 'B');
    }
    if (std.mem.eql(u8, key, "Right")) {
        return writeCsiMod(buf, "1", mod_len, 'C');
    }
    if (std.mem.eql(u8, key, "Left")) {
        return writeCsiMod(buf, "1", mod_len, 'D');
    }
    if (std.mem.eql(u8, key, "Home")) {
        return writeCsiMod(buf, "1", mod_len, 'H');
    }
    if (std.mem.eql(u8, key, "End")) {
        return writeCsiMod(buf, "1", mod_len, 'F');
    }

    return null;
}

fn writeCsiMod(buf: []u8, param: []const u8, mod_len: usize, final: u8) []const u8 {
    // Save modifier digits that were written at buf[0..mod_len] before overwriting
    var mod_copy: [3]u8 = undefined;
    @memcpy(mod_copy[0..mod_len], buf[0..mod_len]);

    var i: usize = 0;
    buf[i] = 0x1b;
    i += 1;
    buf[i] = '[';
    i += 1;
    @memcpy(buf[i .. i + param.len], param);
    i += param.len;
    buf[i] = ';';
    i += 1;
    // Copy modifier digits to correct position
    @memcpy(buf[i .. i + mod_len], mod_copy[0..mod_len]);
    i += mod_len;
    buf[i] = final;
    i += 1;
    return buf[0..i];
}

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
    // Calculate base button code
    const base_cb: u8 = switch (button) {
        .left => 0,
        .middle => 1,
        .right => 2,
        .scroll_up => 64,
        .scroll_down => 65,
        .none => 3,
    };

    // Add modifier bits per xterm spec: Shift=+4, Alt=+8, Ctrl=+16
    var cb = base_cb;
    if (modifiers.shift) cb += 4;
    if (modifiers.alt) cb += 8;
    if (modifiers.ctrl) cb += 16;

    switch (format) {
        .sgr => {
            // SGR format: CSI < Cb ; Cx ; Cy M (press) or m (release)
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
            // X10 format: CSI M Cb Cx Cy (press only, no release tracking)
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

test "encode ctrl+c" {
    var buf: [32]u8 = undefined;
    const result = encodeKeyCombo("Ctrl+C", false, &buf);
    try std.testing.expect(result != null);
    try std.testing.expectEqualSlices(u8, "\x03", result.?);
}

test "encode enter" {
    const result = encodeKey("Enter", false);
    try std.testing.expect(result != null);
    try std.testing.expectEqualSlices(u8, "\r", result.?);
}

test "encode arrow keys" {
    // Normal mode
    try std.testing.expectEqualSlices(u8, "\x1b[A", encodeKey("Up", false).?);
    // Application cursor mode
    try std.testing.expectEqualSlices(u8, "\x1bOA", encodeKey("Up", true).?);
}
