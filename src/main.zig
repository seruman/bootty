//! Bootty: Terminal Automation CLI for AI Agents
//!
//! A ghostty-powered terminal automation tool that enables AI agents
//! to interact with TUI applications.
//!
//! Usage:
//!   bootty spawn [command...]       - Create a new terminal session
//!   bootty type <text>              - Send text to terminal
//!   bootty key <key>...             - Send key presses (e.g., Enter, Ctrl+C)
//!   bootty screenshot               - Capture terminal screen
//!   bootty wait <pattern>           - Wait for text to appear
//!   bootty scroll <up|down> [n]     - Scroll the terminal
//!   bootty resize <cols> <rows>     - Resize terminal
//!   bootty kill [session]           - Close a session
//!   bootty list                     - List active sessions
//!   bootty daemon                   - Run as daemon (internal)

const std = @import("std");
const Allocator = std.mem.Allocator;
const client_mod = @import("client.zig");
const Client = client_mod.Client;
const ParsedResponse = client_mod.ParsedResponse;
const Daemon = @import("daemon.zig").Daemon;
const protocol = @import("protocol.zig");

const version = "0.1.0";

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) {
        try printUsage();
        return;
    }

    var json_output = false;
    var cmd_start: usize = 1;
    while (cmd_start < args.len) : (cmd_start += 1) {
        const arg = args[cmd_start];
        if (std.mem.eql(u8, arg, "--json") or std.mem.eql(u8, arg, "-j")) {
            json_output = true;
        } else {
            break;
        }
    }

    if (cmd_start >= args.len) {
        try printUsage();
        return;
    }

    const command = args[cmd_start];

    if (std.mem.eql(u8, command, "daemon")) {
        try runDaemon(allocator);
    } else if (std.mem.eql(u8, command, "help") or
        std.mem.eql(u8, command, "--help") or
        std.mem.eql(u8, command, "-h"))
    {
        try printUsage();
    } else if (std.mem.eql(u8, command, "version") or
        std.mem.eql(u8, command, "--version") or
        std.mem.eql(u8, command, "-V"))
    {
        try printVersion();
    } else {
        try runClient(allocator, command, args[cmd_start + 1 ..], json_output);
    }
}

fn runDaemon(allocator: Allocator) !void {
    setupDaemonLogging();
    var d = try Daemon.init(allocator);
    defer d.deinit();

    try d.start();
    try d.run();
}

fn setupDaemonLogging() void {
    if (std.posix.getenv("BOOTTY_LOG_PATH")) |path| {
        const fd = std.posix.openZ(
            path,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true },
            0o644,
        ) catch |err| {
            std.debug.print("bootty: failed to open log file {s}: {}\n", .{ path, err });
            return;
        };
        defer std.posix.close(fd);
        _ = std.posix.dup2(fd, std.posix.STDERR_FILENO) catch |err| {
            std.debug.print("bootty: failed to redirect stderr: {}\n", .{err});
        };
    }
}

fn runClient(
    allocator: Allocator,
    command: []const u8,
    args: []const []const u8,
    json_output: bool,
) !void {
    var client = try Client.init(allocator);
    defer client.deinit();

    try client.connect();

    var parsed = dispatchCommand(allocator, &client, command, args) catch |err| {
        if (err == error.HelpRequested) return;
        return err;
    };
    defer parsed.deinit();

    if (json_output) {
        try printJsonResponse(allocator, parsed.value);
    } else {
        try printResponse(parsed.value);
    }

    if (!parsed.value.success) return error.CommandFailed;

    if (parsed.value.result) |result| {
        if (result == .wait and !result.wait.found) return error.PatternNotFound;
    }
}

