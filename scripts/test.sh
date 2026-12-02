#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
action="${1:-test}"
if [[ $# -gt 0 ]]; then shift; fi

"$root/scripts/check-toolchain.sh"
xcodebuild -project "$root/UnlimitedSVG.xcodeproj" -scheme UnlimitedSVG \
    -xcconfig "$root/Config/Metal.xcconfig" \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$root/.build/xcode" \
    -clonedSourcePackagesDirPath "$root/.build/SourcePackages" -onlyUsePackageVersionsFromResolvedFile \
    -parallel-testing-enabled NO "$action" "$@"
