#!/bin/bash
# Compiles freesky and assembles build/FreeSky.app. Needs only the Xcode Command Line Tools.
#
# The app is signed ad hoc unless FREESKY_SIGN_IDENTITY, or the name kept in the uncommitted
# file .signing-identity, names a certificate in your keychain. macOS ties its privacy grants
# to the signature, so an ad hoc build has to be granted Accessibility again after every
# rebuild; a stable identity does not.
set -euo pipefail
cd "$(dirname "$0")/.."

app="build/FreeSky.app"
arch="$(uname -m)"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
if [ "${FREESKY_UNIVERSAL:-0}" = "1" ]; then
  xcrun swiftc -swift-version 5 -O -target "arm64-apple-macosx14.0" Sources/*.swift -o "build/freesky-arm64"
  xcrun swiftc -swift-version 5 -O -target "x86_64-apple-macosx14.0" Sources/*.swift -o "build/freesky-x86_64"
  lipo -create -output "$app/Contents/MacOS/freesky" "build/freesky-arm64" "build/freesky-x86_64"
  rm -f "build/freesky-arm64" "build/freesky-x86_64"
else
  xcrun swiftc -swift-version 5 -O -target "${arch}-apple-macosx14.0" Sources/*.swift -o "$app/Contents/MacOS/freesky"
fi
cp Packaging/Info.plist "$app/Contents/Info.plist"
# The icon is drawn from source on every build, so the repository holds no binary.
iconset="build/FreeSky.iconset"
rm -rf "$iconset"
xcrun swift Packaging/Icon.swift "$iconset"
iconutil -c icns "$iconset" -o "$app/Contents/Resources/FreeSky.icns"
rm -rf "$iconset"

raw_identity="${FREESKY_SIGN_IDENTITY:-$(head -n 1 .signing-identity 2> /dev/null || true)}"
identity="$(printf '%s' "$raw_identity" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
signing_errors="build/codesign.log"
# A rejected identity is worth reading; "replacing existing signature" is not.
if ! codesign --force --sign "${identity:--}" --identifier io.freesky.FreeSky "$app" 2> "$signing_errors"; then
  echo "signing with '${identity:--}' failed:" >&2; cat "$signing_errors" >&2; exit 1
fi
rm -f "$signing_errors"

echo "$PWD/$app"
