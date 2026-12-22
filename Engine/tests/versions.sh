#!/bin/bash
# `nl-engine versions` must list an item in every snapshot that has it, with an ID that changes only when
# the content does, and must change nothing in the repository. Needs restic on PATH.
set -euo pipefail

bin=${NL_ENGINE:-"$(cd "$(dirname "$0")/.." && pwd)/target/release/nl-engine"}
work=$(mktemp -d /tmp/nl-engine-versions.XXXXXX)
work=$(cd "$work" && pwd -P)
src=$work/src repo=$work/repo
export NL_ENGINE_PASSWORD=test RESTIC_PASSWORD=test
fail=0
sftp=()
if [ "${NL_ENGINE_SFTP:-}" = 1 ]; then sftp=(--ssh-json '["/usr/libexec/sftp-server"]'); fi

check() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: got '$2', expected '$3'"; fail=1; fi; }
snap() { restic -r "$repo" backup -q --host h --tag "${1:-t}" "$src"; }
versions() { "$bin" versions ${sftp[@]+"${sftp[@]}"} --repo "$repo" --cache-dir "$work/cache" --tag t -- "$1"; }
# Numbers the different IDs in order of appearance, for example `file:1 file:2 file:1`.
groups() {
  versions "$1" | python3 -c '
import json,sys
ids={}; out=[]
for l in sys.stdin:
    o=json.loads(l)
    if o["type"]=="version": out.append("%s:%d" % (o["kind"], ids.setdefault(o["id"], len(ids)+1)))
print(" ".join(out))'
}

odd=$(printf 'we[i]rd*\n\xe2\x80\xa8"\\.txt')
accented="$src/caf"$(printf '\xc3\xa9')
mkdir -p "$src/dir/sub"
restic -r "$repo" init -q
echo one > "$src/dir/file"; echo x > "$src/dir/sub/same"; echo a > "$src/$odd"; echo x > "$accented"; ln -s /etc "$src/link"
snap
echo two > "$src/dir/file"; snap
touch -t 202001010000 "$src/dir/file"; snap
echo skipped > "$src/dir/file"; snap other
echo one > "$src/dir/file"; ln -sfn /tmp "$src/link"; echo b > "$src/$odd"; snap
rm "$src/dir/file"; snap
mkdir "$src/dir/file"; snap

before=$(cd "$repo" && find . -type f | sort | shasum)
check "a file that changed, changed back, went and became a folder" "$(groups "$src/dir/file")" "file:1 file:2 file:2 file:1 dir:3"
check "an unchanged file" "$(groups "$src/dir/sub/same")" "file:1 file:1 file:1 file:1 file:1 file:1"
check "an unchanged folder" "$(groups "$src/dir/sub")" "dir:1 dir:1 dir:1 dir:1 dir:1 dir:1"
check "a link" "$(groups "$src/link")" "symlink:1 symlink:1 symlink:1 symlink:2 symlink:2 symlink:2"
check "a name with odd characters" "$(groups "$src/$odd")" "file:1 file:1 file:1 file:2 file:2 file:2"
check "an accented name in composed form" "$(groups "$accented")" "file:1 file:1 file:1 file:1 file:1 file:1"
check "an item that never existed" "$(groups "$src/nope")" ""
check "a path below a file" "$(groups "$src/dir/sub/same/x")" ""
for bad in "dir/file" "$src/dir/../dir/file" "/"; do
  rc=0; versions "$bad" > /dev/null 2>&1 || rc=$?
  check "refuses $bad" "$rc" 1
done
check "the repository is unchanged" "$(cd "$repo" && find . -type f | sort | shasum)" "$before"

[ "$fail" = 0 ] && rm -rf "$work"
exit "$fail"
