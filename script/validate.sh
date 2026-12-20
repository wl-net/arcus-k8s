# shellcheck shell=bash
# Manifest validation functions

function validate_manifests() {
  local errors=0

  echo "=== YAML Syntax ==="
  while IFS= read -r f; do
    local err
    if err=$(python3 -c "import yaml, sys; list(yaml.safe_load_all(open(sys.argv[1])))" "$f" 2>&1); then
      echo "  OK:   $f"
    else
      echo "  FAIL: $f"
      while IFS= read -r line; do echo "        $line"; done <<< "$err"
      errors=$((errors + 1))
    fi
  done < <(find config/ overlays/ -name '*.yaml' | sort)

  echo ""
  echo "=== Kustomize Build ==="
  if $KUBECTL kustomize config > /dev/null 2>&1; then
    echo "  OK:   config/ builds cleanly"
  else
    echo "  FAIL: config/ kustomize build failed"
    $KUBECTL kustomize config 2>&1 | sed 's/^/  /'
    errors=$((errors + 1))
  fi

  echo ""
  echo "=== Traefik ==="
  _validate_traefik_config || errors=$((errors + 1))

  echo ""
  echo "=== Kubernetes Schema ==="
  if command -v kubeconform &>/dev/null; then
    # Validate against the Kubernetes version k3s installs (v1.36.5+k3s1 -> 1.36.5)
    local k8s_version=${K3S_VERSION#v}
    k8s_version=${k8s_version%%+*}
    local kc_output kc_exit=0
    kc_output=$($KUBECTL kustomize config 2>/dev/null \
      | kubeconform -summary -strict \
          -ignore-missing-schemas \
          -kubernetes-version "$k8s_version" 2>&1) || kc_exit=$?
    # shellcheck disable=SC2001
    echo "$kc_output" | sed 's/^/  /'
    if [[ $kc_exit -ne 0 ]]; then
      errors=$((errors + 1))
    fi
  else
    echo "  SKIP: kubeconform not installed (install from https://github.com/yannh/kubeconform)"
  fi

  echo ""
  echo "=== Schema Jobs ==="
  _validate_schema_jobs || errors=$((errors + 1))

  echo ""
  echo "=== Shared Secret ==="
  _validate_shared_secret_keys || errors=$((errors + 1))

  echo ""
  echo "=== Alert Rules ==="
  _validate_alert_rules || errors=$((errors + 1))

  echo ""
  echo "=== Monitoring Config ==="
  if command -v docker &>/dev/null && docker info &>/dev/null; then
    _validate_monitoring || errors=$((errors + 1))
  else
    echo "  SKIP: docker not available (the Prometheus, blackbox, Envoy, Loki, Alloy and Grafana checks run their images)"
  fi

  echo ""
  if [[ $errors -eq 0 ]]; then
    echo "Validation passed."
  else
    echo "$errors check(s) failed."
    return 1
  fi
}

# install traefik applies config/traefik-config.yaml, or with proxy-real-ip set
# config/templates/traefik-proxy.yaml, so the two must agree apart from
# proxyProtocol, which only the template has, on web and websecure. Their
# valuesContent is YAML in a string, which the syntax check above doesn't
# parse. Left unset, failurePolicy is reinstall, which uninstalls Traefik when
# an upgrade fails; abort ignores a fixed file until the release is repaired by
# hand, so only retry passes. An entry point middleware that doesn't exist
# breaks every router on that entry point, so each must be defined in the same
# file: name@file in providers.file.content, or <namespace>-<name>@kubernetescrd
# as a Middleware in extraObjects. Nothing checks the file provider's content
# before Traefik starts, which drops a middleware it can't build and still turns
# Ready, so each one there must be a headers middleware setting only a positive
# integer stsSeconds. A redirect without allowACMEByPass would also redirect
# Let's Encrypt's HTTP-01 challenge. The access log goes to Loki, so it must be
# JSON, which Alloy and the Arcus Requests dashboard read, and leave out query
# strings and headers, which carry login and verification tokens.
function _validate_traefik_config() {
  local output
  if output=$(python3 - "$ROOT/config/traefik-config.yaml" "$ROOT/config/templates/traefik-proxy.yaml" 2>&1 <<'PY'
import sys
try:
    import yaml
except ImportError:
    print("python3 can't import yaml (install PyYAML)")
    sys.exit(1)
problems = []

def file_middlewares(label, content):
    """Names of the middlewares in providers.file.content, reporting any validate can't vouch for."""
    where = f"{label}: providers.file.content"
    http = content.get("http") if isinstance(content, dict) else None
    if not isinstance(http, dict) or set(content) != {"http"} or set(http) != {"middlewares"} \
            or not isinstance(http["middlewares"], dict):
        problems.append(f"{where} must hold only http.middlewares, a mapping (validate checks nothing else)")
        return set()
    for name, mw in http["middlewares"].items():
        at = f"{where}.http.middlewares.{name}"
        if not isinstance(mw, dict) or len(mw) != 1:
            problems.append(f"{at} must be a mapping with exactly one middleware type")
        elif "headers" not in mw:
            problems.append(f"{at}: validate only checks headers middlewares, not {next(iter(mw))}")
        elif not isinstance(mw["headers"], dict) or set(mw["headers"]) != {"stsSeconds"}:
            problems.append(f"{at}.headers must set stsSeconds and nothing else (validate checks no other key)")
        elif type(mw["headers"]["stsSeconds"]) is not int or mw["headers"]["stsSeconds"] <= 0:
            problems.append(f"{at}.headers.stsSeconds must be a positive integer, not {mw['headers']['stsSeconds']!r}")
    return {f"{name}@file" for name in http["middlewares"]}

def check(label, path, proxy):
    try:
        spec = (yaml.safe_load(open(path)) or {}).get("spec") or {}
        values = yaml.safe_load(spec.get("valuesContent") or "")
    except (OSError, yaml.YAMLError) as e:
        problems.append(f"{label}: {e}".replace("\n", " "))
        return None
    if not isinstance(values, dict):
        problems.append(f"{label}: spec.valuesContent isn't a YAML mapping")
        return None
    if spec.get("failurePolicy") != "retry":
        problems.append(f"{label}: spec.failurePolicy is {spec.get('failurePolicy') or 'unset'}; set retry "
                        "(unset means reinstall, which uninstalls Traefik when an upgrade fails)")
    ports = values.get("ports") or {}
    for name, port in ports.items():
        if not isinstance(port, dict):
            if port is not None:  # null removes one of the chart's ports
                problems.append(f"{label}: ports.{name} isn't a mapping")
            continue
        pp = port.pop("proxyProtocol", None)
        if proxy and name in ("web", "websecure") and pp != {"trustedIPs": ["PLACEHOLDER_PROXY_IP"]}:
            problems.append(f"{label}: ports.{name}.proxyProtocol isn't trustedIPs: [PLACEHOLDER_PROXY_IP]")
        elif pp is not None and not proxy:
            problems.append(f"{label}: ports.{name} has proxyProtocol, which belongs in templates/traefik-proxy.yaml only")
        http = port.get("http") or {}
        # the chart's default, redirections: {entryPoint: {}}, redirects nothing
        redirect = (http.get("redirections") or {}).get("entryPoint")
        if redirect and port.get("allowACMEByPass") is not True:
            problems.append(f"{label}: ports.{name} redirects without allowACMEByPass: true, "
                            "so Let's Encrypt's HTTP-01 challenge would be redirected too")
    access = values.get("accessLog") or {}
    if access.get("enabled"):
        fields = access.get("fields") or {}
        headers = fields.get("headers") or {}
        if access.get("format") != "json":
            problems.append(f"{label}: accessLog.format must be json")
        if (fields.get("queryParameters") or {}).get("defaultMode") != "drop":
            problems.append(f"{label}: accessLog.fields.queryParameters.defaultMode must be drop (query strings carry tokens)")
        # unset is the chart's default, drop
        if headers.get("defaultMode", "drop") != "drop" or headers.get("names"):
            problems.append(f"{label}: accessLog.fields.headers must drop every header (Cookie and Authorization are credentials)")
    defined = set()
    file_provider = (values.get("providers") or {}).get("file") or {}
    if file_provider.get("enabled"):
        defined |= file_middlewares(label, file_provider.get("content"))
    for o in values.get("extraObjects") or []:
        if isinstance(o, dict) and o.get("kind") == "Middleware":
            meta = o.get("metadata") or {}
            if not meta.get("namespace") or not meta.get("name"):
                problems.append(f"{label}: extraObjects Middleware {meta.get('name') or '(no name)'} "
                                "needs metadata.name and metadata.namespace")
            else:
                defined.add(f"{meta['namespace']}-{meta['name']}@kubernetescrd")
    for name, port in ports.items():
        mws = ((port.get("http") or {}).get("middlewares") or []) if isinstance(port, dict) else []
        if not isinstance(mws, list):
            problems.append(f"{label}: ports.{name}.http.middlewares must be a list, not {mws!r}")
            continue
        for mw in mws:
            if not isinstance(mw, str) or "@" not in mw:
                problems.append(f"{label}: ports.{name}.http.middlewares: {mw!r} needs its provider (name@file)")
            elif mw not in defined:
                problems.append(f"{label}: ports.{name}.http.middlewares: {mw} isn't defined in this file "
                                "(in providers.file.content for @file, as an extraObjects Middleware for @kubernetescrd)")
    spec.pop("valuesContent", None)
    return spec, values

checked = []
for label, path, proxy in (("traefik-config.yaml", sys.argv[1], False),
                           ("templates/traefik-proxy.yaml", sys.argv[2], True)):
    try:
        checked.append(check(label, path, proxy))
    except Exception as e:
        problems.append(f"{label}: couldn't check: {type(e).__name__}: {e}")
        checked.append(None)
if all(checked):
    (plain_spec, plain_values), (proxy_spec, proxy_values) = checked
    for what, a, b in (("spec", plain_spec, proxy_spec), ("valuesContent (apart from proxyProtocol)", plain_values, proxy_values)):
        keys = sorted(str(k) for k in set(a) | set(b) if a.get(k) != b.get(k))
        if keys:
            problems.append(f"traefik-config.yaml and templates/traefik-proxy.yaml differ in {what}: {', '.join(keys)}")
print("\n".join(problems))
sys.exit(1 if problems else 0)
PY
  ); then
    echo "  OK:   both Traefik configs set failurePolicy retry, match apart from proxyProtocol, define each entry point middleware they use (file provider ones: headers with only a positive stsSeconds), redirect only with allowACMEByPass, and keep query strings and headers out of the access log"
    return 0
  fi
  echo "  FAIL: Traefik config"
  local line
  while IFS= read -r line; do echo "        $line"; done <<< "$output"
  return 1
}

# apply and deploy run the Jobs labelled arcus.io/role=schema-migration
# themselves and leave them out of kubectl apply -k, which can't change a Job,
# so a Job in config/ without the label would stop apply the first time it
# changed. And modelmanager's tag has to keep up with the services', or a
# release's schema changes don't run before its services start.
function _validate_schema_jobs() {
  local rendered jobs unlabelled schema_tag newest failed=0
  if ! rendered=$($KUBECTL kustomize config 2>/dev/null); then
    echo "  SKIP: config/ does not build"
    return 0
  fi
  jobs=$(awk '
    function flush() { if (kind == "Job") print name, role; kind = ""; name = ""; role = ""; meta = 0 }
    $0 == "---" { flush(); next }
    $1 == "kind:" && !/^ / { kind = $2 }
    $0 == "metadata:" { meta = 1; next }
    meta && !/^  / { meta = 0 }
    meta && /^  name: / { name = $2 }
    meta && /^    arcus\.io\/role: / { role = $2 }
    END { flush() }
  ' <<< "$rendered")
  unlabelled=$(awk '$2 != "schema-migration" { printf " %s", $1 }' <<< "$jobs")
  if [[ -z "$jobs" ]]; then
    echo "  FAIL: config/ has no schema jobs, so apply would have nothing to run before the services"
    failed=1
  elif [[ -n "$unlabelled" ]]; then
    echo "  FAIL: Jobs without the arcus.io/role: schema-migration label:${unlabelled}"
    failed=1
  else
    echo "  OK:   every Job in config/ is a labelled schema job ($(awk '{ printf "%s%s", sep, $1; sep = ", " }' <<< "$jobs"))"
  fi

  schema_tag=$(_configured_tag "$(_schema_image)")
  newest=$(awk '$1 == "newTag:" { gsub(/["\047]/, "", $2); print $2 }' "$ROOT/config/kustomization.yaml" | sort -V | tail -n 1)
  if [[ -z "$schema_tag" ]]; then
    echo "  FAIL: config/kustomization.yaml sets no newTag for $(_schema_image)"
    failed=1
  elif [[ "$schema_tag" != "$newest" ]]; then
    echo "  FAIL: modelmanager is at ${schema_tag} in config/kustomization.yaml, behind the services' ${newest}"
    failed=1
  else
    echo "  OK:   modelmanager runs the services' release (${schema_tag})"
  fi
  return "$failed"
}

# apply builds the shared Secret from the files in secret/, and a pod that requires
# a key the Secret lacks (a secretKeyRef, or an item of a secret volume or a
# projected volume's secret source, without optional: true) doesn't start. So
# every key a manifest requires must be one configure creates and verifyconfig
# checks (SHARED_SECRETS_* in config.sh), and every key listed there must still
# be read by a manifest. A key in RETIRED_SECRETS must be in neither: no manifest
# reads it, optional or not, and configure doesn't create it.
function _validate_shared_secret_keys() {
  local rendered output
  if ! rendered=$($KUBECTL kustomize config 2>/dev/null); then
    echo "  SKIP: config/ does not build"
    return 0
  fi
  # grafana.yaml isn't in config/kustomization.yaml: apply copies it into the overlay
  if output=$(python3 - <(printf '%s\n' "$rendered") "$ROOT/config/stateful/grafana.yaml" \
      "${SHARED_SECRETS_GENERATED[*]} ${SHARED_SECRETS_EXTERNAL[*]}" "${RETIRED_SECRETS[*]}" 2>&1 <<'PY'
import sys, yaml
listed = set(sys.argv[3].split())
retired = set(sys.argv[4].split())
required, optional = {}, {}
def walk(o, src):
    if isinstance(o, dict):
        ref = o.get("secretKeyRef")
        if isinstance(ref, dict) and ref.get("name") == "shared":
            if ref.get("optional"):
                optional.setdefault(ref["key"], set()).add(src)
            else:
                required.setdefault(ref["key"], set()).add(src)
        # a secret volume names it secretName, a projected volume's source name
        vol = o.get("secret")
        if isinstance(vol, dict) and vol.get("secretName", vol.get("name")) == "shared":
            for item in vol.get("items") or []:
                if vol.get("optional"):
                    optional.setdefault(item["key"], set()).add(src)
                else:
                    required.setdefault(item["key"], set()).add(src)
        for v in o.values():
            walk(v, src)
    elif isinstance(o, list):
        for v in o:
            walk(v, src)
for f in sys.argv[1:3]:
    for doc in yaml.safe_load_all(open(f)):
        if isinstance(doc, dict):
            walk(doc, f"{doc.get('kind')}/{doc.get('metadata', {}).get('name')}")
problems = []
for key in sorted(retired & (set(required) | set(optional))):
    srcs = required.get(key, set()) | optional.get(key, set())
    problems.append(f"{key}: retired (RETIRED_SECRETS in script/config.sh), but {', '.join(sorted(srcs))} reads it")
for key in sorted(retired & listed):
    problems.append(f"{key}: in both RETIRED_SECRETS and SHARED_SECRETS_* in script/config.sh")
for key in sorted(set(required) - listed - retired):
    problems.append(f"{key}: required by {', '.join(sorted(required[key]))}, but configure doesn't create it; "
                    "add it to SHARED_SECRETS_GENERATED (and generate it in configure) or SHARED_SECRETS_EXTERNAL "
                    "in script/config.sh, or make the reference optional: true")
for key in sorted(listed - set(required) - set(optional)):
    problems.append(f"{key}: listed in script/config.sh's SHARED_SECRETS_*, but no manifest in config/ reads it")
for p in problems:
    print(p)
only_optional = sorted(set(optional) - set(required))
print(f"{len(required)} required keys" + (f"; optional: {', '.join(only_optional)}" if only_optional else ""))
sys.exit(1 if problems else 0)
PY
  ); then
    echo "  OK:   every key of Secret shared that a manifest requires is created by configure and checked by verifyconfig (${output##*$'\n'})"
    return 0
  fi
  echo "  FAIL: Secret shared: the manifests and script/config.sh's SHARED_SECRETS_* do not match up"
  sed '/^[0-9]* required keys/d; s/^/        /' <<< "$output"
  return 1
}

# Every rule in alerting.yaml needs a runbook in docs/runbooks/<uid>.md (with the
# four sections the README asks for, and a header that states the rule's severity
# and group) that its runbook_url annotation points to, every runbook needs a rule
# and a matching entry in the README's index, and every rule needs a
# __dashboardUid__/__panelId__ naming a panel in config/dashboards/. This is what
# the notification's Runbook and Panel links rely on. The text Pushover gets
# (summary, description and the runbook line) must fit its 1024-character limit.
function _validate_alert_rules() {
  local output
  if output=$(python3 - "$ROOT" 2>&1 <<'PY'
import glob, json, os, re, sys, yaml
root = sys.argv[1]
base = "https://github.com/wl-net/arcus-k8s/blob/PLACEHOLDER_RUNBOOK_REF/docs/runbooks/"
sections = ["What it means", "Confirm", "Fix", "Related alerts"]
problems, rules = [], 0
panels = {}
for f in glob.glob(f"{root}/config/dashboards/*.json"):
    d = json.load(open(f))
    ids = set()
    def walk(ps):
        for p in ps:
            ids.add(str(p.get("id")))
            walk(p.get("panels") or [])
    walk(d["panels"])
    panels[d["uid"]] = ids
readme = open(f"{root}/docs/runbooks/README.md").read()
index = dict(re.findall(r"^\| \[[^\]]+\]\(([^)]+)\.md\) \| \S+ \| (.*) \|$", readme, re.M))
seen = set()
for g in yaml.safe_load(open(f"{root}/config/grafana/alerting.yaml"))["groups"]:
    for r in g["rules"]:
        rules += 1
        uid, a = r["uid"], r.get("annotations", {})
        seen.add(uid)
        path = f"{root}/docs/runbooks/{uid}.md"
        want = "Error" if uid == "monitoring-service-down" else "KeepLast"
        if r.get("execErrState") != want:
            problems.append(f"{uid}: execErrState should be {want} (a datasource restarting during apply must not raise DatasourceError; only Monitoring Service Down carries a datasource outage)")
        if a.get("runbook_url") != f"{base}{uid}.md":
            problems.append(f"{uid}: runbook_url should be {base}{uid}.md")
        if not os.path.exists(path):
            problems.append(f"{uid}: docs/runbooks/{uid}.md is missing")
        else:
            text = open(path).read()
            if not text.startswith(f"# {r['title']}\n"):
                problems.append(f"{uid}: docs/runbooks/{uid}.md should start with '# {r['title']}'")
            for sec in sections:
                if f"\n## {sec}\n" not in text:
                    problems.append(f"{uid}: docs/runbooks/{uid}.md has no '## {sec}' section")
            header = text.split("\n")[2]
            if not header.startswith(f"Severity **{r['labels'].get('severity')}** · group {g['name']} · fires "):
                problems.append(f"{uid}: line 3 of docs/runbooks/{uid}.md should start 'Severity **{r['labels'].get('severity')}** · group {g['name']} · fires ...'")
            fires = header.split(" · ")[-1].rstrip(".")
            if uid not in index:
                problems.append(f"{uid}: not in the docs/runbooks/README.md index")
            elif index[uid].lower() != fires.lower():
                problems.append(f"{uid}: the README index says '{index[uid]}' but the runbook says '{fires}'")
        # $value renders every query's labels and values, not a number: use $values.<refId>.Value
        if re.search(r"\$value\b", a.get("summary", "") + a.get("description", "")):
            problems.append(f"{uid}: summary or description uses $value, which renders the whole values dump; use $values.<refId>.Value")
        # what Pushover gets: the summary line, the description and the runbook line
        text_len = len(a.get("summary", "")) + len(a.get("description", "")) + len(a.get("runbook_url", "")) + 16
        if text_len > 1024:
            problems.append(f"{uid}: summary + description + runbook link is {text_len} characters, over Pushover's 1024 limit")
        dash, panel = a.get("__dashboardUid__"), a.get("__panelId__")
        if dash not in panels:
            problems.append(f"{uid}: __dashboardUid__ {dash} is not a dashboard in config/dashboards/")
        elif str(panel) not in panels[dash]:
            problems.append(f"{uid}: panel {panel} is not in dashboard {dash}")
for f in glob.glob(f"{root}/docs/runbooks/*.md"):
    name = os.path.basename(f)[:-3]
    if name != "README" and name not in seen:
        problems.append(f"docs/runbooks/{name}.md has no rule with that uid")
for pr in problems:
    print(pr)
print(f"{rules} rules")
sys.exit(1 if problems else 0)
PY
  ); then
    echo "  OK:   alerting.yaml: every rule has a runbook, an index entry and a panel that exist, and fits Pushover (${output##*$'\n'})"
    return 0
  fi
  echo "  FAIL: alerting.yaml: rules, runbooks and panel links do not match up"
  sed '$d' <<< "$output" | sed 's/^/        /'
  return 1
}

# The image config/$1 runs (its first image: line), so the checks use the versions
# that are deployed.
function _manifest_image() {
  awk '$1 == "image:" { print $2; exit } $1 == "-" && $2 == "image:" { print $3; exit }' "$ROOT/config/$1"
}

# Run check $1 as a docker command, printing OK or FAIL with the command's output.
function _docker_check() {
  local name=$1 output
  shift
  if output=$("$@" 2>&1); then
    echo "  OK:   $name"
    return 0
  fi
  echo "  FAIL: $name"
  tail -n 30 <<< "$output" | sed 's/^/        /'
  return 1
}

# Check the monitoring configuration with the programs that will load it:
# promtool for Prometheus, the blackbox exporter's and Loki's own config checks,
# alloy validate, and a Grafana started against the provisioning files, which is
# the only way to find out whether every alert rule, the notification template
# and the contact points apply would write are accepted. Grafana exits at
# startup when provisioning fails, so this is what keeps a typo in
# alerting.yaml from taking down a datacenter's alerting.
function _validate_monitoring() {
  local failed=0 image
  local work
  work=$(mktemp -d)
  # shellcheck disable=SC2064 # expand now: the directory name is fixed
  trap "rm -rf '$work'" RETURN

  image=$(_manifest_image stateful/prometheus.yaml)
  _docker_check "prometheus.yaml (promtool, $image)" \
    docker run --rm -v "$ROOT/config/extrafiles/prometheus.yaml:/check/prometheus.yaml:ro" \
    --entrypoint promtool "$image" check config --syntax-only /check/prometheus.yaml || failed=1

  image=$(_manifest_image monitoring/blackbox-exporter.yaml)
  _docker_check "blackbox.yaml ($image)" \
    docker run --rm -v "$ROOT/config/extrafiles/blackbox.yaml:/check/blackbox.yaml:ro" \
    "$image" --config.check --config.file=/check/blackbox.yaml || failed=1

  image=$(_manifest_image egress/egress-proxy.yaml)
  _docker_check "egress-proxy.yaml (envoy --mode validate, $image)" \
    docker run --rm -v "$ROOT/config/extrafiles/egress-proxy.yaml:/check/egress-proxy.yaml:ro" \
    "$image" --mode validate -c /check/egress-proxy.yaml || failed=1

  # Rendered with the default retention, as apply would
  image=$(_manifest_image stateful/loki.yaml)
  ARCUS_LOKI_RETENTION_DAYS="" _render_loki_config "$work/loki.yaml"
  chmod a+r "$work/loki.yaml"
  _docker_check "loki.yaml ($image)" \
    docker run --rm -v "$work/loki.yaml:/check/loki.yaml:ro" \
    "$image" -config.file=/check/loki.yaml -verify-config || failed=1

  image=$(_manifest_image logging/alloy.yaml)
  _docker_check "config.alloy ($image)" \
    docker run --rm -v "$ROOT/config/logging/config.alloy:/check/config.alloy:ro" "$image" validate /check/config.alloy || failed=1

  # Grafana, provisioned the way the StatefulSet mounts it: rules rendered with the
  # default thresholds, plus the contact points and policy for a Discord webhook
  # and Pushover keys, so that generator is checked too
  mkdir -p "$work/provisioning/datasources" "$work/provisioning/alerting" "$work/provisioning/dashboards/json"
  cp "$ROOT/config/grafana/datasources.yaml" "$work/provisioning/datasources/"
  cp "$ROOT/config/grafana/dashboards.yaml" "$work/provisioning/dashboards/"
  cp "$ROOT"/config/dashboards/*.json "$work/provisioning/dashboards/json/"
  ARCUS_EXPECTED_HUBS="" _render_alert_rules "$work/provisioning/alerting/alerting.yaml"
  ARCUS_ALERT_DISCORD_WEBHOOK="https://discord.com/api/webhooks/0/check" \
    ARCUS_ALERT_PUSHOVER_USER_KEY="check" ARCUS_ALERT_PUSHOVER_API_TOKEN="check" \
    _grafana_notifications > "$work/provisioning/alerting/notifications.yaml"
  chmod -R a+rX "$work"
  local expected_rules
  expected_rules=$(grep -c '^  - uid: ' "$ROOT/config/grafana/alerting.yaml")
  image=$(_manifest_image stateful/grafana.yaml)
  local name="arcus-validate-grafana-$$"
  docker rm -f "$name" &>/dev/null || true
  if ! docker run -d --name "$name" -e GF_SECURITY_ADMIN_PASSWORD=validate \
       -v "$work/provisioning:/etc/grafana/provisioning:ro" "$image" > /dev/null; then
    echo "  FAIL: could not start $image"
    return 1
  fi
  local deadline=$((SECONDS + 120)) health="" rules
  while ((SECONDS < deadline)); do
    if [[ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" != "true" ]]; then
      break
    fi
    health=$(docker exec "$name" curl -sf http://localhost:3000/api/health 2>/dev/null) && break
    sleep 2
  done
  if [[ -z "$health" ]]; then
    echo "  FAIL: Grafana ($image) did not come up with this provisioning"
    docker logs "$name" 2>&1 | grep -iE 'error|fail|provision' | tail -n 20 | sed 's/^/        /'
    failed=1
  else
    rules=$(docker exec "$name" curl -sf -u admin:validate http://localhost:3000/api/v1/provisioning/alert-rules 2>/dev/null \
      | python3 -c 'import sys, json; print(len(json.load(sys.stdin)))' 2>/dev/null) || rules=0
    if [[ "$rules" == "$expected_rules" ]]; then
      echo "  OK:   alerting.yaml: Grafana ($image) loaded all $rules alert rules, the notification template and the contact points"
    else
      echo "  FAIL: alerting.yaml: Grafana ($image) loaded $rules of $expected_rules alert rules"
      docker logs "$name" 2>&1 | grep -iE 'error|fail|provision' | tail -n 20 | sed 's/^/        /'
      failed=1
    fi
    # Every dashboard in config/dashboards/ must have been provisioned: Grafana logs
    # and skips a dashboard whose JSON is invalid, so a typo would only show up as
    # a missing dashboard (and alert rules that lose their panel links) after apply.
    local dash_file dash_uid dash_loaded=0 dash_total=0
    for dash_file in "$ROOT"/config/dashboards/*.json; do
      dash_total=$((dash_total + 1))
      dash_uid=$(python3 -c 'import sys, json; print(json.load(open(sys.argv[1]))["uid"])' "$dash_file" 2>/dev/null) || dash_uid=""
      if [[ -n "$dash_uid" ]] && docker exec "$name" curl -sf -u admin:validate "http://localhost:3000/api/dashboards/uid/${dash_uid}" > /dev/null 2>&1; then
        dash_loaded=$((dash_loaded + 1))
      else
        echo "  FAIL: dashboard $(basename "$dash_file") (uid ${dash_uid:-unreadable}) was not provisioned"
        failed=1
      fi
    done
    if [[ "$dash_loaded" -eq "$dash_total" ]]; then
      echo "  OK:   all $dash_total dashboards provisioned"
    fi
    local policy
    policy=$(docker exec "$name" curl -sf -u admin:validate http://localhost:3000/api/v1/provisioning/policies 2>/dev/null)
    if [[ "$policy" == *'"receiver":"arcus-discord"'* ]]; then
      echo "  OK:   notification policy provisioned"
    else
      echo "  FAIL: notification policy was not provisioned: ${policy:-no answer}"
      failed=1
    fi
  fi
  docker rm -f "$name" &>/dev/null || true
  return $failed
}
