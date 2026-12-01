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
/usr/bin/codesign --force --sign - --timestamp=none "$app_dir"
/usr/bin/codesign --verify --strict "$app_dir"
echo "$app_dir"
