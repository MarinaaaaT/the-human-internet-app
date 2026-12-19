#!/bin/bash
# Renders the iOS screen-map screenshots into $1 (default: tools/screen-map/out/ios-screens).
# Runs ScreenMapSnapshotTests on an iPhone 16 Pro simulator. Needs Xcode.
#   SCREEN_MAP_DESTINATION  override the xcodebuild destination
#   SCREEN_MAP_DERIVED_DATA override the DerivedData path
#   SCREEN_MAP_ONLY         comma-separated screen ids, to render just those
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
OUT="$(mkdir -p "${1:-$HERE/out/ios-screens}" && cd "${1:-$HERE/out/ios-screens}" && pwd)"
# The first of these the installed Xcode has a simulator for. Screenshots
# are 402×874 points on any of them.
pick_simulator() {
  local list; list="$(xcrun simctl list devices available)"
  for name in "iPhone 16 Pro" "iPhone 17 Pro" "iPhone 16" "iPhone 17"; do
    local id; id="$(printf '%s\n' "$list" | grep -E "^ +$name \(" | head -1 | grep -oE '[0-9A-F-]{36}' || true)"
    [ -n "$id" ] && { echo "platform=iOS Simulator,id=$id"; return; }
  done
  echo "No iPhone simulator found" >&2; exit 1
}
DEST="${SCREEN_MAP_DESTINATION:-$(pick_simulator)}"
echo "Destination: $DEST"
DERIVED="${SCREEN_MAP_DERIVED_DATA:-/tmp/screen-map-derived-data}"

rm -f "$OUT"/*.png
TEST_RUNNER_SCREEN_MAP_SNAPSHOT_DIR="$OUT" \
TEST_RUNNER_SCREEN_MAP_ONLY="${SCREEN_MAP_ONLY:-}" \
xcodebuild test \
  -project "$REPO/the-human-internet/the-human-internet.xcodeproj" \
  -scheme the-human-internet \
  -destination "$DEST" \
  -derivedDataPath "$DERIVED" \
  -clonedSourcePackagesDirPath "$REPO/SourcePackages" \
  -only-testing:the-human-internetTests/ScreenMapSnapshotTests \
  CODE_SIGNING_ALLOWED=NO \
  | grep -E "error:|warning: .*ScreenMap|Test Case|Executed|\*\* TEST" || true

count=$(ls "$OUT"/*.png 2>/dev/null | wc -l | tr -d ' ')
echo "Rendered $count screenshots into $OUT"
[ "$count" -gt 0 ] || { echo "No screenshots were rendered." >&2; exit 1; }
