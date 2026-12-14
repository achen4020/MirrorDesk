#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
output_dir="${1:-$project_dir/build}"
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"
arch_name="$(uname -m)"
app_dir="$output_dir/映台.app"
contents="$app_dir/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources" "$project_dir/.build/ModuleCache"

xcrun swiftc -swift-version 5 -target "$arch_name-apple-macos13.0" -O \
    -whole-module-optimization -parse-as-library -module-name MirrorDesk \
    -module-cache-path "$project_dir/.build/ModuleCache" \
    "$project_dir"/Sources/MirrorDesk/*.swift -o "$contents/MacOS/MirrorDesk"

install -m 644 "$project_dir/Resources/Info.plist" "$contents/Info.plist"
install -m 644 "$project_dir/Resources/AppIcon.icns" "$contents/Resources/AppIcon.icns"
# A stable app identity lets macOS recognize local network consent across builds.
# Use the unique local development identity when available.
sign_identity="${MIRRORDESK_SIGN_IDENTITY:-}"
if [[ -z "$sign_identity" ]]; then
    dev_identities=$(/usr/bin/security find-identity -v -p codesigning | awk '/"Apple Development:/ { print $2 }')
    dev_count=$(printf '%s\n' "$dev_identities" | sed '/^$/d' | wc -l | tr -d ' ')
    if [[ "$dev_count" -eq 1 ]]; then
        sign_identity="$dev_identities"
    else
        sign_identity="-"
        if [[ "$dev_count" -gt 1 ]]; then
            echo "Warning: found $dev_count Apple Development identities; falling back to ad-hoc signing (-). Set MIRRORDESK_SIGN_IDENTITY to keep macOS local network permission stable across builds." >&2
        fi
    fi
fi
echo "Signing with identity: $sign_identity" >&2
/usr/bin/codesign --force --sign "$sign_identity" --timestamp=none "$app_dir"
/usr/bin/codesign --verify --strict "$app_dir"
echo "$app_dir"
