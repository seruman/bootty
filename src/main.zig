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

    // Parse global flags before subcommand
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

    // Watch is special: it streams events instead of a single response
    if (std.mem.eql(u8, command, "watch")) {
        return runWatch(allocator, &client, args, json_output);
    }

    var parsed = try dispatchCommand(allocator, &client, command, args);
    defer parsed.deinit();

    if (json_output) {
        try printJsonResponse(allocator, parsed.value);
    } else {
        try printResponse(parsed.value);
    }

    // Non-zero exit for daemon-level failures
    if (!parsed.value.success) return error.CommandFailed;

    // Non-zero exit when wait times out (found=false)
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
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            // First non-flag is shell, rest are args
            shell = arg;
            if (i + 1 < args.len) {
                cmd_args = try allocator.dupe([]const u8, args[i + 1 ..]);
            }
            break;
        }
    }

    const env: ?[]const []const u8 = if (env_list.items.len > 0) env_list.items else null;
    return client.spawn(shell, cmd_args, name, cols, rows, cwd, env);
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

    // Resolve the actual text to send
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
    var keys = std.array_list.Managed([]const u8).init(allocator);
    defer keys.deinit();

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i < args.len) session = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            try keys.append(arg);
        }
    }

    if (keys.items.len == 0) {
        std.debug.print("Error: No keys specified\n", .{});
        return error.MissingArgument;
    }

    return client.sendKeys(session, keys.items);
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

fn runWatch(
    allocator: Allocator,
    client: *Client,
    args: []const []const u8,
    json_output: bool,
) !void {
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

    // Send watch request and get initial "Watching" response
    var sub = try client.watch(session);
    defer sub.deinit();

    if (!sub.value.success) {
        if (json_output) {
            try printJsonResponse(allocator, sub.value);
        } else {
            try printResponse(sub.value);
        }
        return error.CommandFailed;
    }

    // Stream events until connection closes
    while (true) {
        var event_parsed = try client.readEvent() orelse break;
        defer event_parsed.deinit();

        if (json_output) {
            try printJsonResponse(allocator, event_parsed.value);
        } else {
            try printWatchEvent(event_parsed.value);
        }

        // Stop after exit event
        if (event_parsed.value.result) |result| {
            if (result == .event and result.event.type == .exit) break;
        }
    }
}

fn printWatchEvent(response: protocol.Response) !void {
    var buf: [4096]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buf);
    const stdout = &stdout_writer.interface;

    if (response.result) |result| {
        if (result == .event) {
            const ev = result.event;
            switch (ev.type) {
                .output => {
                    if (ev.content) |content| {
                        try stdout.writeAll(content);
                        try stdout.writeAll("\n---\n");
                    }
                },
                .exit => {
                    if (ev.exit_code) |code| {
                        try stdout.print("Process exited with code {d}\n", .{code});
                    } else {
                        try stdout.print("Process exited\n", .{});
                    }
                },
            }
        }
    }
    try stdout.flush();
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
            // Try to parse as amount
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
            try stdout.print("Error: {s}\n", .{err.message});
        }
        try stdout.flush();
        return;
    }

    if (response.result) |result| {
        switch (result) {
            .session_created => |sc| {
                try stdout.print("Session created: {s}\n", .{sc.session_id});
            },
            .screenshot => |ss| {
                try stdout.writeAll(ss.content);
            },
            .screenshot_begin,
            .screenshot_chunk,
            .screenshot_end,
            => {},
            .session_detail => |d| {
                try stdout.print("Session: {s}\n", .{d.id});
                if (d.name) |name| {
                    try stdout.print("  Name:    {s}\n", .{name});
                }
                try stdout.print("  Command: {s}\n", .{d.command});
                try stdout.print("  Size:    {d}x{d}\n", .{ d.cols, d.rows });
                try stdout.print("  Cursor:  ({d},{d})\n", .{ d.cursor.row, d.cursor.col });
                try stdout.print("  Alive:   {}\n", .{d.alive});
                if (d.pid) |pid| {
                    try stdout.print("  PID:     {d}\n", .{pid});
                }
                if (d.exit_code) |code| {
                    try stdout.print("  Exit:    {d}\n", .{code});
                }
            },
            .sessions => |sessions| {
                if (sessions.len == 0) {
                    try stdout.print("No active sessions\n", .{});
                } else {
                    try stdout.print("Active sessions:\n", .{});
                    for (sessions) |s| {
                        if (s.name) |name| {
                            try stdout.print("  {s} ({s}): {s} [{d}x{d}]\n", .{
                                name, s.id, s.command, s.cols, s.rows,
                            });
                        } else {
                            try stdout.print("  {s}: {s} [{d}x{d}]\n", .{
                                s.id, s.command, s.cols, s.rows,
                            });
                        }
                    }
                }
            },
            .wait => |w| {
                if (w.found) {
                    try stdout.print("Pattern found in {d}ms\n", .{w.elapsed_ms});
                } else {
                    try stdout.print("Pattern not found\n", .{});
                }
            },
            .event => {}, // Events are handled by printWatchEvent
            .ok => |msg| {
                try stdout.print("{s}\n", .{msg});
            },
        }
    }

    try stdout.flush();
}

fn printUsage() !void {
    var buf: [4096]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buf);
    const stdout = &stdout_writer.interface;
    try stdout.writeAll(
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
        \\  watch [session]           Stream events (output changes, exit)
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
    );
    try stdout.flush();
}

test {
    _ = @import("client.zig");
    _ = @import("daemon.zig");
    _ = @import("export.zig");
    _ = @import("input.zig");
    _ = @import("protocol.zig");
    _ = @import("pty.zig");
    _ = @import("session.zig");
    _ = @import("terminal.zig");
    _ = @import("vt_handler.zig");
}
