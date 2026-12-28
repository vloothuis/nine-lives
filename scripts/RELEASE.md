# Signing and notarization

Run **Release** from GitHub Actions on `main`. Leave **Publish a GitHub release**
unchecked for a rehearsal. Review the commit before approving the `release`
environment. Both architectures submit the app and disk image to Apple, including
during rehearsals. Download the DMGs and SHA-256 files from the workflow run.
Test the downloaded app on a Mac with Gatekeeper enabled before the first public
release. Update the installation instructions in README.md and docs/index.html
when the latest published release is notarized.

## Credentials

Restrict the GitHub environment to the main branch and require reviewer approval.
Use environment secrets for the following values.

| Secret | Value |
| --- | --- |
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
