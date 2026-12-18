#!/bin/bash
# Prompt test: does Claude, given plain requests the way a person would type
# them, use the tools correctly? Runs Claude Code headless inside a disposable
# macOS VM against a seeded calendar, then checks what actually changed in
# EventKit (scripts/prompt-test/Fixture.swift). The VM is deleted afterwards.
#
#   EK_CLAUDE_TOKEN_REF=op://vault/item/field scripts/prompt-test.sh [scenario...]
#
# Options, as environment variables:
#   EK_CLAUDE_TOKEN_REF  1Password reference to a token from `claude setup-token`.
#                        Required. The token goes to the VM on stdin only: never
#                        on a command line, in a file or in the output.
#   EK_MODEL             Model to test with (default: Claude Code's default).
#   EK_MCPB              Package to test (default: dist/eventkit-mcp-<version>.mcpb).
#
# Costs real usage on the token's account (one Claude session per scenario),
# so run it on purpose before a release, not on every change.
#
# Claude Code stands in for Claude Desktop here. The model and the tool
# descriptions are the same; the surrounding app prompt is not. It narrows the
# manual Desktop check, it does not replace it.
#
# Transcripts are saved to dist/prompt-test-<time>/ for reading afterwards.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/vm.sh

all_scenarios=(read move skip add shift all-time cancel clear tz-lunch tz-travel tz-dst)
if [[ $# -gt 0 ]]; then scenarios=("$@"); else scenarios=("${all_scenarios[@]}"); fi

base="${EK_VM_BASE:-tahoe-base}"
stamp=$(date +%Y%m%d-%H%M%S)
vm="ek-prompt-$stamp"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
mcpb="${EK_MCPB:-dist/eventkit-mcp-$version.mcpb}"
model="${EK_MODEL:-default}"
results="dist/prompt-test-$stamp"

vm_require
[[ -f "$mcpb" ]] || { echo "no package at $mcpb: run scripts/package-mcpb.sh first" >&2; exit 2; }
[[ -n "${EK_CLAUDE_TOKEN_REF:-}" ]] || { echo "set EK_CLAUDE_TOKEN_REF (see the header of this script)" >&2; exit 2; }
claude_bin=$(readlink -f "$(command -v claude)" 2>/dev/null || true)
[[ -x "$claude_bin" ]] || claude_bin=$(readlink -f "$HOME/.local/bin/claude")
file "$claude_bin" | grep -q 'Mach-O 64-bit executable arm64' \
    || { echo "could not find an arm64 Claude Code binary to copy into the VM" >&2; exit 2; }

# Fetch the token first, so a locked or missing 1Password item fails before
# a VM is booted. stderr goes nowhere: some op builds echo secrets on it.
token=$(op read "$EK_CLAUDE_TOKEN_REF" 2>/dev/null) || true
[[ -n "$token" ]] || { echo "could not read the token from 1Password" >&2; exit 2; }

work=$(mktemp -d)
trap vm_cleanup EXIT

echo "Package: $mcpb"
echo "Claude Code: $("$claude_bin" --version 2>/dev/null)  model: $model"
vm_extract_server "$mcpb"

echo "Compiling the fixture..."
swiftc -O scripts/prompt-test/Fixture.swift -o "$work/fixture" 2>/dev/null

# Claude Code is too big (~330 MB) to send through the guest agent, so its
# folder is shared read-only for the copy.
# Newer Claude Code installs as an app bundle (.../claude.app/Contents/MacOS/
# claude). Its signature covers the whole bundle, so copying the inner file
# alone gets it killed on launch: copy the bundle and run it in place.
mkdir -p "$work/share"
if [[ "$claude_bin" == */Contents/MacOS/* ]]; then
    ditto "${claude_bin%/Contents/MacOS/*}" "$work/share/claude.app"
    claude_rel="claude.app/Contents/MacOS/$(basename "$claude_bin")"
else
    cp "$claude_bin" "$work/share/claude"
    claude_rel="claude"
fi
vm_boot "--dir=share:$work/share:ro"
# Same file name as in the package, space included, so the launch path is tested too.
vm_send "$work/server/eventkit-mcp" "/Users/admin/ek/EventKit MCP"
vm_send "$work/fixture" /Users/admin/ek/fixture
vm_send scripts/prompt-test/run-in-vm.sh /Users/admin/ek/run-in-vm.sh
echo "Copying Claude Code into the VM..."
tart exec "$vm" sh -c "
    src='/Volumes/My Shared Files/share'
    for _ in \$(seq 1 20); do [ -e \"\$src/$claude_rel\" ] && break; sleep 1; done
    if [ '$claude_rel' = claude ]; then
        cp \"\$src/claude\" /Users/admin/ek/claude && chmod 755 /Users/admin/ek/claude
    else
        ditto \"\$src/claude.app\" /Users/admin/ek/claude.app && ln -sf '/Users/admin/ek/$claude_rel' /Users/admin/ek/claude
    fi"
vm_grant_calendar

echo "Running ${#scenarios[@]} scenarios (each is a real Claude session; a minute or so apiece)..."
set +e
printf '%s\n' "$token" | tart exec -i "$vm" /Users/admin/ek/run-in-vm.sh "$model" "${scenarios[@]}"
status=$?
set -e
unset token

mkdir -p "$results"
for s in "${scenarios[@]}"; do
    tart exec "$vm" cat "/Users/admin/ek/work/$s.jsonl" >"$results/$s.jsonl" 2>/dev/null || true
done
echo
echo "Transcripts: $results/"
[[ $status -eq 0 ]] && echo "PASS: $mcpb" || echo "FAIL: $mcpb (exit $status)"
exit $status
