#!/usr/bin/env bash
# Public IPA for re-signing. Keep distribution archives and profiles separate.
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' iOS/Info.plist)"
mkdir -p .build dist
stage="$(mktemp -d "$PWD/.build/unsigned.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
xcodebuild -project CADQuickLook.xcodeproj -scheme CADQuickLookiOS \
    -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$PWD/.build/UnsignedDerivedData" CODE_SIGNING_ALLOWED=NO build
app="$stage/Payload/CADQuickLook.app"
mkdir -p "$stage/Payload"
ditto --norsrc --noextattr .build/UnsignedDerivedData/Build/Products/Release-iphoneos/CADQuickLook.app "$app"
xcrun strip -S "$app/CADQuickLook"
if [[ -n "$(find "$app" \( -name '*.mobileprovision' -o -name _CodeSignature \) -print -quit)" ]]; then
    echo 'Unexpected signing files in public build' >&2
    exit 1
fi
(cd "$stage" && zip -qrX unsigned.ipa Payload)
mv "$stage/unsigned.ipa" "dist/CADQuickLook-$version-iOS-unsigned.ipa"
