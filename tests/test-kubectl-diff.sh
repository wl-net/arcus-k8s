#!/bin/bash
# Tests script/kubectl-diff.sh, apply's KUBECTL_EXTERNAL_DIFF, on directories laid
# out as kubectl diff lays them out: no last-applied annotation value (where a
# Secret's data hides) reaches the output, the rest of the diff does, and the
# exit status is that of the real directories. Every value below is made up.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
# shellcheck source=tests/lib.sh
. "$HERE/lib.sh"
DIFF=$ROOT/script/kubectl-diff.sh
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/LIVE-1" "$WORK/MERGED-2"

# A Secret gaining a label: kubectl masked data, the annotation as a block scalar
cat > "$WORK/LIVE-1/v1.Secret.default.notifications-8mcd9c475k" <<'EOF'
apiVersion: v1
data:
  notifications.yaml: '***'
kind: Secret
metadata:
  annotations:
    kubectl.kubernetes.io/last-applied-configuration: |
      {"apiVersion":"v1","data":{"notifications.yaml":"RkFLRS1MSVZFLVZBTFVF"},"kind":"Secret","metadata":{"annotations":{},"name":"notifications-8mcd9c475k","namespace":"default"},"type":"Opaque"}
  creationTimestamp: "2026-12-07T19:41:48Z"
  name: notifications-8mcd9c475k
  namespace: default
type: Opaque
EOF
cat > "$WORK/MERGED-2/v1.Secret.default.notifications-8mcd9c475k" <<'EOF'
apiVersion: v1
data:
  notifications.yaml: '***'
kind: Secret
metadata:
  annotations:
    kubectl.kubernetes.io/last-applied-configuration: |
      {"apiVersion":"v1","data":{"notifications.yaml":"RkFLRS1NRVJHRUQtVkFMVUU="},"kind":"Secret","metadata":{"annotations":{},"labels":{"arcus.io/generated-by":"kustomize"},"name":"notifications-8mcd9c475k","namespace":"default"},"type":"Opaque"}
  creationTimestamp: "2026-12-07T19:41:48Z"
  labels:
    arcus.io/generated-by: kustomize
  name: notifications-8mcd9c475k
  namespace: default
type: Opaque
EOF
# The annotation folded over several lines as a quoted scalar, and one inside a
# pod template followed by a sibling annotation that must stay
cat > "$WORK/LIVE-1/v1.Secret.default.folded" <<'EOF'
apiVersion: v1
kind: Secret
metadata:
  annotations:
    kubectl.kubernetes.io/last-applied-configuration: '{"apiVersion":"v1","data":{"k":"RkFLRS1GT0xERUQtT05F"},
      "kind":"Secret","metadata":{"name":"folded"}}'
    other: kept-1
  name: folded
EOF
sed 's/T05F/VFdP/; s/kept-1/kept-2/' "$WORK/LIVE-1/v1.Secret.default.folded" > "$WORK/MERGED-2/v1.Secret.default.folded"
cat > "$WORK/MERGED-2/apps.v1.Deployment.default.x" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: x
spec:
  template:
    metadata:
      annotations:
        kubectl.kubernetes.io/last-applied-configuration: |
          {"data":{"k":"RkFLRS1ORVNURUQ="}}
        sibling: stays
      labels:
        app: x
EOF

rc=0; out=$("$DIFF" "$WORK/LIVE-1" "$WORK/MERGED-2") || rc=$?
check "differences: exit 1" "1" "$rc"
check "no annotation value in the output" "" "$(grep -E 'RkFLRS|FAKE|"data"' <<< "$out" || true)"
check "the annotation key stays, masked (as context twice, new once)" "3" "$(grep -c "kubectl.kubernetes.io/last-applied-configuration: '\*\*\*'" <<< "$out")"
check "the label change shows" "+  labels:|+    arcus.io/generated-by: kustomize" \
  "$(grep -E '^\+(  labels:|    arcus.io)' <<< "$out" | paste -sd'|')"
check "the sibling after a folded value shows" "-    other: kept-1|+    other: kept-2" \
  "$(grep -E '^[-+] +other:' <<< "$out" | paste -sd'|')"
check "the sibling after a nested value stays" "+        sibling: stays" "$(grep 'sibling' <<< "$out")"
check "headers name LIVE and MERGED" "--- LIVE/v1.Secret.default.folded|+++ MERGED/v1.Secret.default.folded" \
  "$(grep -E '^(---|\+\+\+) [A-Z]+/v1.Secret.default.folded' <<< "$out" | cut -f1 | paste -sd'|')"

