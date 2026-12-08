#!/bin/bash
# Tests _lock_apply (script/deploy.sh), which apply and prune take first: a second
# one stops with a message while the first holds .cache/apply.lock, and gets the
# lock once the first is done. Needs flock (util-linux).
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
. "$HERE/lib.sh"
# shellcheck source=script/common.sh
. "$HERE/../script/common.sh"
# shellcheck source=script/funcs.sh
. "$HERE/../script/funcs.sh"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT

rc=0; out=$( (_lock_apply; echo locked) ) || rc=$?
check "free: takes the lock" "0|locked" "$rc|$out"
check "free: the lock file is in .cache" "yes" "$([[ -f "$ROOT/.cache/apply.lock" ]] && echo yes || echo no)"

# Another apply holds it
mkfifo "$ROOT/held"
( exec 8> "$ROOT/.cache/apply.lock"; flock 8; echo > "$ROOT/held"; exec sleep 30 ) &
holder=$!
read -r < "$ROOT/held"
rc=0; out=$( (_lock_apply; echo locked) ) || rc=$?
check "held: stops with exit 1" "1" "$rc"
check "held: says why" "Error: another apply or prune is running on this host (it holds .cache/apply.lock); try again once it has finished." "$out"
kill "$holder"
wait "$holder" 2> /dev/null || true

rc=0; out=$( (_lock_apply; echo locked) ) || rc=$?
check "released: takes the lock again" "0|locked" "$rc|$out"

# Held for the rest of the process that took it: another process can't
out=$( (_lock_apply; bash -c 'exec 9> "$1"; flock -n 9 && echo got || echo busy' _ "$ROOT/.cache/apply.lock") )
check "held until exit: another process can't take it" "busy" "$out"

# No flock: stops rather than run unlocked
mkdir "$ROOT/bin"
ln -s "$(command -v mkdir)" "$ROOT/bin/mkdir"
rc=0; out=$( (PATH=$ROOT/bin; _lock_apply; echo locked) ) || rc=$?
check "no flock: stops with exit 1 and says so" "1|Error: flock (util-linux) is needed to keep two applies from running at once; install it and try again." "$rc|$out"

finish
