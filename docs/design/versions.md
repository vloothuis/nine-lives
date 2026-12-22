# Versions of one file or folder

## Problem

Restore starts with a date. People often know which file they want, but not when it was still good.

## Change

1. **Show Versions.** The Restore window has **Show Versions** for one selected file or folder. A
   sheet lists each different version, newest first, with its modification date, its size for a
   file, and the first and last backup that holds it.
2. **Actions.** Each version can be restored to the Desktop, a folder or the original location,
   through the normal restore. **Show in Backup** opens that backup at the item.
3. **`nl-engine versions`.** The engine opens the repository once, takes the
   snapshots with the given tag, walks from the root of each
   snapshot to the path, and prints one JSON line per snapshot and a `done` line at the end:
   `{"type":"version","snapshot":…,"time":…,"kind":"file|dir|symlink|other","id":…,"size":…,"mtime":…}`.
   `id` is a hash over the content list for a file, the tree ID for a folder and the target for a
   link. A snapshot without the path prints nothing. One whose folders cannot be read prints
   `{"type":"unreadable","snapshot":…}`. A damaged snapshot file stops the command. Trees are read once, because snapshots share
   them. One process is used because one restic process per snapshot would open dozens of ssh
   connections, which some servers treat as an attack.
4. **Grouping.** The app groups snapshots in a row with the same `kind` and `id`. When a file
   changed and later changed back, both periods are shown. Backups of different Macs in one
   server folder are grouped apart, and the list then names the Mac. A backup that cannot be read is
   skipped, so it does not split a version. A folder's ID also changes when only
   dates or permissions inside it change, so two versions of a folder can hold the same files.
5. **Without nl-engine** (development builds only) the action is not shown.

A renamed or moved item is a different path, so its older versions are not found.

## Threat model

Assets: the backups and the names in them. The command only reads. It takes the repository password
from the environment, as the other commands do.

| Threat | Effect | Mitigation |
| --- | --- | --- |
| The command changes or locks the repository | Backups are blocked or damaged | It writes nothing to the repository and takes no lock. |
| A clean-up runs at the same time and removes trees | An error, or a version that is gone | This Mac runs one job at a time. Another Mac can clean up the same server folder. A snapshot whose folders cannot be read is then reported, and the others are still listed. |
| The path holds `..`, is relative or has pattern characters | Another item is shown | The engine needs a clean absolute path and compares names byte for byte. The app passes the path without changing the encoding of accented letters. There are no patterns. |
| A name holds control characters or line breaks | The output is misread | The output is JSON, which escapes them. |
| The wrong version is restored over a current file | The current file is lost | The restore uses the same choices as every restore, and replaced files go to the Trash. |
| Two different contents look the same | A version is hidden | The ID covers the hashes of the content, not only the size and date. |
| A long history makes the list slow | The app seems stuck | Shared trees are read once. The sheet shows progress and can be closed, which stops the command. |