fn dispatchCommand(
    allocator: Allocator,
    client: *Client,
    command: []const u8,
    args: []const []const u8,
) !ParsedResponse {
    if (hasHelpFlag(args)) {
        try printSubcommandHelp(command);
        return error.HelpRequested;
    }

    if (std.mem.eql(u8, command, "spawn")) {
        return handleSpawn(allocator, client, args);
    } else if (std.mem.eql(u8, command, "type")) {
        return handleType(allocator, client, args);
    } else if (std.mem.eql(u8, command, "key")) {
        return handleKey(allocator, client, args);
    } else if (std.mem.eql(u8, command, "screenshot")) {
        return handleScreenshot(client, args);
    } else if (std.mem.eql(u8, command, "wait")) {
        return handleWait(client, args);
    } else if (std.mem.eql(u8, command, "resize")) {
        return handleResize(client, args);
    } else if (std.mem.eql(u8, command, "kill")) {
        return handleKill(client, args);
    } else if (std.mem.eql(u8, command, "info")) {
        return handleInfo(client, args);
    } else if (std.mem.eql(u8, command, "signal")) {
        return handleSignal(client, args);
    } else if (std.mem.eql(u8, command, "list")) {
        return client.listSessions();
    } else if (std.mem.eql(u8, command, "click")) {
        return handleClick(client, args);
    } else if (std.mem.eql(u8, command, "drag")) {
        return handleDrag(client, args);
    } else if (std.mem.eql(u8, command, "scroll")) {
        return handleScroll(client, args);
    } else if (std.mem.eql(u8, command, "shutdown")) {
        return client.shutdown();
    } else {
        std.debug.print("Error: Unknown command '{s}'\n", .{command});
        try printUsage();
        return error.UnknownCommand;
    }
}

fn handleSpawn(allocator: Allocator, client: *Client, args: []const []const u8) !ParsedResponse {
    var shell: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var cols: ?u16 = null;
    var rows: ?u16 = null;
    var cwd: ?[]const u8 = null;
    var cmd_args: ?[]const []const u8 = null;
    defer if (cmd_args) |ca| allocator.free(ca);
    var env_list = std.array_list.Managed([]const u8).init(allocator);
    defer env_list.deinit();
    var record_path: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "--name") or std.mem.eql(u8, arg, "-n")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            name = args[i];
        } else if (std.mem.eql(u8, arg, "--cols") or std.mem.eql(u8, arg, "-c")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            cols = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--rows") or std.mem.eql(u8, arg, "-r")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            rows = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--cwd") or std.mem.eql(u8, arg, "-d")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            cwd = args[i];
        } else if (std.mem.eql(u8, arg, "--env")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            try env_list.append(args[i]);
        } else if (std.mem.eql(u8, arg, "--record")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            record_path = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            shell = arg;
            if (i + 1 < args.len) {
                cmd_args = try allocator.dupe([]const u8, args[i + 1 ..]);
            }
            break;
        }
    }

    const env: ?[]const []const u8 = if (env_list.items.len > 0) env_list.items else null;
    return client.spawn(shell, cmd_args, name, cols, rows, cwd, env, record_path);
}

fn handleType(allocator: Allocator, client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;
    var paste = false;
    var from_stdin = false;
    var text_start: ?usize = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            session = args[i];
        } else if (std.mem.eql(u8, arg, "--paste") or std.mem.eql(u8, arg, "-p")) {
            paste = true;
        } else if (std.mem.eql(u8, arg, "--stdin") or std.mem.eql(u8, arg, "-")) {
            from_stdin = true;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            text_start = i;
            break;
        }
    }

    const text = if (from_stdin)
        try readStdin(allocator)
    else if (text_start) |start| blk: {
        const positionals = args[start..];
        if (positionals.len == 1) break :blk null; // use directly
        break :blk try std.mem.join(allocator, " ", positionals);
    } else {
        std.debug.print("Error: No text specified\n", .{});
        return error.MissingArgument;
    };
    defer if (text) |t| allocator.free(t);

    const raw = text orelse args[text_start.?];

    if (paste) {
        const wrapped = try std.mem.concat(allocator, u8, &.{ "\x1b[200~", raw, "\x1b[201~" });
        defer allocator.free(wrapped);
        return client.sendText(session, wrapped);
    }

    return client.sendText(session, raw);
}

