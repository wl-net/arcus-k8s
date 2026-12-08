#!/bin/bash
# apply's kubectl diff runs this as KUBECTL_EXTERNAL_DIFF, with two directories
# (the live objects and the merged ones, a YAML file each). kubectl masks a
# Secret's data, but not its kubectl.kubernetes.io/last-applied-configuration
# annotation, which repeats the whole Secret as JSON, data included, and which
# diff prints whenever a change is near it (a label added, say). This copies both
# directories with that annotation's value replaced by '***', in every object
# (for the others it only repeats the object on one line), and prints diff -u -N
# of the copies, as kubectl would. The exit status, which apply's decision to
# apply rests on, comes from a quiet diff of the real directories, so a change in
# that annotation alone still counts: 0 the same, 1 different, 2 trouble. When
# only the annotation differs, the copies are the same, and this says so instead.
set -uo pipefail

if [[ $# -ne 2 || ! -d "$1" || ! -d "$2" ]]; then
  echo "usage: kubectl-diff.sh <live directory> <merged directory>" >&2
  exit 2
fi
# -q prints only which files differ, and that goes nowhere
real=0
diff -r -q -N "$1" "$2" > /dev/null || real=$?
((real <= 1)) || exit 2
tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT

key='kubectl.kubernetes.io/last-applied-configuration:'
for side in LIVE MERGED; do
  if [[ $side == LIVE ]]; then dir=$1; else dir=$2; fi
  copy="$tmp/$side"
  mkdir "$copy" || exit 2
  for f in "$dir"/*; do
    [[ -f "$f" ]] || continue
    # The value is a block or folded scalar: every line after the key that is
    # indented further than it (or blank) belongs to it
    awk -v key="$key" '
      skip {
        if ($0 ~ /^[ ]*$/) next
        match($0, /^[ ]*/)
        if (RLENGTH > indent) next
        skip = 0
      }
      {
        match($0, /^[ ]*/)
        if (substr($0, RLENGTH + 1, length(key)) == key) {
          indent = RLENGTH
          print substr($0, 1, RLENGTH + length(key)) " '\''***'\''"
          skip = 1
          next
        }
        print
      }' "$f" > "$copy/${f##*/}" || exit 2
  done
done

cd "$tmp" || exit 2
masked=0
diff -u -N LIVE MERGED || masked=$?
((masked <= 1)) || exit 2
if ((real == 1 && masked == 0)); then
  echo "Only the kubectl.kubernetes.io/last-applied-configuration annotation differs; its value isn't shown."
fi
exit "$real"
