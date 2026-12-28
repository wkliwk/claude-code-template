#!/usr/bin/env bash
# Plain-bash tests for hooks/verify-done-gate.sh. Uses a stub `gh` on PATH;
# never touches the real GitHub API.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="$HERE/../verify-done-gate.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Stub gh. Behaviour controlled by env: STUB_USER, STUB_AUTH_FAIL,
# STUB_COMMENTS (file with JSON array), STUB_REPO, STUB_LOG.
echo "gh $*" >> "${STUB_LOG:-/dev/null}"
case "$1 $2" in
  "api user")
    [ -n "${STUB_AUTH_FAIL:-}" ] && { echo "gh: not logged in" >&2; exit 4; }
    echo "${STUB_USER:-me}" ;;
  "repo view") echo "${STUB_REPO:-acme/widgets}" ;;
  "api repos/"*)
    [ -n "${STUB_AUTH_FAIL:-}" ] && exit 4
    cat "${STUB_COMMENTS:-/dev/null}" ;;
  *) echo "stub: unexpected: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$WORK/bin/gh"

PASS=0; FAIL=0
export STUB_LOG="$WORK/gh.log"
export VERIFY_DONE_LOG="$WORK/gate.log"

# run_gate <json> -> sets RC and ERR
run_gate() {
  ERR="$(printf '%s' "$1" | PATH="$WORK/bin:$PATH" bash "$GATE" 2>&1 >/dev/null)"
  RC=$?
}
check() { # name expected_rc [stderr substring]
  local name="$1" want="$2" sub="${3:-}"
  if [ "$RC" -eq "$want" ] && { [ -z "$sub" ] || [[ "$ERR" == *"$sub"* ]]; }; then
    PASS=$((PASS+1)); echo "ok   - $name"
  else
    FAIL=$((FAIL+1)); echo "FAIL - $name (rc=$RC want=$want sub='$sub')"; echo "       stderr: $ERR"
  fi
}
comments() { printf '%s' "$1" > "$WORK/comments.json"; export STUB_COMMENTS="$WORK/comments.json"; }
reset() { unset STUB_AUTH_FAIL VERIFY_DONE_STRICT VERIFY_DONE_SKIP; export STUB_USER=me; : > "$STUB_LOG"; : > "$VERIFY_DONE_LOG"; }

mcp() { printf '{"tool_name":"mcp__github__update_issue","tool_input":%s}' "$1"; }
bash_cmd() { jq -cn --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}'; }

GOOD='[{"user":{"login":"me"},"body":"## Verify Done\n- tests pass"}]'
OTHER='[{"user":{"login":"someone-else"},"body":"## Verify Done\nlgtm"}]'
NONE='[{"user":{"login":"me"},"body":"just a note"}]'
MIDDLE='[{"user":{"login":"me"},"body":"see ## Verify Done later"}]'

CLOSE_MCP='{"owner":"acme","repo":"widgets","issue_number":7,"state":"closed"}'

# 1 no comment (MCP)
reset; comments "$NONE"; run_gate "$(mcp "$CLOSE_MCP")"
check "MCP close, no proof comment -> blocked, names what is missing" 2 "## Verify Done"

# 2 valid comment (MCP)
reset; comments "$GOOD"; run_gate "$(mcp "$CLOSE_MCP")"
check "MCP close, valid proof comment -> allowed" 0

# 3 comment by another author
reset; comments "$OTHER"; run_gate "$(mcp "$CLOSE_MCP")"
check "MCP close, comment by another author -> blocked" 2 "authenticated GitHub user"

# 3b marker not at start of body
reset; comments "$MIDDLE"; run_gate "$(mcp "$CLOSE_MCP")"
check "marker not at start of comment -> blocked" 2

# 4 touch flag file no longer enough
reset; comments "$NONE"; touch /tmp/verify-done-7
run_gate "$(mcp "$CLOSE_MCP")"; rm -f /tmp/verify-done-7
check "flag file alone does not allow close" 2