fn handleKey(allocator: Allocator, client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;
    var keys = std.array_list.Managed(protocol.KeyEventParams).init(allocator);
    defer keys.deinit();

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i < args.len) session = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            const parsed = parseKeyArg(arg) orelse {
                std.debug.print("Error: Invalid key '{s}'\n", .{arg});
                return error.InvalidArgument;
            };
            try keys.append(parsed);
        }
    }

    if (keys.items.len == 0) {
        std.debug.print("Error: No keys specified\n", .{});
        return error.MissingArgument;
    }

    return client.sendKeys(session, keys.items);
}

const cli_key_map = std.StaticStringMap([]const u8).initComptime(.{
    .{ "Enter", "Enter" },
    .{ "Return", "Enter" },
    .{ "Tab", "Tab" },
    .{ "Backspace", "Backspace" },
    .{ "Escape", "Escape" },
    .{ "Esc", "Escape" },
    .{ "Space", "Space" },
    .{ "Delete", "Delete" },
    .{ "Insert", "Insert" },
    .{ "Home", "Home" },
    .{ "End", "End" },
    .{ "PageUp", "PageUp" },
    .{ "PageDown", "PageDown" },
    .{ "Up", "ArrowUp" },
    .{ "ArrowUp", "ArrowUp" },
    .{ "Down", "ArrowDown" },
    .{ "ArrowDown", "ArrowDown" },
    .{ "Left", "ArrowLeft" },
    .{ "ArrowLeft", "ArrowLeft" },
    .{ "Right", "ArrowRight" },
    .{ "ArrowRight", "ArrowRight" },
    .{ "F1", "F1" },
    .{ "F2", "F2" },
    .{ "F3", "F3" },
    .{ "F4", "F4" },
    .{ "F5", "F5" },
    .{ "F6", "F6" },
    .{ "F7", "F7" },
    .{ "F8", "F8" },
    .{ "F9", "F9" },
    .{ "F10", "F10" },
    .{ "F11", "F11" },
    .{ "F12", "F12" },
});

fn parseKeyArg(arg: []const u8) ?protocol.KeyEventParams {
    var shift = false;
    var ctrl = false;
    var alt = false;
    var meta = false;

    var iter = std.mem.splitScalar(u8, arg, '+');
    var parts: [6][]const u8 = undefined;
    var part_count: usize = 0;

    while (iter.next()) |part| {
        if (part_count >= parts.len) return null;
        parts[part_count] = part;
        part_count += 1;
    }

    if (part_count == 0) return null;
    const key_part = parts[part_count - 1];
    if (key_part.len == 0) return null;

    for (parts[0 .. part_count - 1]) |mod| {
        if (eqlIgnoreCase(mod, "Ctrl") or eqlIgnoreCase(mod, "Control")) {
            ctrl = true;
        } else if (eqlIgnoreCase(mod, "Alt") or eqlIgnoreCase(mod, "Option") or eqlIgnoreCase(mod, "Meta")) {
            alt = true;
        } else if (eqlIgnoreCase(mod, "Shift")) {
            shift = true;
        } else if (eqlIgnoreCase(mod, "Super") or eqlIgnoreCase(mod, "Cmd") or eqlIgnoreCase(mod, "Command")) {
            meta = true;
        } else {
            return null;
        }
    }

    if (cli_key_map.get(key_part)) |code| {
        return .{
            .key = "",
            .code = code,
            .shiftKey = shift,
            .ctrlKey = ctrl,
            .altKey = alt,
            .metaKey = meta,
        };
    }

    return .{
        .key = key_part,
        .code = null,
        .shiftKey = shift,
        .ctrlKey = ctrl,
        .altKey = alt,
        .metaKey = meta,
    };
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn handleScreenshot(client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;
    var format: protocol.ScreenshotFormat = .text;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            session = args[i];
        } else if (std.mem.eql(u8, arg, "--format") or std.mem.eql(u8, arg, "-f")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            const fmt = args[i];
            if (std.mem.eql(u8, fmt, "html")) {
                format = .html;
            } else if (std.mem.eql(u8, fmt, "json")) {
                format = .json;
            } else if (std.mem.eql(u8, fmt, "text")) {
                format = .text;
            } else if (std.mem.eql(u8, fmt, "vt")) {
                format = .vt;
            } else {
                std.debug.print("Error: Unknown format '{s}' (use text, html, json, or vt)\n", .{fmt});
                return error.InvalidArgument;
            }
        }
    }

    return client.screenshot(session, format);
}

