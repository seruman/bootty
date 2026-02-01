Bootty
======

Bootty is a terminal automation CLI and daemon that wraps a PTY and a
ghostty-vt terminal emulator. It exposes a small JSON protocol over a
Unix socket so other tools can drive TUI apps and capture screen output.

> [!NOTE]
> This project is built with the help of LLMs.

Quick start
-----------

Build:

```
zig build
```

Spawn a session and run nvim:

```
bootty spawn --name editor
bootty type nvim
bootty key Enter
```

Send keys with modifiers:

```
bootty key Ctrl+C
bootty key Ctrl+Shift+A
bootty key Alt+Enter
bootty key Shift+Up
bootty key F5
```

Interact with the terminal:

```
# Click at row 10, col 20
bootty click 10 20

# Scroll up 5 lines
bootty scroll up 5

# Wait for text to appear (useful for automation)
bootty wait "Ready" --timeout 5000
bootty wait "Error: .*" --regex
```

Resize and capture output:

```
bootty resize 120 40
bootty screenshot --format json
```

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
