# Disk cards and the notice bar

## Problem

The main window shows a running backup, the last failure and the disk in three separate places.
A failure from days ago stays on top, often with the text "restic reported an error (code 1)."
While a backup runs, the overall status says "Backing up…" and hides every problem. When idle, one
old failure of an unplugged disk turns the status red, although other disks have newer backups.

## Change

1. **Notice bar.** The top of the window lists what the user must do, one line per problem, most
   serious first. There is no bar without problems. A notice has at most one button and no close
   button: it goes away when the problem is solved. It also shows while a backup runs.

   | Notice, in this order | Shown when | Button |
   | --- | --- | --- |
   | Backup engine missing | restic is not found; the app looks again every minute; also without disks | Open Settings |
   | Server identity changed | the last result has this cause | Show Disk |
   | Check found a problem | the last check of a disk did not pass, connected or not | Show Disk |
   | Key rejected, passphrase missing or wrong, backup folder missing or replaced, no SFTP, disk read-only, no folders to back up, this Mac is full | the last result has this cause | Show Disk |
   | Disk is full | `isFull` and connected | Free Up Space… |
   | No recent backup | no disk has a backup newer than `remindAfterDays`, and no backup runs | Back Up Now when a disk is connected |
   | Full Disk Access lost | as today | Open Settings |
   | Backups keep failing | 3 failures since the last good backup | Show Disk |
   | Backups keep getting interrupted | as today: 3 skipped runs to a server that answers | Show Disk |
   | Last backup failed | it will not be tried again by itself, and no disk has a newer backup | Show Disk |

   The last result is the newest finished backup since the disk was added. Stopped and skipped runs
   do not count. A dropped connection does not replace an earlier cause. The result of a disk that is
   being backed up counts until the new backup ends.
   Each disk gives at most one notice about its last result. A local disk that is not connected
   gives only the check notice, "Last backup failed" and problems of the Mac itself: the user cannot act on the rest.
   "Tried again by itself" means that scheduled backups are on and the disk is connected or is a
   server.
2. **Cause of a failure.** `BackupRecord.problem` stores the cause (for example `keyRejected`) when
   the backup fails. The notices use it, not the text. It is stored as a plain string, so a version
   that does not know a cause reads it as "no known cause". Older versions ignore the key. For older
   records the cause is worked out from `details`. "No space left" is a full Mac when the backup
   location still has room. Denied access waits for 3 failures, because a disk that is disconnected
   during a backup also causes it.
3. **Status line.** It only says how recent the last backup is. It shows the green check mark only
   when there is no notice and the last backup is recent, also while a backup runs. The menu bar icon and panel use the same notices. The icon shows a
   notice also while a backup runs.
4. **Disk cards.** A card shows the name, connection and last backup. Below it is one block: the
   progress of the running backup or check, or else the last failure or notes. A full disk, a failed
   check and interrupted attempts have their own line, which always shows. The remaining facts are under
   **Details**, closed at first. A failure turns grey when another disk has a newer backup and the bar lists no problem for this disk.
5. **Order.** The disk that is busy comes first, then the disks by their latest attempt, good or
   not. A disk without attempts counts from when it was added. Only the display is sorted. The scheduler keeps the stored order.
6. **Clearer errors.** A changed server identity no longer reads "Could not reach the server."
   Denied access to the backup location gets its own sentence. The remaining errors say "The backup
   engine reported an error (code N)", because nl-engine also gives them. Stored failures with the
   old general text are read again from their `details` when shown.

7. **Checks that could not run.** A check that stops on one of these causes, on a lock of another
   computer, or because the disk was disconnected, no longer counts as "Problem found". The last check result stays, and
   `KnownDisk.checkFailure` holds the cause for the card and the notices. The next good backup or
   finished check clears it. A scheduled check then waits a day, or for the next good backup
   when the connection dropped. A read-only or full disk is checked without a lock. Errors that are not
   recognised still count as a problem with the backups.
8. **Fixing a changed identity.** Until now nothing explained how to continue after reinstalling a server. The
   card shows an `ssh-keygen -R` command for the app's own `known_hosts`, with the warning
   to use it only after a reinstall. ssh's own settings give the name in that file, so aliases from
   `~/.ssh/config` work.

Restore progress, the latest restore and the question about large items stay above the cards.

## Threat model

Assets: the user's trust that a quiet app means the backups are good, and the completeness of the
backups. The change adds no network surface, permission or typed input.

| Threat | Effect | Mitigation |
| --- | --- | --- |
| A real problem gives no notice | The user believes the backups work | Failures without a known cause still give a notice after 3 in a row, or at once when nothing retries and no disk has a newer backup. "No recent backup" does not depend on any cause. A failed backup still posts a notification. |
| A changed host key (possible attacker in the middle) looks like a network problem | The user does not notice a possible attack | It has its own cause, text and notice near the top. No button accepts the new identity. The card shows a command to run in Terminal, below the warning. |
| The green check mark shows next to a damaged backup | False trust | The check mark needs an empty notice list. A failed check gives a notice also when the disk is not connected. |
| Too many or permanent notices | The user ignores the bar | Problems that solve themselves stay in the card. An unplugged disk with a newer backup elsewhere gives no failure notice. |
| A card moves while the user clicks | The wrong disk is backed up, stopped or forgotten | The order changes only when a backup or check starts or ends. Forget and Free Up Space ask for confirmation and name the disk. |
| A disk name or error text from a disk or server contains formatting or is very long | Misleading text or a broken layout | Text is shown as is, without Markdown. The title of a notice is at most two lines. A card shows at most 5 problems of a check. |
| The host name in the `ssh-keygen` command contains shell characters | A copied command runs something else | The host and the path are quoted for the shell. |
| A damaged backup is seen as a check that could not run | The user is not warned | Only known causes, lock errors and the app's own errors count as "could not run". Text about a dropped connection counts only for servers. Everything else stays "Problem found". |
| Raw output in `details` holds host names or paths | Information on screen | As today: it stays local and shows only when the user asks. |
| An unknown `problem` from a newer version | The state file cannot be read, and disks and settings are lost | The cause is decoded as a string and turned into a known cause only when used. |
| An error text is matched too widely | The user gets wrong advice | Only fixed phrases are matched. The technical details stay available. Host key and key errors are tested before "access denied". |
