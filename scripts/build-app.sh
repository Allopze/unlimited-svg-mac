#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
output="${BUILD_OUTPUT:-$root/dist}"
identity="${SIGN_IDENTITY:--}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
build="$(mktemp -d "$output/.build-app.XXXXXX")"
trap 'rm -rf "$build"' EXIT

xcodebuild -project "$root/UnlimitedSVG.xcodeproj" -scheme UnlimitedSVG -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$root/.build/xcode" CODE_SIGNING_ALLOWED=NO build
app="$build/UnlimitedSVG.app"
ditto "$root/.build/xcode/Build/Products/Release/UnlimitedSVG.app" "$app"
resources="$app/Contents/Resources"
runtime="$resources/Runtime"
"$root/scripts/stage-runtime.sh" "$runtime"
ditto "$root/licenses" "$resources/Licenses"
cp "$root/THIRD_PARTY_NOTICES.md" "$resources/Licenses/Third-Party Notices.md"
cp "$root/LICENSE" "$resources/Licenses/UnlimitedSVG.txt"
cp "$root/scripts/runtime.lock" "$resources/Licenses/Runtime Versions.txt"

sign() {
    if [[ "$identity" == "-" ]]; then
        codesign --force --sign - --timestamp=none "$1"
    else
        codesign --force --sign "$identity" --timestamp --options runtime "$1"
    fi
}
while IFS= read -r -d '' artifact; do
    sign "$artifact"
done < <(find "$runtime" -type f \( -name '*.so' -o -name '*.dylib' -o -name 'python3.12' \) -print0)
sign "$app"
codesign --verify --deep --strict --verbose=2 "$app"

# Publish only the complete verified bundle.
rm -rf "$output/UnlimitedSVG.app"
mv "$app" "$output/UnlimitedSVG.app"
echo "$output/UnlimitedSVG.app"
