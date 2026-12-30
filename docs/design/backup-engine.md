# Backup engine: rustic for backups, with incremental snapshots

## Goal

Backups should take seconds when little changed, instead of a full walk of the home folder.

- Most backups are *incremental*. Nine Lives reads only the folders that FSEvents reports as changed and
  splices them into the last snapshot. This is the technique from `rustic-spike.md`.
- A periodic *full sweep* walks everything, as backups do today. It catches anything FSEvents missed.
- Both are done by one program, `nl-engine`, built on rustic_core. Both produce the same snapshot for the
  same files, so a sweep after an incremental backup changes only what really changed.
- restic stays for everything else: `init`, `snapshots`, `ls`, `restore`, `forget`, `prune`, `check`,
  `unlock`, `cat config` and `stats`. Repositories stay plain restic repositories, readable with restic alone.

## Why one program for both kinds of backup

- **Same metadata.** restic and rustic write different folder metadata for the same files, for example
  atime. If restic made the sweeps, every sweep after an incremental backup would rewrite every tree.
- **Same exclude rules.** The splice must leave out exactly what the sweep leaves out. One filter module
  in one program guarantees that.
- **No extra binaries.** One Rust binary next to restic, instead of rustic, nl-splice and an SFTP helper.

## nl-engine

A Rust command-line program in `Engine/`. It uses rustic_core 0.14.0 with a small patch (see below).
Arguments and JSON output are a private protocol between Nine Lives and the engine. Swift and Rust both
test against it.

```
nl-engine backup  --repo R [--ssh-json A] --tag T --host H [--parent ID] [--force] [filters] SOURCE...
nl-engine splice  --repo R [--ssh-json A] --tag T --host H --parent ID --changed FILE [filters] SOURCE...
nl-engine size    --repo R [--ssh-json A]
nl-engine browse  --repo R [--ssh-json A] --tag T [--repository-id ID]
nl-engine sample  --repo R [--ssh-json A] --parent ID
nl-engine audit   --repo R [--ssh-json A] --parent ID --watch PATH ... [--compare-before UNIX_SECONDS] [filters] -- SOURCES
nl-engine explain --watch PATH [filters] -- SOURCES
nl-engine versions --repo R [--ssh-json A] --tag T -- PATH
```

- `size` adds up the sizes of the repository's files, as the backend lists them, and prints
  `{"type":"size","bytes":N}`. It needs no password and takes no lock, because it reads only the file
  list. It replaces `restic stats --mode raw-data`, which opens every tree of every snapshot and took
  longer than the backup itself on a slow server.
- `versions` lists one item in every snapshot. See [versions.md](versions.md).

- `--ssh-json` is the ssh command as a JSON array of arguments. The engine runs it directly, never
  through a shell.
- `--parent` is required to be used. The engine looks it up by ID, not by host and paths, and fails when it
  does not exist. rustic's own parent lookup by host, label and paths is switched off, because it silently
  drops a parent whose paths differ (for example after a source was added).
- Sources are made absolute, sorted and de-nested (a source inside another source is dropped) before use.
  Both commands get the same sources, so the snapshot's `paths` are the same.

Filters, the same for both commands:

- `--exclude P`: a restic exclude pattern, `!P` takes back an earlier match, as in restic.
- `--exclude-if-present SPEC`, `--exclude-caches` and `--one-file-system`, as in restic.

The password comes from the environment (`NL_ENGINE_PASSWORD`), never from an argument. The cache folder
comes from `--cache-dir`, so it stays inside the app's own cache folder. Exit codes follow restic, so
`ResticExit` keeps working:

| Exit code | Meaning |
|---|---|
| 0 | done |
| 3 | done, but some files could not be read |
| 1 | failed, and no snapshot was written |
| 11 | the repository is locked by another process, or it was pruned while the Mac slept |
| 130 | stopped by a signal |

### Filter (`filter.rs`)

This is a port of restic 0.18's `internal/filter`, so the patterns Nine Lives writes keep their meaning.
It is used exactly as restic's backup uses it:

- Each item is checked with `filter.List` on its absolute path. An excluded folder is never entered. A
  later `!P` only takes back a match of that same item; it cannot reach inside an excluded folder.
