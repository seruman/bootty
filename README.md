Bootty
======

Bootty is a terminal automation CLI and daemon that wraps a PTY and a
ghostty-vt terminal emulator. It exposes a small JSON protocol over a
Unix socket so other tools can drive TUI apps and capture screen output.

Quick start
-----------

Build:

```
zig build
```

Spawn a session and run nvim:

```
bootty spawn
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

Resize and capture output:

```
bootty resize 120 40
bootty screenshot --format json
```

Environment
-----------

- BOOTTY_SOCKET: absolute or relative path to the Unix socket.
- XDG_RUNTIME_DIR: used as the default socket directory when set.
- BOOTTY_LOG_PATH: if set, daemon logs are appended to this file; otherwise
  stderr is used.

Security notes
--------------

- The daemon listens on a Unix socket without authentication. Limit access
  to the socket path using filesystem permissions and avoid sharing it across
  users.
- The default socket path is in /tmp if XDG_RUNTIME_DIR is unset. Consider
  setting BOOTTY_SOCKET or XDG_RUNTIME_DIR for tighter control.

Protocol
--------

See docs/protocol.md for request/response schemas and streaming screenshots.
