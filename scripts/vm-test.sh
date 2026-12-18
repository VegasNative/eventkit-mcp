#!/bin/bash
# Live end-to-end test of a release, in a disposable macOS VM. Runs headless
# and unattended: nothing appears on screen and the host's calendars are
# never touched.
#
#   scripts/vm-test.sh                       # tests dist/eventkit-mcp-<version>.mcpb
#   scripts/vm-test.sh path/to/file.mcpb     # tests a specific package
#
# Takes the server out of the .mcpb, boots a clean VM, grants it calendar
# access, and runs scripts/live-test/LiveTest.swift, which checks every result
# in EventKit directly. The VM is deleted, pass or fail. Setup and the details
# are in scripts/lib/vm.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/vm.sh

base="${EK_VM_BASE:-tahoe-base}"
vm="ek-test-$(date +%Y%m%d-%H%M%S)"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
mcpb="${1:-dist/eventkit-mcp-$version.mcpb}"

vm_require
[[ -f "$mcpb" ]] || { echo "no package at $mcpb: run scripts/package-mcpb.sh first" >&2; exit 2; }

work=$(mktemp -d)
trap vm_cleanup EXIT

echo "Package: $mcpb"
vm_extract_server "$mcpb"

echo "Compiling the live test..."
swiftc -O scripts/live-test/LiveTest.swift -o "$work/live-test" 2>/dev/null

vm_boot
vm_send "$work/server/eventkit-mcp" /Users/admin/ek/eventkit-mcp
vm_send "$work/live-test" /Users/admin/ek/live-test
vm_grant_calendar

echo "Running the live test..."
echo
set +e
tart exec "$vm" /Users/admin/ek/live-test /Users/admin/ek/eventkit-mcp
status=$?
set -e
echo
[[ $status -eq 0 ]] && echo "PASS: $mcpb" || echo "FAIL: $mcpb (exit $status)"
exit $status