# 5 gh CLI path
reset; comments "$NONE"; run_gate "$(bash_cmd 'gh issue close 7 --repo acme/widgets')"
check "gh issue close N --repo, no proof -> blocked" 2 "#7"
reset; comments "$GOOD"; run_gate "$(bash_cmd 'gh issue close 7 -R acme/widgets')"
check "gh issue close N -R, proof -> allowed" 0
reset; comments "$NONE"; run_gate "$(bash_cmd 'gh issue close 7')"
check "gh issue close N resolves repo via gh repo view" 2
grep -q 'repo view' "$STUB_LOG" && { PASS=$((PASS+1)); echo "ok   - repo resolved with gh repo view"; } || { FAIL=$((FAIL+1)); echo "FAIL - repo view not called"; }

# 5b gh api PATCH path
reset; comments "$NONE"; run_gate "$(bash_cmd 'gh api -X PATCH repos/acme/widgets/issues/7 -f state=closed')"
check "gh api -X PATCH ... state=closed, no proof -> blocked" 2
reset; comments "$GOOD"; run_gate "$(bash_cmd 'gh api --method PATCH repos/acme/widgets/issues/7 -f state=closed')"
check "gh api --method PATCH ... state=closed, proof -> allowed" 0

# 6 unauthenticated
reset; export STUB_AUTH_FAIL=1; run_gate "$(mcp "$CLOSE_MCP")"
check "gh unauthenticated, non-strict -> warn and allow" 0 "WARNING"
reset; export STUB_AUTH_FAIL=1 VERIFY_DONE_STRICT=1; run_gate "$(mcp "$CLOSE_MCP")"
check "gh unauthenticated, VERIFY_DONE_STRICT=1 -> blocked" 2

# 7 non-close commands untouched
reset; run_gate "$(bash_cmd 'gh issue list')"
check "gh issue list untouched" 0
run_gate "$(bash_cmd 'git status')"
check "git status untouched" 0
run_gate "$(bash_cmd 'gh issue comment 7 --body "closed soon"')"
check "gh issue comment untouched" 0
run_gate '{"tool_name":"Read","tool_input":{"file_path":"x"}}'
check "unrelated tool untouched" 0
[ ! -s "$STUB_LOG" ] && { PASS=$((PASS+1)); echo "ok   - gh never called for non-close commands"; } || { FAIL=$((FAIL+1)); echo "FAIL - gh called for non-close"; }

# 8 reopen / title edit allowed
reset; comments "$NONE"
run_gate "$(mcp '{"owner":"acme","repo":"widgets","issue_number":7,"state":"open"}')"
check "MCP reopen allowed" 0
run_gate "$(mcp '{"owner":"acme","repo":"widgets","issue_number":7,"title":"new title"}')"
check "MCP title edit allowed" 0
run_gate "$(bash_cmd 'gh issue reopen 7')"
check "gh issue reopen allowed" 0
run_gate "$(bash_cmd 'gh api -X PATCH repos/acme/widgets/issues/7 -f title=x')"
check "gh api PATCH title edit allowed" 0
run_gate "$(bash_cmd 'gh api -X PATCH repos/acme/widgets/issues/7 -f state=open')"
check "gh api PATCH reopen allowed" 0

# 9 documented bypass is logged
reset; comments "$NONE"; export VERIFY_DONE_SKIP=7
run_gate "$(mcp "$CLOSE_MCP")"
check "VERIFY_DONE_SKIP=N allows close" 0 "SKIP"
grep -q 'skip issue=7' "$VERIFY_DONE_LOG" && { PASS=$((PASS+1)); echo "ok   - bypass written to log file"; } || { FAIL=$((FAIL+1)); echo "FAIL - bypass not logged"; }
reset; comments "$NONE"; export VERIFY_DONE_SKIP=8
run_gate "$(mcp "$CLOSE_MCP")"
check "VERIFY_DONE_SKIP for another issue does not apply" 2

echo; echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