# The same objects on both sides: exit 0, nothing printed
rm -rf "$WORK/MERGED-2"
cp -r "$WORK/LIVE-1" "$WORK/MERGED-2"
rc=0; out=$("$DIFF" "$WORK/LIVE-1" "$WORK/MERGED-2") || rc=$?
check "no differences: exit 0, no output" "0|" "$rc|$out"

# Only the annotation differs: still a difference (apply must apply), said in one
# line, since the masked copies are the same
mkdir "$WORK/LIVE-3" "$WORK/MERGED-4"
cp "$WORK/LIVE-1/v1.Secret.default.notifications-8mcd9c475k" "$WORK/LIVE-3/"
sed 's/RkFLRS1MSVZFLVZBTFVF/RkFLRS1DSEFOR0VE/' "$WORK/LIVE-3/v1.Secret.default.notifications-8mcd9c475k" \
  > "$WORK/MERGED-4/v1.Secret.default.notifications-8mcd9c475k"
rc=0; out=$("$DIFF" "$WORK/LIVE-3" "$WORK/MERGED-4") || rc=$?
check "only the annotation differs: exit 1, one line saying so" \
  "1|Only the kubectl.kubernetes.io/last-applied-configuration annotation differs; its value isn't shown." "$rc|$out"

# A double-quoted value folded over lines, as kubectl writes a string with
# characters it escapes (an emoji here, escaped and as it is), a continuation
# line starting with a backslash, and a sibling after it
mkdir "$WORK/LIVE-5" "$WORK/MERGED-6"
cat > "$WORK/LIVE-5/v1.Secret.default.quoted" <<'EOF'
apiVersion: v1
kind: Secret
metadata:
  annotations:
    kubectl.kubernetes.io/last-applied-configuration: "{\"apiVersion\":\"v1\",\"data\":{\"k\":\"RkFLRS1RVU9URUQ=\"},\"kind\":\"Secret\",\"metadata\":{\"annotations\":{\"note\":\"FAKE
      wave \U0001F44B 👋\"},\"name\":\"quoted\"},\"type\":\"Opaque\"}\n\
      \ FAKE-TAIL"
    other: quoted-1
  name: quoted
type: Opaque
EOF
sed 's/RkFLRS1RVU9URUQ=/RkFLRS1RVU9URUQy/; s/quoted-1/quoted-2/' "$WORK/LIVE-5/v1.Secret.default.quoted" \
  > "$WORK/MERGED-6/v1.Secret.default.quoted"
rc=0; out=$("$DIFF" "$WORK/LIVE-5" "$WORK/MERGED-6") || rc=$?
check "double-quoted, folded: exit 1" "1" "$rc"
check "double-quoted, folded: no part of the value in the output" "" \
  "$(grep -E 'RkFLRS|FAKE|U0001F44B|👋|"data"' <<< "$out" || true)"
check "double-quoted, folded: the key masked, the sibling's change shown" \
  "     kubectl.kubernetes.io/last-applied-configuration: '***'|-    other: quoted-1|+    other: quoted-2" \
  "$(grep -E 'last-applied|^[-+] +other:' <<< "$out" | paste -sd'|')"

# An object kubectl would create: only in MERGED
rm -rf "$WORK/LIVE-1"/*
rc=0; out=$("$DIFF" "$WORK/LIVE-1" "$WORK/MERGED-2") || rc=$?
check "a new object: exit 1, masked" "1|" "$rc|$(grep -E 'RkFLRS' <<< "$out" || true)"
check "a new object: everything else in full, kubectl's data masking too" "+  creationTimestamp: \"2026-12-07T19:41:48Z\"|+  notifications.yaml: '***'" \
  "$(grep -E "^\+  (notifications.yaml|creationTimestamp)" <<< "$out" | sort -u | paste -sd'|')"

# Trouble: exit 2, which kubectl reports as an error
rc=0; "$DIFF" "$WORK/nonexistent" "$WORK/MERGED-2" > /dev/null 2>&1 || rc=$?
check "a missing directory: exit 2" "2" "$rc"
rc=0; "$DIFF" > /dev/null 2>&1 || rc=$?
check "no arguments: exit 2" "2" "$rc"

finish
