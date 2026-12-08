#!/bin/bash
# Tests prune_generated (script/deploy.sh, script/prune_generated.py) against the
# fixtures in fixtures/prune. kubectl is a stub: it serves the fixtures, filtered
# by -n; renders the real go-template's per-object body against them with
# 'kubectl label --local', which needs no cluster; records every call; and fails
# the call named in $FAIL. Needs bash, kubectl, python3 and PyYAML.
set -euo pipefail
shopt -s inherit_errexit
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
# shellcheck source=tests/lib.sh
. "$HERE/lib.sh"
# shellcheck source=script/common.sh
. "$ROOT/script/common.sh"
# shellcheck source=script/funcs.sh
. "$ROOT/script/funcs.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
python3 -I "$HERE/fixtures/prune/make_fixtures.py" "$WORK"
REAL_KUBECTL=$(command -v kubectl)
CALLS=$WORK/calls
FAIL="" FAIL_NS="" FAIL_DELETE="" CTX_NS="" OBJECTS_RAW="" WORKLOADS_MODE=""
BUILD=$HERE/fixtures/prune/build.yaml OBJECTS=$WORK/objects.yaml WORKLOADS=$WORK/workloads.json

function stub_kubectl() {
  local call="$*"
  printf '%s\n' "${call//$'\n'/\\n}" >> "$CALLS"
  local context=""
  if [[ "${1:-}" == --context ]]; then
    context=$2
    shift 2
  fi
  local a ns="" tpl=""
  for a in "$@"; do
    case "$a" in
      go-template=*) tpl=${a#go-template=} ;;
    esac
  done
  local -a args=("$@")
  for ((a = 0; a < ${#args[@]}; a++)); do
    [[ "${args[a]}" == -n ]] && ns=${args[a + 1]}
  done
  case "$1 ${2:-}" in
    kustomize*)
      [[ "$FAIL" == kustomize ]] && { head -20 "$BUILD"; echo "error: accumulating resources: boom" >&2; return 1; }
      cat "$BUILD" ;;
    "config current-context")
      [[ "$FAIL" == context ]] && { echo "error: current-context is not set" >&2; return 1; }
      echo test-context ;;
    "config view")
      [[ "$context" == test-context ]] || { echo "stub: config view without --context" >&2; return 97; }
      [[ "$FAIL" == namespace ]] && { echo "error: cannot locate context" >&2; return 1; }
      printf '%s' "$CTX_NS" ;;
    "get configmaps,secrets")
      if [[ "$FAIL" == objects && "$ns" == "${FAIL_NS:-$ns}" ]]; then
        # as kubectl does when one of several types fails: the ConfigMaps came back
        printf 'ConfigMap\t%s\tgrafana-alerting-5b6t9244hk\t\t\tapplied\t\t\t=kustomize\n' "$ns"
        echo 'Error from server (Forbidden): secrets is forbidden' >&2; return 1
      fi
      if [[ -n "$OBJECTS_RAW" ]]; then printf '%s\n' "$OBJECTS_RAW"; return 0; fi
      # the template is {{range .items}}<body>{{- end}}; label --local renders per object
      local body=${tpl#'{{range .items}}'}
      body=${body%'{{- end}}'}
      [[ "$body" != "$tpl" ]] || { echo "stub: template not in the expected form" >&2; return 98; }
      "$REAL_KUBECTL" label --local -f "$OBJECTS" stub-probe=x -o go-template="$body" \
        | awk -F'\t' -v ns="$ns" '$2 == ns' ;;
    "get pods,replicasets,replicationcontrollers,deployments,statefulsets,daemonsets,controllerrevisions,jobs,cronjobs")
      # output a real kubectl wouldn't give with exit status 0, which must still fail closed
      case "$WORKLOADS_MODE" in
        empty) return 0 ;;
        notlist) echo '{"apiVersion": "v1", "kind": "Status", "items": []}'; return 0 ;;
        truncated) printf '{"apiVersion": "v1", "kind": "List", "items": ['; return 0 ;;
      esac
      local drop=""
      if [[ "$FAIL" == workloads && "$ns" == "${FAIL_NS:-$ns}" ]]; then
        drop=ControllerRevision   # everything but the ControllerRevisions came back
      fi
      python3 -c 'import json, sys