- Malformed patterns stop the run before it starts, as in restic.
- A marker (`--exclude-if-present name[:header]`) excludes every item in the folder that holds it, except
  the marker itself. The folder and the marker stay in the snapshot, as in restic. With a header, the
  marker must start with exactly those bytes. `--exclude-caches` is the marker
  `CACHEDIR.TAG:Signature: 8a477f597d28d172789f06886806bc55`.
- `--one-file-system` keeps a mount point as a folder, but nothing inside it, as in restic.

The tests run 12,000 cases whose answers restic itself computed (`Engine/tests/filtergen`), plus restic's
own test cases.

Nine Lives passes paths from `pathChoices` as patterns. Today these are not escaped, so a folder named
`Photos [2020]` is never matched. Swift escapes `\`, `[`, `]`, `*` and `?` in them. This also fixes it for
restic.

### Walker (`walk.rs`)

The walker reads folders itself with `std::fs::read_dir`, sorts the names by bytes, and makes each node with
rustic's public `LocalSourceSaveOptions::map_entry`. It does not follow symbolic links. It can list one
folder (for a splice) or a whole tree (for a sweep).

A sweep wraps the walker in a `ReadSource` and passes it to rustic's public `Repository::archive`, the same
archiver `rustic backup` uses. That archiver needs a strict order, which the walker guarantees and checks:

- items in depth-first order, names in byte order, each folder's node directly followed by its contents;
- the source roots themselves are not emitted, as in rustic's `LocalSource`, so their nodes are
  placeholders in both sweep and splice;
- sources sorted and not nested.

The walker leaves out the extended attribute `com.apple.data-container-personality`. macOS puts it on each
folder in `~/Library/Containers`, at up to 8.5 MB per folder. With it, that folder's
listing was about 900 MB, stored again on every backup that touched the folder. A splice also removes it from
nodes it copies from an older snapshot. Plain restic still stores it, so a sweep and `restic backup` differ
there.

A folder is opened before its node is emitted. If it cannot be read, the folder is left out and an error is
reported. restic does the same, and an empty folder in a snapshot would look like lost data at restore.

### Splice (`splice.rs`)

As in the spike, with these changes:

- **Recursive entries.** A line `R <path>` in the change file means "this folder and everything below it".
  Every subfolder is then listed as well, but unchanged files still keep their content. This is how
  FSEvents' `MustScanSubDirs` is handled.
- **No temporary snapshot.** The patch adds a narrow call that chunks and packs one file's content and
  returns its node. There is no second open of the repository and no snapshot to delete, which also makes
  append-only servers work. One indexer is shared, and the order is: data packs, index, trees, snapshot.
- **Same filter and walker.** The splice lists folders with the sweep's walker and filter, so it cannot
  disagree with a sweep about what is in a folder.
- **Large folders.** On first lookup in a stored folder with more than 16 entries, the splice indexes
  decoded filenames by their position in the tree. Each lookup then takes constant time on average.
  The in-memory index lasts for one backup. It preserves tree order and handles unsorted snapshots.
- **Progress.** A splice counts entries as it reads their metadata, including unchanged entries.
  Reading changed contents updates the byte count without counting the same entries again.
- **Hard links.** When a changed file has more than one link, the splice reports it. Swift then makes the
  next backup a sweep, because the other links may be in folders FSEvents did not report.
- **Summary.** The snapshot gets a restic-style summary: the parent's totals plus the changes. So Nine
  Lives can show the number of files and their size after a splice, as after a sweep.

### Output

There is one JSON object per line on standard output:

- `{"type":"progress","files":N,"bytes":N,"path":"..."}`, at most four times a second.
- `{"type":"folder","path":"/a/b/","items":N}`, for each folder the walker lists. It feeds the folder index.
- `{"type":"error","path":"...","message":"..."}`, for unreadable files and folders.
- `{"type":"summary","snapshot_id":"...","kind":"backup|splice","files":N,"bytes":N,"files_new":N,`
  `"files_changed":N,"data_added":N,"data_added_packed":N,"duration":S,"hard_links_changed":bool}`.
- `{"type":"sample","snapshot_id":"...","sample":[{"path":"...","size":N}]}` from the sample command.

Verification asks for up to 50 regular files (1 byte to 20 MB) by random walks through the latest
snapshot. Two slots favour the newest files encountered. The remaining picks are spread over
the random sample. Restic verifies restored bytes against the recorded content hashes. Each
successful check advances a per-disk pack partition (1/100 through 100/100). A matching sample from an older engine
or restic is still usable. If sampling fails or finds nothing, verification samples a streaming restic listing in memory.

### Backup maintenance

Nine Lives applies retention after every backup. It runs a standalone prune every seven days per
destination, or sooner under space pressure. A standalone prune also reclaims data from earlier
retention passes when no snapshots expire today. New repositories start the interval at creation.
Existing repositories with no recorded date are due immediately. Failed pruning leaves the date unchanged.

Full backups and prune runs measure repository size. Quick backups with a previous measurement
add the packed bytes to that estimate. Repository metadata and changes by other clients can make
the estimate drift. Space recovery uses actual free space or a reported out-of-space failure.
The app logs phase durations in the `backup` category of `com.ninelives.app`.

### SFTP (`sftp.rs`)

Pack listings for lock checks and size measurement use up to 16 concurrent directory handles
on one connection. A worker error fails the listing.

The engine runs the ssh command from `--ssh-json` (Nine Lives' `SSHOptions`, unchanged) and speaks SFTP over
its standard input and output. It has its own small synchronous SFTP version 3 client (about 700 lines)
instead of an async crate, because rustic calls the backend from plain threads. It implements rustic's
public `ReadBackend` and `WriteBackend` traits with restic's file layout.

- **Atomic writes.** Files are written to a temporary name in the same folder, as restic's SFTP backend
  does, synced with `fsync@openssh.com` when offered, and then renamed. The engine uses
  `posix-rename@openssh.com` when the server offers it. Listings ignore temporary names and remove those
  older than a day.
- **Threads.** Every request has an ID. One thread reads all answers and hands each to the thread that
  waits for it. Reads and writes of one file keep 32 requests in flight, with the sizes the server
  announces in `limits@openssh.com`, so speed is not limited by round trips.
- **Timeouts.** Each request has a timeout of 120 seconds, both for sending (the pipe is non-blocking) and
  for the answer. A hung server ends the run with an error instead of waiting forever.
- **Tests** run the client against OpenSSH's `sftp-server` directly, without sshd, and through a proxy
  that drops the connection or stops answering halfway through an upload.
- It uses the same known-hosts file and key as today, and never prompts.

### Locks

restic tells other processes "I am using this repository" with a file in `locks/`. rustic does not. The
engine writes restic-format lock files through the raw backend, so no new rustic file type is needed:

- The lock holds the real host name and the engine's process ID, so `restic unlock` can tell when it is
  stale.
- It is not exclusive, like the lock of `restic backup`. Acquiring follows restic: check for an exclusive
  lock, write ours, wait, check again. An exclusive lock means exit code 11. The index is loaded after
  the lock is taken.
- Every five minutes a new lock file is written and the old one deleted, because lock files are named after
  their content.
- When the lock was not refreshed in time, for example while the Mac slept, the engine takes a new one and
  checks that no pack or index file it relies on is gone. If one is, it stops at once. See
  [survive-sleep.md](survive-sleep.md).
- On exit, and on SIGINT or SIGTERM, the engine removes its lock. Swift sends the signal to the engine only,
  and stops ssh after the engine has exited or the grace period has passed.

### Cache

The engine and restic share one cache folder. Both use the layout `<cache-dir>/<repository ID>/{data,index,snapshots}/<xx>/<id>`,
cache the same files (index, snapshots, packs with trees) byte for byte, and write each file under a
temporary name before renaming it, so neither sees a half-written file. Each skips the other's temporary
names. Sharing halves the cache: before, both kept a copy of the same tree packs. The app deletes the old
`nl-engine` cache folder on start.

rustic only removes packs that are gone from the repository during `check`. So the engine trims the cache
itself: after it holds its lock, it lists the repository's packs and deletes every cached pack
that is not in the list. The lock keeps prune out while the list is made and used. After a long
sleep, see [survive-sleep.md](survive-sleep.md).

- Only regular files named with 64 hex characters, in `<cache-dir>/<repository ID>/data/<xx>/`, are
  deleted. Links are never followed.
- If listing fails, or returns no packs, nothing is deleted. Errors go to stderr and never fail the backup.
- A wrongly deleted file costs one download. The cache never decides what goes into a snapshot.
- The cache is scoped by repository ID. Two repositories with the same ID (a copied repository) would share
  one cache folder, and each would drop the other's packs. That only costs downloads.

### rustic_core patch

The patch is kept small and could be proposed upstream:

1. `Repository::save_trees` and `Repository::save_snapshot` (from the spike).
2. `Repository::file_saver()`: a handle that chunks and packs a reader's content for a given node and
   returns the node with its content, plus `finalize()`. It shares one indexer with `save_trees`.

## Nine Lives

### Choosing incremental or full

After each successful backup, Nine Lives stores an *incremental state* per disk and server:

- the snapshot ID;
- the FSEvents ID taken just before that backup began;
- the UUID of each source volume (`FSEventsCopyUUIDForDevice`);
- a hash of the sources and the filter arguments;
- when the last sweep was, and when the last sweep with `--force` was;
- the permissions state (Full Disk Access).

The state lives in the app's state file next to `KnownDisk`. Before a backup, Nine Lives replays FSEvents
since the stored ID for the source paths, with `kFSEventStreamCreateFlagWatchRoot`, until `HistoryDone`.
Event paths are made canonical with `realpath`. Paths that the filter excludes are dropped before
counting. Then:

| Situation | Backup |
|---|---|
| No state, or the newest snapshot in the repository is not the stored one | full |
| Sources or filters changed (different hash) | full |
| A source volume has a different UUID, or the event ID went back | full |
| A source is not on the internal startup volume | full |
| An event has `RootChanged`, `Mount`, `Unmount`, `EventIdsWrapped`, `UserDropped` or `KernelDropped` | full |
| More than 50,000 changed folders remain after filtering | full |
| The last sweep is older than 7 days | full |
| The previous splice changed a hard-linked file | full |
| The permissions state changed since the last sweep | full |
| Otherwise | incremental, with `MustScanSubDirs` paths as recursive entries |

A full sweep is run with `--force` (all file content read again) when the last forced sweep is more than
30 days old and the Mac is on mains power.

If a splice fails for a reason other than cancellation or a connection problem, the same run retries at once
as a full sweep, and the failure is logged in the backup notes.

### Swift changes

- `ResticKit/Engine.swift`: runs nl-engine with the same `ProcessRunner`, environment, priority handling and
  error mapping as restic, and parses the JSON lines above.
- `NineLivesCore/ChangeTracker.swift`: FSEvents collection, and the decision table above as a pure
  function so it can be tested.
- `BackupEngine.runBackup`: calls the engine instead of `restic backup`. The folder index comes from the engine's output.
- **Folder index after a splice:** the folder index needs every folder, and a splice lists only a few. After
  a splice, Nine Lives keeps the index of the last sweep and accepts it for snapshots that were spliced from it.
- **Notes after a splice:** a splice reports only problems in the folders it read. Folders that could not be
  read at the last sweep are still missing from the snapshot. So the notes of a splice also repeat the
  unreadable items from the last sweep that are not inside a folder this splice read.
- **Activity:** the history shows "Quick backup" for incremental runs and "Full backup" for sweeps.
- **Logging:** the reason for each full sweep is logged. When a sweep follows a splice and still finds new
  or changed files, that is logged too, because it means FSEvents missed something.
- **Fallback:** a hidden setting `useResticBackup` runs `restic backup` as before, for one release.
- **Bundling:** `scripts/bundle.sh` builds nl-engine for the target architecture and signs it like restic.
  CI runs `cargo test`, the comparison tests and `swift test`. The release workflow builds it for both
  architectures.

### Upgrade

The first engine sweep of a repository made by restic reads no file data, because rustic matches files
with restic's parent. Only symbolic links count as changed once, and they have no content. It does write every tree again, because the folder metadata differs. These trees
are kept until the old restic snapshots expire. This is a one-off cost, measured before release.

## Threat model

What must be protected:

- Every file that should be in a backup is in it, with the right content. A missing or stale file is
  found only at restore time.
- The repository stays consistent and readable with plain restic.
- The repository password and the SSH key stay secret.
- The server learns nothing beyond what restic already shows it (sizes and timing of encrypted files).

| Threat | Mitigation |
|---|---|
| FSEvents misses a change, so a snapshot keeps an old file | Full sweep on every condition in the table above, and at least every 7 days. A sweep compares every file's metadata with the parent, so it repairs any missed change. Misses are logged |
| A splice bug keeps a wrong node, and every later sweep trusts it | The parent is never changed. CI compares splices with sweeps by root tree ID over many cases. Monthly verification restores random files and runs `check --read-data-subset`. A monthly `--force` sweep reads all file data again, so wrong content cannot survive for long |
| The engine's filter and restic's disagree, so files are silently left out | The filter is a port of restic's, tested against 12,000 answers computed by restic. A test backs up one tree with both programs and compares `restic ls` |
| The archiver gets items out of order and silently misses the parent or duplicates names | The walker sorts and checks the order, and sources are de-nested. Tests with names such as `a`, `a-b`, `a.txt`, `a/b` and non-ASCII names |
| The parent is silently dropped, so a sweep re-reads everything | The parent is looked up by ID. If it is not used, the snapshot is still complete, and the engine's warning goes into the backup's notes |
| An unreadable folder is stored as an empty folder | The folder is opened before its node is written. If that fails it is left out and reported |
| A hard-linked file changes through a folder that was not reported | The splice reports changed files with several links, and the next backup is a sweep |
| Another process prunes while the engine writes | Restic-format lock with the real host and process ID, refreshed. The engine refuses to start with an exclusive lock. After its lock went stale it continues only when no file is gone |
| Crash or kill halfway | Data packs, then index and trees, are written before the snapshot, which is one file. Nothing refers to unfinished packs. The next prune removes them. `restic unlock` sees the dead process and removes the lock |
| SFTP connection drops while writing | Temporary name, then rename. A file is only listed under its final name once complete |
| SFTP server hangs | A timeout on every request |
| Man in the middle on SFTP | The same ssh command as today: own known-hosts file, `StrictHostKeyChecking=accept-new`, key only (`IdentitiesOnly`, `IdentityAgent=none`), no prompts |
| Shell injection through the ssh command | The command is passed as a JSON array and run without a shell |
| Password exposure | From the environment only, never in arguments, logs or JSON output. The environment of the child is built from scratch, as for restic. The engine removes the password from the environment of ssh, so a `ProxyCommand` in the user's ssh config cannot read it |
| File paths in the system log | Engine warnings and error summaries are logged with the default private level, so paths are redacted in `log show` unless the Mac is set to show private data |
| `NINELIVES_ENGINE` points at another binary | A development override, read from the app's own environment. Whoever can set that environment can already run code as the user |
| Change list or arguments point outside the sources | Paths must be absolute, without `.` or `..`, and inside a source. Links are stored, never followed |
| A malicious file name breaks the JSON or the notes | Paths are JSON-escaped by `serde_json`. Swift treats every path as data |
| Tampered repository on a server | As with restic: everything is encrypted and authenticated, and rustic checks each blob it reads. The repository ID check before each backup stays |
| Tampered dependency or build | Cargo.lock with checksums, `cargo build --locked` in CI and release, and the patch in this repository. Release builds are signed with the hardened runtime |
| Cache trimming deletes files outside the cache | Only 64-hex names in `<cache-dir>/<repository ID>/data/<xx>/`, regular files only, links not followed. The repository ID comes from the decrypted, authenticated config |
| restic and the engine disturb each other's cache files | Both write a temporary file and rename it, and each only deletes 64-hex names, never the other's temporary files. Every blob read from the cache is authenticated, so a damaged file is an error, never wrong data, and deleting a cached file only costs a download |
| A server hides packs, so the engine drops cached packs | The cache only saves downloads. An empty list deletes nothing, and a dropped pack is read from the server again |
| A skipped extended attribute is needed at restore | Only one attribute, by exact name, on folders that macOS's container manager owns. File content and all other attributes are kept. Residual risk: a restored container folder lacks it, and whether macOS recreates it is not tested |
| `size` reports a wrong number, because a server lies or prune runs at the same time | The number is only shown as "Backups use". Nothing is decided from it, and the next sweep or prune measures again |
| Resource exhaustion on a huge change list | The change list is deduplicated. Above 50,000 folders, Nine Lives does a sweep instead |
| The engine has a serious bug in the field | A hidden setting falls back to `restic backup` for one release |

## Tests

- **Rust unit tests:** filter (12,000 restic answers, restic's cases, Nine Lives' default rules), walker
  order, change-list normalisation, lock file format, JSON output.
- **Comparison tests** (`Engine/tests/compare.sh`): every scenario from the spike plus recursive entries,
  negated patterns, markers, `CACHEDIR.TAG`, unreadable folders, hard links, and names that sort
  differently as strings and as paths. Each splice must have the same root tree ID as a sweep of the same
  tree. A control case must fail. `restic check` runs at the end.
- **Cross-check with restic:** the same tree backed up by restic and by the engine with the default rules,
  markers, a folder with mode 000 and a path choice. `restic ls` must list the same paths.
- **Locks:** `restic prune` during an engine run must fail; `restic unlock` after `kill -9` of the engine
  must remove its lock. After a long pause the engine must continue, and it must stop when a prune ran
  or the connection dropped meanwhile.
- **Upgrade:** the engine's first sweep of a restic-made repository has no new files and adds only trees.
- **SFTP:** with `NL_ENGINE_SFTP=1` the comparison, cross-check and lock tests run over SFTP, with
  OpenSSH's `sftp-server` started directly instead of ssh. `sftp_faults.sh` puts a proxy in between that
  drops or stalls the connection. All of these run in CI.
- **Swift unit tests:** the incremental-or-full decision table, JSON parsing, notes carry-over, escaping of
  path choices.
- **Property tests:** `Engine/tests/splice_props.rs` builds random trees and applies random changes
  (files, folders, renames, deletions, links, markers, unreadable files). After each round, a splice over
  the folders FSEvents would report must give the same root tree and totals as a `--force` sweep. CI runs
  16 cases; set `PROPTEST_CASES` for more. In Swift, random cases check that any failed check gives a
  full backup, that the skipper never skips the way to a kept path, that it skips only what restic's
  matcher excludes, and the rules of `covers` and `canonical`.
- **End to end:** `scripts/e2e.sh` builds the app and mounts an APFS disk image. `EndToEndTests` then
  runs `BackupEngine` with the restic and nl-engine inside the app: a full backup, three rounds of quick
  backups with changes made right before each one, a run without changes, and a full backup after a rule
  change. After each round restic restores the newest snapshot, which must match the source, and
  `check --read-data` must pass.


## Folder coverage

After writing the snapshot, audit opens the finished repository read-only and looks up the
watched paths in that exact snapshot. It loads only the trees along those paths and the
watched directories. Counts are stored per disk. A daily quick-backup comparison independently
lists their immediate children using the backup filters, ignoring entries whose change or
modification times fall during the run. A mismatch invalidates the incremental baseline.
A full sweep already walks the sources, so it only needs the snapshot counts.
The explain command uses the same local filters and needs no repository credentials.

## Restore browsing

The browser opens a read-only session per location. It verifies the configured repository ID,
lists the tagged snapshots and keeps the tree index open. Each stdin line is a JSON object with
`snapshot`, `path` and `query` strings. An empty initial snapshot requests the dates. Paths are
relative to the snapshot root. An empty query lists one folder. A search walks that subtree
first, then the rest of the snapshot, skipping the already visited subtree. Replies are JSON
lines containing batches, progress and a terminal done, missing or failure message.

The engine keeps up to 16 MiB of decoded directory listings by tree ID in addition to the repository
index, the active traversal and the normal restic cache. Restore writes no SQLite catalog.
Changing locations or closing the window closes the session. Cancelling an active read interrupts
the worker and the next request can start a fresh session with the selected snapshot ID.
Concurrent browsing reads immutable trees without a repository lock. If retention removes the
snapshot or repacks its data, refresh to reopen the repository. File restores remain exclusive.
