#!/bin/bash
# Builds a universal (Apple silicon + Intel) release binary and wraps it as a
# Claude Desktop extension: dist/eventkit-mcp-<version>.mcpb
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

echo "Testing..."
swift test >/dev/null 2>&1 || { echo "Tests failed; run swift test" >&2; exit 1; }

echo "Building universal release binary..."
flags=(-c release --arch arm64 --arch x86_64)
if ! build_log=$(swift build "${flags[@]}" 2>&1); then echo "$build_log" >&2; exit 1; fi
bin="$(swift build "${flags[@]}" --show-bin-path)/eventkit-mcp"
[[ -x "$bin" ]] || { echo "Build failed: no $bin" >&2; exit 1; }
lipo -info "$bin"

# Ad-hoc signature: required to run on Apple silicon, and keeps the binary's
# identity stable for macOS privacy prompts. Not notarized (no paid developer
# account), which is why the README has an install note about Gatekeeper.
codesign --force --sign - --identifier io.github.vegasnative.eventkit-mcp "$bin"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/server" dist
cp mcpb/manifest.json "$stage/"
cp LICENSE "$stage/"
cp "$bin" "$stage/server/eventkit-mcp"
chmod 755 "$stage/server/eventkit-mcp"

out="dist/eventkit-mcp-$version.mcpb"
rm -f "$out"
(cd "$stage" && zip -qrX "$OLDPWD/$out" manifest.json LICENSE server)
echo "Wrote $out ($(du -h "$out" | cut -f1))"
shasum -a 256 "$out"
