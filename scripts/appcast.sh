#!/bin/bash
# Run only after stapling. Signing covers the final, downloadable bytes.
set -euo pipefail
cd "$(dirname "$0")/.."
app="dist/Nine Lives.app"
plist="$app/Contents/Info.plist"
version=$(plutil -extract CFBundleVersion raw "$plist")
arch=${ARCH:-$(uname -m)}
[[ $version =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}(\.[0-9]+)?$ ]]
[[ $arch == arm64 || $arch == x86_64 ]]
[[ $version == "${VERSION:-$version}" ]]
feed="appcast-$arch.xml"
releases=https://github.com/vloothuis/nine-lives/releases
[[ $(plutil -extract SUFeedURL raw "$plist") == "$releases/latest/download/$feed" ]]
name="NineLives-$version-$arch.dmg"
(cd dist && shasum -c "$name.sha256")
tool=.build/artifacts/sparkle/Sparkle/bin/sign_update
sign_update() {
  if [[ -n ${SPARKLE_PRIVATE_KEY:-} ]]; then
    printf '%s\n' "$SPARKLE_PRIVATE_KEY" | "$tool" --ed-key-file - "$@"
  else
    "$tool" --account org.ninelives.NineLives "$@"
  fi
}
signature=$(sign_update -p "dist/$name")
size=$(/usr/bin/stat -f %z "dist/$name")
cat > "dist/$feed" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Nine Lives</title>
    <sparkle:bundleIdentifier>org.ninelives.NineLives</sparkle:bundleIdentifier>
    <item>
      <title>Nine Lives $version</title>
      <link>$releases/tag/v$version</link>
      <sparkle:version>$version</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <enclosure url="$releases/download/v$version/$name" length="$size"
        type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
sign_update "dist/$feed"
sign_update --verify "dist/$feed"
# Verify with the public key in the shipped app as well as the signing key.
swift scripts/verify-update.swift "$plist" "dist/$feed" "dist/$name"
