#!/bin/bash
# Template: Run a command and verify output
# Spawns a shell, runs a command, waits for expected output, captures result.
#
# Usage: ./command-and-verify.sh <command> <expected_pattern>
# Example: ./command-and-verify.sh "echo hello" "hello"
# Example: ./command-and-verify.sh "ls -la" "total"

set -euo pipefail

COMMAND="${1:?Usage: $0 <command> <expected_pattern>}"
PATTERN="${2:?Usage: $0 <command> <expected_pattern>}"
SESSION_NAME="cmd-verify"
TIMEOUT="${3:-10000}"

bootty kill "$SESSION_NAME" >/dev/null 2>&1 || true

echo "Command: $COMMAND"
echo "Expected: $PATTERN"

# 1. Spawn a shell
bootty spawn --name "$SESSION_NAME" bash

# 2. Wait for shell prompt
bootty wait -s "$SESSION_NAME" --regex '[$#]' --timeout 5000

# 3. Run the command
bootty type -s "$SESSION_NAME" "$COMMAND"
bootty key -s "$SESSION_NAME" Enter

# 4. Wait for expected output
if bootty wait -s "$SESSION_NAME" "$PATTERN" --timeout "$TIMEOUT"; then
	echo "PASS: Found expected pattern"
	bootty screenshot -s "$SESSION_NAME"
	EXIT_CODE=0
else
	echo "FAIL: Pattern not found within timeout"
	echo "--- Actual screen ---"
	bootty screenshot -s "$SESSION_NAME"
	echo "--- End ---"
	EXIT_CODE=1
fi

# 5. Clean up
bootty kill "$SESSION_NAME"

exit $EXIT_CODE
