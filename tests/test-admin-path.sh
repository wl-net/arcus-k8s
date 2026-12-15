#!/bin/bash
# Tests .config/admin-path, the path Grafana is served under on the admin
# domains: _admin_path's normalising and refusals, and what apply renders from
# it (script/deploy.sh): the admin Ingresses' route, Grafana's public and
# renderer callback URLs, and Prometheus's grafana target. Also _grafana_url
# (script/grafana.sh), which reads the path from the running pod through a
# stubbed kubectl. Needs python3 with PyYAML.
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
ROOT=$(cd "$HERE/.." && pwd)
ARCUS_DOMAIN_NAME=example.net
ARCUS_ADMIN_ALLOWED_SOURCES=""
ARCUS_CERT_TYPE=""

# _admin_path prints "<rc>|<output>"
function path_of() {
  local rc=0 out
  out=$(ARCUS_ADMIN_PATH=$1 _admin_path) || rc=$?
  printf '%s|%s' "$rc" "$out"
}
check "unset: no path" "0|" "$(unset ARCUS_ADMIN_PATH; rc=0; out=$(_admin_path) || rc=$?; printf '%s|%s' "$rc" "$out")"
check "empty: no path" "0|" "$(path_of "")"
check "/: no path" "0|" "$(path_of /)"
check "a name: gets its slash" "0|/mons" "$(path_of mons)"
check "slashes either end: trimmed" "0|/mons" "$(path_of //mons//)"
check "spaces and a newline round it: trimmed" "0|/mons" "$(path_of $'  /mons \n')"
check "nested" "0|/a/b-c_d.e~f" "$(path_of /a/b-c_d.e~f/)"
check "starts with api but isn't under it" "0|/apis" "$(path_of /apis)"
check "a space inside: refused" \
  "1|'/mo ns' isn't a path of letters, digits and . _ ~ - (no part may start with a dot)" "$(path_of '/mo ns')"
check "a part starting with a dot: refused" "1" "$(path_of /.well-known | cut -d'|' -f1)"
check "..: refused" "1" "$(path_of /a/../b | cut -d'|' -f1)"
check "an empty part: refused" "1" "$(path_of /a//b | cut -d'|' -f1)"
check "a query: refused" "1" "$(path_of '/mons?x=1' | cut -d'|' -f1)"
check "/api: refused" "1|'/api' is under /api, where Grafana's API and the open /api/health are" "$(path_of /api)"
check "under /api: refused" "1" "$(path_of /api/x | cut -d'|' -f1)"
check "the start of /api/health: refused, since Grafana would strip it from the probes' request" \
  "1|'/a' is the start of /api/health, which Grafana would then fail to answer at the root" "$(path_of /a)"
check "/ap: refused" "1" "$(path_of /ap | cut -d'|' -f1)"
check "/apx: not a start of /api/health" "0|/apx" "$(path_of /apx)"

# The Ingresses' paths and hosts, and the health IngressRoutes' rules, in a file
function routes() {
  python3 -I - "$1" <<'EOF'
import sys, yaml
for doc in yaml.safe_load_all(open(sys.argv[1])):
    if doc["kind"] == "Ingress":
        for rule in doc["spec"]["rules"]:
            print("ingress", rule["host"], ",".join(
                f'{p["path"]}:{p["pathType"]}:{p["backend"]["service"]["name"]}:{p["backend"]["service"]["port"]["number"]}'
                for p in rule["http"]["paths"]))
    elif doc["kind"] == "IngressRoute":
        for route in doc["spec"]["routes"]:
            print("ingressroute", route["match"])
EOF
}
# Grafana's URL settings in a rendered StatefulSet
function grafana_env() {
  python3 -I - "$1" <<'EOF'
import sys, yaml
sts, = [d for d in yaml.safe_load_all(open(sys.argv[1]))
        if d and d["kind"] == "StatefulSet" and d["metadata"]["name"] == "grafana"]
container, = [c for c in sts["spec"]["template"]["spec"]["containers"] if c["name"] == "grafana"]
env = {e["name"]: e.get("value") for e in container["env"]}
for name in ("GF_SERVER_ROOT_URL", "GF_SERVER_SERVE_FROM_SUB_PATH", "GF_RENDERING_CALLBACK_URL"):
    print(name, env.get(name))
EOF
}

ARCUS_ADMIN_PATH=/mons
_render_admin_ingress "$WORK/admin.yaml"
check "admin-ingress: only the path, exactly or under it, routes to Grafana; health stays at the root" \
  "ingress admin.example.net /mons:Exact:grafana-service:3000,/mons/:Prefix:grafana-service:3000
