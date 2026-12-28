#!/bin/bash
# Build locally, or sign a freshly built bundle on the release runner.
set -euo pipefail
cd "$(dirname "$0")/.."
export ARCH="${ARCH:-$(uname -m)}"
export VERSION="${VERSION:-$(date -u +%Y.%m.%d)}"
export SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Adaptive Constant B.V. (5Y4UFLX8L2)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-adaptive-constant}"
APP="dist/Nine Lives.app"
NAME="NineLives-$VERSION-$ARCH.dmg"
DMG="dist/$NAME"

if ! security find-identity -v -p codesigning | grep -F "\"$SIGN_IDENTITY\"" >/dev/null; then
  echo "Missing signing identity with private key: $SIGN_IDENTITY" >&2
  exit 1
fi
if [[ ${1:-} != --prebuilt ]]; then
  scripts/fetch-restic.sh
  REQUIRE_ENGINE=1 REQUIRE_RESTIC=1 SIGN_IDENTITY=- scripts/bundle.sh
fi
for binary in MacOS/NineLives Resources/restic Resources/nl-engine; do
  lipo "$APP/Contents/$binary" -verify_arch "$ARCH"
done
scripts/sign-app.sh
codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "5Y4UFLX8L2" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$APP"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
auth=(--keychain-profile "$NOTARY_PROFILE")
if [[ -n ${NOTARY_KEYCHAIN:-} ]]; then auth+=(--keychain "$NOTARY_KEYCHAIN"); fi
notarize() {
  local result="$tmp/submission.json"
  xcrun notarytool submit "$1" "${auth[@]}" --wait --output-format json > "$result"
  cat "$result"
  if [[ $(plutil -extract status raw "$result") != Accepted ]]; then
    xcrun notarytool log "$(plutil -extract id raw "$result")" "${auth[@]}" || true
    exit 1
  fi
  xcrun stapler staple "$2"
  xcrun stapler validate "$2"
}

ditto -c -k --keepParent "$APP" "$tmp/NineLives.zip"
notarize "$tmp/NineLives.zip" "$APP"
spctl --assess --type execute --verbose "$APP"

mkdir "$tmp/stage"
ditto "$APP" "$tmp/stage/Nine Lives.app"
ln -s /Applications "$tmp/stage/Applications"
hdiutil create -volname "Nine Lives" -srcfolder "$tmp/stage" -ov -format UDZO "$DMG"
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
notarize "$DMG" "$DMG"
codesign --verify --strict "$DMG"
spctl --assess --type open --context context:primary-signature --verbose "$DMG"
(cd dist && shasum -a 256 "$NAME" | tee "$NAME.sha256")
