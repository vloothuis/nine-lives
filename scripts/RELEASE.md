# Signing and notarization

Run **Release** from GitHub Actions on `main`. Leave **Publish a GitHub release**
unchecked for a rehearsal. Review the commit before approving the `release`
environment. Both architectures submit the app and disk image to Apple, including
during rehearsals. Download the DMGs and SHA-256 files from the workflow run.
Each release must include both signed Sparkle feeds, `appcast-arm64.xml` and
`appcast-x86_64.xml`. Installed apps read them via GitHub’s latest release URL.
Each feed points to the immutable versioned DMG URL. Never replace the DMG
after signing or edit the signed XML. The calendar version doubles as the
Sparkle build number, including the suffix for additional same-day releases.

## Credentials

Restrict the GitHub environment to the main branch and require reviewer approval.
Use environment secrets for the following values.

| Secret | Value |
| --- | --- |
| SPARKLE_PRIVATE_KEY | Sparkle signing key exported with generate_keys for the org.ninelives.NineLives account |
| CERTIFICATE_P12 | Base64 of a password-protected Developer ID Application export including the private key for Adaptive Constant B.V. |
| CERTIFICATE_PASSWORD | Password for the export |
| NOTARY_KEY | Contents of the App Store Connect API private key (.p8) |
| NOTARY_KEY_ID | API key ID |
| NOTARY_ISSUER | Issuer UUID for a team key. Omit for an individual key. |

Keep key files outside the checkout. The signing step uses a temporary keychain
on each GitHub-hosted runner. Rotate the certificate and password together.

## Local build

Install the Developer ID Application identity in Keychain and configure the
notary profile once. For a team API key, run the following with the appropriate
path and IDs.

```sh
xcrun notarytool store-credentials adaptive-constant \
  --key /path/to/AuthKey_KEYID.p8 --key-id KEYID --issuer ISSUER_UUID
```

With Xcode, Swift and Rust installed, run `scripts/release.sh` from the checkout.
Set `ARCH=x86_64` or `ARCH=arm64` for a specific architecture. Each run produces
a DMG and its checksum under `dist/`. Run builds sequentially because they share
the same intermediate app bundle.


Run `scripts/appcast.sh` after `scripts/release.sh` with the same `ARCH` to
sign the final DMG and feed. It uses the `org.ninelives.NineLives` account
in the login Keychain. Sparkle’s tools are installed by SwiftPM under
`.build/artifacts/sparkle/Sparkle/bin`. Back up the private key securely outside
the checkout. Keep the public key in Resources/Info.plist in sync with the
signing key already trusted by installed apps.
