# Recovering when a backup disk is full

## Problem

A backup stops when less than 200 MB is free. Old backups are removed only after a successful
backup. A full disk therefore stays full, and choosing a shorter history changes nothing.

## Change

1. **Apply the history setting first.** When too little space is free, or the last backup failed
   because the location was full, `runBackup` removes the backups that the user's history setting no
   longer keeps, then measures the free space again. If there is still too little, the backup fails
   with `diskFull` as before. `restic prune --max-repack-size 0` also removes the data a failed
   backup left behind. The free space is read with `statfs` at that moment. The value macOS offers
   for "important usage" is 0 on some ExFAT disks that have room.
2. **Free Up Space.** The disk's menu has **Free Up Space**. When the last backup failed because the
   location was full, the disk's card also shows the button. A sheet lists the choices, from keeping
   the most to keeping the least: leftover data only, the history setting, a shorter history, one
   week, and only the newest backup. Each choice shows how many backups go, their dates and how much
   space that frees. A choice that removes the same backups as an earlier one is left out. Nothing
   is removed until the user clicks **Remove N Backups**.
3. **What is removed.** A preview is a list of snapshot IDs. The removal deletes exactly those IDs.
   Before it does, it reads the snapshot list again. It refuses to run when an ID is no longer
   there, or when the list holds the newest snapshot of any Mac in the repository.
4. **How it is removed.** `restic forget <IDs>`, then `restic prune --max-repack-size 0`. Without
   repacking, restic deletes only pack files that hold no needed data, so it needs little free
   space: a new index, about 40 bytes for each stored chunk. It worked on an APFS disk image with 3 MB left. With no space at all, restic cannot write
   its lock file. The app then asks the user to delete a few megabytes of other files from the disk
   first. The previews take no lock. The next normal clean-up repacks the rest. When an earlier
   removal or backup was interrupted, unused data can remain without a snapshot to remove. It is
   then offered as the first choice, which removes no backups.
5. **Remembering a full location.** `KnownDisk.outOfSpace` is set when a backup fails with
   `diskFull` or "no space left", and cleared by the next good backup or by a removal. While it is
   set, scheduled backups try once a day instead of every 15 minutes, so a full disk is not filled
   and cleaned in a loop. The short wait returns when a local disk has 5 GB free or the history setting changes. Plugging in the disk and **Back Up Now** always try.
6. **Full servers.** An SFTP server reports a full disk only as "Failure". After such a write error
   nl-engine asks the server for its free space and reports "no space left on device" when there is
   less than 32 MB. Servers without the `statvfs@openssh.com` extension keep the general error.

The history setting itself does not change. The sheet says that a shorter history can be chosen in
Settings.

## Threat model

Assets: the user's backups, above all the newest one. The change adds a way to delete backups. It
adds no network surface and no typed input.

| Threat | Effect | Mitigation |
| --- | --- | --- |
| The newest backup is removed | The user has no current backup | Every choice keeps the newest snapshot of each Mac. The removal checks this again against a fresh list. |
| A backup made after the preview is removed | Unexpected loss | Only the IDs in the preview are deleted, never a rule that is worked out again. |
| The user removes backups without understanding it | Old versions are lost for good | The sheet shows the number, the dates and that it cannot be undone. The button names the number. The mildest choice that leaves 5 GB is selected first, or the mildest of all when none does. |
| The automatic step removes more than the user agreed to | Unexpected loss | It uses the same history setting as the clean-up after every backup, and logs the IDs it removed. An empty setting removes nothing. |
| Backups of another Mac are removed | Someone else's data is lost | On a disk each Mac has its own repository. Two Macs can be set to the same server folder. The choices then group by host name and keep the newest of each. The sheet says how many of the removed backups are from another Mac. The automatic step removes only backups of this Mac and never its newest one. The existing clean-up after a backup does not look at host names; this change leaves it as it was. |
| The disk was swapped for one with another repository | The wrong backups are removed | The repository ID is compared with the recorded one before anything is removed. |
| The removal is interrupted or the disk is unplugged | A damaged repository | The snapshots go before their data, so what remains is complete. When there is no room to free the data, a message of its own says that the backups are gone and how to continue. The leftover data is offered as a choice later. |
| Another program uses the repository | Data in use is removed | restic takes an exclusive lock. The app runs one job at a time. |
| Freed space is overstated | The next backup fails again | The amount comes from restic's dry run with the same options. The backup measures free space itself. |

Not covered: a server account that can write can always delete backups, with or without this change.