fn handleWait(client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;
    var pattern: ?[]const u8 = null;
    var regex: bool = false;
    var timeout_ms: ?u64 = null;
    var row: ?u16 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            session = args[i];
        } else if (std.mem.eql(u8, arg, "--regex") or std.mem.eql(u8, arg, "-e")) {
            regex = true;
        } else if (std.mem.eql(u8, arg, "--timeout") or std.mem.eql(u8, arg, "-t")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            timeout_ms = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--row")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            row = try std.fmt.parseInt(u16, args[i], 10);
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            pattern = arg;
        }
    }

    if (pattern == null) {
        std.debug.print("Error: No pattern specified\n", .{});
        return error.MissingArgument;
    }

    return client.wait(session, pattern.?, regex, timeout_ms, row);
}

fn handleResize(client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;
    var cols: ?u16 = null;
    var rows: ?u16 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            session = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            if (cols == null) {
                cols = try std.fmt.parseInt(u16, arg, 10);
            } else if (rows == null) {
                rows = try std.fmt.parseInt(u16, arg, 10);
            }
        }
    }

    if (cols == null or rows == null) {
        std.debug.print("Error: Must specify both cols and rows\n", .{});
        return error.MissingArgument;
    }

    return client.resize(session, cols.?, rows.?);
}

fn handleKill(client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            session = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            session = arg;
        }
    }

    return client.closeSession(session);
}

fn handleSignal(client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;
    var signal: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            session = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            signal = arg;
        }
    }

    if (signal == null) {
        std.debug.print("Error: No signal specified\n", .{});
        return error.MissingArgument;
    }

    return client.sendSignal(session, signal.?);
}

fn handleInfo(client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            session = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            session = arg;
        }
    }

    return client.sessionInfo(session);
}

fn handleClick(client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;
    var row: ?u16 = null;
    var col: ?u16 = null;
    var button: protocol.MouseButton = .left;
    var shift = false;
    var ctrl = false;
    var alt = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            session = args[i];
        } else if (std.mem.eql(u8, arg, "--button") or std.mem.eql(u8, arg, "-b")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            button = parseMouseButton(args[i]) orelse {
                std.debug.print("Error: Unknown button '{s}' (use left, right, or middle)\n", .{args[i]});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--shift")) {
            shift = true;
        } else if (std.mem.eql(u8, arg, "--ctrl")) {
            ctrl = true;
        } else if (std.mem.eql(u8, arg, "--alt")) {
            alt = true;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            if (row == null) {
                row = try std.fmt.parseInt(u16, arg, 10);
            } else if (col == null) {
                col = try std.fmt.parseInt(u16, arg, 10);
            }
        }
    }

    if (row == null or col == null) {
        std.debug.print("Error: Must specify both row and col\n", .{});
        return error.MissingArgument;
    }

    return client.request(.{
        .send = .{
            .session = session,
            .mouse = .{
                .button = button,
                .row = row.?,
                .col = col.?,
                .modifiers = if (shift or ctrl or alt)
                    .{ .shift = shift, .ctrl = ctrl, .alt = alt }
                else
                    null,
            },
        },
    });
}

