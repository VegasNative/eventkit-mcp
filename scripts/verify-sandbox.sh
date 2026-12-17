#!/bin/bash
# Proves the sandbox the release binary runs under actually blocks network and
# file access. Builds a small probe that tries both, signs it with the *same*
# entitlements file as the server, and runs it with and without them.
#
# Pass: the sandboxed run prints BLOCKED for the network and blocked for every
# folder. Also checks the release binary carries exactly those entitlements.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

sed 's/io.github.vegasnative.eventkit-mcp/io.github.vegasnative.sandbox-probe/' Resources/Info.plist > "$work/Info.plist"
swiftc -O scripts/sandbox-probe/probe.swift -o "$work/probe" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$work/Info.plist" 2>/dev/null
cp "$work/probe" "$work/probe-sandboxed"
codesign -f -s - --identifier io.github.vegasnative.sandbox-probe \
    --entitlements mcpb/eventkit-mcp.entitlements "$work/probe-sandboxed" 2>/dev/null

echo "== Without sandbox (expect ALLOWED / READABLE)"
"$work/probe" || true
echo
echo "== With the server's sandbox (expect BLOCKED / blocked)"
out=$("$work/probe-sandboxed")
echo "$out"
echo

status=0
if grep -qE 'ALLOWED|READABLE' <<<"$out"; then
    echo "FAIL: the sandbox let something through." >&2
    status=1
fi

bin="${1:-.build/release/eventkit-mcp}"
if [[ -x "$bin" ]]; then
    got=$(codesign -d --entitlements - --xml "$bin" 2>/dev/null | plutil -convert xml1 -o - - 2>/dev/null || true)
    if grep -q 'com.apple.security.app-sandbox' <<<"$got" && ! grep -q 'network' <<<"$got"; then
        echo "OK: $bin is signed with the sandbox and no network entitlement."
    else
        echo "FAIL: $bin is not signed with the sandbox entitlements. Run scripts/package-mcpb.sh." >&2
        status=1
    fi
fi
[[ $status -eq 0 ]] && echo "PASS"
exit $status
