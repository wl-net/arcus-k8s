#!/bin/bash
# Tests _cluster_tunable_warnings (script/config.sh), which verifyconfig and apply
# print: one warning for each cluster-membership key a node's -local cluster
# tunable sets, and none for the committed template or before the first apply.
set -euo pipefail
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
cd "$WORK"
ARCUS_OVERLAY_NAME=local-production
ARCUS_ZOOKEEPER_HOST=zk1:2181,zk2:2181,zk3:2181
TUNABLE=overlays/local-production-local/cluster-config-tunable.yaml
STEPS="delete the line, then stop every Arcus service on this node before apply starts them again (README.md, Cluster membership)"

function tunable() {
  mkdir -p "$(dirname "$TUNABLE")"
  cat > "$TUNABLE"
}

check "nothing before the first apply" "" "$(_cluster_tunable_warnings)"

tunable < "$ROOT/overlays/local-production/cluster-config-tunable.yaml"
check "nothing for the committed template" "" "$(_cluster_tunable_warnings)"

# As the template had it before it dropped the key, with a CR line ending
printf '%s\r\n' "data:" "  CLUSTER_SERVICE_DAO: cassandra" "  CASSANDRA_KEYSPACE: dev" | tunable
check "the old template's cassandra" \
  "$TUNABLE sets CLUSTER_SERVICE_DAO: cassandra, so this node's services claim their cluster ids outside the ZooKeeper the other datacenters use, and two copies of a service can work on the same places; $STEPS" \
  "$(_cluster_tunable_warnings)"

tunable <<'EOF'
data:
  CLUSTER_SERVICE_DAO: 'zookeeper'  # explicit
  CLUSTER_ZK_HOST: zk1:2181,zk2:2181,zk3:2181
  # CLUSTER_ZK_TIMEOUT: "30000"
  CLUSTER_ZK_TIMEOUT: "30000"
EOF
check "the same values as config/ and .config/, and a timeout" \
  "$TUNABLE sets CLUSTER_SERVICE_DAO: zookeeper, which config/ already sets; delete the line so config/ decides (no restart needed)
$TUNABLE sets CLUSTER_ZK_HOST to .config/zookeeper-host's value; delete the line so .config/ decides (no restart needed)
$TUNABLE sets CLUSTER_ZK_TIMEOUT: 30000 for this node only; delete the line unless it needs its own, so config/configmaps/cluster-config.yaml decides" \
  "$(_cluster_tunable_warnings)"

# The legacy .yml name apply still migrates, keys that move the claims
rm "$TUNABLE"
TUNABLE=${TUNABLE%.yaml}.yml
tunable <<'EOF'
data:
  CLUSTER_ZK_HOST: 192.0.2.13:2181
  cluster_zk_pathPrefix: /dc2
  CLUSTER_ZK_PATHPREFIX: /dc2
  CASSANDRA_CONTACTPOINTS: 192.0.2.10
EOF
check "another ensemble and path prefixes, in the legacy .yml" \
  "$TUNABLE sets CLUSTER_ZK_HOST: 192.0.2.13:2181, overriding .config/zookeeper-host (zk1:2181,zk2:2181,zk3:2181); if they name different ensembles, the claims move, so $STEPS
$TUNABLE sets cluster_zk_pathPrefix: /dc2, so this node's services claim their cluster ids apart from the other datacenters'; $STEPS
$TUNABLE sets CLUSTER_ZK_PATHPREFIX, which no service reads (the key is cluster_zk_pathPrefix, case as written); delete the line" \
  "$(_cluster_tunable_warnings)"

finish