ingressroute Host(\`admin.example.net\`) && Path(\`/api/health\`) && (Method(\`GET\`) || Method(\`HEAD\`))" \
  "$(routes "$WORK/admin.yaml")"
ARCUS_ADMIN_DOMAIN=admin.dc1.example.net
_render_dc_admin_ingress "$WORK/dc-admin.yaml"
check "dc-admin-ingress: likewise" \
  "ingress admin.dc1.example.net /mons:Exact:grafana-service:3000,/mons/:Prefix:grafana-service:3000
ingressroute Host(\`admin.dc1.example.net\`) && Path(\`/api/health\`) && (Method(\`GET\`) || Method(\`HEAD\`))" \
  "$(routes "$WORK/dc-admin.yaml")"
_render_grafana "$WORK/grafana.yaml"
check "grafana: public URL and renderer callback under the path" \
  "GF_SERVER_ROOT_URL https://admin.dc1.example.net/mons/
GF_SERVER_SERVE_FROM_SUB_PATH true
GF_RENDERING_CALLBACK_URL http://grafana-service.default.svc.cluster.local:3000/mons/" \
  "$(grafana_env "$WORK/grafana.yaml")"
check "grafana: no placeholder left" "" "$(grep -o 'PLACEHOLDER_[A-Z_]*' "$WORK/grafana.yaml" || true)"
check "prometheus target: metrics under the path" \
  "grafana-service.default.svc.cluster.local:3000 /mons/metrics" \
  "$(_grafana_targets "$(_admin_path)" | python3 -I -c 'import sys, json
g = json.load(sys.stdin)[0]; print(g["targets"][0], g["labels"]["__metrics_path__"])')"

ARCUS_ADMIN_PATH=/a/b
_render_admin_ingress "$WORK/admin.yaml"
check "admin-ingress: a nested path" \
  "ingress admin.example.net /a/b:Exact:grafana-service:3000,/a/b/:Prefix:grafana-service:3000" \
  "$(routes "$WORK/admin.yaml" | grep '^ingress ')"
check "admin-ingress: without a path, the file is config/'s but for host, certificate and list" \
  "" "$(ARCUS_ADMIN_PATH=""; _render_admin_ingress "$WORK/plain.yaml"
       diff <(sed 's/arcussmarthome\.com/example.net/g' "$ROOT/config/service/admin-ingress.yaml") "$WORK/plain.yaml")"
_render_grafana "$WORK/grafana.yaml"
check "grafana: a nested path" \
  "GF_SERVER_ROOT_URL https://admin.dc1.example.net/a/b/
GF_SERVER_SERVE_FROM_SUB_PATH true
GF_RENDERING_CALLBACK_URL http://grafana-service.default.svc.cluster.local:3000/a/b/" \
  "$(grafana_env "$WORK/grafana.yaml")"

# Without a path everything stays at /
ARCUS_ADMIN_PATH=""
ARCUS_ADMIN_DOMAIN=""
_render_admin_ingress "$WORK/admin.yaml"
check "no path: admin-ingress routes /" "ingress admin.example.net /:Prefix:grafana-service:3000" "$(routes "$WORK/admin.yaml" | grep '^ingress ')"
ARCUS_ADMIN_DOMAIN=admin.dc1.example.net
_render_dc_admin_ingress "$WORK/dc-admin.yaml"
check "no path: dc-admin-ingress routes /" "ingress admin.dc1.example.net /:Prefix:grafana-service:3000" "$(routes "$WORK/dc-admin.yaml" | grep '^ingress ')"
ARCUS_ADMIN_DOMAIN=""
_render_grafana "$WORK/grafana.yaml"
check "no path, no admin domain: Grafana at localhost's root" \
  "GF_SERVER_ROOT_URL https://localhost/
GF_SERVER_SERVE_FROM_SUB_PATH true
GF_RENDERING_CALLBACK_URL http://grafana-service.default.svc.cluster.local:3000/" \
  "$(grafana_env "$WORK/grafana.yaml")"
check "no path: metrics at /metrics" '"/metrics"' "$(_grafana_targets "" | grep -o '"/metrics"')"

# A bad path fails each renderer, writing nothing in its place
ARCUS_ADMIN_PATH=/api
rc=0; out=$(_render_admin_ingress "$WORK/bad.yaml") || rc=$?
check "bad path: admin-ingress fails and says why" \
  "1|Error: .config/admin-path: '/api' is under /api, where Grafana's API and the open /api/health are." "$rc|$out"
rc=0; _render_grafana "$WORK/bad.yaml" > /dev/null || rc=$?
check "bad path: grafana fails" "1" "$rc"
rc=0; _render_dc_admin_ingress "$WORK/bad.yaml" > /dev/null || rc=$?
check "bad path: dc-admin-ingress fails" "1" "$rc"
check "bad path: nothing written" "no" "$([[ -e "$WORK/bad.yaml" ]] && echo yes || echo no)"

# _grafana_url: GRAFANA_URL under the path in the running pod's GF_SERVER_ROOT_URL
ROOT_URL=""
function kubectl() {
  [[ "$*" == 'get pod grafana-0 -o jsonpath={.spec.containers[?(@.name=="grafana")].env[?(@.name=="GF_SERVER_ROOT_URL")].value}' ]] \
    || { echo "stub: $*" >&2; return 99; }
  [[ "$ROOT_URL" != fail ]] || { echo 'Error from server (NotFound): pods "grafana-0" not found' >&2; return 1; }
  printf '%s' "$ROOT_URL"
}
for case in "https://admin.example.net/mons/|/mons" "https://admin.example.net/a/b/|/a/b" \
            "https://admin.example.net/|" "https://admin.example.net|" "fail|"; do
  ROOT_URL=${case%%|*}
  check "_grafana_url: root URL ${ROOT_URL}" "http://grafana-service.default.svc.cluster.local:3000${case#*|}" "$(_grafana_url)"
done

finish
