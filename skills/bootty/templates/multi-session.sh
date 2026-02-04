#!/bin/bash
# Template: Multi-session orchestration
# Run multiple TUI apps in parallel and interact with each.
#
# Usage: ./multi-session.sh
# Demonstrates parallel session management with bootty.

set -euo pipefail

echo "=== Multi-Session Orchestration Demo ==="

SESSION_SHELL="worker-shell"
SESSION_MONITOR="system-monitor"
SESSION_EDITOR="file-editor"

bootty kill "$SESSION_SHELL" >/dev/null 2>&1 || true
bootty kill "$SESSION_MONITOR" >/dev/null 2>&1 || true
bootty kill "$SESSION_EDITOR" >/dev/null 2>&1 || true

cleanup() {
	echo ""
	echo "Cleaning up sessions..."
	bootty kill "$SESSION_SHELL" >/dev/null 2>&1 || true
	bootty kill "$SESSION_MONITOR" >/dev/null 2>&1 || true
	bootty kill "$SESSION_EDITOR" >/dev/null 2>&1 || true
	echo "Done."
}

trap cleanup EXIT

# --- 1. Start all sessions ---
echo ""
echo "1. Starting sessions..."

bootty spawn --name "$SESSION_SHELL" bash
echo "   Started: $SESSION_SHELL (bash)"

MONITOR_MODE="top"
bootty spawn --name "$SESSION_MONITOR" top
if ! bootty info -s "$SESSION_MONITOR" >/dev/null 2>&1; then
	MONITOR_MODE="clock"
	bootty spawn --name "$SESSION_MONITOR" bash -c "while true; do date; sleep 1; done"
fi
if [ "$MONITOR_MODE" = "top" ]; then
	echo "   Started: $SESSION_MONITOR (top)"
else
	echo "   Started: $SESSION_MONITOR (clock loop)"
fi

TEMP_FILE="/tmp/bootty-demo-$$.txt"
bootty spawn --name "$SESSION_EDITOR" vi "$TEMP_FILE"
echo "   Started: $SESSION_EDITOR (vi)"

# Wait for all to be ready
bootty wait -s "$SESSION_SHELL" --regex '[$#]' --timeout 5000 || true
if bootty info -s "$SESSION_MONITOR" >/dev/null 2>&1; then
	if [ "$MONITOR_MODE" = "top" ]; then
		bootty wait -s "$SESSION_MONITOR" "load" --timeout 5000 ||
			bootty wait -s "$SESSION_MONITOR" "CPU" --timeout 5000 || true
	else
		bootty wait -s "$SESSION_MONITOR" ":" --timeout 5000 || true
	fi
else
	echo "   Monitor session not available"
fi
bootty wait -s "$SESSION_EDITOR" "~" --timeout 5000 || true

echo "   All sessions ready"

# --- 2. List active sessions ---
echo ""
echo "2. Active sessions:"
bootty list

# --- 3. Interact with shell ---
echo ""
echo "3. Running command in shell session..."

bootty type -s "$SESSION_SHELL" 'echo "Hello from bootty multi-session demo"'
bootty key -s "$SESSION_SHELL" Enter
bootty wait -s "$SESSION_SHELL" "Hello from bootty" --timeout 5000

echo "   Shell output:"
bootty screenshot -s "$SESSION_SHELL"

# --- 4. Check monitor ---
echo ""
echo "4. Checking system monitor..."
if bootty info -s "$SESSION_MONITOR" >/dev/null 2>&1; then
	bootty screenshot -s "$SESSION_MONITOR"
else
	echo "   Monitor session not available"
fi

# --- 5. Write to editor ---
echo ""
echo "5. Writing to editor..."

bootty key -s "$SESSION_EDITOR" i
bootty type -s "$SESSION_EDITOR" "# Multi-session demo"
bootty key -s "$SESSION_EDITOR" Enter
bootty type -s "$SESSION_EDITOR" "This file was created by bootty"
bootty key -s "$SESSION_EDITOR" Escape

# Save (but don't quit yet)
bootty type -s "$SESSION_EDITOR" ":w"
bootty key -s "$SESSION_EDITOR" Enter

echo "   Content written to $TEMP_FILE"

# --- 6. Verify from shell ---
echo ""
echo "6. Verifying file from shell..."

bootty type -s "$SESSION_SHELL" "cat $TEMP_FILE"
bootty key -s "$SESSION_SHELL" Enter
bootty wait -s "$SESSION_SHELL" "Multi-session" --timeout 5000
bootty screenshot -s "$SESSION_SHELL"

# --- 7. Close editor ---
echo ""
echo "7. Closing editor..."
bootty type -s "$SESSION_EDITOR" ":q"
bootty key -s "$SESSION_EDITOR" Enter

# --- 8. Stop monitor ---
echo ""
echo "8. Stopping monitor..."
if bootty info -s "$SESSION_MONITOR" >/dev/null 2>&1; then
	bootty key -s "$SESSION_MONITOR" q
else
	echo "   Monitor session not available"
fi

# --- Summary ---
echo ""
echo "=== Demo Complete ==="
echo "Demonstrated:"
echo "  - Starting multiple named sessions"
echo "  - Interacting with each independently"
echo "  - Running commands in a shell session"
echo "  - Monitoring output in a second session"
echo "  - Editing files with vi"
echo "  - Verifying output across sessions"

# Cleanup handled by trap
