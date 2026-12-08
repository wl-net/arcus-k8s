#!/bin/bash
# Tests _lock_apply (script/deploy.sh), which apply and prune take first: a second
# one against the same cluster stops with a message while the first holds the
# lock, from whichever checkout, and gets it once the first is done. The lock is
# named from the cluster's API server URL, read from a stubbed kubectl; without
# one it falls back to the checkout's .cache/apply.lock. Needs flock (util-linux).
set -euo pipefail
shopt -s inherit_errexit
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
. "$HERE/lib.sh"
# shellcheck source=script/common.sh
. "$HERE/../script/common.sh"
# shellcheck source=script/funcs.sh
. "$HERE/../script/funcs.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export XDG_CACHE_HOME=$WORK/cache
mkdir "$WORK/a" "$WORK/b"
ROOT=$WORK/a

# kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}'
SERVER=https://192.0.2.10:6443
function stub_kubectl() {
  [[ "$*" == "config view --minify -o jsonpath={.clusters[0].cluster.server}" ]] || { echo "stub: $*" >&2; return 99; }
  [[ "$SERVER" != fail ]] || { echo "error: current-context must exist in order to minify" >&2; return 1; }
  printf '%s' "$SERVER"
}
KUBECTL=stub_kubectl

# Holds the lock file $1 in the background until killed
function hold() {
  rm -f "$WORK/held"
  mkfifo "$WORK/held"
  ( if exec 8> "$1" && flock 8; then echo > "$WORK/held"; exec sleep 30; fi; echo > "$WORK/held" ) &
  holder=$!
  read -r < "$WORK/held"
}
function release() {
  kill "$holder"
  wait "$holder" 2> /dev/null || true
}

rc=0; out=$( (_lock_apply; echo locked) ) || rc=$?
check "free: takes the lock, quietly" "0|locked" "$rc|$out"
LOCK_A=$(find "$XDG_CACHE_HOME/arcus-k8s" -name 'apply-*.lock' 2> /dev/null || true)
check "free: one lock file in the cache, named from a hash" "yes" \
  "$([[ "$LOCK_A" =~ ^$XDG_CACHE_HOME/arcus-k8s/apply-[0-9a-f]{16}\.lock$ ]] && echo yes || echo "no: $LOCK_A")"
[[ -n "$LOCK_A" ]] || LOCK_A=$WORK/missing.lock  # so the checks below fail rather than stop
check "free: nothing in the checkout" "no" "$([[ -e "$ROOT/.cache" ]] && echo yes || echo no)"

# Another apply against the same cluster holds it, from another checkout
hold "$LOCK_A"
rc=0; out=$( (ROOT=$WORK/b _lock_apply; echo locked) ) || rc=$?
check "held from another checkout: stops with exit 1 and says why" \
  "1|Error: another apply or prune against this cluster (https://192.0.2.10:6443) is running on this host (it holds ${LOCK_A}); try again once it has finished." \
  "$rc|$out"
rc=0; out=$( (SERVER=https://192.0.2.20:6443; _lock_apply; echo locked) ) || rc=$?
check "held: an apply against another cluster goes ahead" "0|locked" "$rc|$out"
check "held: the other cluster has a lock file of its own" "2" "$(find "$XDG_CACHE_HOME/arcus-k8s" -name 'apply-*.lock' 2> /dev/null | wc -l)"
release

rc=0; out=$( (ROOT=$WORK/b _lock_apply; echo locked) ) || rc=$?
check "released: takes the lock again" "0|locked" "$rc|$out"

# Held for the rest of the process that took it: another process can't take it,
# and the process itself can take it again (apply after arcuscmd's own call)
out=$( (_lock_apply; bash -c 'exec 9> "$1"; flock -n 9 && echo got || echo busy' _ "$LOCK_A") )
check "held until exit: another process can't take it" "busy" "$out"
rc=0; out=$( (_lock_apply; first=$_ARCUS_APPLY_LOCK; _lock_apply; echo "again $((first == _ARCUS_APPLY_LOCK))") ) || rc=$?
check "held by this process: taking it again returns at once" "0|again 1" "$rc|$out"

# No API server: the checkout's lock, and says so
WARN="Warning: couldn't read the cluster's API server from kubectl's config, so only applies from this checkout are kept out (.cache/apply.lock)."
for server in fail ""; do
  rc=0; out=$( (SERVER=$server; _lock_apply; echo locked) ) || rc=$?
  check "no server (${server:-empty}): the checkout's lock, with a warning" "0|$WARN|locked" "$rc|${out//$'\n'/|}"
done
check "no server: the lock file is in .cache" "yes" "$([[ -f "$ROOT/.cache/apply.lock" ]] && echo yes || echo no)"
hold "$ROOT/.cache/apply.lock"
rc=0; out=$( (SERVER=fail; _lock_apply; echo locked) ) || rc=$?
check "no server, held: stops with exit 1 and says why" \
  "1|$WARN|Error: another apply or prune from this checkout is running on this host (it holds ${ROOT}/.cache/apply.lock); try again once it has finished." \
  "$rc|${out//$'\n'/|}"
release

# arcuscmd.sh takes the lock before the Discord notice, so a run turned away
# posts nothing (apply's and prune's own calls then return at once)
function first_of() {
  sed -n "/^$1)\$/,/^  ;;\$/p" "$HERE/../arcuscmd.sh" | grep -o '_lock_apply\|_notify_start' | head -1
}
check "arcuscmd.sh apply: the lock before the notice" "_lock_apply" "$(first_of apply)"
check "arcuscmd.sh prune: the lock before the notice" "_lock_apply" "$(first_of prune)"

# No flock: stops rather than run unlocked
mkdir "$WORK/bin"
ln -s "$(command -v mkdir)" "$WORK/bin/mkdir"
rc=0; out=$( (PATH=$WORK/bin; _lock_apply; echo locked) ) || rc=$?
check "no flock: stops with exit 1 and says so" "1|Error: flock (util-linux) is needed to keep two applies from running at once; install it and try again." "$rc|$out"

finish