d = json.load(open(sys.argv[1]))
d["items"] = [i for i in d["items"] if i["metadata"]["namespace"] == sys.argv[2] and i["kind"] != sys.argv[3]]
json.dump(d, sys.stdout)' "$WORKLOADS" "$ns" "$drop"
      if [[ -n "$drop" ]]; then
        echo 'Error from server (Forbidden): controllerrevisions.apps is forbidden' >&2; return 1
      fi ;;
    delete*)
      [[ "$3" == "$FAIL_DELETE" ]] && { echo "Error from server (Conflict): boom" >&2; return 1; }
      echo "$2 \"$3\" deleted" ;;
    *) echo "stub: unexpected call: $*" >&2; return 99 ;;
  esac
}
KUBECTL=stub_kubectl

function deletes() { grep -o 'delete .*' "$CALLS" || true; }
function run() {  # prune_generated with errexit on, as in arcuscmd.sh; stdout only
  : > "$CALLS"
  prune_generated "$@" 2>/dev/null
}
NOTE="Leaving the older copies of legacy-cm-2222222222 alone: they look generated but have no arcus.io/generated-by label in the build. A -local overlay from before the label gets it at the next apply; another kustomization needs generatorOptions like config/kustomization.yaml's."
NOLABEL="it has no arcus.io/generated-by label (made before the label existed?); --include-unlabelled would delete it"

# 1. Dry run: the whole selection, and nothing deleted
expected_dry="$NOTE
Would delete configmap default/grafana-alerting-27dh5dkht4
Keeping configmap default/grafana-alerting-2bt8hh748b: it is managed by Helm
Would delete configmap default/grafana-alerting-f9kd978ktf
Keeping configmap default/grafana-alerting-k24g6fc82h: $NOLABEL
Keeping configmap default/grafana-alerting-k6cc5th528: its arcus.io/generated-by label is other
Keeping configmap default/grafana-alerting-m2c4f6h8k9: its arcus.io/generated-by label is empty
Keeping configmap default/grafana-alerting-t6kgmb2gh7: it has an owner
Keeping configmap default/grafana-alerting-tcbcbgg4f4: kubectl apply didn't create it
Keeping configmap default/grafana-alerting-tt65fd2fgf: it is managed by Helm
Keeping configmap default/grafana-alerting-5b6t9244hk: in use by replicaset/grafana-old
Keeping configmap default/grafana-alerting-5t869t6bf8: in use by controllerrevision/grafana-6d4f
Keeping configmap default/grafana-alerting-8m89429mmh: in use by pod/grafana-0
Keeping configmap default/grafana-alerting-9m8c97h6g7: in use by job/modelmanager-platform
Keeping configmap default/grafana-alerting-b4f6tg8bk8: in use by cronjob/hub-keystore-renewal
Would delete configmap default/grafana-dashboards-27dh5dkht4
Keeping configmap default/grafana-dashboards-bdfg4kc2mh: $NOLABEL
Would delete configmap default/grafana-dashboards-provider-27dh5dkht4
Keeping configmap default/loki-config-t78m2c89ch: the build's loki-config-h559b22tk2 isn't in the cluster
Keeping configmap default/prometheus-config-4tg89hk246: in use by deployment/blackbox-exporter
Keeping configmap default/prometheus-config-672bg74dmt: in use by statefulset/prometheus
Keeping configmap default/prometheus-config-79d2gbh88t: in use by daemonset/alloy
Keeping configmap default/prometheus-config-b5tg7bt2bb: in use by replicationcontroller/legacy
Keeping configmap default/prometheus-config-cbhbhh4kmg: in use by replicaset/prometheus-old
Would delete configmap monitoring/mon-config-27dh5dkht4
Would delete secret default/grafana-notifications-27dh5dkht4
Keeping secret default/grafana-notifications-5b6t9244hk: in use by pod/grafana-0
Keeping secret default/grafana-notifications-5t869t6bf8: in use by pod/puller
Keeping secret default/grafana-notifications-9m8c97h6g7: in use by pod/csi-user
Keeping secret default/grafana-notifications-bcdfghkm24: $NOLABEL
Keeping secret default/grafana-notifications-t6kgmb2gh7: its type is kubernetes.io/tls, the build's is Opaque
6 would be deleted, 24 kept."
rc=0; out=$(run --dry-run overlay) || rc=$?
check "dry run: returns 0" "0" "$rc"
check "dry run: selection" "$(sort <<< "$expected_dry")" "$(sort <<< "$out")"
check "dry run: the note first, the summary last" "$NOTE|6 would be deleted, 24 kept." "${out%%$'\n'*}|${out##*$'\n'}"
check "dry run: no delete calls" "" "$(deletes)"
check "dry run: lists each namespace on its own, never all of them" \
  "get configmaps,secrets -n default|get configmaps,secrets -n monitoring|get pods -n default|get pods -n monitoring" \
  "$(grep -o 'get [a-z]*[,a-z]* -n [a-z]*\|--all-namespaces\| -A ' "$CALLS" | sed 's/get pods,[a-z,]*/get pods/' | sort | paste -sd'|')"
