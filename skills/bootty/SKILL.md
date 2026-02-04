---
name: bootty
description: >-
  Automates terminal and TUI applications (vim, htop, lazygit, dialog) through
  managed PTY sessions. Use when the agent needs to interact with terminal apps,
  run commands and verify output, edit files in vim/nano, navigate TUI menus,
  click terminal UI elements, or automate CLI workflows with interactive prompts.
compatibility: Requires bootty in PATH. macOS and Linux.
allowed-tools: Bash(bootty *)
---

# Terminal Automation with bootty

## Quick start

```bash
bootty spawn --name editor vim file.txt
bootty wait "file.txt"
bootty screenshot
bootty key i
bootty type "Hello, World!"
bootty key Escape : w q Enter
bootty kill editor
```

## Core workflow

1. **Spawn**: `bootty spawn <command>` starts the app in a background PTY
2. **Wait**: `bootty wait <pattern>` ensures the app is ready
3. **Screenshot**: `bootty screenshot` captures screen state
4. **Interact**: Use `type` for text, `key` for special keys, `click` for mouse
5. **Re-screenshot**: Verify the result after interaction

## Commands

### Session management

```bash
bootty spawn [options] [shell] [args...]
    --name, -n <name>       Session name (default: auto-generated UUID)
    --cols, -c <cols>       Terminal width (default: 80)
    --rows, -r <rows>       Terminal height (default: 24)
    --cwd, -d <path>        Working directory
    --env <KEY=VALUE>       Set environment variable (repeatable)

bootty kill [--session <id>] [name-or-id]
bootty list
bootty info [--session <id>] [name-or-id]
bootty shutdown                 # Stop daemon and all sessions
```

### Screen capture

```bash
bootty screenshot [--session <id>] [--format <fmt>]
    --format, -f <fmt>      text (default), json, html, vt

bootty wait [--session <id>] [--regex] [--timeout <ms>] [--row <n>] <pattern>
    --regex, -e             Use regex matching
    --timeout, -t <ms>      Timeout in milliseconds (default: 30000)
    --row <n>               Only check specific row (0-indexed)
    # Exit code is non-zero on timeout
```

### Input

```bash
bootty type [--session <id>] [--paste] [--stdin] <text...>
    --paste, -p             Wrap in bracketed paste sequences
    --stdin                 Read text from stdin
    # Multiple arguments joined with spaces

bootty key [--session <id>] <key>...
    # Each argument is a separate key press
    # Modifier+KeyName format: Ctrl+C, Alt+Enter, Shift+Up
    # Named keys: Enter, Escape, Tab, Backspace, Space, Delete,
    #   Insert, Home, End, PageUp, PageDown, Up, Down, Left, Right, F1-F12
    # Single characters: a, Z, 1, ;, /
```

### Mouse

```bash
bootty click [--session <id>] [--button <btn>] [--shift] [--ctrl] [--alt] <row> <col>
    --button, -b <btn>      left (default), right, middle
    # Coordinates are 0-indexed

bootty drag [--session <id>] <start_row> <start_col> <end_row> <end_col>

bootty scroll [--session <id>] <up|down> [amount]
```

### Terminal control

```bash
bootty resize [--session <id>] <cols> <rows>

bootty signal [--session <id>] <signal>
    # Accepts names (TERM, HUP, SIGKILL) or numbers (15, 1, 9)
```

## Global options

| Option | Description |
|--------|-------------|
| `--session, -s <id>` | Target session by name or UUID (default: most recently created) |
| `--json, -j` | Output raw JSON responses |
| `--version, -V` | Print version |

## Environment variables

```bash
BOOTTY_SOCKET="/path/to/sock"    # Custom Unix socket path
XDG_RUNTIME_DIR="/run/user/1000" # Default directory for socket and logs
BOOTTY_LOG_PATH="/path/to/log"   # Custom log file path
```

## Example: Run command and verify output

```bash
bootty spawn --name sh bash
bootty wait '\$'
bootty type "echo hello world"
bootty key Enter
bootty wait "hello world"
bootty screenshot
bootty kill sh
```

## Example: Edit file with vim

```bash
bootty spawn --name editor vim /tmp/hello.txt
bootty wait "hello.txt"
bootty key i
bootty type "Hello from bootty!"
bootty key Escape
bootty key : w q Enter
bootty wait '\$' --timeout 5000 || bootty kill editor
```

## Example: Navigate a TUI menu

```bash
bootty spawn --name app my-tui-app
bootty wait "Main Menu"
bootty key Down Down Enter
bootty wait "Settings"
bootty screenshot --format json
bootty key Escape
bootty kill app
```

## Example: Multi-session orchestration

```bash
bootty spawn --name monitor htop
bootty spawn --name editor vim main.py

bootty wait -s monitor "CPU"
bootty wait -s editor "main.py"

bootty screenshot -s monitor
bootty key -s editor i
bootty type -s editor "print('hello')"
bootty key -s editor Escape : w q Enter

bootty kill monitor
bootty kill editor
```

## Common patterns

### Wait then act (recommended)

```bash
bootty spawn --name app my-app
bootty wait "Ready"              # Ensure app is ready before interacting
bootty key Enter
```

### Retry on timeout

```bash
bootty wait "Ready" --timeout 5000 || {
  bootty screenshot --format text  # Check what is on screen
  # Adjust approach based on actual state
}
```

### Check output with regex

```bash
bootty wait --regex "Error:.*" --timeout 3000
# Exit code 0 if found, non-zero if timeout
```

### Check specific row

```bash
bootty wait --row 0 "user@host"  # Only check the first row
```

### JSON screenshot for structured parsing

```bash
bootty screenshot --format json
# Returns: cols, rows, cursor position, text content, terminal modes
```

### Bracketed paste for multi-line input

```bash
bootty type --paste "line one
line two
line three"
```

## Deep-dive documentation

For detailed patterns and edge cases, see:

| Reference | Description |
|-----------|-------------|
| [references/key-input.md](references/key-input.md) | Complete key combinations, modifier syntax, TUI-specific patterns |
| [references/screenshot-formats.md](references/screenshot-formats.md) | Format details, JSON schema, when to use each format |
| [references/session-management.md](references/session-management.md) | Session lifecycle, naming rules, multi-session patterns, daemon behavior |

## Ready-to-use templates

Executable workflow scripts:

| Template | Description |
|----------|-------------|
| [templates/vim-workflow.sh](templates/vim-workflow.sh) | Edit file with vim, save, exit |
| [templates/command-and-verify.sh](templates/command-and-verify.sh) | Run command, wait for output, verify |
| [templates/multi-session.sh](templates/multi-session.sh) | Parallel TUI orchestration |

Usage:

```bash
./templates/vim-workflow.sh /tmp/myfile.txt "File content here"
./templates/command-and-verify.sh "ls -la" "total"
./templates/multi-session.sh
```
