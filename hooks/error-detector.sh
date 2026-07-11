#!/usr/bin/env bash
# error-detector.sh — PostToolUse / PostToolUseFailure hook
# Detects Bash errors and injects additionalContext for the AI.
# IMPORTANT: All output goes to stdout only (stderr = hook error in Claude Code).

set -uo pipefail

# Read stdin JSON (redirect stderr to /dev/null globally to prevent hook errors)
INPUT=$(cat) || exit 0

# Extract a top-level field from the input JSON
extract_field() {
  local field="$1"
  if command -v jq >/dev/null 2>&1; then
    echo "$INPUT" | jq -r ".$field // empty" 2>/dev/null || echo ""
  else
    python3 -c "
import sys, json
d = json.loads(sys.stdin.read())
for key in '$field'.split('.'):
    d = d.get(key, '') if isinstance(d, dict) else ''
print(d if isinstance(d, str) else json.dumps(d))
" <<< "$INPUT" 2>/dev/null || echo ""
  fi
}

HOOK_EVENT=$(extract_field "hook_event_name")
TOOL_NAME=$(extract_field "tool_name")

# Only process Bash tool
if [ "$TOOL_NAME" != "Bash" ]; then
  exit 0
fi

# The context message to inject (as plain text)
CONTEXT_MSG="A command error was detected. If this was unexpected or required investigation:
1. Log to .learnings/ERRORS.md with pattern-key for recurrence tracking
2. If similar to an existing entry, update recurrence count instead of creating new
3. Use /self-improving:pattern-scan to check existing patterns"

# JSON-encode a string safely
json_encode() {
  python3 -c "import json,sys; print(json.dumps(sys.stdin.read().strip()))" <<< "$1"
}

emit_context() {
  local event_name="$1"
  local encoded
  encoded=$(json_encode "$CONTEXT_MSG")
  printf '{"hookSpecificOutput":{"hookEventName":"%s","additionalContext":%s}}\n' "$event_name" "$encoded"
}

# --- PostToolUseFailure path: always trigger ---
if [ "$HOOK_EVENT" = "PostToolUseFailure" ]; then
  emit_context "PostToolUseFailure"
  exit 0
fi

# --- PostToolUse path: check for error patterns in tool_response ---
# NOTE: PostToolUse only fires when the Bash tool itself succeeded (real
# command failures go through PostToolUseFailure above). This branch exists
# to catch errors buried in output of a *successful* pipeline (e.g. `cmd |
# tee log`). Because it's a plain substring match, it must not run against
# commands whose entire purpose is to print file/text content (cat, grep,
# find, ...) -- their output is someone else's text, not diagnostic output
# about this command's own execution, and will false-positive on any file
# that happens to mention these phrases (this script's own PATTERNS list
# included).
if [ "$HOOK_EVENT" = "PostToolUse" ]; then
  COMMAND=$(extract_field "tool_input.command")
  # First whitespace-separated token, skipping leading VAR=val assignments.
  LEAD_CMD=$(awk '{for (i=1;i<=NF;i++) if ($i !~ /^[A-Za-z_][A-Za-z0-9_]*=/) {print $i; exit}}' <<< "$COMMAND")
  LEAD_CMD=$(basename "${LEAD_CMD:-}" 2>/dev/null || echo "$LEAD_CMD")
  case "$LEAD_CMD" in
    cat|bat|less|more|head|tail|grep|egrep|fgrep|rg|find|sed|awk|echo|printf|jq|strings|xxd|hexdump)
      exit 0
      ;;
  esac
  # git subcommands that print historical/repo text (commit messages, diffs)
  # rather than diagnostic output about this invocation's own execution.
  # Whole-word match anywhere in the command line rather than positional
  # arg parsing: git accepts value-taking global flags before the
  # subcommand (e.g. `git -C <path> log ...`), which positional parsing
  # would misidentify by picking up the flag's argument as the subcommand.
  if [ "$LEAD_CMD" = "git" ] && echo "$COMMAND" | grep -qE '(^|[[:space:]])(log|show|diff|blame|reflog|cat-file)([[:space:]]|$)'; then
    exit 0
  fi

  # Extract tool_response as string for pattern matching
  RESPONSE=""
  if command -v jq >/dev/null 2>&1; then
    RESPONSE=$(echo "$INPUT" | jq -r 'if .tool_response | type == "string" then .tool_response elif .tool_response then (.tool_response | tostring) else "" end' 2>/dev/null || true)
  else
    RESPONSE=$(python3 -c "
import sys, json
d = json.loads(sys.stdin.read())
r = d.get('tool_response', '')
print(r if isinstance(r, str) else json.dumps(r))
" <<< "$INPUT" 2>/dev/null || true)
  fi

  [ -z "$RESPONSE" ] && exit 0

  # High-precision error patterns (case-insensitive check)
  PATTERNS=(
    "fatal:"
    "Traceback (most recent"
    "command not found"
    "Permission denied"
    "No such file or directory"
    "SyntaxError:"
    "ModuleNotFoundError:"
    "ImportError:"
    "ENOENT:"
    "EACCES:"
  )

  for pattern in "${PATTERNS[@]}"; do
    if echo "$RESPONSE" | grep -qi "$pattern" 2>/dev/null; then
      emit_context "PostToolUse"
      exit 0
    fi
  done
fi