check "dry run: every cluster call names the context" "" \
  "$(grep -v '^kustomize \|^config current-context$' "$CALLS" | grep -v '^--context test-context ' || true)"
check "dry run: Secrets come through the metadata template, never -o json/yaml" "" \
  "$(grep 'get configmaps,secrets' "$CALLS" | grep -E -- '-o (json|yaml)' || true)"

# 2. --include-unlabelled: the three unlabelled, unused copies too, and nothing else
out=$(run --dry-run --include-unlabelled overlay) || true
check "include unlabelled: what it adds" "Would delete configmap default/grafana-alerting-k24g6fc82h
Would delete configmap default/grafana-dashboards-bdfg4kc2mh
Would delete secret default/grafana-notifications-bcdfghkm24" \
  "$(comm -13 <(grep '^Would' <<< "$expected_dry" | sort) <(grep '^Would' <<< "$out" | sort))"
check "include unlabelled: keeps the rest" "9 would be deleted, 21 kept." "${out##*$'\n'}"
check "include unlabelled: another label value still keeps it" \
  "Keeping configmap default/grafana-alerting-k6cc5th528: its arcus.io/generated-by label is other" \
  "$(grep k6cc5th528 <<< "$out")"
check "include unlabelled: so does the label with an empty value" \
  "Keeping configmap default/grafana-alerting-m2c4f6h8k9: its arcus.io/generated-by label is empty" \
  "$(grep m2c4f6h8k9 <<< "$out")"

# 3. For real: the six deletes, with kind, namespace and context
rc=0; out=$(run overlay) || rc=$?
check "apply: returns 0" "0" "$rc"
check "apply: output" "$NOTE
Deleted unused generated configmap default/grafana-alerting-27dh5dkht4
Deleted unused generated configmap default/grafana-alerting-f9kd978ktf
Deleted unused generated configmap default/grafana-dashboards-27dh5dkht4
Deleted unused generated configmap default/grafana-dashboards-provider-27dh5dkht4
Deleted unused generated configmap monitoring/mon-config-27dh5dkht4
Deleted unused generated secret default/grafana-notifications-27dh5dkht4
Deleted 6 unused generated ConfigMaps and Secrets." "$out"
check "apply: delete calls" "delete configmap grafana-alerting-27dh5dkht4 -n default --ignore-not-found --wait=false
delete configmap grafana-alerting-f9kd978ktf -n default --ignore-not-found --wait=false
delete configmap grafana-dashboards-27dh5dkht4 -n default --ignore-not-found --wait=false
delete configmap grafana-dashboards-provider-27dh5dkht4 -n default --ignore-not-found --wait=false
delete configmap mon-config-27dh5dkht4 -n monitoring --ignore-not-found --wait=false
delete secret grafana-notifications-27dh5dkht4 -n default --ignore-not-found --wait=false" "$(deletes)"
check "apply: deletes name the context" "6" "$(grep -c '^--context test-context delete ' "$CALLS")"

# 4. kubectl's namespace is arcus: the unnamespaced generators go there, where the
# cluster has none of them, so only monitoring's stale copy goes
CTX_NS=arcus
out=$(run overlay) || true
check "namespace arcus: only the monitoring copy" "$NOTE
Deleted unused generated configmap monitoring/mon-config-27dh5dkht4
Deleted 1 unused generated ConfigMaps and Secrets." "$out"
check "namespace arcus: lists arcus and monitoring only" "arcus monitoring" \
  "$(grep -o 'get configmaps,secrets -n [a-z]*' "$CALLS" | awk '{print $4}' | sort | paste -sd' ')"
CTX_NS=default
out=$(run overlay) || true
check "namespace default named explicitly: the same six" "6" "$(deletes | wc -l)"
CTX_NS=""

