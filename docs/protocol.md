Bootty Protocol
===============

Bootty uses newline-delimited JSON over a Unix socket. Each request is a
single JSON object on one line. Each response is a single JSON object on one
line. Large screenshots may be streamed as multiple response lines.

Requests
--------

Each request has an id and a command:

```
{ "id": "abc123", "command": { "spawn": { "cols": 80, "rows": 24 } } }
```

Command payloads (fields omitted are optional):

- spawn: { shell, args, cols, rows, cwd, name }
- send: { session, text, keys, mouse }
- screenshot: { session, format }
- resize: { session, cols, rows }
- wait: { session, pattern, regex, timeout_ms }
- scroll: { session, direction, amount }
- close: { session }
- list: {}
- shutdown: {}

Key format
----------

The `keys` array in a send command accepts strings in the format
`[Modifier+...]KeyName`. Modifiers and key names are case-sensitive
except for modifier parsing (Ctrl/ctrl both work).

Modifiers (combine with `+`):

- Ctrl (or Control)
- Alt (or Meta)
- Shift

Named keys:

- Enter, Return, Tab, Backspace, Escape (or Esc), Space, Delete, Insert
- Up, Down, Left, Right, Home, End, PageUp, PageDown
- F1 through F12

Single characters are passed directly: `a`, `Z`, `1`, `;`, `/`, etc.

Examples:

```
{ "keys": ["Enter"] }
{ "keys": ["Ctrl+C"] }
{ "keys": ["Ctrl+Shift+A"] }
{ "keys": ["Alt+Enter"] }
{ "keys": ["Shift+Up"] }
{ "keys": ["F5"] }
{ "keys": ["a", "b", "c", "Enter"] }
```

Key encoding uses ghostty-vt internally and automatically respects
the terminal's active modes (application cursor, kitty keyboard
protocol, modifyOtherKeys, keypad application mode).

Responses
---------

Each response echoes the request id and includes either a result or error:

```
{ "id": "abc123", "success": true, "result": { "ok": "Resized" } }
{ "id": "abc123", "success": false, "error": { "code": "timeout", "message": "..." } }
```

Result types:

- session_created: { session_id, message }
- screenshot: { format, cols, rows, cursor, content }
- screenshot_begin: { format, cols, rows, cursor, total_bytes }
- screenshot_chunk: { index, data }
- screenshot_end: { chunks, total_bytes }
- sessions: [ { id, name, command, created_at, cols, rows } ]
- wait: { found, matched_text, elapsed_ms }
- ok: string

Streaming screenshots
---------------------

If a screenshot is large, the daemon may stream it as multiple responses:

1) screenshot_begin
2) one or more screenshot_chunk responses
3) screenshot_end

Clients should concatenate chunk data in order and reconstruct a single
screenshot payload. For small screenshots, the daemon will return a single
screenshot result.
