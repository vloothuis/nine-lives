#!/bin/bash
# Builds dist/Nine Lives.app. Set SIGN_IDENTITY to a Developer ID name to sign for distribution.
set -euo pipefail
cd "$(dirname "$0")/.."

ARCH="${ARCH:-$(uname -m)}"
# Calendar version (YYYY.MM.DD, plus .N for more releases on the same day) and the commit it was built from.
VERSION="${VERSION:-$(date -u +%Y.%m.%d)}"
BUILD="${BUILD:-$(git rev-parse --short HEAD 2>/dev/null || echo dev)}"
IDENTITY="${SIGN_IDENTITY:--}"
APP="dist/Nine Lives.app"

# macOS uses the SDK version recorded in the binary to pick the current or the older
# window design. SwiftPM's default build system records the deployment target instead,
# so set the real SDK version explicitly. Keep 15.0 in sync with Package.swift.
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
FLAGS=(-c release -Xlinker -rpath -Xlinker @executable_path/../Frameworks --arch "$ARCH" -Xlinker -platform_version -Xlinker macos -Xlinker 15.0 -Xlinker "$SDK_VERSION")
swift build "${FLAGS[@]}"
BIN="$(swift build "${FLAGS[@]}" --show-bin-path)/NineLives"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/NineLives"
mkdir -p "$APP/Contents/Frameworks"
ditto "$(dirname "$BIN")/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
cp .build/artifacts/sparkle/Sparkle/LICENSE "$APP/Contents/Resources/Sparkle License.txt"
sed -e "s/__ARCH__/$ARCH/g" -e "s/__VERSION__/$VERSION/g" -e "s/__BUILD__/$BUILD/g" Resources/Info.plist > "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Help book, with its search index. Copied before signing so the signature covers it.
HELP="$APP/Contents/Resources/NineLives.help"
cp -R help/NineLives.help "$HELP"
sed -i '' "s/__VERSION__/$VERSION/g" "$HELP/Contents/Info.plist"
LPROJ="$HELP/Contents/Resources/en.lproj"
hiutil -I corespotlight -Cf "$LPROJ/NineLives.cshelpindex" -l en "$LPROJ"

RESTIC="vendor/restic-$ARCH/restic"
if [ -x "$RESTIC" ]; then
  cp "$RESTIC" "$APP/Contents/Resources/restic"
  cp LICENSE "$APP/Contents/Resources/LICENSE.txt"
elif [ -n "${REQUIRE_RESTIC:-}" ]; then
  echo "Error: $RESTIC not found." >&2
  exit 1
else
  echo "Note: $RESTIC not found. Run scripts/fetch-restic.sh to bundle restic."
  echo "      Without it the app uses a restic installed by Homebrew."
fi

# nl-engine makes the snapshots; restic is still used for everything else.
if command -v cargo >/dev/null; then
  ENGINE="$(scripts/build-engine.sh)"
  cp "$ENGINE" "$APP/Contents/Resources/nl-engine"
  scripts/engine-notices.py "$APP/Contents/Resources/nl-engine notices.txt"
elif [ -n "${REQUIRE_ENGINE:-}" ]; then
  echo "Error: cargo not found, so nl-engine cannot be built." >&2
  exit 1
else
  echo "Note: cargo not found, so nl-engine is not bundled. Backups use restic backup."
fi

if [ "$IDENTITY" = "-" ]; then
  codesign --force --deep --sign - "$APP"
else
  scripts/sign-app.sh
fi
echo "Built $APP ($VERSION, build $BUILD)"