# 5. A delete that fails is reported, the rest go ahead, and it returns 1
FAIL_DELETE=grafana-dashboards-27dh5dkht4
rc=0; out=$(run overlay) || rc=$?
check "failed delete: returns 1" "1" "$rc"
check "failed delete: reported" "Could not delete configmap default/grafana-dashboards-27dh5dkht4; the next apply tries again." \
  "$(grep '^Could not' <<< "$out")"
check "failed delete: summary" "Deleted 5 unused generated ConfigMaps and Secrets; 1 could not be deleted." "${out##*$'\n'}"
FAIL_DELETE=""

# 6. Fail closed: each failure deletes nothing, says so, and returns 1
declare -A said=(
  [kustomize]="overlay doesn't build."
  [context]="couldn't read kubectl's current context."
  [namespace]="couldn't read the namespace of kubectl's context test-context."
  [objects]="couldn't list the ConfigMaps and Secrets in default."
  [workloads]="couldn't list what might use them in default.")
for f in kustomize context namespace objects workloads; do
  FAIL=$f
  for mode in "" --dry-run; do
    rc=0; out=$(run ${mode:+"$mode"} overlay) || rc=$?
    check "fail closed ($f${mode:+, $mode}): returns 1" "1" "$rc"
    check "fail closed ($f${mode:+, $mode}): no delete calls" "" "$(deletes)"
    check "fail closed ($f${mode:+, $mode}): says so" "Not deleting unused generated ConfigMaps and Secrets: ${said[$f]}" \
      "$(grep -v '^Leaving' <<< "$out")"
  done
done
# the second namespace failing stops it too, after the first was listed
FAIL=workloads FAIL_NS=monitoring
out=$(run overlay) || true
check "fail closed (second namespace): says so" "Not deleting unused generated ConfigMaps and Secrets: couldn't list what might use them in monitoring." \
  "$(grep -v '^Leaving' <<< "$out")"
check "fail closed (second namespace): no delete calls" "" "$(deletes)"
FAIL="" FAIL_NS=""

# 7. Fail closed when the selection can't be worked out
BUILD=$WORK/bad-build.yaml
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: x\n' > "$BUILD"
rc=0; out=$(run overlay) || rc=$?
check "unparsable build: returns 1, no delete calls" "1|" "$rc|$(deletes)"
check "unparsable build: says so" "yes" \
  "$([[ "$out" == "Not deleting unused generated ConfigMaps and Secrets: couldn't read the build of overlay ("* ]] && echo yes || echo "no: $out")"
BUILD=$HERE/fixtures/prune/build.yaml

OBJECTS_RAW=$'ConfigMap\tdefault\tgrafana-alerting-27dh5dkht4'
out=$(run overlay) || true
check "malformed object list: no delete calls" "" "$(deletes)"
check "malformed object list: says so" "Not deleting unused generated ConfigMaps and Secrets: couldn't work out which are unused (the ConfigMap and Secret list isn't in the expected form)." \
  "$(grep -v '^Leaving' <<< "$out")"
OBJECTS_RAW=""

# A workload list that succeeds but is empty, not a List, or cut short
for WORKLOADS_MODE in empty notlist truncated; do
  rc=0; out=$(run overlay) || rc=$?
  check "workload list ${WORKLOADS_MODE}: returns 1, no delete calls" "1|" "$rc|$(deletes)"
  check "workload list ${WORKLOADS_MODE}: says so" "yes" \
    "$([[ "$(grep -v '^Leaving' <<< "$out")" == "Not deleting unused generated ConfigMaps and Secrets: couldn't work out which are unused ("* ]] && echo yes || echo "no: $out")"
done
WORKLOADS_MODE=""