fn handleDrag(client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;
    var positions: [4]?u16 = .{ null, null, null, null };
    var pos_idx: usize = 0;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            session = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            if (pos_idx < 4) {
                positions[pos_idx] = try std.fmt.parseInt(u16, arg, 10);
                pos_idx += 1;
            }
        }
    }

    if (positions[0] == null or positions[1] == null or
        positions[2] == null or positions[3] == null)
    {
        std.debug.print("Error: Must specify start_row start_col end_row end_col\n", .{});
        return error.MissingArgument;
    }

    return client.request(.{
        .send = .{
            .session = session,
            .mouse = .{
                .button = .left,
                .row = positions[0].?,
                .col = positions[1].?,
                .end_row = positions[2].?,
                .end_col = positions[3].?,
            },
        },
    });
}

fn handleScroll(client: *Client, args: []const []const u8) !ParsedResponse {
    var session: ?[]const u8 = null;
    var direction: ?protocol.ScrollDirection = null;
    var amount: u32 = 1;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return error.MissingArgument;
            session = args[i];
        } else if (std.mem.eql(u8, arg, "up")) {
            direction = .up;
        } else if (std.mem.eql(u8, arg, "down")) {
            direction = .down;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            amount = std.fmt.parseInt(u32, arg, 10) catch {
                std.debug.print("Error: Invalid scroll amount '{s}'\n", .{arg});
                return error.InvalidArgument;
            };
        }
    }

    if (direction == null) {
        std.debug.print("Error: Must specify scroll direction (up or down)\n", .{});
        return error.MissingArgument;
    }

    return client.scroll(session, direction.?, amount);
}

fn readStdin(allocator: Allocator) ![]u8 {
    const stdin = std.fs.File.stdin();
    return stdin.readToEndAlloc(allocator, 1024 * 1024) catch |err| {
        std.debug.print("Error: Failed to read from stdin: {}\n", .{err});
        return error.ReadFailed;
    };
}

fn parseMouseButton(name: []const u8) ?protocol.MouseButton {
    if (std.mem.eql(u8, name, "left")) return .left;
    if (std.mem.eql(u8, name, "right")) return .right;
    if (std.mem.eql(u8, name, "middle")) return .middle;
    return null;
}

fn printVersion() !void {
    var buf: [256]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buf);
    const stdout = &stdout_writer.interface;
    try stdout.print("bootty {s}\n", .{version});
    try stdout.flush();
}

fn printJsonResponse(allocator: Allocator, response: protocol.Response) !void {
    const json_data = try protocol.serialize(allocator, response);
    defer allocator.free(json_data);

    var buf: [4096]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buf);
    const stdout = &stdout_writer.interface;
    try stdout.writeAll(json_data);
    try stdout.writeAll("\n");
    try stdout.flush();
}

fn printResponse(response: protocol.Response) !void {
    var buf: [4096]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buf);
    const stdout = &stdout_writer.interface;

    if (!response.success) {
        if (response.@"error") |err| {
            try stdout.print("Error [{s}]: {s}\n", .{ @tagName(err.code), err.message });
        }
        try stdout.flush();
        return;
    }

    if (response.result) |result| {
        switch (result) {
            .session_created => |sc| try stdout.print("Session created: {s}\n", .{sc.session_id}),
            .screenshot => |ss| try stdout.writeAll(ss.content),
            .screenshot_begin, .screenshot_chunk, .screenshot_end => {},
            .session_detail => |d| try printSessionDetail(stdout, d),
            .sessions => |sessions| try printSessionList(stdout, sessions),
            .wait => |w| if (w.found) {
                try stdout.print("Pattern found in {d}ms\n", .{w.elapsed_ms});
            } else {
                try stdout.print("Pattern not found\n", .{});
            },
            .ok => |msg| try stdout.print("{s}\n", .{msg}),
        }
    }

    try stdout.flush();
}

