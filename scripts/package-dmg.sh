#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
output="${BUILD_OUTPUT:-$root/dist}"
app="$output/UnlimitedSVG.app"
identity="${SIGN_IDENTITY:--}"
profile="${NOTARY_PROFILE:-}"
[[ -d "$app" ]]
if [[ "$identity" != "-" && -z "$profile" ]]; then
    echo "Set NOTARY_PROFILE for Developer ID distribution." >&2
    exit 1
fi
codesign --verify --deep --strict "$app"
stage="$(mktemp -d "$output/.package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/image"
ditto "$app" "$stage/image/UnlimitedSVG.app"
ln -s /Applications "$stage/image/Applications"

if [[ -n "$profile" ]]; then
    [[ "$identity" != "-" ]] || { echo "Notarization requires a Developer ID identity." >&2; exit 1; }
    notary=(--keychain-profile "$profile")
    if [[ -n "${NOTARY_KEYCHAIN:-}" ]]; then notary+=(--keychain "$NOTARY_KEYCHAIN"); fi
    ditto -c -k --keepParent "$stage/image/UnlimitedSVG.app" "$stage/UnlimitedSVG.zip"
    xcrun notarytool submit "$stage/UnlimitedSVG.zip" "${notary[@]}" --wait
    xcrun stapler staple "$stage/image/UnlimitedSVG.app"
    xcrun stapler validate "$stage/image/UnlimitedSVG.app"
fi

hdiutil create -volname "Unlimited SVG" -srcfolder "$stage/image" -format UDZO -fs APFS "$stage/UnlimitedSVG.dmg"
if [[ -n "$profile" ]]; then
    codesign --sign "$identity" --timestamp "$stage/UnlimitedSVG.dmg"
    xcrun notarytool submit "$stage/UnlimitedSVG.dmg" "${notary[@]}" --wait
    xcrun stapler staple "$stage/UnlimitedSVG.dmg"
    xcrun stapler validate "$stage/UnlimitedSVG.dmg"
    spctl --assess --type open --context context:primary-signature "$stage/UnlimitedSVG.dmg"
fi
hdiutil verify "$stage/UnlimitedSVG.dmg"
mv -f "$stage/UnlimitedSVG.dmg" "$output/UnlimitedSVG.dmg"
(cd "$output" && shasum -a 256 UnlimitedSVG.dmg > UnlimitedSVG.dmg.sha256)
