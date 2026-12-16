# Backup results on the disk cards, and ignoring notes in Activity

## Problem

- The main window lists the notes of each disk's latest backup in full. Old notes, most of them already
  answered, push the disks out of view.
- While one disk is backing up, the menu bar does not show that the last backup to another disk failed.
- Activity often offers nothing to ignore. Three cases have no button:
  - The folder is already skipped, but the note does not say by which rule, and the skip cannot be undone there.
  - Files that disappeared during the backup are hidden behind one sentence.
  - General messages, such as "Cleaning up old backups failed", belong to no folder.
- Skip covers the folder that holds the failing items. For items directly in a shared folder such as
  `~/Library/Group Containers`, one click skips the data of every app in it.

## Change

1. **Status line per disk.** The disk card and the menu bar row show one line for the latest result:
   "Last backup failed" with the reason, or "3 notes to review". Clicking it opens Activity on that backup.
   The notes list on the main window goes away. The line is hidden while that disk is backing up.
2. **Which notes count.** A note counts when the user can still decide something. These do not count:
   skipped folders, ignored notes, "the Mac was busy", files that disappeared, and blocked items that the
   next backup tries again because Full Disk Access is on now.
3. **Stop Skipping.** A skipped note names the user's own rules that cover it and offers to remove them.
   Built-in rules are changed in Settings only.
4. **Disappeared files.** Activity groups them by folder and offers Skip.
5. **Ignore.** A note that cannot be skipped offers Ignore, with Undo. It applies to that backup only and is
   stored in its record. Failed backups have no Ignore.
6. **Shared folders.** The home folder, its standard folders (such as Documents) and the folders in `~/Library`
   that hold data of many apps are never skipped from a note. Items directly in them are offered one by one,
   and no wildcard is suggested directly below them. Existing rules are not changed.

## Threat model

Assets: the completeness of backups, and the user's knowledge of problems. There is no new input from the
network, no new process and no new privilege. Note texts contain file names, which other programs choose.

| Threat | Effect | Mitigation |
| --- | --- | --- |
| A short line makes a failed backup easy to miss | The user is unprotected without knowing | The line is red and gives the reason. The overall status, the notification and the stale reminder stay. A failure cannot be ignored. |
| Ignore hides a lasting problem | Cleanup fails for months | Ignore applies to one backup. The next one that reports the problem counts again. |
| Skip on a disappeared temporary file covers real files | Data is missing from backups | Shared folders are refused, the button names the folder, and the text says that nothing needs to be done. |
| Skip on an item in a shared folder covers every app | Data is missing from backups | Only the item itself is offered (change 6). |
| Stop Skipping removes a wider rule than expected | More is backed up than before | The text names the rule first. The result is a larger backup, not lost data. |
| A crafted file name becomes a wildcard or markup | A wrong folder is skipped, or a misleading link is shown | Patterns are escaped with `escapedPattern`. Paths are shown as plain strings, not as Markdown. |
| An older version reads the new state file | The history is lost | The new field is optional, and older versions ignore unknown fields. |

## Design review

- **Opening Activity does not mark notes as read.** A glance is not a decision, and the line would vanish
  before the user acted.
- **Ignore is offered only where Skip is not**, so there is never a choice between two similar buttons.
- **The counting rule is a pure function in the core module**, so it can be tested without the app.
- **Activity may already be open.** The requested backup is passed through `Navigation` and consumed both on
  appearance and on change.
