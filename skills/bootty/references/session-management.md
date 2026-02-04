# Session Management

bootty manages multiple isolated terminal sessions, each running its own application with independent state.

## Session Basics

Each session has:
- **PTY**: Pseudo-terminal for the application
- **Screen buffer**: Virtual terminal emulator state (via ghostty-vt)
- **Child process**: The running application

Maximum 100 concurrent sessions.

## Creating Sessions

### Named Sessions

```bash
bootty spawn --name editor vim file.txt
bootty spawn --name monitor htop
bootty spawn --name shell bash
```

### Auto-Named Sessions

Without `--name`, a UUID is generated:

```bash
bootty spawn htop
# Creates session with UUID like 42ac2fff-33a6-1842-d9e9-c40d6b02044b
```

### Session Naming Rules

Names must match `[a-zA-Z0-9_-]{1,64}`:
- Alphanumeric characters, hyphens, underscores
- 1 to 64 characters
- Names must be unique

### Spawn Options

```bash
bootty spawn --name dev --cols 120 --rows 40 bash
bootty spawn --cwd /path/to/project bash
bootty spawn --env EDITOR=vim --env LANG=en_US.UTF-8 bash
bootty spawn --name build /bin/sh -c "make && ./run"
```

If no shell is given, the default login shell is used.

## Targeting Sessions

Use `--session` or `-s` to target a specific session:

```bash
bootty screenshot -s editor
bootty key -s editor Ctrl+S
bootty kill -s monitor
bootty info -s shell
```

Without `-s`, commands target the **most recently created** session.

Session can be targeted by name or UUID:

```bash
bootty kill editor
bootty kill 42ac2fff-33a6-1842-d9e9-c40d6b02044b
bootty kill --session editor
```

`kill` and `info` also accept the session as a positional argument.

## Session Lifecycle

### Spawn

1. Daemon creates PTY
2. Forks child process with the command
3. Initializes virtual terminal emulator (default: 80x24)
4. Background reader thread begins polling PTY output
5. Returns session ID

### Active Use

While a session is active:
- Screen buffer updates as the process writes output
- Cursor position is tracked
- Terminal modes are tracked (application cursor, bracketed paste, etc.)
- Terminal can be resized with `resize`

### Process Exit

When the child process exits:
- Session records the exit code
- `info` reports `alive: false` and the exit code

### Manual Kill

```bash
bootty kill editor
```

Terminates the child process and removes the session.

## Listing and Inspecting

```bash
bootty list                      # List all active sessions
bootty info editor               # Detailed info about a session
```

`info` returns: session ID, name, PID, alive status, cursor position, terminal dimensions, exit code (if exited).

## Daemon Lifecycle

### Auto-Start

The daemon starts automatically on the first CLI command:

```bash
bootty spawn vim                 # Starts daemon if not running
```

### Auto-Stop

After 5 minutes with no active sessions, the daemon shuts down automatically.

### Manual Shutdown

```bash
bootty shutdown                  # Stop daemon and close all sessions
```

### Socket Location

The daemon listens on a Unix socket at (in priority order):
1. `$BOOTTY_SOCKET` (if set)
2. `$XDG_RUNTIME_DIR/bootty.sock`
3. `/tmp/bootty.sock`

## Multi-Session Patterns

### Parallel Monitoring

```bash
bootty spawn --name cpu htop
bootty spawn --name logs bash -c "tail -f /var/log/syslog"

bootty screenshot -s cpu
bootty screenshot -s logs

bootty kill cpu
bootty kill logs
```

### Editor + Runner

```bash
bootty spawn --name editor vim main.py
bootty spawn --name runner bash

# Edit file
bootty key -s editor i
bootty type -s editor "print('hello')"
bootty key -s editor Escape
bootty type -s editor ":wq"
bootty key -s editor Enter

# Run it
bootty type -s runner "python main.py"
bootty key -s runner Enter
bootty wait -s runner "hello"
bootty screenshot -s runner

bootty kill editor
bootty kill runner
```

### Pipeline Workflow

```bash
bootty spawn --name worker bash

bootty type -s worker "curl -s https://api.example.com > data.json"
bootty key -s worker Enter
bootty wait -s worker --regex '[$#]'

bootty type -s worker "jq '.items[]' data.json"
bootty key -s worker Enter
bootty wait -s worker --regex '[$#]'

bootty screenshot -s worker
bootty kill worker
```

## Session Isolation

Sessions are fully isolated:
- Separate PTY file descriptors
- Independent screen buffers and cursor positions
- Independent terminal mode state
- No shared state between sessions

Killing session A does not affect session B.

## Error Handling

### Session Not Found

If a targeted session does not exist, bootty returns a non-zero exit code with an error message. Use `bootty list` to see available sessions.

### Spawn Failures

If the command cannot be found or the process fails to start, `spawn` returns a non-zero exit code. Check that the command exists and is in PATH.

## Best Practices

1. **Always name sessions**: `--name editor` is clearer than relying on UUIDs
2. **Use wait after spawn**: Ensure the app is ready before interacting
3. **Clean up when done**: Kill sessions that are no longer needed
4. **Check session state**: Use `info` or `list` to verify sessions exist before targeting them
