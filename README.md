<p align="center"><img src="docs/icon.png" width="128" alt="Nine Lives icon"></p>

# Nine Lives

**Backups for your Mac that take care of themselves.**
Plug in a USB disk, or point Nine Lives at a server, and your files are backed up. If something goes wrong, you get them back.

[**Download the latest version**](https://github.com/vloothuis/nine-lives/releases/latest) · macOS 15 or later · Apple silicon and Intel · free and open source

<p align="center"><img src="docs/shots/overview.png" width="720" alt="Nine Lives overview window"></p>

Website: https://vloothuis.github.io/nine-lives

## How it works

1. Open Nine Lives and choose a backup disk, or a server you reach over SSH.
2. Leave it alone. Backups run when the disk is connected, and on a schedule for servers.
3. To get something back, open **Restore**, browse your backups by date, and restore to a folder or the original place.

Your backups are always encrypted before they leave your Mac. Nine Lives shows you a recovery passphrase to keep somewhere safe.

## Features

- Starts a backup when a known USB disk is plugged in, then notifies you and can eject the disk.
- Several rotating disks, each with its own backup.
- Network backups over SSH to any server with SFTP (a NAS, a rented server, a backup service). Nine Lives creates its own SSH key and shows you what to install on the server.
- Keeps hourly, daily, weekly and monthly backups, like Time Machine, and skips caches and other files you do not need.
- Checks your backups every month by restoring real files from them.
- Restore browser without extra software (no macFUSE).
- Backups stay readable with plain `restic`. A `HOW TO RESTORE.txt` is written next to them. On a Mac with Nine Lives, double-clicking it opens Restore for that disk.
- Backups made with older versions (borg) are replaced automatically on the first backup. The recovery passphrase stays the same.

The manual is built into the app: choose **Nine Lives Help** in the menu bar panel or the Help menu. Its source is in [help/](help/NineLives.help/Contents/Resources/en.lproj).

## Install

1. Download the `.dmg` for your Mac from the [latest release](https://github.com/vloothuis/nine-lives/releases/latest). Pick `arm64` for Apple silicon (M1 and later) or `x86_64` for Intel.
2. Open it and drag **Nine Lives** to **Applications**.
3. Open **Nine Lives** from **Applications**. If macOS asks you to confirm the download, click **Open**.
4. For a complete backup, give Nine Lives **Full Disk Access** in System Settings, Privacy & Security.

Starting with version `2026.12.28`, Adaptive Constant B.V. signs Nine Lives and Apple notarizes it.

Versions are dates, for example `2026.11.22`. **Nine Lives, About** shows the version and build.

## Updates

If you use version `2026.12.28` or earlier, download the latest DMG once and replace the old copy in Applications. Newer versions check GitHub daily while Nine Lives is running. To check now, click the menu bar icon and choose **Check for Updates…**. Turn off scheduled checks in **Settings → Updates**.

Nine Lives uses [Sparkle](https://sparkle-project.org/) to verify the update feed and disk image. You choose when to install. If a backup, restore or verification is running, Nine Lives waits for it to finish before restarting.

## Under the hood

Nine Lives is a SwiftUI menu bar app that makes [restic](https://restic.net) repositories, and bundles restic 0.20 in the download. Snapshots are made by nl-engine, a Rust tool in `Engine/` built on rustic_core: a quick backup reads again only the folders macOS reports as changed, and a full backup runs when that is not safe and at least every 7 days. restic does restores, checks and clean-up. restic always encrypts. On encrypted disks the repository password is generated and stored in your Keychain and in a file next to the backups. On other disks and on servers it is your recovery passphrase. Servers are reached over SFTP, so they need no extra software.

## Build from source

```bash
swift test                 # needs restic installed (brew install restic)
scripts/fetch-restic.sh    # downloads and checksum-verifies the official restic binary
scripts/bundle.sh          # produces dist/Nine Lives.app, and builds nl-engine when cargo is installed
scripts/e2e.sh             # end-to-end test of the built app on a disk image
```

nl-engine needs Rust (`rustup`). `Engine/vendor.sh` copies rustic_core from the Cargo registry and applies `Engine/rustic_core.patch`; then `cargo build --release --locked` in `Engine/` builds it. The engine's own tests are `cargo test` and the scripts in `Engine/tests/`.

Set `SIGN_IDENTITY="Developer ID Application: …"` for a hardened-runtime build. Without a bundled restic the app falls back to `/opt/homebrew/bin/restic`.

- `Sources/ResticKit`: typed restic wrapper (process runner, JSON log parsing, commands).
- `Sources/NineLivesCore`: models, engine, scheduling policy, catalog, disk monitor, coordinator.
- `Sources/NineLivesApp`: SwiftUI menu bar app and window.

Releases are built by the **Release** GitHub Action (run it from the Actions tab). It builds both architectures and publishes DMGs with checksums.

Use `NINELIVES_RESTIC` to point at another restic install, and `NINELIVES_ENGINE` at another nl-engine. The SSH lifecycle test runs only when `NINELIVES_TEST_SSH=port:authorized_keys_file` points at a local sshd.

## Not done yet

Disk erase and encrypt helper, consistent APFS snapshots.

## Releasing

See [Signing and notarization](scripts/RELEASE.md) for the local and GitHub release procedures.

## License

BSD 3-Clause. See [LICENSE](LICENSE).