fn printSessionDetail(stdout: anytype, d: protocol.SessionDetail) !void {
    try stdout.print("Session: {s}\n", .{d.id});
    if (d.name) |name| {
        try stdout.print("  Name:    {s}\n", .{name});
    }
    try stdout.print("  Command: {s}\n", .{d.command});
    try stdout.print("  Size:    {d}x{d}\n", .{ d.cols, d.rows });
    try stdout.print("  Cursor:  ({d},{d})\n", .{ d.cursor.row, d.cursor.col });
    try stdout.print("  Alive:   {}\n", .{d.alive});
    if (d.recording) {
        try stdout.print("  Record:  {s}\n", .{if (d.recording_failed) "failed" else "active"});
    }
    if (d.pid) |pid| {
        try stdout.print("  PID:     {d}\n", .{pid});
    }
    if (d.exit_code) |code| {
        try stdout.print("  Exit:    {d}\n", .{code});
    }
}

fn printSessionList(stdout: anytype, sessions: []const protocol.SessionInfo) !void {
    if (sessions.len == 0) {
        try stdout.print("No active sessions\n", .{});
        return;
    }
    try stdout.print("Active sessions:\n", .{});
    for (sessions) |s| {
        const record_suffix = if (!s.recording)
            ""
        else if (s.recording_failed)
            ", record=failed"
        else
            ", record=active";

        if (s.name) |name| {
            try stdout.print("  {s} ({s}): {s} [{d}x{d}{s}]\n", .{
                name, s.id, s.command, s.cols, s.rows, record_suffix,
            });
        } else {
            try stdout.print("  {s}: {s} [{d}x{d}{s}]\n", .{
                s.id, s.command, s.cols, s.rows, record_suffix,
            });
        }
    }
}

fn printUsage() !void {
    var buf: [4096]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buf);
    const stdout = &stdout_writer.interface;
    try stdout.writeAll(usage_header);
    try stdout.writeAll(usage_commands);
    try stdout.flush();
}

const usage_header =
    \\Bootty: Terminal Automation CLI for AI Agents
    \\
    \\Usage: bootty [--json] <command> [options]
    \\
    \\Global flags:
    \\  --json, -j               Output raw JSON responses
    \\  --version, -V            Print version and exit
    \\  --help, -h               Print this help message
    \\
    \\Commands:
    \\  spawn [shell] [args...]  Create a new terminal session
    \\    --name, -n <name>      Session name (default: auto-generated)
    \\    --cols, -c <cols>      Terminal width (default: 80)
    \\    --rows, -r <rows>      Terminal height (default: 24)
    \\    --cwd, -d <path>       Working directory
    \\    --env <KEY=VALUE>      Set environment variable (repeatable)
    \\    --record <path>        Record session to asciicast v2 file
    \\
    \\  type <text>              Send text to terminal
    \\    --session, -s <id>     Target session (default: first session)
    \\    --paste, -p            Wrap in bracketed paste sequences
    \\    --stdin                Read text from stdin
    \\
    \\  key <key>...             Send key presses (e.g., Enter, Ctrl+C, Up)
    \\    --session, -s <id>     Target session
    \\
    \\  screenshot               Capture terminal screen
    \\    --session, -s <id>     Target session
    \\    --format, -f <fmt>     Output format: text, vt, html, json (default: text)
    \\
    \\  wait <pattern>           Wait for text to appear
    \\    --session, -s <id>     Target session
    \\    --regex, -e            Use regex matching
    \\    --timeout, -t <ms>     Timeout in milliseconds (default: 30000)
    \\    --row <n>              Only check specific row (0-indexed)
    \\
;

const usage_commands =
    \\  resize <cols> <rows>     Resize terminal
    \\    --session, -s <id>     Target session
    \\
    \\  click <row> <col>        Click at position
    \\    --session, -s <id>     Target session
    \\    --button, -b <btn>     Button: left, right, middle (default: left)
    \\    --shift                With Shift modifier
    \\    --ctrl                 With Ctrl modifier
    \\    --alt                  With Alt modifier
    \\
    \\  drag <r1> <c1> <r2> <c2> Drag from (r1,c1) to (r2,c2)
    \\    --session, -s <id>     Target session
    \\
    \\  scroll <up|down> [amount]  Scroll the terminal
    \\    --session, -s <id>     Target session
    \\
    \\  signal <signal> [session]  Send signal (e.g., TERM, 15, SIGKILL)
    \\  info [session]            Show session details
    \\  kill [session]           Close a session
    \\  list                     List active sessions
    \\  shutdown                 Stop the daemon
    \\
    \\Examples:
    \\  bootty spawn bash
    \\  bootty spawn --name editor vim file.txt
    \\  bootty type "ls -la"
    \\  bootty key Enter
    \\  bootty key Ctrl+C
    \\  bootty screenshot --format html > output.html
    \\  bootty wait "Ready" --timeout 5000
    \\  bootty scroll up 5
    \\  bootty kill editor
    \\
