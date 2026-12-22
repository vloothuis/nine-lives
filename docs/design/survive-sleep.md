# Backups that survive a closed lid

## Problem

The engine holds a restic lock file and refreshes it every five minutes. restic treats a lock as stale
after 30 minutes. Closing the lid puts the Mac to sleep even though the app prevents idle sleep. After
a sleep of 30 minutes or more:

- The refresh thread stops for good. The engine continues for hours and then refuses to save the
  snapshot. No other backup can start in the meantime.
- Until then it still writes index files. When another computer pruned during the sleep, such an index
  can name packs that no longer exist. A later backup would trust it and skip data that is gone.
- A connection that dropped during the sleep is only noticed at the next request, which can be hours
  later when few files changed.

The overview shows none of this, because skipped runs only appear in Activity.

## Change

1. **Lock before reading the index.** The engine takes its lock, lists all packs, and then loads the
   index. It remembers the packs and every index file it loads. So it never relies on data that was
   pruned before it held the lock.
2. **Count the time asleep.** The age of the lock is measured with a clock that keeps running during sleep
   and that setting the time does not change. It starts just before the lock file is written. A thread
   checks the age every second and refreshes the lock when it is five minutes old, so within a second
   after waking.
3. **Take the lock again.** restic calls a lock stale after 30 minutes and stops relying on its own after
   22.5. The engine uses 22.5 minutes too. When its lock is that old, or was that old before a refresh
   finished, the engine:
   1. writes a new lock file, waits 200 ms and looks for the exclusive lock of another process. When a
      lock file cannot be read, it lists the locks again, because the owner may have replaced it. If the
      file is still there, the step fails and is tried again. A damaged lock file is ignored;
   2. copies the list of files it expects: all packs and index files from step 1, and all it wrote since;
   3. lists the packs and index files. Every expected file must still exist.

   If all is well, the backup continues. If the new lock is too old by then, this step starts over.
4. **Stop at once when that is impossible.** The engine removes its lock, prints the reason and exits. If
   the connection is gone, the lock file stays until `restic unlock` removes it. The exit code is:
   - 11 if an expected file is missing or another process holds an exclusive lock. The app
     removes stale locks and starts that kind of backup (quick or full) again, once. If that ends with code 11 too, the run is
     saved as failed.
   - 1 if the connection is gone. For an automatic backup to a server, the app saves a skipped run and
     tries again after 15 minutes. A manual backup is saved as failed.
   - 1 if another error, such as a disk that is slow to wake, is still there after ten
     minutes. Until then the engine tries again every ten seconds.
   A run that fails for another reason also checks for missing files first, so it can end with code 11.
5. **Guard index files and snapshots.** The lock must be valid before the engine writes one, and step 3
   runs first if it is not. If the lock is too old after the write, step 3 runs again. When that fails, the
   engine removes the file it just wrote and stops.
6. **Any exclusive lock stops a run,** also an old one. Its owner may have slept and continue when it wakes.
   `restic unlock`, which the app runs before its second attempt, removes old locks.
7. **Look up the parent again.** When the app starts a full backup after a failed attempt, it reads the
   newest snapshot again, because the earlier one may be deleted.
8. **Show interrupted attempts.** When the newest runs of a disk were skipped, its card on the overview
   shows "Interrupted: 3 attempts since 19 Dec 2026 at 19:00". The next finished backup removes it. The
   text of a skipped run says that the connection dropped and that the backup did not finish.

`NL_ENGINE_LOCK_STALE` (seconds) shortens these times for tests. It cannot make them longer.

## Why comparing file names is enough

Packs and index files are named after the hash of their content and never change. Harm to a running
backup is only possible when a file it relies on is removed. `restic prune` removes packs that no
snapshot uses, including packs that this run wrote and has not indexed yet. It replaces index files.
Both show up as missing names. Added files do no harm. Removing a snapshot without a prune removes no
data. The new lock is written before the files are listed, so a prune that starts later sees it and
refuses, and one that is still running shows its exclusive lock.

## Threat model

Assets: the backups in the repository, and the user's trust that backups are made. No new input,
credential, network connection or dependency is added.

| Threat | Effect | Mitigation |
| --- | --- | --- |
| Another computer prunes while the Mac sleeps | The snapshot or an index refers to missing data | Step 3.3 finds any missing file. The engine stops and saves neither. |
| A prune is still running when the Mac wakes | Files disappear after the comparison | Its exclusive lock is found after the new lock is written, and the engine stops. An old exclusive lock counts too. |
| A prune starts between the new lock and the comparison | As above | It sees the new lock and refuses. |
| The Mac sleeps again during the recovery | The comparison is old before it is used | The age counts from just before the new lock file was written. When it is too old at the end, the recovery starts over. |
| The Mac sleeps between the check and the end of writing an index or snapshot | A prune in that time is missed | The lock is checked again after the write. If files are missing by then, the engine removes the file it just wrote and stops. Remaining risk: if the connection is also gone, it cannot remove the file. The monthly check finds missing data. |
| Another thread writes a pack during the comparison | The pack looks missing and the backup restarts without need | The expected list is copied before the files are listed, and a pack is added only after it was written. |
| A pack was written before the sleep, but not yet on the expected list | A prune removes it and the comparison does not notice | A pack whose write overlaps with step 3 forces another comparison before the next index or snapshot. |
| Another computer adds a pack and an index while this run starts, and prunes them during the sleep | The loaded index names a pack that is gone, and the pack was never on the expected list | Every index file that is loaded is on the list. A prune that removes a pack also replaces the index file that names it. |
| The run is stopped while a thread waits to write an index or snapshot | A half-written file | No new write can start between removing the lock and the end of the process. |
| The exclusive lock of a running prune is damaged | The engine does not notice the prune | Accepted. Lock files are written under a temporary name first, and restic starts no new prune beside a damaged lock. |
| A listing is incomplete without an error | The backup restarts without need | This fails safe: only missing names stop a run, extra names never do. |
| The restart repeats forever | Load on the Mac and the server | The app restarts each kind of backup at most once. A scheduled run that fails then waits 15 minutes. |
| The clock is set back or forward | A stale lock looks fresh, or a fresh one looks stale | The clock that is used does not follow the set time. |
| Someone with write access to the repository removes or forges locks | The engine works next to a prune | Not new: such a person can also delete the backups. |
| The connection error of a sleeping Mac hides a real problem | A lasting problem stays quiet | The error keeps its existing classification. The overview now shows interrupted attempts, and three in a row still give a warning. |
| The comparison costs time on a slow server | The backup pauses | It lists names only, as every run does at its start. Other threads continue meanwhile. |

## Not included

- Continuing after the connection dropped. The backup starts again. Data that was already sent and
  listed in an index is not sent again.
- Keeping the Mac awake with the lid closed. macOS decides that.

## Tests

- `Engine/tests/locks.sh` pauses the engine with SIGSTOP for longer than a shortened stale time, locally
  and over SFTP. It continues and saves a snapshot when nothing changed. It exits with code 11 and saves
  nothing when a prune ran during the pause. `restic check --read-data` passes after both.
  Over SFTP it also stops with code 1 when the connection was cut during the pause.
- Unit tests cover the comparison, the retry after a passing error, a pack written during the sleep, and
  exclusive locks.
- Swift tests cover the count of interrupted attempts and the text for changed backups.
