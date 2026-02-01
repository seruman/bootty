Bootty
======

Bootty is a terminal automation CLI and daemon that wraps a PTY and a
ghostty-vt terminal emulator. It exposes a small JSON protocol over a
Unix socket so other tools can drive TUI apps and capture screen output.

> [!NOTE]
> This project is built with the help of LLMs.

Quick start
-----------

```
zig build
bootty spawn --name editor
bootty type "vim file.txt"
bootty key Enter
bootty screenshot
bootty key : q ! Enter
bootty kill editor
```

Commands
--------

### spawn

Create a new terminal session with a PTY and virtual terminal. The daemon
starts automatically on the first command if not already running.

    bootty spawn [options] [shell] [args...]

    --name, -n <name>    Session name (default: auto-generated UUID)
    --cols, -c <cols>    Terminal width (default: 80)
    --rows, -r <rows>    Terminal height (default: 24)
    --cwd, -d <path>     Working directory

If no shell is given, the default login shell is used.

```
bootty spawn --name dev bash
bootty spawn --cols 120 --rows 40 /bin/sh -c "make && ./run"
```

### type

Send raw text to the terminal. Characters are written directly to the PTY.
Multiple arguments are joined with spaces. Use `key` instead for special
keys or modifier combos.

    bootty type [--session <id>] <text...>

```
bootty type "ls -la"
bootty type hello world     # same as "hello world"
```

### key

Send one or more key presses. Each argument is a separate key event
processed through the terminal's key encoder, respecting active modes
(application cursor, kitty keyboard protocol, etc.).

    bootty key [--session <id>] <key>...

Supported key names: `Enter`, `Escape` (`Esc`), `Tab`, `Backspace`,
`Space`, `Delete`, `Insert`, `Home`, `End`, `PageUp`, `PageDown`,
`Up`, `Down`, `Left`, `Right`, `F1`-`F12`, and single characters.

Modifiers are joined with `+`:

```
bootty key Ctrl+C
bootty key Ctrl+Shift+A
bootty key Alt+Enter
bootty key Shift+Up
bootty key : q a Enter       # four separate key presses
```

### screenshot

Capture the terminal screen contents.

    bootty screenshot [--session <id>] [--format <fmt>]

Formats: `text` (default), `json`, `html`, `vt`.

```
bootty screenshot
bootty screenshot --format json
bootty screenshot --format html > output.html
```

### wait

Block until a pattern appears on screen or the timeout expires.

    bootty wait [--session <id>] [--regex] [--timeout <ms>] <pattern>

```
bootty wait "Ready" --timeout 5000
bootty wait "Error: .*" --regex
```

### click

Send a mouse click (press + release) at the given row and column (0-indexed).

    bootty click [--session <id>] [--shift] [--ctrl] [--alt] <row> <col>

```
bootty click 10 20
bootty click --ctrl 0 0
```

### scroll

Scroll the terminal up or down.

    bootty scroll [--session <id>] <up|down> [amount]

```
bootty scroll up 5
bootty scroll down 1
```

### resize

Resize the terminal.

    bootty resize [--session <id>] <cols> <rows>

```
bootty resize 120 40
```

### kill

Close a session. Accepts a session name, UUID, or `--session` flag.

    bootty kill [--session <id>] [name-or-id]

```
bootty kill editor
bootty kill --session 42ac2fff-33a6-1842-d9e9-c40d6b02044b
```

### list

List all active sessions.

    bootty list

### shutdown

Stop the daemon and close all sessions.

    bootty shutdown

Environment
-----------

- `BOOTTY_SOCKET`: absolute or relative path to the Unix socket.
- `XDG_RUNTIME_DIR`: used as the default directory for socket and logs when set.
- `BOOTTY_LOG_PATH`: if set, daemon logs are written to this file. If unset,
  logs are written to `$XDG_RUNTIME_DIR/bootty.log` (or `/tmp/bootty.log`).

Logging & Troubleshooting
-------------------------

The daemon runs in the background. If it fails to start or behaves unexpectedly,
check the logs:

- Default location: `$XDG_RUNTIME_DIR/bootty.log` (e.g., `/run/user/1000/bootty.log`)
- Fallback location: `/tmp/bootty.log`

To force logging to a specific file:

```bash
export BOOTTY_LOG_PATH=/path/to/debug.log
bootty ...
```

Security notes
--------------

- The daemon listens on a Unix socket without authentication. Limit access
  to the socket path using filesystem permissions and avoid sharing it across
  users.
- The default socket path is in `/tmp` if `XDG_RUNTIME_DIR` is unset. Consider
  setting `BOOTTY_SOCKET` or `XDG_RUNTIME_DIR` for tighter control.

Protocol
--------

See `docs/protocol.md` for request/response schemas and streaming screenshots.
