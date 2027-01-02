#!/bin/bash
# Tests _cluster_tunable_warnings (script/config.sh), which verifyconfig and apply
# print: a warning, or a note for one that changes nothing, for each
# cluster-membership key a node's -local cluster tunable sets, and nothing for
# the committed template or before the first apply.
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

# Each line as "level: message"
function findings() {
  local level message
  while IFS=$'\t' read -r level message; do
    echo "${level}: ${message}"
  done < <(_cluster_tunable_warnings)
}

check "nothing before the first apply" "" "$(findings)"

tunable < "$ROOT/overlays/local-production/cluster-config-tunable.yaml"
check "nothing for the committed template" "" "$(findings)"

# As the template had it before it dropped the key, with a CR line ending
printf '%s\r\n' "data:" "  CLUSTER_SERVICE_DAO: cassandra" "  CASSANDRA_KEYSPACE: dev" | tunable
check "the old template's cassandra" \
  "warning: $TUNABLE sets CLUSTER_SERVICE_DAO: cassandra, so this node's services claim their cluster ids outside the ZooKeeper the other datacenters use, and two copies of a service can work on the same places; $STEPS" \
  "$(findings)"

tunable <<'EOF'
data:
  CLUSTER_SERVICE_DAO: 'zookeeper'  # explicit
  CLUSTER_ZK_HOST: zk1:2181,zk2:2181,zk3:2181
  # CLUSTER_ZK_TIMEOUT: "30000"
  CLUSTER_ZK_TIMEOUT: "30000"
EOF
check "the same values as config/ and .config/, and a timeout" \
  "note: $TUNABLE sets CLUSTER_SERVICE_DAO: zookeeper, which config/ already sets; delete the line so config/ decides (no restart needed)
note: $TUNABLE sets CLUSTER_ZK_HOST to .config/zookeeper-host's value; delete the line so .config/ decides (no restart needed)
warning: $TUNABLE sets CLUSTER_ZK_TIMEOUT: 30000 for this node only; delete the line unless it needs its own, so config/configmaps/cluster-config.yaml decides" \
  "$(findings)"

tunable <<'EOF'
data:
  "CLUSTER_SERVICE_DAO": cassandra
  'cluster_zk_pathPrefix' : '/dc2'
  "CASSANDRA_KEYSPACE": dev
EOF
check "quoted keys" \
  "warning: $TUNABLE sets CLUSTER_SERVICE_DAO: cassandra, so this node's services claim their cluster ids outside the ZooKeeper the other datacenters use, and two copies of a service can work on the same places; $STEPS
warning: $TUNABLE sets cluster_zk_pathPrefix: /dc2, so this node's services claim their cluster ids apart from the other datacenters'; $STEPS" \
  "$(findings)"

# Only cluster, zk and pathPrefix in exactly that case reach cluster.zk.pathPrefix
tunable <<'EOF'
data:
  cluster_zk_pathPrefix: /arcus
  cluster.zk.pathPrefix: "/arcus/"
  CLUSTER_ZK_pathPrefix: /dc2
  cluster_zk_pathprefix: /dc2
EOF
check "the default path prefix, and spellings no service reads" \
  "note: $TUNABLE sets cluster_zk_pathPrefix: /arcus, the default; delete the line (no restart needed)
note: $TUNABLE sets cluster.zk.pathPrefix: /arcus/, the default; delete the line (no restart needed)
warning: $TUNABLE sets CLUSTER_ZK_pathPrefix, which no service reads (the key is cluster_zk_pathPrefix, case as written); delete the line
warning: $TUNABLE sets cluster_zk_pathprefix, which no service reads (the key is cluster_zk_pathPrefix, case as written); delete the line" \
  "$(findings)"

# The tunable is a strategic merge patch: nothing, null or ~ deletes the key
# from cluster-config, so the services fall back to their built-in default. A
# quoted empty string is a value.
tunable <<'EOF'
data:
  CLUSTER_SERVICE_DAO:
  "CLUSTER_ZK_HOST": null
  CLUSTER_ZK_TIMEOUT: ~  # use the default
  cluster_zk_pathPrefix:   # use the default
  CLUSTER_ZK_PORT: ""
EOF
check "null and empty values" \
  "warning: $TUNABLE sets CLUSTER_SERVICE_DAO to null, which deletes config/'s zookeeper from cluster-config, so the services use their built-in default, Cassandra in images from before it became ZooKeeper; $STEPS
warning: $TUNABLE sets CLUSTER_ZK_HOST to null, which deletes .config/zookeeper-host's value from cluster-config, so the services connect to their built-in default instead (zookeeper.eyeris:2181, or nothing in older images); $STEPS
warning: $TUNABLE sets CLUSTER_ZK_TIMEOUT to null, which deletes it from cluster-config, so the services use their built-in default; delete the line so config/configmaps/cluster-config.yaml decides
note: $TUNABLE sets cluster_zk_pathPrefix to null, which leaves the services on the default /arcus; delete the line (no restart needed)
warning: $TUNABLE sets CLUSTER_ZK_PORT: \"\" for this node only; delete the line unless it needs its own, so config/configmaps/cluster-config.yaml decides" \
  "$(findings)"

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
  "warning: $TUNABLE sets CLUSTER_ZK_HOST: 192.0.2.13:2181, overriding .config/zookeeper-host (zk1:2181,zk2:2181,zk3:2181); if they name different ensembles, the claims move, so $STEPS
warning: $TUNABLE sets cluster_zk_pathPrefix: /dc2, so this node's services claim their cluster ids apart from the other datacenters'; $STEPS
warning: $TUNABLE sets CLUSTER_ZK_PATHPREFIX, which no service reads (the key is cluster_zk_pathPrefix, case as written); delete the line" \
  "$(findings)"

finish
