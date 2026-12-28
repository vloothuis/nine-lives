#!/bin/bash
set -euo pipefail
app="dist/Nine Lives.app"
: "${SIGN_IDENTITY:?Set SIGN_IDENTITY to a Developer ID Application identity}"
# Sparkle bundles its installer, updater and XPC services inside the framework.
framework="$app/Contents/Frameworks/Sparkle.framework"
version="$framework/Versions/Current"
for component in "$version"/XPCServices/*.xpc "$version/Autoupdate" "$version/Updater.app" "$framework"; do
  codesign --force --timestamp --options runtime --sign "$SIGN_IDENTITY" "$component"
done
for tool in restic nl-engine; do
  binary="$app/Contents/Resources/$tool"
  if [[ -x "$binary" ]]; then
    codesign --force --timestamp --options runtime --sign "$SIGN_IDENTITY" "$binary"
    codesign --verify --strict "$binary"
  fi
done
codesign --force --timestamp --options runtime --sign "$SIGN_IDENTITY" "$app"
codesign --verify --deep --strict "$app"
