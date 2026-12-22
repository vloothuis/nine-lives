# Safer restores

## Problem

- **Restore to Original Location** overwrites current files, with no way back.
- A restore shows no progress and cannot be stopped.
- Paths are given to `restic restore --include` unescaped. For an item named `we[i]rd*.txt`, restic
  restores `weirdZ.txt` instead. An item that was not restored is skipped silently, and the app
  says "Restored".

## Change

1. **Staging.** Every restore first writes to a temporary folder, on the same volume as the
   destination where possible. The items move into place only after restic has finished. A stopped
   or failed restore therefore changes nothing at the destination. When restic reports errors for
   single items, for example because of a damaged backup, those items are left out and the others are
   restored. When the backup disk itself is gone, the restore stops and nothing is placed. The folder is made with macOS's item replacement directory. Its path is written down, so
   the next launch removes it after a crash.
2. **Two choices for the original location.**
   - **Keep Both** puts the item back under its own name when that name is free. Otherwise it is
     named `report (backup 2026-12-22 08.57).txt`.
   - **Replace** merges folders: files that are not in the backup stay. A folder is never replaced by
     a file or link; it is left alone and listed. A current file that differs
     from the backup is first moved to a folder `Replaced by Nine Lives <date>`, with its full path
     kept. The folder is in the user's home, or at the top of the volume for an item on another
     volume. It goes to the Trash at the end. When it cannot, it stays where it is and the app says
     so. A file with the same content is left alone.
     - An app or other package, such as a photo library, is replaced as one item. Merging two
       versions of a package breaks it. When a part of it is damaged in the backup, or it is the same
       as the current one, the current one stays.
     - When a file is replaced, its `-wal`, `-shm` and `-journal` companions are moved aside too if
       the backup does not have them and they really are SQLite logs. SQLite would otherwise apply a newer log to an older database.
3. **Symlinks.** The current item is looked at without following links. A link where the backup has
   a folder is moved aside like a file, so a restore never writes through it. Links in the folders
   above the chosen item are followed, because the user may have moved a folder that way.
4. **Problems are reported.** The outcome stays in the restore window and the overview until the user
   dismisses it, also when the window was closed. Items that are missing from the restored copy or cannot be moved are
   listed. If moving a restored file into place fails, the current file is moved back.
5. **Progress and Stop.** The window shows a bar with the amount restored, and **Stop**. Stop works
   until the items start to move into place. After that the restore finishes.
6. **Space.** Before it starts, a dry run of restic gives the size, and the app refuses when the
   volume has too little free space.
7. **Escaped paths.** `\`, `*`, `?` and `[` are escaped in the paths given to restic. The paths
   are passed byte for byte, because macOS's `Process` changes how accented letters are encoded.
8. **Overlapping choices.** An item inside another chosen folder is restored once.
9. **Read-only folders.** Staged folders are made writable for the move and get their own
   permissions back afterwards.

## Threat model

Assets: the user's current files and the restored copy. The names and links in a backup are treated
as untrusted, because a downloaded archive can put any name on the disk before a backup.

| Threat | Effect | Mitigation |
| --- | --- | --- |
| Replace overwrites newer work | The work is lost | The current file moves to the Trash first. Keep Both is the first choice in the dialog. |
| The app stops halfway through moving | Some files are replaced and some are not | Replaced files are in a visible folder in the home folder, with their full paths. Each file moves with a rename where the volume allows it. |
| A name contains pattern characters | Another file is restored | The paths are escaped. Arguments that go through a shell to keep their exact bytes have every special byte written as an octal code. A test uses such names. |
| A folder at the destination is now a link to somewhere else | Files are written outside the chosen place | Links below the chosen item are not followed. |
| A restored link points somewhere else | A later write goes elsewhere | Links are moved as links. The app does not open or follow them. |
| The home folder or Library is chosen for Replace | The folder itself disappears | Folders other than packages are merged, never moved aside for another folder. |
| A damaged file from the backup replaces a good one | The good file is lost | Items that restic reports as failed are never moved into place, and neither are other names of the same file. A damaged package never replaces the current one. |
| The volume fills up | The Mac becomes unusable | The space check before the start, and staging is removed at the end. |
| A part of the restore fails silently | The user deletes the only good copy | Missing and failed items are listed. "Restored" is shown without a warning only when there are none. |
| The staging folder is readable by other users | Private files leak | The staging folder is created with access for the user only. |

Not covered: Finder-locked files, which cannot be moved and are listed as a problem; permissions that
a shared folder normally passes on to new files; a program that changes files at the destination during the move, and running programs
that hold an old copy of a replaced file, such as a database.
