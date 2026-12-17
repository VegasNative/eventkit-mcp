#!/bin/bash
# Live end-to-end test of a release, in a disposable macOS VM. Runs headless
# and unattended: nothing appears on screen and the host's calendars are
# never touched.
#
#   scripts/vm-test.sh                       # tests dist/eventkit-mcp-<version>.mcpb
#   scripts/vm-test.sh path/to/file.mcpb     # tests a specific package
#
# What it does:
#   1. Takes the server binary out of the .mcpb, so the exact artifact a user
#      would install is what gets tested (sandbox signature included).
#   2. Clones a clean VM from the base image and boots it headless.
#   3. Grants calendar access by writing the VM's TCC database. That works
#      only because the Cirrus Labs base images ship with SIP disabled. Fine
#      for a throwaway VM; never do this on a real Mac.
#   4. Runs scripts/live-test/LiveTest.swift, which checks every result in
#      EventKit directly.
#   5. Deletes the VM, pass or fail.
#
# One-time setup (about 33 GB):
#   brew install openai/tools/tart     (Tart moved from Cirrus Labs to OpenAI in 2026-11)
#   tart clone ghcr.io/cirruslabs/macos-tahoe-base:latest tahoe-base
set -euo pipefail
cd "$(dirname "$0")/.."

base="${EK_VM_BASE:-tahoe-base}"
vm="ek-test-$(date +%Y%m%d-%H%M%S)"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
mcpb="${1:-dist/eventkit-mcp-$version.mcpb}"

command -v tart >/dev/null || { echo "tart is not installed (see the header of this script)" >&2; exit 2; }
tart list --quiet 2>/dev/null | grep -qx "$base" || { echo "no base VM named $base (see the header)" >&2; exit 2; }
[[ -f "$mcpb" ]] || { echo "no package at $mcpb: run scripts/package-mcpb.sh first" >&2; exit 2; }

work=$(mktemp -d)
cleanup() {
    tart stop "$vm" >/dev/null 2>&1 || true
    tart delete "$vm" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

echo "Package: $mcpb"
unzip -q "$mcpb" server/eventkit-mcp -d "$work"
codesign -d --entitlements - "$work/server/eventkit-mcp" 2>/dev/null | grep -q app-sandbox \
    || { echo "FAIL: the packaged binary is not sandboxed" >&2; exit 1; }

echo "Compiling the live test..."
swiftc -O scripts/live-test/LiveTest.swift -o "$work/live-test" 2>/dev/null

echo "Booting $vm from $base (headless)..."
tart clone "$base" "$vm"
tart run --no-graphics "$vm" >"$work/vm.log" 2>&1 &
for _ in $(seq 1 100); do
    tart exec "$vm" true >/dev/null 2>&1 && break
    sleep 3
done
tart exec "$vm" true >/dev/null 2>&1 || { echo "VM did not come up; log:" >&2; cat "$work/vm.log" >&2; exit 1; }
echo "  $(tart exec "$vm" sw_vers -productVersion | tr -d '\r') is up"

send() { tart exec -i "$vm" sh -c "cat > '$2' && chmod 755 '$2'" < "$1"; }
tart exec "$vm" mkdir -p /Users/admin/ek
send "$work/server/eventkit-mcp" /Users/admin/ek/eventkit-mcp
send "$work/live-test" /Users/admin/ek/live-test

# macOS checks calendar permission against the top of the launch chain (here
# the guest agent; for a real user, Claude Desktop). The sandboxed server inherits
# it. Measured 2026-12-17: granting only the agent is enough.
echo "Granting calendar access inside the VM..."
tart exec "$vm" sh -c '
    set -e
    db="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
    [ "$(csrutil status | grep -c disabled)" = 1 ] || { echo "SIP is on in the VM; cannot pre-grant" >&2; exit 1; }
    for c in /opt/homebrew/bin/tart-guest-agent "$(readlink -f /opt/homebrew/bin/tart-guest-agent)"; do
        sqlite3 "$db" "insert or replace into access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier, indirect_object_code_identity, flags, last_modified, pid, pid_version, boot_uuid, last_reminded) values (\"kTCCServiceCalendar\", \"$c\", 1, 2, 3, 1, NULL, NULL, 0, \"UNUSED\", NULL, 0, $(date +%s), NULL, NULL, \"UNUSED\", 0);"
    done
    killall tccd 2>/dev/null || true
    sleep 2
'

echo "Running the live test..."
echo
set +e
tart exec "$vm" /Users/admin/ek/live-test /Users/admin/ek/eventkit-mcp
status=$?
set -e
echo
[[ $status -eq 0 ]] && echo "PASS: $mcpb" || echo "FAIL: $mcpb (exit $status)"
exit $status
