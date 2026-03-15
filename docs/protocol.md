Bootty Protocol
===============

Bootty uses newline-delimited JSON over a Unix socket. Each request is a
single JSON object on one line. Each response is a single JSON object on one
line. Screenshots may be streamed as multiple response lines.

Requests
--------

Each request has an id and a command:

```
{ "id": "abc123", "command": { "spawn": { "cols": 80, "rows": 24 } } }
```

Command payloads (fields omitted are optional). Unknown request fields are rejected so clients get an explicit error instead of a silently ignored typo:

- spawn: { shell, args, cols, rows, cwd, name, env }
- send: { session, text, keys, mouse }
- screenshot: { session, format }
- resize: { session, cols, rows }
- wait: { session, pattern, regex, timeout_ms, row }
- scroll: { session, direction, amount }
- kill: { session }
- info: { session }
- signal: { session, signal }
- list: {}
- shutdown: {}

Session selection
-----------------

If `session` is omitted, the daemon uses the last active session, otherwise a
session named `default`, otherwise the first active session.

Key format
----------

The `keys` array in a send command is a list of key event objects:

```
{ "keys": [ { "key": ":" } ] }
{ "keys": [ { "key": "c", "ctrlKey": true } ] }
{ "keys": [ { "key": "", "code": "Enter" } ] }
{ "keys": [ { "key": "", "code": "ArrowUp", "shiftKey": true } ] }
```

Fields:

- key: UTF-8 text produced by the key (optional; use empty string for non-text keys)
- code: optional W3C physical key code (e.g. Enter, ArrowUp, KeyA, Digit1, Semicolon)
- shiftKey, ctrlKey, altKey, metaKey: optional modifiers (default false)

For printable characters, set `key` to the character and omit `code`. For
non-text keys, set `code` and use an empty `key` string. A key event must
include at least one of `key` or `code`.

Key encoding uses ghostty-vt internally and automatically respects
the terminal's active modes (application cursor, kitty keyboard
protocol, modifyOtherKeys, keypad application mode).

Mouse format
------------

The `mouse` field in `send` commands is a JSON object:

```
{ "button": "left", "row": 10, "col": 20, "end_row": 12, "end_col": 40, "modifiers": { "shift": true } }
```

- button: left, right, middle, scroll_up, scroll_down
- row/col: 0-indexed position for the press
- end_row/end_col: optional release position for drag
- modifiers: { shift, ctrl, alt }

Send semantics
--------------

`send` is an ordered, best-effort input operation.

- If a request includes multiple input forms, bootty applies them in the fixed order `text`, then `keys`, then `mouse`.
- Validation errors reject the whole request before bootty writes anything to the PTY.
- `send` is still not atomic overall. If a later PTY write fails, earlier bytes from the same request may already have been delivered.
- Clients that need confirmation should follow a `send` with `wait`, `screenshot`, or `info` rather than assuming that an error means nothing was delivered.

Screenshot formats
------------------

`screenshot.format` accepts: `text`, `vt`, `html`, `json`.

Responses
---------

Each response echoes the request id and includes either a result or error:

```
{ "id": "abc123", "success": true, "result": { "ok": "Resized" } }
{ "id": "abc123", "success": false, "error": { "code": "timeout", "message": "..." } }
```

Result types:

- session_created: { session_id, message, name, shell, cols, rows }
- screenshot: { format, cols, rows, cursor, content }
- screenshot_begin: { format, cols, rows, cursor, total_bytes }
- screenshot_chunk: { index, data }
- screenshot_end: { chunks, total_bytes }
- sessions: [ { id, name, command, created_at, cols, rows, recording, recording_failed } ]
- session_detail: { id, name, command, created_at, cols, rows, pid, alive, cursor, exit_code, recording, recording_failed }
- wait: { found, matched_text, elapsed_ms }
- ok: string

Cursor objects include `{ row, col, visible }` with 0-indexed positions.
For non-regex wait matches, `matched_text` is null.
When recording is enabled, `recording` is true. If the recorder later disables itself after an I/O or allocation failure, `recording_failed` becomes true so clients can detect the degraded session state.

Error codes
-----------

`error.code` values:

- session_not_found
- spawn_failed
- invalid_input
- timeout
- internal
- duplicate_name

Streaming screenshots
---------------------

The daemon may stream a screenshot as multiple responses:

1) screenshot_begin
2) one or more screenshot_chunk responses
3) screenshot_end

Clients should concatenate chunk data in order and reconstruct a single
screenshot payload. Clients must accept either the streamed form or a single
screenshot result.

A screenshot reflects only terminal state that the daemon has already
processed. It does not wait for pending PTY output, and it does not guarantee
that output triggered by an immediately preceding `send` request is already
visible.
