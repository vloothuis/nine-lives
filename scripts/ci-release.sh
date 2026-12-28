#!/bin/bash
# GitHub-hosted macOS runners only.
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]]
: "${CERTIFICATE_P12:?Missing certificate}" "${CERTIFICATE_PASSWORD:?Missing certificate password}"
: "${NOTARY_KEY:?Missing API key}" "${NOTARY_KEY_ID:?Missing API key ID}"
umask 077
tmp=$(mktemp -d)
keychain="$tmp/signing.keychain-db"
cleanup() {
  security delete-keychain "$keychain" || true
  rm -rf "$tmp"
}
trap cleanup EXIT
password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security list-keychains -d user -s "$keychain"
printf '%s' "$CERTIFICATE_P12" | base64 -D > "$tmp/signing.p12"
security import "$tmp/signing.p12" -k "$keychain" -P "$CERTIFICATE_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
printf '%s' "$NOTARY_KEY" > "$tmp/AuthKey.p8"
args=(--key "$tmp/AuthKey.p8" --key-id "$NOTARY_KEY_ID")
if [[ -n ${NOTARY_ISSUER:-} ]]; then args+=(--issuer "$NOTARY_ISSUER"); fi
xcrun notarytool store-credentials adaptive-constant --keychain "$keychain" "${args[@]}"
unset CERTIFICATE_P12 CERTIFICATE_PASSWORD NOTARY_KEY NOTARY_KEY_ID NOTARY_ISSUER
NOTARY_KEYCHAIN="$keychain" scripts/release.sh --prebuilt
