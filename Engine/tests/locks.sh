#!/bin/bash
# The engine's lock must stop `restic prune`, and `restic unlock` must remove the lock of an engine
# that was killed. After a pause as long as a night's sleep, the engine must continue when nothing
# changed, and stop when data was pruned or the connection is gone. Needs restic on PATH.
set -euo pipefail

bin=${NL_ENGINE:-"$(cd "$(dirname "$0")/.." && pwd)/target/release/nl-engine"}
work=$(mktemp -d /tmp/nl-engine-locks.XXXXXX)
work=$(cd "$work" && pwd -P)
src=$work/src repo=$work/repo
export NL_ENGINE_PASSWORD=test RESTIC_PASSWORD=test
fail=0
sftp=()
if [ "${NL_ENGINE_SFTP:-}" = 1 ]; then sftp=(--ssh-json '["/usr/libexec/sftp-server"]'); fi

mkdir -p "$src"
head -c 400000000 /dev/urandom > "$src/big"
restic -r "$repo" init -q

wait_for_lock() {
  for _ in $(seq 100); do [ -n "$(ls "$repo/locks")" ] && return 0; sleep 0.05; done
  return 1
}

"$bin" backup ${sftp[@]+"${sftp[@]}"} --repo "$repo" --host h --force "$src" > /dev/null &
pid=$!
wait_for_lock || { echo "FAIL  engine wrote no lock"; fail=1; }
if restic -r "$repo" prune > "$work/prune.txt" 2>&1; then
  echo "FAIL  prune ran while the engine worked"; fail=1
else
  grep -q locked "$work/prune.txt" && echo "ok    prune refused while the engine works" || { echo "FAIL  prune failed otherwise"; cat "$work/prune.txt"; fail=1; }
fi
wait "$pid" && echo "ok    engine finished" || { echo "FAIL  engine failed"; fail=1; }
[ -z "$(ls "$repo/locks")" ] && echo "ok    lock removed at exit" || { echo "FAIL  lock left"; fail=1; }

"$bin" backup ${sftp[@]+"${sftp[@]}"} --repo "$repo" --host h --force "$src" > /dev/null &
pid=$!
wait_for_lock
kill -9 "$pid"; wait "$pid" 2>/dev/null || true
restic -r "$repo" unlock -q
[ -z "$(ls "$repo/locks")" ] && echo "ok    restic unlock removes a killed engine's lock" || { echo "FAIL  unlock left the lock"; fail=1; }

"$bin" backup ${sftp[@]+"${sftp[@]}"} --repo "$repo" --host h --force "$src" > /dev/null &
pid=$!
wait_for_lock
kill -TERM "$pid"
rc=0; wait "$pid" || rc=$?
[ "$rc" = 130 ] && echo "ok    SIGTERM gives exit code 130" || { echo "FAIL  SIGTERM exit code $rc"; fail=1; }
[ -z "$(ls "$repo/locks")" ] && echo "ok    lock removed on SIGTERM" || { echo "FAIL  lock left after SIGTERM"; fail=1; }

# Starts a backup with a lock that is stale after 2 seconds, and pauses it once it has written a pack.
start_and_pause() {
  local before
  before=$(find "$repo/data" -type f | wc -l)
  head -c 400000000 /dev/urandom > "$src/big"
  NL_ENGINE_LOCK_STALE=2 "$bin" backup ${sftp[@]+"${sftp[@]}"} --repo "$repo" --host h --force "$src" > /dev/null 2> "$work/err.txt" &
  pid=$!
  for _ in $(seq 500); do
    [ "$(find "$repo/data" -type f ! -name '*-tmp-*' | wc -l)" -gt "$before" ] && break
    sleep 0.01
  done
  kill -STOP "$pid" || { echo "FAIL  the backup ended before the pause"; fail=1; }
  sleep 3
}
snapshots() { find "$repo/snapshots" -type f | wc -l | tr -d ' '; }
ends_with() {
  rc=0; wait "$pid" || rc=$?
  [ "$rc" = "$1" ] && echo "ok    $2" || { echo "FAIL  $2: exit code $rc"; cat "$work/err.txt"; fail=1; }
  [ -z "$(ls "$repo/locks")" ] || [ "${3:-}" = lock-stays ] || { echo "FAIL  $2: lock left"; fail=1; }
}

n=$(snapshots)
start_and_pause
restic -r "$repo" unlock --remove-all -q
kill -CONT "$pid"
ends_with 0 "continues after a long pause"
[ "$(snapshots)" = $((n + 1)) ] || { echo "FAIL  no snapshot after the pause"; fail=1; }

n=$(snapshots)
start_and_pause
restic -r "$repo" unlock --remove-all -q
restic -r "$repo" prune -q
kill -CONT "$pid"
ends_with 11 "stops when data was pruned during the pause"
grep -q "changed while the Mac slept" "$work/err.txt" || { echo "FAIL  no reason given"; cat "$work/err.txt"; fail=1; }
[ "$(snapshots)" = "$n" ] || { echo "FAIL  saved a snapshot after a prune"; fail=1; }

if [ "${NL_ENGINE_SFTP:-}" = 1 ]; then
  start_and_pause
  pkill -KILL -P "$pid"
  kill -CONT "$pid"
  ends_with 1 "stops when the connection dropped during the pause" lock-stays
  grep -qi "SFTP connection ended\|closed its input\|broken pipe" "$work/err.txt" || { echo "FAIL  no connection error"; cat "$work/err.txt"; fail=1; }
  restic -r "$repo" unlock -q
fi

restic -r "$repo" check --read-data -q && echo "ok    restic check" || fail=1
[ "$fail" = 0 ] && rm -rf "$work"
exit "$fail"
