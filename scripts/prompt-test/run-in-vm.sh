#!/bin/sh
# Runs inside the test VM. Reads the Claude token from the first line of stdin
# so it never appears in a command line, a file or a log.
#
#   run-in-vm.sh <model or "default"> <scenario>...
set -u
IFS= read -r CLAUDE_CODE_OAUTH_TOKEN
export CLAUDE_CODE_OAUTH_TOKEN DISABLE_AUTOUPDATER=1
# The fixture refuses to run without this, because seeding wipes calendars.
export EK_PROMPT_TEST_VM=1
model="$1"; shift

ek=/Users/admin/ek
mkdir -p "$ek/work"
cat > "$ek/work/mcp.json" <<EOF
{"mcpServers": {"calendar": {"command": "$ek/EventKit MCP", "args": []}}}
EOF

failed=""
for s in "$@"; do
    echo
    echo "== $s"
    prompt=$("$ek/fixture" seed "$s") || { echo "  ABORT  seeding failed: $prompt"; failed="$failed $s"; continue; }
    set -- --mcp-config mcp.json --strict-mcp-config --tools "" --allowedTools mcp__calendar \
           --max-turns 15 --output-format stream-json --verbose
    [ "$model" = default ] || set -- "$@" --model "$model"
    (cd "$ek/work" && "$ek/claude" -p "$prompt" "$@" >"$s.jsonl" 2>"$s.err" </dev/null)
    "$ek/fixture" check "$s" "$ek/work/$s.jsonl" || { failed="$failed $s"; [ -s "$ek/work/$s.err" ] && sed 's/^/  stderr: /' "$ek/work/$s.err" | head -5; }
done

echo
if [ -z "$failed" ]; then echo "ALL SCENARIOS PASSED"; exit 0; fi
echo "FAILED:$failed"
exit 1
