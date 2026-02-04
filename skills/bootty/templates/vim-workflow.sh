#!/bin/bash
# Template: Edit a file with vim
# Creates/edits a file, writes content, saves and exits.
#
# Usage: ./vim-workflow.sh <filepath> [content]
# Example: ./vim-workflow.sh /tmp/hello.txt "Hello, World!"

set -euo pipefail

FILE_PATH="${1:?Usage: $0 <filepath> [content]}"
CONTENT="${2:-}"
SESSION_NAME="vim-editor"
TEMP_DIR="$(mktemp -d)"

cleanup() {
	rm -rf "$TEMP_DIR"
}

trap cleanup EXIT

echo "Editing: $FILE_PATH"

bootty kill "$SESSION_NAME" >/dev/null 2>&1 || true

if [ -n "$CONTENT" ]; then
	if [ -f "$FILE_PATH" ]; then
		cp "$FILE_PATH" "$TEMP_DIR/original"
	fi
	: >"$FILE_PATH"
fi

# 1. Spawn vim with the file
bootty spawn --name "$SESSION_NAME" vim "$FILE_PATH"

# 2. Wait for vim to be ready (shows filename or new file indicator)
FILENAME=$(basename "$FILE_PATH")
bootty wait -s "$SESSION_NAME" "$FILENAME" --timeout 10000 ||
	bootty wait -s "$SESSION_NAME" "VIM" --timeout 5000

echo "Vim ready"

# 3. If content provided, enter insert mode and type it
if [ -n "$CONTENT" ]; then
	echo "Writing content..."

	bootty key -s "$SESSION_NAME" i
	bootty type -s "$SESSION_NAME" "$CONTENT"
	bootty key -s "$SESSION_NAME" Escape

	echo "Content written"
fi

# 4. Save and quit
echo "Saving and quitting..."
bootty type -s "$SESSION_NAME" ":wq"
bootty key -s "$SESSION_NAME" Enter

# 5. Wait for vim to exit, then clean up
sleep 0.5
if bootty list 2>/dev/null | grep -q "$SESSION_NAME"; then
	echo "Warning: vim session still active, killing..."
	bootty kill "$SESSION_NAME"
fi

echo "Done. File saved: $FILE_PATH"

# 6. Verify content
if [ -f "$FILE_PATH" ]; then
	echo "--- File contents ---"
	cat "$FILE_PATH"
	echo "--- End ---"
fi