# The selection itself refuses when a namespace it would delete in wasn't listed,
# and never takes a generator's own object, even with no "built" line for it
printf 'generator\tConfigMap\tdefault\tgrafana-alerting\tgrafana-alerting-bh45248fdt\t\n' > "$WORK/plan"
printf 'ConfigMap\tdefault\t%s\t\t\tapplied\t\t\t=kustomize\n' grafana-alerting-bh45248fdt grafana-alerting-27dh5dkht4 > "$WORK/objects"
printf 'namespace monitoring\n{"apiVersion": "v1", "kind": "List", "items": []}\n' > "$WORK/workloads"
rc=0; out=$(python3 -I "$ROOT/script/prune_generated.py" select "$WORK/plan" "$WORK/objects" "$WORK/workloads" arcus.io/generated-by no 2>&1) || rc=$?
check "selection: a namespace without its list" "1|nothing was listed for what might use them in default" "$rc|$out"
printf 'namespace default\n{"apiVersion": "v1", "kind": "List", "items": []}\n' > "$WORK/workloads"
out=$(python3 -I "$ROOT/script/prune_generated.py" select "$WORK/plan" "$WORK/objects" "$WORK/workloads" arcus.io/generated-by no)
check "selection: the same with its list" $'delete\tConfigMap\tdefault\tgrafana-alerting-27dh5dkht4' "$out"
# An object in the build that only looks like an older copy (a resource of the
# kustomization named like one) is no candidate either
printf 'built\tConfigMap\tdefault\tgrafana-alerting-27dh5dkht4\n' >> "$WORK/plan"
out=$(python3 -I "$ROOT/script/prune_generated.py" select "$WORK/plan" "$WORK/objects" "$WORK/workloads" arcus.io/generated-by no)
check "selection: nothing in the build is a candidate" "" "$out"

function python3() { return 127; }
rc=0; out=$(run overlay) || rc=$?
check "no python3: returns 1, no delete calls" "1|" "$rc|$(deletes)"
unset -f python3

# 8. Builds without the label
BUILD=$WORK/unlabelled-build.yaml
grep -v 'arcus.io/generated-by' "$HERE/fixtures/prune/build.yaml" | sed '/^  labels:$/d' > "$BUILD"
rc=0; out=$(run --dry-run overlay) || rc=$?
check "unlabelled build: says why instead of a count" "0|None of the build's generated ConfigMaps and Secrets carries the arcus.io/generated-by label yet: its kustomization predates the label. The next apply writes it with the label, and older copies can be told apart from then on." "$rc|$out"
check "unlabelled build: lists nothing in the cluster" "" "$(grep '^--context test-context get' "$CALLS" || true)"
BUILD=$WORK/partly-labelled-build.yaml
awk '/^kind: Secret/ { s = 1 } s && /arcus.io\/generated-by/ { next } s && /^  labels:$/ { next } { print }' \
  "$HERE/fixtures/prune/build.yaml" > "$BUILD"
out=$(run --dry-run overlay) || true
check "partly labelled build: names what it leaves" "Leaving the older copies of legacy-cm-2222222222, grafana-notifications-8mcd9c475k alone: they look generated but have no arcus.io/generated-by label in the build. A -local overlay from before the label gets it at the next apply; another kustomization needs generatorOptions like config/kustomization.yaml's." \
  "${out%%$'\n'*}"
check "partly labelled build: no Secret selected" "" "$(grep -i 'secret' <<< "$out" | grep -v '^Leaving' || true)"
BUILD=$HERE/fixtures/prune/build.yaml

# 9. Nothing stale: silent apart from the note
OBJECTS=$WORK/current-only.yaml
python3 - "$WORK/objects.yaml" "$OBJECTS" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
keep = {"grafana-alerting-bh45248fdt", "grafana-dashboards-mgmcft89cb", "grafana-dashboards-provider-bg26cch57k",
        "prometheus-config-ggg5c6d7f6", "mon-config-4444444444", "grafana-notifications-8mcd9c475k",
        "kube-root-ca.crt", "arcus-config", "my-app-bcdfghkm24"}
d["items"] = [i for i in d["items"] if i["metadata"]["name"] in keep]
json.dump(d, open(sys.argv[2], "w"))
PY
rc=0; out=$(run overlay) || rc=$?
check "nothing stale: returns 0, prints only the note" "0|$NOTE" "$rc|$out"
OBJECTS=$WORK/objects.yaml

# 10. apply's call site: '|| true' under errexit carries on after a failure
FAIL=workloads
after=$( (set -euo pipefail; prune_generated overlay > /dev/null 2>&1 || true; echo carried-on) )
check "apply call site carries on after a failure" "carried-on" "$after"
FAIL=""

# 11. The prune command takes only its two flags
rc=0; out=$(prune --bogus) || rc=$?
check "prune command: rejects an unknown option" "1|Usage: ./arcuscmd.sh prune [--dry-run] [--include-unlabelled]" "$rc|$out"
rc=0; out=$(prune_generated --bogus overlay) || rc=$?
check "prune_generated: rejects an unknown option" "1" "$rc"

finish
