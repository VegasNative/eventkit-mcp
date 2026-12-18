#!/bin/bash
# Builds the Apple silicon release binary, signs it into the App Sandbox
# (calendars only: no network, no files), verifies the sandbox holds, and wraps
# it as a Claude Desktop extension: dist/eventkit-mcp-<version>.mcpb
#
# A .mcpb is a zip with manifest.json at its root. Built here with plain `zip`
# so packaging needs nothing beyond the Xcode command line tools.
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
manifest_version=$(/usr/bin/python3 -c 'import json,sys; print(json.load(open("mcpb/manifest.json"))["version"])')
if [[ "$version" != "$manifest_version" ]]; then
    echo "Version mismatch: Info.plist says $version, mcpb/manifest.json says $manifest_version" >&2
    exit 1
fi
server_version=$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' Sources/EventKitMCPCore/Server.swift)
if [[ "$version" != "$server_version" ]]; then
    echo "Version mismatch: Info.plist says $version, MCPServer.version says $server_version" >&2
    exit 1
fi

echo "Testing..."
# EK_SKIP_UNIT_TESTS=1 is only for scripts/mutation-check.sh, which packages
# deliberately broken builds to see whether the VM test catches them.
if [[ "${EK_SKIP_UNIT_TESTS:-}" != 1 ]]; then
    swift test >/dev/null 2>&1 || { echo "Tests failed; run swift test" >&2; exit 1; }
fi

echo "Building release binary (Apple silicon)..."
flags=(-c release --arch arm64)
if ! build_log=$(swift build "${flags[@]}" 2>&1); then echo "$build_log" >&2; exit 1; fi
bin="$(swift build "${flags[@]}" --show-bin-path)/eventkit-mcp"
[[ -x "$bin" ]] || { echo "Build failed: no $bin" >&2; exit 1; }
lipo -info "$bin"

# Ad-hoc signature with the sandbox entitlements. Ad-hoc is enough for both:
# Apple silicon needs some signature to run, and the kernel enforces App
# Sandbox entitlements on ad-hoc code. Not notarized (no paid developer
# account), which is why the README has an install note about Gatekeeper.
codesign --force --sign - --identifier io.github.vegasnative.eventkit-mcp \
    --entitlements mcpb/eventkit-mcp.entitlements "$bin"

echo "Verifying the sandbox..."
# Full output on failure, the verdict only on success.
if ! sandbox_log=$(scripts/verify-sandbox.sh "$bin" 2>&1); then
    echo "$sandbox_log" >&2
    exit 1
fi
tail -2 <<<"$sandbox_log"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/server" dist
cp mcpb/manifest.json "$stage/"
cp LICENSE "$stage/"
# The file name is what macOS shows in the calendar permission prompt
# ("EventKit MCP" would like full access to your Calendar), so it is the
# friendly name, not the build product's.
cp "$bin" "$stage/server/EventKit MCP"
chmod 755 "$stage/server/EventKit MCP"
cp mcpb/icon.png "$stage/"

out="dist/eventkit-mcp-$version.mcpb"
rm -f "$out"
(cd "$stage" && zip -qrX "$OLDPWD/$out" manifest.json icon.png LICENSE server)
echo "Wrote $out ($(du -h "$out" | cut -f1))"
shasum -a 256 "$out"
