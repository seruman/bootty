# Screenshot Formats

Complete reference for `bootty screenshot` output formats.

## Usage

```bash
bootty screenshot                      # Default: text format
bootty screenshot --format text        # Plain text
bootty screenshot --format json        # Structured JSON
bootty screenshot --format vt          # ANSI escape sequences
bootty screenshot --format html        # HTML markup
```

## When to Use Each Format

| Format | Use Case |
|--------|----------|
| `text` | Quick screen check, grep for content, simple verification |
| `json` | Structured parsing, cursor position, terminal mode inspection |
| `vt` | Preserving colors and styles, piping to another terminal |
| `html` | Rendering in a browser, visual documentation |

## Format Details

### text (default)

Plain text, one row per line. No color or style information.

```
user@host:~$ ls
file1.txt  file2.txt  dir/
user@host:~$
```

Best for: checking if specific text is on screen, simple output verification.

### json

Structured JSON with screen content and terminal metadata.

```json
{
  "cols": 80,
  "rows": 24,
  "cursor": { "row": 2, "col": 13, "visible": true },
  "text": "user@host:~$ ls\nfile1.txt  file2.txt  dir/\nuser@host:~$ ",
  "app_cursor_mode": false,
  "bracketed_paste": false
}
```

| Field | Type | Description |
|-------|------|-------------|
| `cols` | number | Terminal width in columns |
| `rows` | number | Terminal height in rows |
| `cursor.row` | number | Cursor row (0-indexed) |
| `cursor.col` | number | Cursor column (0-indexed) |
| `cursor.visible` | boolean | Whether cursor is visible |
| `text` | string | Screen content as text with newlines |
| `app_cursor_mode` | boolean | Whether application cursor mode is active |
| `bracketed_paste` | boolean | Whether bracketed paste mode is active |

Best for: agents that need cursor position, terminal dimensions, or mode state.

### vt

ANSI/VT escape sequences preserving colors and styles. Each row ends with a reset (`\x1b[0m`).

```
\x1b[32muser@host\x1b[0m:\x1b[34m~\x1b[0m$ ls
file1.txt  file2.txt  \x1b[34mdir/\x1b[0m
\x1b[32muser@host\x1b[0m:\x1b[34m~\x1b[0m$
```

Best for: preserving terminal colors when forwarding output, debugging color issues.

### html

HTML markup with inline styles for colors and formatting.

Best for: rendering terminal output in a browser or embedding in documents.

## Using --json for Structured Parsing

The JSON format is most useful for agents that need to make decisions based on terminal state:

```bash
# Check cursor position
bootty screenshot --format json | jq '.cursor'

# Get terminal dimensions
bootty screenshot --format json | jq '{cols, rows}'

# Extract just the text content
bootty screenshot --format json | jq -r '.text'

# Check if application cursor mode is active
bootty screenshot --format json | jq '.app_cursor_mode'
```

## Global --json Flag vs --format json

These are different:

```bash
bootty screenshot --format json    # Screenshot content as structured JSON
bootty --json screenshot           # Raw protocol response as JSON
```

Use `--format json` for structured screen content. Use `--json` for debugging the protocol response.

## Streaming

Large screenshots may be streamed by the daemon as multiple response chunks. The CLI reassembles them transparently. No special handling is needed.