;

fn hasHelpFlag(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return true;
    }
    return false;
}

fn printSubcommandHelp(command: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buf);
    const stdout = &stdout_writer.interface;
    try stdout.writeAll(subcommandHelp(command));
    try stdout.flush();
}

fn subcommandHelp(command: []const u8) []const u8 {
    if (std.mem.eql(u8, command, "spawn")) return help_spawn;
    if (std.mem.eql(u8, command, "type")) return help_type;
    if (std.mem.eql(u8, command, "key")) return help_key;
    if (std.mem.eql(u8, command, "screenshot")) return help_screenshot;
    if (std.mem.eql(u8, command, "wait")) return help_wait;
    if (std.mem.eql(u8, command, "resize")) return help_resize;
    if (std.mem.eql(u8, command, "click")) return help_click;
    if (std.mem.eql(u8, command, "drag")) return help_drag;
    if (std.mem.eql(u8, command, "scroll")) return help_scroll;
    if (std.mem.eql(u8, command, "signal")) return help_signal;
    if (std.mem.eql(u8, command, "info")) return help_info;
    if (std.mem.eql(u8, command, "kill")) return help_kill;
    if (std.mem.eql(u8, command, "list")) return help_list;
    if (std.mem.eql(u8, command, "shutdown")) return help_shutdown;
    return "Unknown command. Run 'bootty --help' for usage.\n";
}

const help_spawn =
    \\Usage: bootty spawn [shell] [args...]
    \\
    \\Create a new terminal session.
    \\
    \\Options:
    \\  --name, -n <name>    Session name (default: auto-generated)
    \\  --cols, -c <cols>    Terminal width (default: 80)
    \\  --rows, -r <rows>    Terminal height (default: 24)
    \\  --cwd, -d <path>     Working directory
    \\  --env <KEY=VALUE>    Set environment variable (repeatable)
    \\  --record <path>      Record session to asciicast v2 file (.cast)
    \\
    \\Examples:
    \\  bootty spawn
    \\  bootty spawn bash
    \\  bootty spawn --name editor vim file.txt
    \\  bootty spawn --cols 120 --rows 40 --env TERM=xterm
    \\  bootty spawn --record /tmp/session.cast bash
    \\
;

const help_type =
    \\Usage: bootty type <text>
    \\
    \\Send text input to a terminal session.
    \\
    \\Options:
    \\  --session, -s <id>   Target session (default: first session)
    \\  --paste, -p          Wrap in bracketed paste sequences
    \\  --stdin              Read text from stdin
    \\
    \\Examples:
    \\  bootty type "ls -la"
    \\  bootty type --paste "multi\nline\ntext"
    \\  echo "hello" | bootty type --stdin
    \\
;

const help_key =
    \\Usage: bootty key <key>...
    \\
    \\Send key presses to a terminal session.
    \\
    \\Options:
    \\  --session, -s <id>   Target session
    \\
    \\Examples:
    \\  bootty key Enter
    \\  bootty key Ctrl+C
    \\  bootty key Up Up Enter
    \\  bootty key Alt+F4
    \\
;

const help_screenshot =
    \\Usage: bootty screenshot
    \\
    \\Capture the terminal screen contents.
    \\
    \\Options:
    \\  --session, -s <id>   Target session
    \\  --format, -f <fmt>   Output format: text, vt, html, json (default: text)
    \\
    \\Examples:
    \\  bootty screenshot
    \\  bootty screenshot --format html > output.html
    \\  bootty screenshot -f json
    \\
