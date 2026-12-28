#!/usr/bin/env bash
# verify-done-gate.sh -- PreToolUse hook (opt-in, stronger than a flag-file check).
#
# Blocks closing a GitHub issue unless the issue has a real proof comment:
# a comment whose body starts with "## Verify Done", authored by the
# authenticated `gh` user. Checked against GitHub, so `touch /tmp/...` does
# not bypass it.
#
# Close paths covered:
#   - MCP tool mcp__github__update_issue with state "closed"
#   - Bash: gh issue close N [--repo o/r | -R o/r]
#   - Bash: gh api -X PATCH repos/o/r/issues/N -f state=closed
#
# Exit codes: 0 allow, 2 block (message on stderr, shown to Claude).
#
# Env:
#   VERIFY_DONE_STRICT=1   block when gh is unauthenticated / unreachable
#                          (default: warn and allow)
#   VERIFY_DONE_SKIP=N     emergency bypass for issue N (comma list ok); logged
#   VERIFY_DONE_LOG=path   log file (default: ~/.claude/verify-done-gate.log)
#   VERIFY_DONE_MARKER     comment prefix (default: "## Verify Done")

MARKER="${VERIFY_DONE_MARKER:-## Verify Done}"
LOG="${VERIFY_DONE_LOG:-$HOME/.claude/verify-done-gate.log}"

log() { mkdir -p "$(dirname "$LOG")" 2>/dev/null; printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" 2>/dev/null; }

INPUT="$(cat)"
if ! command -v jq >/dev/null 2>&1; then
  echo "verify-done-gate: WARNING jq not found, gate cannot run." >&2
  [ "${VERIFY_DONE_STRICT:-}" = "1" ] && exit 2
  exit 0
fi

TOOL="$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)"
N=""; REPO=""

case "$TOOL" in
  mcp__github__update_issue)
    [ "$(printf '%s' "$INPUT" | jq -r '.tool_input.state // empty')" = "closed" ] || exit 0
    N="$(printf '%s' "$INPUT" | jq -r '.tool_input.issue_number // empty')"
    O="$(printf '%s' "$INPUT" | jq -r '.tool_input.owner // empty')"
    R="$(printf '%s' "$INPUT" | jq -r '.tool_input.repo // empty')"
    [ -n "$O" ] && [ -n "$R" ] && REPO="$O/$R"
    ;;
  Bash)
    CMD="$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty')"
    if [[ "$CMD" =~ gh[[:space:]]+issue[[:space:]]+close[[:space:]]+\#?([0-9]+) ]]; then
      N="${BASH_REMATCH[1]}"
      if [[ "$CMD" =~ (--repo|-R)[[:space:]=]+([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+) ]]; then
        REPO="${BASH_REMATCH[2]}"
      fi
    elif [[ "$CMD" =~ gh[[:space:]]+api[[:space:]] ]] \
      && [[ "$CMD" =~ (-X|--method)[[:space:]=]*PATCH|-XPATCH ]] \
      && [[ "$CMD" =~ state=closed|\"state\"[[:space:]]*:[[:space:]]*\"closed\" ]] \
      && [[ "$CMD" =~ repos/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/issues/([0-9]+) ]]; then
      REPO="${BASH_REMATCH[1]}"; N="${BASH_REMATCH[2]}"
    else
      exit 0
    fi
    ;;
  *) exit 0 ;;
esac

if [ -z "$N" ]; then
  echo "verify-done-gate: BLOCKED. Close requested but the issue number could not be determined." >&2
  exit 2
fi

# Documented emergency bypass, always logged.
if [ -n "${VERIFY_DONE_SKIP:-}" ]; then
  IFS=',' read -r -a SKIPS <<< "$VERIFY_DONE_SKIP"
  for s in "${SKIPS[@]}"; do
    if [ "$s" = "$N" ]; then
      log "skip issue=$N repo=${REPO:-unknown} (VERIFY_DONE_SKIP)"
      echo "verify-done-gate: SKIP in effect for #$N (logged to $LOG)." >&2
      exit 0
    fi
  done
fi

[ -z "$REPO" ] && REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null)"

degrade() { # reason
  if [ "${VERIFY_DONE_STRICT:-}" = "1" ]; then
    echo "verify-done-gate: BLOCKED (strict). $1" >&2
    exit 2
  fi
  echo "verify-done-gate: WARNING $1 Allowing close of #$N (set VERIFY_DONE_STRICT=1 to block)." >&2
  log "warn issue=$N reason=$1"
  exit 0
}

[ -z "$REPO" ] && degrade "Could not resolve the repository."
ME="$(gh api user --jq .login 2>/dev/null)"
[ -z "$ME" ] && degrade "gh is not authenticated."
COMMENTS="$(gh api "repos/$REPO/issues/$N/comments" --paginate 2>/dev/null)" \
  || degrade "Could not read comments for $REPO#$N."

FOUND="$(printf '%s' "$COMMENTS" | jq -s --arg me "$ME" --arg m "$MARKER" \
  '[.[] | (if type=="array" then .[] else . end)
    | select(.user.login == $me and ((.body // "") | startswith($m)))] | length' 2>/dev/null)"

if [ "${FOUND:-0}" -ge 1 ]; then
  exit 0
fi

cat >&2 <<MSG
verify-done-gate: BLOCKED. Cannot close #$N in $REPO.
Missing: a comment on the issue whose body starts with "$MARKER", posted by the
authenticated GitHub user ($ME). A flag file does not count.
Do this first:
  1. Run your verify-done checks (typecheck, tests, UAT, diff review).
  2. Post the results: gh issue comment $N --repo $REPO --body "$MARKER ..."
  3. Retry the close.
MSG
exit 2
