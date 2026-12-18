# Shared helpers for the VM tests (sourced, not run). Expects $vm, $base and
# $work to be set by the caller, and a cleanup trap that stops and deletes $vm.
#
# One-time setup (about 33 GB):
#   brew install openai/tools/tart
#     Tart moved from Cirrus Labs to OpenAI in 2026-11; the project now lives
#     at https://github.com/openai/tart (the old cirruslabs/tart URL redirects
#     there). Checked 2026-12-17: the binary is still Developer ID signed by
#     Cirrus Labs and notarized by Apple. Verify that before trusting the tap.
#   tart clone ghcr.io/cirruslabs/macos-tahoe-base:latest tahoe-base

vm_require() {
    command -v tart >/dev/null || { echo "tart is not installed (see scripts/lib/vm.sh)" >&2; exit 2; }
    tart list --quiet 2>/dev/null | grep -qx "$base" || { echo "no base VM named $base (see scripts/lib/vm.sh)" >&2; exit 2; }
}

vm_cleanup() {
    tart stop "$vm" >/dev/null 2>&1 || true
    tart delete "$vm" >/dev/null 2>&1 || true
    rm -rf "$work"
}

# Takes the server binary out of the .mcpb, so the exact artifact a user would
# install is what gets tested, sandbox signature included.
vm_extract_server() {
    local mcpb="$1"
    unzip -q "$mcpb" "server/*" -d "$work"
    # The packaged name has a space ("EventKit MCP"); keep a plain copy for the VM.
    mv "$work/server/EventKit MCP" "$work/server/eventkit-mcp"
    codesign -d --entitlements - "$work/server/eventkit-mcp" 2>/dev/null | grep -q app-sandbox \
        || { echo "FAIL: the packaged binary is not sandboxed" >&2; exit 1; }
}

# vm_boot [extra tart run args]: e.g. --dir=name:/host/path:ro to share a
# folder read-only; it appears in the guest under "/Volumes/My Shared Files/name".
vm_boot() {
    echo "Booting $vm from $base (headless)..."
    tart clone "$base" "$vm"
    tart run --no-graphics "$@" "$vm" >"$work/vm.log" 2>&1 &
    for _ in $(seq 1 100); do
        tart exec "$vm" true >/dev/null 2>&1 && break
        sleep 3
    done
    tart exec "$vm" true >/dev/null 2>&1 || { echo "VM did not come up; log:" >&2; cat "$work/vm.log" >&2; exit 1; }
    echo "  $(tart exec "$vm" sw_vers -productVersion | tr -d '\r') is up"
    tart exec "$vm" mkdir -p /Users/admin/ek
}

# vm_send <host file> <guest path>: copies through the guest agent's stdin.
vm_send() { tart exec -i "$vm" sh -c "cat > '$2' && chmod 755 '$2'" < "$1"; }

# Grants calendar access by writing the VM's TCC database. That works only
# because the Cirrus Labs base images ship with SIP disabled. Fine for a
# throwaway VM; never do this on a real Mac.
#
# macOS checks calendar permission against the top of the launch chain (here
# the guest agent; for a real user, Claude Desktop), and everything it launches
# inherits it. Measured 2026-12-17: granting only the agent is enough.
vm_grant_calendar() {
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
}