;

const help_wait =
    \\Usage: bootty wait <pattern>
    \\
    \\Wait for text to appear on the terminal screen.
    \\Exit code 0 if found, 1 if timed out.
    \\
    \\Options:
    \\  --session, -s <id>   Target session
    \\  --regex, -e          Use regex matching
    \\  --timeout, -t <ms>   Timeout in milliseconds (default: 30000)
    \\  --row <n>            Only check specific row (0-indexed)
    \\
    \\Examples:
    \\  bootty wait "$"
    \\  bootty wait --regex "error|warning" --timeout 5000
    \\  bootty wait --row 0 "title"
    \\
;

const help_resize =
    \\Usage: bootty resize <cols> <rows>
    \\
    \\Resize the terminal to the specified dimensions.
    \\
    \\Options:
    \\  --session, -s <id>   Target session
    \\
    \\Examples:
    \\  bootty resize 120 40
    \\  bootty resize -s editor 80 24
    \\
;

const help_click =
    \\Usage: bootty click <row> <col>
    \\
    \\Click at a position in the terminal.
    \\
    \\Options:
    \\  --session, -s <id>   Target session
    \\  --button, -b <btn>   Button: left, right, middle (default: left)
    \\  --shift              With Shift modifier
    \\  --ctrl               With Ctrl modifier
    \\  --alt                With Alt modifier
    \\
    \\Examples:
    \\  bootty click 5 10
    \\  bootty click --button right 0 0
    \\  bootty click --ctrl 3 15
    \\
;

const help_drag =
    \\Usage: bootty drag <r1> <c1> <r2> <c2>
    \\
    \\Drag from (r1,c1) to (r2,c2) in the terminal.
    \\
    \\Options:
    \\  --session, -s <id>   Target session
    \\
    \\Examples:
    \\  bootty drag 0 0 0 20
    \\  bootty drag -s editor 5 0 10 40
    \\
;

const help_scroll =
    \\Usage: bootty scroll <up|down> [amount]
    \\
    \\Scroll the terminal up or down.
    \\
    \\Options:
    \\  --session, -s <id>   Target session
    \\
    \\Examples:
    \\  bootty scroll up
    \\  bootty scroll down 5
    \\
;

const help_signal =
    \\Usage: bootty signal <signal> [session]
    \\
    \\Send a signal to the session's process.
    \\Accepts signal names (TERM, KILL, HUP) or numbers (15, 9, 1).
    \\
    \\Options:
    \\  --session, -s <id>   Target session
    \\
    \\Examples:
    \\  bootty signal TERM
    \\  bootty signal 9 editor
    \\  bootty signal SIGHUP
    \\
;

const help_info =
    \\Usage: bootty info [session]
    \\
    \\Show detailed information about a session.
    \\
    \\Options:
    \\  --session, -s <id>   Target session
    \\
    \\Examples:
    \\  bootty info
    \\  bootty info editor
    \\
;

const help_kill =
    \\Usage: bootty kill [session]
    \\
    \\Close a terminal session.
    \\
    \\Options:
    \\  --session, -s <id>   Target session
    \\
    \\Examples:
    \\  bootty kill
    \\  bootty kill editor
    \\
;

const help_list =
    \\Usage: bootty list
    \\
    \\List all active terminal sessions.
    \\
;

const help_shutdown =
    \\Usage: bootty shutdown
    \\
    \\Stop the bootty daemon and close all sessions.
    \\
;

test {
    _ = @import("client.zig");
    _ = @import("daemon.zig");
    _ = @import("export.zig");
    _ = @import("input.zig");
    _ = @import("protocol.zig");
    _ = @import("pty.zig");
    _ = @import("recorder.zig");
    _ = @import("session.zig");
    _ = @import("terminal.zig");
    _ = @import("vt_handler.zig");
    _ = @import("xev_api.zig");
}
