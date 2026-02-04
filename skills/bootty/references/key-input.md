# Key Input Reference

Complete reference for key input with `bootty key` and `bootty type`.

## key vs type

| Command | Purpose | Example |
|---------|---------|---------|
| `bootty type "text"` | Send raw text characters to the PTY | `bootty type "hello world"` |
| `bootty key <key>...` | Send key presses through the terminal key encoder | `bootty key Ctrl+C` |

Use `type` for text content. Use `key` for special keys, modifiers, and navigation.

**Important**: Each argument to `bootty key` is a separate key press:

```bash
bootty key : q ! Enter           # Four key presses: :  q  !  Enter
bootty key Ctrl+Shift+A          # One key press with modifiers
```

## Named Keys

| Key | Aliases | Description |
|-----|---------|-------------|
| `Enter` | `Return` | Enter/Return key |
| `Tab` | | Tab key |
| `Escape` | `Esc` | Escape key |
| `Space` | | Space bar |
| `Backspace` | | Backspace key |
| `Delete` | | Delete key |
| `Insert` | | Insert key |

## Arrow Keys

| Key | Description |
|-----|-------------|
| `Up` | Up arrow |
| `Down` | Down arrow |
| `Left` | Left arrow |
| `Right` | Right arrow |

## Navigation Keys

| Key | Description |
|-----|-------------|
| `Home` | Home key |
| `End` | End key |
| `PageUp` | Page up |
| `PageDown` | Page down |

## Function Keys

`F1` through `F12`.

## Modifier Combinations

Modifiers are joined with `+`. Modifier names are case-insensitive.

| Modifier | Aliases |
|----------|---------|
| `Ctrl` | `Control` |
| `Alt` | `Meta` |
| `Shift` | |

### Ctrl Combinations

| Key | Common Use |
|-----|------------|
| `Ctrl+C` | Interrupt/cancel |
| `Ctrl+D` | EOF/exit |
| `Ctrl+Z` | Suspend process |
| `Ctrl+L` | Clear screen |
| `Ctrl+A` | Beginning of line (bash/emacs) |
| `Ctrl+E` | End of line (bash/emacs) |
| `Ctrl+K` | Kill to end of line |
| `Ctrl+U` | Kill to beginning of line |
| `Ctrl+W` | Kill word backward |
| `Ctrl+R` | Reverse search (bash) |
| `Ctrl+S` | Save (many apps) |

### Alt Combinations

| Key | Common Use |
|-----|------------|
| `Alt+F` | Forward word / File menu |
| `Alt+B` | Backward word |
| `Alt+D` | Delete word forward |
| `Alt+Enter` | App-specific (often submit) |

### Shift Combinations

| Key | Common Use |
|-----|------------|
| `Shift+Tab` | Reverse tab (previous field) |
| `Shift+Up` | Select up |
| `Shift+Down` | Select down |

### Combined Modifiers

```bash
bootty key Ctrl+Shift+A
bootty key Ctrl+Alt+C
```

## Mode-Aware Encoding

Key encoding respects the terminal's active modes automatically:
- Application cursor mode
- Kitty keyboard protocol
- modifyOtherKeys
- Keypad application mode

No configuration needed. The correct escape sequences are generated based on what the running application has requested.

## Common TUI Patterns

### Vim

```bash
bootty key i                     # Insert mode
bootty type "text content"       # Type text (use type, not key)
bootty key Escape                # Normal mode
bootty type ":wq"                # Save and quit (:wq + Enter)
bootty key Enter
bootty type ":q!"                # Force quit (:q! + Enter)
bootty key Enter
bootty key d d                   # Delete line
bootty key g g                   # Go to top
bootty key Shift+G               # Go to bottom
bootty key / pattern Enter       # Search (type / then pattern then Enter)
```

### Nano

```bash
bootty key Ctrl+O Enter          # Save with default filename
bootty key Ctrl+X                # Exit
bootty key Ctrl+K                # Cut line
bootty key Ctrl+U                # Paste
bootty key Ctrl+W                # Search
```

### Htop

```bash
bootty key F1                    # Help
bootty key F2                    # Setup
bootty key F5                    # Tree view
bootty key F9                    # Kill process
bootty key F10                   # Quit
bootty key q                     # Also quit
```

### Dialog/Whiptail

```bash
bootty key Tab                   # Move between buttons
bootty key Enter                 # Activate button
bootty key Space                 # Toggle checkbox
bootty key Escape                # Cancel dialog
bootty key Up                    # Move up in list
bootty key Down                  # Move down in list
```

### Less/More

```bash
bootty key Space                 # Page down
bootty key b                     # Page up
bootty key q                     # Quit
bootty key /                     # Search (then type pattern)
bootty key n                     # Next match
```

### Tmux (default prefix)

```bash
bootty key Ctrl+B                # Prefix key
bootty key c                     # New window (after prefix)
bootty key n                     # Next window (after prefix)
bootty key d                     # Detach (after prefix)
```

### Readline/Bash

```bash
bootty key Ctrl+A                # Beginning of line
bootty key Ctrl+E                # End of line
bootty key Ctrl+U                # Clear line
bootty key Ctrl+R                # Reverse search
bootty key Ctrl+L                # Clear screen
bootty key Up                    # Previous history
bootty key Down                  # Next history
```

## Troubleshooting

### key vs type confusion

```bash
# To type the text "hello":
bootty type "hello"              # Correct
bootty key h e l l o             # Works but verbose

# To press Enter:
bootty key Enter                 # Correct
bootty type "\n"                 # Wrong: sends literal \n characters
```

### Modifier not working

Some TUI apps intercept modifiers before the terminal sees them. Verify with:

```bash
bootty spawn --name test cat
bootty key Ctrl+C                # Should show ^C or exit
bootty kill test
```

### Timing issues

Some TUIs need time to process input. Use `wait` between actions:

```bash
bootty key F9                    # Opens menu
bootty wait "SIGTERM"            # Wait for menu to appear
bootty key Enter                 # Then select
```
