# shellcheck shell=bash
# Deployment and application management functions

# Print a Prometheus file_sd target group labeled datastore=$1 for the
# comma-separated hosts in $3, adding the default port $2 to any host without one.
function _datastore_targets() {
  local name=$1 port=$2 host targets=""
  local -a hosts
  IFS=',' read -ra hosts <<< "$3"
  for host in "${hosts[@]}"; do
    host=${host// /}
    [[ -n "$host" ]] || continue
    [[ "$host" == *:* ]] || host="$host:$port"
    targets+="${targets:+, }\"$host\""
  done
  printf '{"targets": [%s], "labels": {"datastore": "%s"}}' "$targets" "$name"
}

# Print Prometheus file_sd target groups for the comma-separated admin domains of
# the other datacenters in $1: each one's Grafana health endpoint, labeled peer=<domain>.
function _peer_targets() {
  local domain groups=""
  local -a domains
  IFS=',' read -ra domains <<< "$1"
  for domain in "${domains[@]}"; do
    domain=${domain// /}
    [[ -n "$domain" ]] || continue
    groups+="${groups:+,$'\n' }{\"targets\": [\"https://$domain/api/health\"], \"labels\": {\"peer\": \"$domain\"}}"
  done
  printf '[%s]\n' "$groups"
}

# Print Prometheus file_sd target groups for this cluster's public URLs on domain $1
# (and the admin domain $2 if there is one), resolved through public DNS as a user would.
function _public_targets() {
  local domain=$1 admin=$2
  local targets="\"https://$domain/\", \"https://client.$domain/\", \"https://static.$domain/\""
  [[ -z "$admin" ]] || targets+=", \"https://$admin/api/health\""
  printf '[{"targets": [%s], "labels": {}}]\n' "$targets"
}

# Print the Prometheus file_sd target group for the grafana job: Grafana's Service,
# with its metrics under the sub path $1 (_admin_path), since under one Grafana
# answers /metrics with a redirect to its public URL.
function _grafana_targets() {
  printf '[{"targets": ["grafana-service.default.svc.cluster.local:3000"], "labels": {"__metrics_path__": "%s/metrics"}}]\n' "$1"
}

# Print Prometheus file_sd target groups that reach each other datacenter's public
# services at that datacenter: for the comma-separated peer admin domains in $1, the
# peer's own address with the public hostnames of domain $2 sent as Host header and
# TLS server name (the blackbox exporter's hostname parameter), labeled
# peer=<admin domain> and hostname=<public hostname>.
function _peer_public_targets() {
  local peer host groups=""
  local -a admin_domains
  IFS=',' read -ra admin_domains <<< "$1"
  for peer in "${admin_domains[@]}"; do
    peer=${peer// /}
    [[ -n "$peer" ]] || continue
    for host in "$2" "client.$2" "static.$2"; do
      groups+="${groups:+,$'\n' }{\"targets\": [\"https://$peer/\"], \"labels\": {\"peer\": \"$peer\", \"hostname\": \"$host\"}}"
    done
  done
  printf '[%s]\n' "$groups"
}

# Write config/grafana/alerting.yaml to $1 with its PLACEHOLDER_* tokens filled in:
# PLACEHOLDER_EXPECTED_HUBS from .config/expected-hubs (default 4), the most hubs
# Unexpected Hub Connections allows, and PLACEHOLDER_RUNBOOK_REF, the commit the
# runbook links name, so they show the runbook that matches the deployed rule
# even after a rollback (master when this isn't a git checkout).
function _render_alert_rules() {
  local hubs="${ARCUS_EXPECTED_HUBS:-4}" ref
  if ! [[ "$hubs" =~ ^[0-9]+$ ]]; then
    echo "Error: .config/expected-hubs must be a whole number, not '${hubs}'."
    return 1
  fi
  ref=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null) || ref=master
  sed -e "s/PLACEHOLDER_EXPECTED_HUBS/${hubs}/g" -e "s/PLACEHOLDER_RUNBOOK_REF/${ref}/g" \
    "$ROOT/config/grafana/alerting.yaml" > "$1"
}

# Write config/extrafiles/loki.yaml to $1 with PLACEHOLDER_LOKI_RETENTION filled
# from .config/loki-retention-days (default 7), how many days Loki keeps logs.
# Grafana's alert state history keeps its own 30 days (retention_stream).
function _render_loki_config() {
  local days="${ARCUS_LOKI_RETENTION_DAYS:-7}"
  if ! [[ "$days" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: .config/loki-retention-days must be a whole number of days, not '${days}'."
    return 1
  fi
  sed "s/PLACEHOLDER_LOKI_RETENTION/$((days * 24))h/" "$ROOT/config/extrafiles/loki.yaml" > "$1"
}

# Print the entries of .config/admin-allowed-sources one per line: IPv4 and IPv6
# addresses and CIDR ranges, separated by commas, spaces or newlines; # starts
# a comment that runs to the end of the line. If one isn't an address or range,
# print why and fail: Traefik would refuse the Middleware and drop the admin
# routes with it.
function _admin_sources() {
  [[ -n "${ARCUS_ADMIN_ALLOWED_SOURCES-}" ]] || return 0
  if ! command -v python3 > /dev/null; then
    echo "python3, which checks it, is not installed"
    return 1
  fi
  python3 - "$ARCUS_ADMIN_ALLOWED_SOURCES" <<'PY'
import ipaddress, re, sys
text = re.sub(r"#[^\n]*", "", sys.argv[1])
entries = [e for e in re.split(r"[,\s]+", text) if e]
for e in entries:
    # Only what Go's net.ParseIP and ParseCIDR take: no netmasks, no zones
    try:
        if not re.fullmatch(r"[0-9A-Fa-f.:]+(/[0-9]{1,3})?", e):
            raise ValueError
        ipaddress.ip_network(e, strict=False)
    except ValueError:
        print(f"'{e}' is not an IP address or CIDR range")
        sys.exit(1)
print("\n".join(entries))
PY
}

# Print .config/admin-path, the path Grafana is served under on the admin
# domains, as /name[/name...] with no trailing slash, or nothing when it is unset
# or /. Under one, Traefik routes only that path to Grafana and answers 404 at /,
# so finding the admin domain (it is in DNS and the certificate logs) doesn't
# find Grafana; GET /api/health stays open at the root for the probes. If it
# isn't a plain path, print why and fail.
function _admin_path() {
  local path=${ARCUS_ADMIN_PATH-}
  path=${path#"${path%%[![:space:]]*}"}
  path=${path%"${path##*[![:space:]]}"}
  while [[ "$path" == /* ]]; do path=${path#/}; done
  while [[ "$path" == */ ]]; do path=${path%/}; done
  [[ -n "$path" ]] || return 0
  if [[ ! "/$path" =~ ^(/[A-Za-z0-9_~-][A-Za-z0-9._~-]*)+$ ]]; then
    echo "'${ARCUS_ADMIN_PATH}' isn't a path of letters, digits and . _ ~ - (no part may start with a dot)"
    return 1
  fi
  if [[ "$path" == api || "$path" == api/* ]]; then
    echo "'${ARCUS_ADMIN_PATH}' is under /api, where Grafana's API and the open /api/health are"
    return 1
  fi
  # Grafana strips the path from any request that starts with it, string-wise,
  # so /a would turn the probes' /api/health into pi/health
  if [[ /api/health == "/$path"* ]]; then
    echo "'${ARCUS_ADMIN_PATH}' is the start of /api/health, which Grafana would then fail to answer at the root"
    return 1
  fi
  printf '/%s\n' "$path"
}

# Print the arguments of kube-system's Traefik, one per line; fail when they
# can't be read (no such Deployment, no access, no cluster)
function _traefik_args() {
  $KUBECTL get deployment -n kube-system traefik \
    -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' 2>/dev/null
}

# Print, one per line, what would let more through the admin-allowlist than its
# list says: an entry that is a /0, has host bits set (Traefik widens it to the
# network), or covers k3s's default pod network or proxy-real-ip; a
# proxy-real-ip that is wide or covers the pod network, since Traefik believes
# a PROXY header from any address in it; and, when the cluster answers, a
# Traefik that doesn't see each client's own address: externalTrafficPolicy
# other than Local, PROXY protocol trusted from anyone, or not from all of
# proxy-real-ip. Prints nothing while the list is empty.
function _admin_allowlist_warnings() {
  local sources etp args
  if ! sources=$(_admin_sources) || [[ -z "$sources" ]]; then
    return 0
  fi
  if etp=$($KUBECTL get service -n kube-system traefik -o jsonpath='{.spec.externalTrafficPolicy}' 2>/dev/null) \
      && [[ "$etp" != Local ]]; then
    echo "Traefik's Service has externalTrafficPolicy ${etp:-unset}, not Local, so every client arrives as the node; run ./arcuscmd.sh install traefik"
  fi
  # Empty when they can't be read, and then not checked
  args=$(_traefik_args) || args=""
  python3 - "$sources" "${ARCUS_PROXY_REAL_IP-}" "$args" <<'PY'
import ipaddress, re, sys

MAPPED = ipaddress.ip_network("::ffff:0:0/96")
# k3s's default --cluster-cidr
PODS = ipaddress.ip_network("10.42.0.0/16")

def net(text):
    # As Go's net.IPNet.Contains, which Traefik uses, matches it: from /96 up,
    # ::ffff:a.b.c.d/n is the IPv4 range a.b.c.d/(n-96)
    n = ipaddress.ip_network(text, strict=False)
    if n.version == 6 and n.prefixlen >= 96 and n.subnet_of(MAPPED):
        n = ipaddress.ip_network(f"{n.network_address.ipv4_mapped}/{n.prefixlen - 96}")
    return n

def nets(text):
    out = []
    for e in re.split(r"[,\s]+", text.strip()):
        try:
            out.append((e, net(e)))
        except ValueError:
            pass
    return out

def overlaps(a, b):
    return a.version == b.version and a.overlaps(b)

proxies = nets(sys.argv[2])
for e, n in nets(sys.argv[1]):
    if n.prefixlen == 0:
        print(f"{e} lets in every IPv{n.version} address")
        continue
    i = ipaddress.ip_interface(e)
    if i.ip != i.network.network_address:
        print(f"{e} has host bits set, so Traefik lets in all of {n}")
    if overlaps(n, PODS):
        print(f"{e} covers k3s's pod network ({PODS}): any pod, and the node itself (10.42.0.1), that connects to Traefik inside the cluster gets in")
    for p_text, p in proxies:
        if overlaps(n, p):
            print(f"{e} covers proxy-real-ip ({p_text}): whatever reaches Traefik through the proxy without a PROXY header gets in")

for p_text, p in proxies:
    if p.num_addresses > 8:
        print(f"proxy-real-ip ({p_text}) is wider than a few proxies, and Traefik takes the PROXY header from all of {p}: any device there can claim a listed address")
    if overlaps(p, PODS):
        print(f"proxy-real-ip ({p_text}) covers k3s's pod network ({PODS}): any pod can send Traefik a PROXY header claiming a listed address")

args = [a.lower() for a in sys.argv[3].split("\n") if a]
for ep in ("web", "websecure") if args else ():
    flag = f"--entrypoints.{ep}.proxyprotocol."
    if flag + "insecure" in args or flag + "insecure=true" in args:
        print(f"Traefik's {ep} entry point trusts PROXY protocol from anyone, so a client can claim any address; run ./arcuscmd.sh install traefik")
    trusted = [t for a in args if a.startswith(flag + "trustedips=")
               for _, t in nets(a[len(flag + "trustedips="):])]
    missing = [p_text for p_text, p in proxies
               if not any(p.version == t.version and p.subnet_of(t) for t in trusted)]
    if missing:
        print(f"Traefik's {ep} entry point doesn't trust PROXY protocol from proxy-real-ip ({', '.join(missing)}), so it sees the proxy instead of the client; run ./arcuscmd.sh install traefik")
PY
}

# Filter an admin Ingress, stdin to stdout: with Grafana's sub path $1, each
# path: / entry becomes two, $1 (Exact) and $1/ (Prefix). Traefik turns a Prefix
# into a plain string PathPrefix, so a Prefix of $1 alone would also send
# /<path>xyz to Grafana, which strips the path from it and answers with a page
# that gives both away. Without a path the Ingress passes unchanged.
function _admin_ingress_paths() {
  ADMIN_PATH=$1 awk '
    function entry(path, type,    i, line) {
      print indent "- path: " path
      for (i = 1; i <= n; i++) {
        line = body[i]
        if (line ~ /^ *pathType: /) sub(/pathType: .*/, "pathType: " type, line)
        print line
      }
    }
    function both() {
      entry(ENVIRON["ADMIN_PATH"], "Exact")
      entry(ENVIRON["ADMIN_PATH"] "/", "Prefix")
      held = 0
    }
    # The rest of the entry is indented past its "- "
    held && index($0, indent "  ") == 1 { body[++n] = $0; next }
    held { both() }
    ENVIRON["ADMIN_PATH"] != "" && /^ *- path: \/$/ {
      indent = $0
      sub(/- path: \/$/, "", indent)
      held = 1
      n = 0
      next
    }
    { print }
    END { if (held) both() }'
}

# Write config/service/admin-ingress.yaml to $1 for this datacenter: Grafana's
# routes on admin.<domain> with the certificate for cert-issuer, its path: /
# moved under .config/admin-path (_admin_ingress_paths), and the admin-allowlist Middleware's
# sourceRange from .config/admin-allowed-sources. Without that it keeps config/'s
# 0.0.0.0/0 and ::/0, so anyone reaches Grafana.
function _render_admin_ingress() {
  local sources path cert=staging
  if ! sources=$(_admin_sources); then
    echo "Error: .config/admin-allowed-sources: ${sources}."
    return 1
  fi
  if ! path=$(_admin_path); then
    echo "Error: .config/admin-path: ${path}."
    return 1
  fi
  if [[ "${ARCUS_CERT_TYPE:-}" == production ]]; then
    cert=production
  fi
  sed -e "s/arcussmarthome\.com/${ARCUS_DOMAIN_NAME}/g" -e "s/nginx-staging-tls/nginx-${cert}-tls/g" \
    "$ROOT/config/service/admin-ingress.yaml" | _admin_ingress_paths "$path" | SOURCES="$sources" awk '
      # The list under sourceRange: becomes the configured entries
      skip && /^ *- / { next }
      { skip = 0 }
      /^ *sourceRange:$/ && ENVIRON["SOURCES"] != "" {
        print
        indent = $0
        sub(/sourceRange:$/, "", indent)
        n = split(ENVIRON["SOURCES"], entry, "\n")
        for (i = 1; i <= n; i++) print indent "- " entry[i]
        skip = 1
        next
      }
      { print }' > "$1"
}

# Write config/service/dc-admin-ingress.yaml to $1 for the separate admin domain
# in .config/admin-domain, its path: / moved under .config/admin-path.
function _render_dc_admin_ingress() {
  local path
  if ! path=$(_admin_path); then
    echo "Error: .config/admin-path: ${path}."
    return 1
  fi
  sed "s!PLACEHOLDER_ADMIN_DOMAIN!${ARCUS_ADMIN_DOMAIN}!" "$ROOT/config/service/dc-admin-ingress.yaml" \
    | _admin_ingress_paths "$path" > "$1"
}

# Write config/stateful/grafana.yaml to $1 for this datacenter: its public URL
# on .config/admin-domain (localhost without one) under .config/admin-path, which
# the image renderer's callback URL carries too.
function _render_grafana() {
  local path
  if ! path=$(_admin_path); then
    echo "Error: .config/admin-path: ${path}."
    return 1
  fi
  sed -e "s!PLACEHOLDER_ADMIN_DOMAIN!${ARCUS_ADMIN_DOMAIN:-localhost}!" \
      -e "s!PLACEHOLDER_ADMIN_PATH!${path:+${path#/}/}!g" \
      "$ROOT/config/stateful/grafana.yaml" > "$1"
}

# Print Grafana alerting provisioning for the contact points in .config/alert-*:
# a Discord contact point, a Pushover one, and a notification policy that sends
# every alert to Discord and critical ones to Pushover as well (with only
# Pushover, the rest go there quietly). With neither configured, prints a file
# that provisions nothing, so a policy set up by hand in Grafana is left alone.
function _grafana_notifications() {
  local discord="${ARCUS_ALERT_DISCORD_WEBHOOK-}"
  local user="${ARCUS_ALERT_PUSHOVER_USER_KEY-}" token="${ARCUS_ALERT_PUSHOVER_API_TOKEN-}"
  if [[ -n "$user" && -z "$token" || -z "$user" && -n "$token" ]]; then
    echo "Error: .config/alert-pushover-user-key and alert-pushover-api-token are needed together." >&2
    return 1
  fi
  echo 'apiVersion: 1'
  if [[ -z "$discord" && -z "$user" ]]; then
    return 0
  fi
  echo 'contactPoints:'
  if [[ -n "$discord" ]]; then
    cat <<EOF
- orgId: 1
  name: arcus-discord
  receivers:
  - uid: arcus-discord
    type: discord
    settings:
      url: '${discord}'
      title: '{{ template "arcus.title" . }}'
      message: '{{ template "arcus.message" . }}'
EOF
  fi
  if [[ -n "$user" ]]; then
    # Critical alerts at high priority, their resolutions and everything else
    # (when there is no Discord) at the quiet ones
    local name priority ok_priority
    for name in arcus-pushover:1:0 arcus-pushover-quiet:-1:-1; do
      IFS=: read -r name priority ok_priority <<< "$name"
      cat <<EOF
- orgId: 1
  name: ${name}
  receivers:
  - uid: ${name}
    type: pushover
    settings:
      userKey: '${user}'
      apiToken: '${token}'
      priority: '${priority}'
      okPriority: '${ok_priority}'
      title: '{{ template "arcus.title" . }}'
      message: '{{ template "arcus.text" . }}'
EOF
    done
  fi
  local default_receiver=arcus-discord
  [[ -n "$discord" ]] || default_receiver=arcus-pushover-quiet
  cat <<EOF
policies:
- orgId: 1
  receiver: ${default_receiver}
  group_by: [alertname]
  group_wait: 30s
  group_interval: 5m
  repeat_interval: 4h
  routes:
EOF
  if [[ -n "$user" ]]; then
    cat <<EOF
  - receiver: arcus-pushover
    object_matchers:
    - [severity, =, critical]
    repeat_interval: 2h
    continue: true
EOF
  fi
  if [[ -n "$discord" ]]; then
    cat <<EOF
  - receiver: arcus-discord
    object_matchers:
    - [severity, =~, .+]
EOF
  fi
}

# Print the image, without its tag, that config/deployments/$1.yaml runs.
function _app_image() {
  local image
  image=$(awk '$1 == "image:" { print $2; exit } $1 == "-" && $2 == "image:" { print $3; exit }' \
    "$ROOT/config/deployments/$1.yaml" 2>/dev/null) || true
  echo "${image%:*}"
}

# Print the newTag config/kustomization.yaml sets for image $1, if it sets one.
function _configured_tag() {
  awk -v image="$1" '
    $1 == "-" && $2 == "name:" { found = ($3 == image); next }
    found && $1 == "newTag:" { gsub(/["\047]/, "", $2); print $2; exit }
  ' "$ROOT/config/kustomization.yaml"
}

# True if $1 is a release tag: two or more numbers joined by dots, optionally
# followed by a build suffix (2026.11.4, 2026.11.4-SNAPSHOT). latest, pr-397 and
# a bare number (a date stamp, a build or PR number) aren't.
function _is_release_tag() {
  local re='^[0-9]+(\.[0-9]+)+(-.+)?$'
  [[ "$1" =~ $re ]]
}

# True if tag $1 is a later release than tag $2. The numbers are compared in
# turn (2026.10.3 is after 2026.9.12), and a build with a suffix comes before the
# release it leads to (2026.11.4-SNAPSHOT before 2026.11.4); builds of one
# release are ordered by suffix (-rc1 before -rc2). A tag that isn't a release
# (latest, pr-397) can't be placed, so it is neither newer nor older than
# anything. (sort -V put those after every release, so a pin on one was never
# dropped.)
function _version_newer() {
  if ! _is_release_tag "$1" || ! _is_release_tag "$2"; then
    return 1
  fi
  local i x y
  local -a a b
  IFS=. read -r -a a <<< "${1%%-*}"
  IFS=. read -r -a b <<< "${2%%-*}"
  for ((i = 0; i < ${#a[@]} || i < ${#b[@]}; i++)); do
    x=$((10#${a[i]:-0}))
    y=$((10#${b[i]:-0}))
    ((x == y)) && continue
    ((x > y)) && return 0
    return 1
  done
  # The same release. The release itself is newer than any build of it...
  local sa="" sb=""
  [[ "$1" != *-* ]] || sa=${1#*-}
  [[ "$2" != *-* ]] || sb=${2#*-}
  if [[ -z "$sa" || -z "$sb" ]]; then
    if [[ -z "$sa" && -n "$sb" ]]; then return 0; fi
    return 1
  fi
  # ...and two builds of it go by suffix, so the schema tag and the skip test
  # don't depend on which service's record is read first
  [[ "$sa" != "$sb" && "$(printf '%s\n%s\n' "$sa" "$sb" | sort -V | tail -n 1)" == "$sa" ]]
}

# Remember that 'deploy --version' put service $1 on tag $2, so apply keeps it
# there for as long as config/kustomization.yaml is behind it. A tag that isn't
# a release can't be kept, and leaves any earlier record alone, so apply returns
# the service to the version it was held at rather than to config's older one.
function _record_version() {
  local app=$1 version=$2 configured
  configured=$(_configured_tag "$(_app_image "$app")")
  if _version_newer "$version" "$configured"; then
    mkdir -p "$ARCUS_CONFIGDIR/image-version"
    echo "$version" > "$ARCUS_CONFIGDIR/image-version/$app"
  elif _is_release_tag "$version"; then
    rm -f "$ARCUS_CONFIGDIR/image-version/$app"
  fi
}

# Add an images entry to the kustomization $1 for each service 'deploy --version'
# moved ahead of config/kustomization.yaml, so apply doesn't move it back. Once
# config/kustomization.yaml reaches that version the service follows it again.
function _keep_deployed_versions() {
  local kustomization=$1 pin app version image configured entries="" line out=""
  for pin in "$ARCUS_CONFIGDIR"/image-version/*; do
    [[ -f "$pin" ]] || continue
    app=${pin##*/}
    version=$(cat "$pin")
    image=$(_app_image "$app")
    configured=$(_configured_tag "$image")
    if [[ -z "$configured" ]]; then
      echo "${app}: no image tag in config/kustomization.yaml any more, dropping its deployed version ${version}."
      rm -f "$pin"
    elif ! _is_release_tag "$version"; then
      # Recorded before _version_newer stopped placing these after every release
      echo "${app}: ${version} isn't a release tag, so it can't be kept ahead; following config/kustomization.yaml (${configured}) again."
      rm -f "$pin"
    elif ! _version_newer "$version" "$configured"; then
      echo "${app}: config/kustomization.yaml is at ${configured}, which has caught up with ${version}; following it again."
      rm -f "$pin"
    else
      echo "${app}: keeping ${version} from 'deploy --version' (config/kustomization.yaml has ${configured})."
      entries+="- name: ${image}"$'\n'"  newTag: ${version}"$'\n'
    fi
  done
  [[ -n "$entries" ]] || return 0

  if grep -q '^images:' "$kustomization"; then
    # Ahead of the overlay's own entries, which match the same name and may rename it
    while IFS= read -r line || [[ -n "$line" ]]; do
      out+="$line"$'\n'
      [[ "$line" == 'images:' ]] && out+="$entries"
    done < "$kustomization"
    printf '%s' "$out" > "$kustomization"
  else
    printf 'images:\n%s' "$entries" >> "$kustomization"
  fi
}

# The modelmanager Jobs in config/jobs/ make the Cassandra schema changes a
# release needs. apply and 'deploy --version' run them at the release's tag
# before any service changes, and stop if one fails, so a service never starts
# on a release whose schema changes haven't been made. They carry the label
# arcus.io/role=schema-migration, which keeps them out of apply's kubectl
# apply -k: a Job's pod template can't be changed, only replaced.

# The modelmanager image, without its tag, as config/jobs/ names it.
function _schema_image() {
  local image
  image=$(awk '$1 == "image:" { print $2; exit }' "$ROOT/config/jobs/modelmanager-platform.yaml" 2>/dev/null) || true
  [[ "${image##*/}" == *:* ]] && image=${image%:*}
  echo "$image"
}

# The tag the schema jobs run at: modelmanager's in config/kustomization.yaml,
# or the newest version 'deploy --version' has moved a service ahead to.
function _schema_tag() {
  local tag pin version
  tag=$(_configured_tag "$(_schema_image)")
  for pin in "$ARCUS_CONFIGDIR"/image-version/*; do
    [[ -f "$pin" ]] || continue
    version=$(cat "$pin")
    if [[ -z "$tag" ]] || _version_newer "$version" "$tag"; then
      tag=$version
    fi
  done
  echo "$tag"
}

# Write what the -local overlay renders for the schema jobs into directory $1:
# each Job as jobs/<name>.yaml, and the ConfigMaps they read as configmaps.yaml.
function _render_schema_jobs() {
  mkdir -p "$1/jobs"
  $KUBECTL kustomize "overlays/${ARCUS_OVERLAY_NAME}-local" | awk -v out="$1" '
    function flush(  file) {
      if (kind == "Job" && role == "schema-migration") file = out "/jobs/" name ".yaml"
      else if (kind == "ConfigMap" && (name == "cluster-config" || name == "arcus-config")) file = out "/configmaps.yaml"
      if (file != "") { printf "---\n%s", doc >> file; close(file) }
      doc = ""; kind = ""; name = ""; role = ""; meta = 0
    }
    $0 == "---" { flush(); next }
    {
      doc = doc $0 "\n"
      if ($1 == "kind:" && !/^ /) kind = $2
      if ($0 == "metadata:") { meta = 1; next }
      if (meta && !/^  /) meta = 0
      if (meta && /^  name: /) name = $2
      if (meta && /^    arcus\.io\/role: /) role = $2
    }
    END { flush() }
  '
}

# A hash of schema job file $1 leaving out its image tag, so a job is run again
# when anything but the version changes.
function _schema_spec_hash() {
  sed -E 's#^( +image: [^ ]+):[^:/ ]+$#\1#' "$1" | sha256sum | cut -c1-16
}

# Wait for the schema jobs named in $@ to finish. Prints how each one ended,
# with the reason and the end of the log for a failure; returns non-zero if
# any failed. A job whose pod can't start (an image that can't be pulled, a
# missing ConfigMap key) is deleted and counts as failed straight away.
function _wait_schema_jobs() {
  local start=$SECONDS next_note=30 failed=0 name state reason stuck log changes
  local pending=("$@") still
  while [[ ${#pending[@]} -gt 0 ]]; do
    sleep 3
    still=()
    for name in "${pending[@]}"; do
      if ! state=$($KUBECTL get job "$name" --ignore-not-found \
          -o jsonpath='{.metadata.name}{" "}{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}' 2>/dev/null); then
        still+=("$name")   # the API didn't answer; ask again
        continue
      fi
      case "$state " in
        " ")
          echo "${name}: the Job was deleted before it finished."
          failed=1
          ;;
        *" Complete "*)
          # modelmanager lists what it's about to do: "N)  <source>::<id> -
          # <description>" per changeset, then "Import localization strings",
          # which it does every run
          log=$($KUBECTL logs "job/${name}" --tail=-1 2>/dev/null) || true
          changes=$(grep -E '^[0-9]+\)  ' <<< "$log" | grep -vE '^[0-9]+\)  Import localization strings$') || true
          if [[ -n "$changes" ]]; then
            echo "${name}: done in $((SECONDS - start))s. Schema changes made:"
            sed -E 's/^[0-9]+\)  /    /' <<< "$changes"
          elif grep -q '^The following upgrade changes will be executed:' <<< "$log"; then
            echo "${name}: done in $((SECONDS - start))s, no schema changes."
          else
            echo "${name}: done in $((SECONDS - start))s."
          fi
          ;;
        *" Failed "*)
          reason=$($KUBECTL get job "$name" -o jsonpath='{.status.conditions[?(@.type=="Failed")].reason}' 2>/dev/null) || true
          echo "${name}: failed (${reason:-no reason given}). The end of its log:"
          $KUBECTL logs "job/${name}" --tail=30 2>&1 | sed 's/^/    /' || true
          failed=1
          ;;
        *)
          stuck=$($KUBECTL get pods -l "batch.kubernetes.io/job-name=${name}" \
              -o jsonpath='{range .items[*]}{.status.containerStatuses[0].state.waiting.reason}{": "}{.status.containerStatuses[0].state.waiting.message}{"\n"}{end}' 2>/dev/null \
            | grep -E '^(ErrImagePull|ImagePullBackOff|InvalidImageName|CreateContainerConfigError|CreateContainerError):' | head -n 1) || true
          if [[ -n "$stuck" ]]; then
            echo "${name}: its pod can't start: ${stuck}"
            echo "${name}: deleting the Job, so it doesn't keep retrying."
            $KUBECTL delete job "$name" --ignore-not-found > /dev/null 2>&1 || true
            failed=1
          elif [[ $((SECONDS - start)) -gt 1900 ]]; then
            # Past the Jobs' activeDeadlineSeconds, which should have failed it
            echo "${name}: still not finished after $(((SECONDS - start) / 60)) minutes; giving up waiting."
            failed=1
          else
            still+=("$name")
          fi
          ;;
      esac
    done
    pending=("${still[@]}")
    if [[ ${#pending[@]} -gt 0 && $((SECONDS - start)) -ge $next_note ]]; then
      echo "Still running after $((SECONDS - start))s: ${pending[*]}"
      next_note=$((next_note + 30))
    fi
  done
  return "$failed"
}

# Run the schema jobs at image tag $2 (the rendered tag if empty) and wait for
# them. Returns non-zero, before anything else changes, if one fails.
#   $1 force: always run them.
#      auto:  skip a job whose last run succeeded with the same spec at this
#             tag or a newer one. A newer schema contains an older one, so
#             moving a service back doesn't run an older modelmanager over it.
#   $3 required: pull the image first and fail if it can't be pulled, so a tag
#                that doesn't exist stops here ('deploy --version').
#      try:      pull it first, keeping the cached copy if that fails ('deploy --pull').
function _run_schema_jobs() {
  local dir rc=0
  dir=$(mktemp -d)
  _run_schema_jobs_in "$dir" "$@" || rc=$?
  rm -rf "$dir"
  return "$rc"
}

# A schema Job's spec hash, image, succeeded and active counts, and true
# conditions, separated by |; empty if it doesn't exist
function _schema_job_live() {
  $KUBECTL get job "$1" --ignore-not-found \
    -o jsonpath='{.metadata.annotations.arcus\.io/spec-hash}{"|"}{.spec.template.spec.containers[0].image}{"|"}{.status.succeeded}{"|"}{.status.active}{"|"}{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}'
}

function _run_schema_jobs_in() {
  local dir=$1 mode=$2 tag=$3 pull=${4:-}
  local f name image want live live_hash live_image live_ok live_active live_conditions
  local to_run=() pulled=""

  if ! _render_schema_jobs "$dir"; then
    echo "Error: could not render the schema jobs from overlays/${ARCUS_OVERLAY_NAME}-local."
    return 1
  fi
  if ! compgen -G "$dir/jobs/*.yaml" > /dev/null; then
    echo "Error: overlays/${ARCUS_OVERLAY_NAME}-local renders no Jobs labelled arcus.io/role=schema-migration."
    return 1
  fi

  for f in "$dir"/jobs/*.yaml; do
    name=${f##*/}
    name=${name%.yaml}
    [[ -z "$tag" ]] || sed -i -E "s#^( +image: [^ ]+):[^:/ ]+\$#\\1:${tag}#" "$f"
    image=$(awk '$1 == "image:" { print $2; exit }' "$f")
    if [[ "${image##*/}" != *:* ]]; then
      echo "Error: ${name} has no image tag; config/kustomization.yaml should set one for ${image}."
      return 1
    fi
    want=${image##*:}

    if [[ -n "$pull" && " $pulled " != *" $image "* ]]; then
      echo "Pulling ${image}..."
      if sudo crictl pull "$image" > /dev/null 2>&1; then
        pulled+=" $image"
      elif [[ "$pull" == required ]]; then
        echo "Error: could not pull ${image}."
        return 1
      else
        echo "Failed to pull ${image}, continuing with the cached image."
        pulled+=" $image"
      fi
    fi

    live=$(_schema_job_live "$name") || return 1
    IFS='|' read -r live_hash live_image live_ok live_active live_conditions <<< "$live"

    # The controller stops updating a Job once it has finished, so a stale
    # active count on a finished one doesn't mean a run (Jobs from 2020 have them)
    if [[ "${live_active:-0}" -gt 0 && " $live_conditions " != *" Complete "* \
          && " $live_conditions " != *" Failed "* ]]; then
      # An interrupted apply, or ./arcuscmd.sh modelmanager run elsewhere:
      # don't cut a migration off halfway
      echo "${name}: a run of ${live_image##*:} is already in progress; waiting for it first."
      _wait_schema_jobs "$name" || true
      live=$(_schema_job_live "$name") || return 1
      IFS='|' read -r live_hash live_image live_ok live_active live_conditions <<< "$live"
    fi

    # Skipped only at the same tag or one that is provably older: a tag that
    # isn't a release (pr-397) can't be placed against the last run's, so it runs
    if [[ "$mode" != force && "$live_hash" == "$(_schema_spec_hash "$f")" \
          && "${live_image%:*}" == "${image%:*}" && "${live_ok:-0}" -ge 1 ]] \
        && { [[ "${live_image##*:}" == "$want" ]] || _version_newer "${live_image##*:}" "$want"; }; then
      if [[ "${live_image##*:}" == "$want" ]]; then
        echo "${name}: already ran at ${want}."
      else
        echo "${name}: already ran at ${live_image##*:}, newer than ${want}; leaving the schema as it is."
      fi
      continue
    fi
    to_run+=("$name")
  done

  [[ ${#to_run[@]} -gt 0 ]] || return 0

  # The jobs read their hosts and keyspace from these; on a new cluster this
  # creates them
  if [[ -f "$dir/configmaps.yaml" ]]; then
    $KUBECTL apply -f "$dir/configmaps.yaml" > /dev/null || return 1
  fi

  for name in "${to_run[@]}"; do
    f="$dir/jobs/${name}.yaml"
    image=$(awk '$1 == "image:" { print $2; exit }' "$f")
    $KUBECTL delete job "$name" --ignore-not-found --cascade=foreground --timeout=120s > /dev/null || return 1
    $KUBECTL label --local -f "$f" -o yaml --overwrite "app.kubernetes.io/version=${image##*:}" \
      | $KUBECTL annotate --local -f - -o yaml --overwrite "arcus.io/spec-hash=$(_schema_spec_hash "$f")" \
      | $KUBECTL create -f - > /dev/null || return 1
    echo "${name}: running modelmanager ${image##*:}..."
  done
  _wait_schema_jobs "${to_run[@]}"
}

# A dc-admin-ingress this apply didn't render (.config/admin-domain unset, empty
# or admin.<domain>) stays, since the other datacenters may still probe that
# domain's /api/health, and deleting it would take its Certificate with it. It
# is put behind the admin-allowlist so it can't get round the list, and apply
# says what to do with it. A leftover dc-admin-health IngressRoute answers only
# GET and HEAD /api/health, as designed, so it is only reported.
function _guard_stale_dc_admin() {
  local found hosts middlewares health=""
  if ! found=$($KUBECTL get ingress dc-admin-ingress --ignore-not-found -o name); then
    echo "Warning: couldn't check for a dc-admin-ingress left from a separate admin domain (above),"
    echo "  which would reach Grafana without the admin-allowlist. Run apply again."
    return 0
  fi
  [[ -n "$found" ]] || return 0
  if ! hosts=$($KUBECTL get ingress dc-admin-ingress -o jsonpath='{.spec.rules[*].host}') \
      || ! middlewares=$($KUBECTL get ingress dc-admin-ingress \
        -o jsonpath='{.metadata.annotations.traefik\.ingress\.kubernetes\.io/router\.middlewares}'); then
    echo "Warning: couldn't read Ingress dc-admin-ingress, left from a separate admin domain (above),"
    echo "  which may reach Grafana without the admin-allowlist. Run apply again."
    return 0
  fi
  if [[ ",${middlewares// /}," != *,default-admin-allowlist@kubernetescrd,* ]]; then
    $KUBECTL annotate --overwrite ingress dc-admin-ingress \
      "traefik.ingress.kubernetes.io/router.middlewares=default-admin-allowlist@kubernetescrd${middlewares:+,${middlewares}}" > /dev/null
    echo "Put Ingress dc-admin-ingress (${hosts}) behind the admin-allowlist."
  fi
  if [[ -n "$($KUBECTL get ingressroute dc-admin-health --ignore-not-found -o name 2>/dev/null)" ]]; then
    health=" ingressroute/dc-admin-health"
  fi
  echo "Warning: Ingress dc-admin-ingress (${hosts}) is in the cluster, but .config/admin-domain doesn't"
  echo "  name a separate admin domain, so apply leaves it as it is."
  if [[ "$hosts" == "admin.${ARCUS_DOMAIN_NAME}" ]]; then
    echo "  admin-ingress routes ${hosts} now, so it can go:"
  else
    echo "  If ${hosts} is this datacenter's admin domain, write it to .config/admin-domain and"
    echo "  apply again. If not, remove it:"
  fi
  echo "  'kubectl delete ingress/dc-admin-ingress${health}'. Its Certificate goes with it; the"
  echo "  Secret dc-admin-production-tls stays until you delete it."
  local admin_path
  admin_path=$(_admin_path) || admin_path=""
  if [[ -n "$admin_path" ]]; then
    echo "  Until then it routes / on ${hosts} to Grafana, which redirects to .config/admin-path."
  fi
}

# Stop, before apply changes anything, if what install puts in the cluster isn't
# there: cert-manager (the ClusterIssuers), Traefik's CRDs (which k3s installs
# with Traefik) and CRD provider, and, with .config/metallb yes, MetalLB (the
# address pool). Without them kubectl fails partway through apply, or Traefik
# drops Grafana's routes.
function _require_installed() {
  # Traefik's: the admin-allowlist Middleware and the admin-health IngressRoute
  local crds=(clusterissuers.cert-manager.io middlewares.traefik.io ingressroutes.traefik.io)
  local names="cert-manager and Traefik" found missing="" crd traefik=""
  if [[ "${ARCUS_METALLB:-}" == "yes" ]]; then
    crds+=(ipaddresspools.metallb.io)
    names="cert-manager, Traefik and MetalLB"
  fi
  if ! found=$($KUBECTL get crd "${crds[@]}" --ignore-not-found -o name); then
    echo "Error: could not check the cluster for ${names}."
    exit 1
  fi
  for crd in "${crds[@]}"; do
    if [[ $'\n'"$found"$'\n' != *"/${crd}"$'\n'* ]]; then
      case "$crd" in
        *.cert-manager.io) missing+="${missing:+ and }cert-manager" ;;
        *.metallb.io)      missing+="${missing:+ and }MetalLB (.config/metallb is yes)" ;;
        *.traefik.io)      traefik=yes ;;
      esac
    fi
  done
  if [[ -n "$missing" ]]; then
    echo "Error: the cluster doesn't have ${missing} installed."
    echo "Run './arcuscmd.sh install', then apply again; nothing has been changed."
    exit 1
  fi
  if [[ -n "$traefik" ]]; then
    echo "Error: the cluster doesn't have Traefik's CRDs (middlewares.traefik.io, ingressroutes.traefik.io)."
    echo "k3s installs them with the Traefik it bundles, unless it runs with --disable=traefik;"
    echo "'./arcuscmd.sh k3s' installs k3s with Traefik. Nothing has been changed."
    exit 1
  fi
  # ...and its CRD provider, checked when kube-system's Traefik can be read (a
  # Traefik configured by file has no arguments to read). k3s's chart turns
  # it on with a bare --providers.kubernetescrd.
  local args
  if args=$(_traefik_args) && [[ -n "$args" ]] \
      && ! grep -qiE -- '^--providers\.kubernetescrd(=true)?$' <<< "$args"; then
    echo "Error: Traefik (kube-system/traefik) runs without --providers.kubernetescrd, so it would ignore the"
    echo "admin-allowlist Middleware and the health IngressRoutes, and drop Grafana's routes, which name it."
    echo "k3s's Traefik has it unless a HelmChartConfig turns it off; './arcuscmd.sh install traefik'"
    echo "applies this repo's. Nothing has been changed."
    exit 1
  fi
}

# Kustomize's generators name what they make <generator>-<hash of its content>,
# so every apply that changes a generated ConfigMap or Secret creates a new one and
# leaves the last behind. generatorOptions in config/kustomization.yaml and the
# overlays give what their generators make this label: in the build it tells which
# names are generators, and on an object in the cluster that apply made it. Labels
# aren't part of the hash, so it renamed nothing and restarted nothing.
GENERATED_LABEL='arcus.io/generated-by'

# Delete the ConfigMaps and Secrets that earlier builds of the kustomization in
# directory $1 generated and nothing uses any more, printing each one and a count.
# With --dry-run, print what it would delete and why it keeps the rest instead.
# One is deleted when all of these hold:
#   - its name is <generator>-<hash>, where <generator> is the name of a labelled
#     ConfigMap or Secret (of the same kind) in the build without its -<hash>, and
#     the hash has kustomize's form (10 of 2456789bcdfghkmt)
#   - it is in the namespace that object goes to, and isn't in the build itself
#   - the build's own object for that generator is in the cluster
#   - it has no owner, kubectl apply created it, nothing marks it as managed by
#     Helm or anything else, and it has the same type as the build's object
#   - no Pod, ReplicaSet (old ones included: they are the Deployments' rollout
#     history), ReplicationController, Deployment, StatefulSet, DaemonSet,
#     ControllerRevision (StatefulSet and DaemonSet history), Job or CronJob in
#     its namespace mentions its name anywhere, which covers volumes, projected
#     sources, envFrom, env valueFrom and imagePullSecrets. A new kind of
#     consumer has to be added to that list (and to CLAUDE.md's).
#   - it carries the label as well, with the value kustomize; with
#     --include-unlabelled, having no arcus.io/generated-by label at all will do
#     (copies from before the label), but an empty value still won't
# The selection is in prune_generated.py. If the build, or anything it lists,
# fails, it deletes nothing, says so and returns 1; a delete that fails also
# returns 1. kubectl fetches whole Secrets, but the template passes on only their
# metadata, and only whether the last-applied annotation, which holds a Secret's
# data, is there. Every kubectl call uses the context current when it starts.
function prune_generated() {
  local dry_run="" include_unlabelled=no
  while [[ "${1:-}" == --* ]]; do
    case "$1" in
      --dry-run) dry_run=yes ;;
      --include-unlabelled) include_unlabelled=yes ;;
      *) echo "Usage: prune_generated [--dry-run] [--include-unlabelled] <kustomization directory>"; return 1 ;;
    esac
    shift
  done
  local dir=${1:-} build context namespace plan ns out objects="" workloads="" selection
  local nothing="Not deleting unused generated ConfigMaps and Secrets:"
  if [[ -z "$dir" ]]; then
    echo "Usage: prune_generated [--dry-run] [--include-unlabelled] <kustomization directory>"
    return 1
  fi
  if ! build=$($KUBECTL kustomize "$dir"); then
    echo "$nothing ${dir} doesn't build."
    return 1
  fi
  if ! context=$($KUBECTL config current-context); then
    echo "$nothing couldn't read kubectl's current context."
    return 1
  fi
  # Where kubectl apply put the objects that don't name a namespace
  if ! namespace=$($KUBECTL --context "$context" config view --minify -o jsonpath='{.contexts[0].context.namespace}'); then
    echo "$nothing couldn't read the namespace of kubectl's context ${context}."
    return 1
  fi
  if ! plan=$(python3 -I "$ROOT/script/prune_generated.py" plan <(printf '%s\n' "$build") \
      "${namespace:-default}" "$GENERATED_LABEL" 2>&1); then
    echo "$nothing couldn't read the build of ${dir} (${plan##*$'\n'})."
    return 1
  fi
  local tag text
  while IFS=$'\t' read -r tag text; do
    if [[ "$tag" == note ]]; then
      echo "$text"
    fi
  done <<< "$plan"
  local -a namespaces
  mapfile -t namespaces < <(awk -F'\t' '$1 == "generator" { print $3 }' <<< "$plan" | sort -u)
  if [[ ${#namespaces[@]} -eq 0 ]]; then
    if [[ -n "$dry_run" ]] && ! grep -q '^note' <<< "$plan"; then
      echo "The build of ${dir} has no generated ConfigMaps or Secrets."
    fi
    return 0
  fi

  for ns in "${namespaces[@]}"; do
    # The last field is "=" and the label's value, or nothing without the label,
    # so an empty value doesn't pass for no label ($k and $v are the template's)
    # shellcheck disable=SC2016
    if ! out=$($KUBECTL --context "$context" get configmaps,secrets -n "$ns" -o go-template='{{range .items}}
{{- .kind}}{{"\t"}}{{.metadata.namespace}}{{"\t"}}{{.metadata.name}}{{"\t"}}{{with .type}}{{.}}{{end}}{{"\t"}}
{{- with .metadata.ownerReferences}}owned{{end}}{{"\t"}}
{{- with .metadata.annotations}}{{with index . "kubectl.kubernetes.io/last-applied-configuration"}}applied{{end}}{{end}}{{"\t"}}
{{- with .metadata.labels}}{{with index . "app.kubernetes.io/managed-by"}}{{.}}{{end}}{{end}}{{"\t"}}
{{- with .metadata.annotations}}{{with index . "meta.helm.sh/release-name"}}Helm{{end}}{{end}}{{"\t"}}
{{- with .metadata.labels}}{{range $k, $v := .}}{{if eq $k "arcus.io/generated-by"}}={{$v}}{{end}}{{end}}{{end}}{{"\n"}}
{{- end}}'); then
      echo "$nothing couldn't list the ConfigMaps and Secrets in ${ns}."
      return 1
    fi
    objects+="$out"$'\n'
    if ! out=$($KUBECTL --context "$context" get pods,replicasets,replicationcontrollers,deployments,statefulsets,daemonsets,controllerrevisions,jobs,cronjobs \
        -n "$ns" -o json); then
      echo "$nothing couldn't list what might use them in ${ns}."
      return 1
    fi
    workloads+="namespace ${ns}"$'\n'"$out"$'\n'
  done
  if ! selection=$(python3 -I "$ROOT/script/prune_generated.py" select <(printf '%s\n' "$plan") \
      <(printf '%s' "$objects") <(printf '%s' "$workloads") "$GENERATED_LABEL" "$include_unlabelled" 2>&1); then
    echo "$nothing couldn't work out which are unused (${selection##*$'\n'})."
    return 1
  fi

  local action kind name why deleted=0 failed=0 kept=0
  while IFS=$'\t' read -r action kind ns name why; do
    if [[ "$action" == keep ]]; then
      kept=$((kept + 1))
      if [[ -n "$dry_run" ]]; then
        echo "Keeping ${kind,,} ${ns}/${name}: ${why}"
      fi
    elif [[ "$action" == delete && -n "$dry_run" ]]; then
      echo "Would delete ${kind,,} ${ns}/${name}"
      deleted=$((deleted + 1))
    elif [[ "$action" == delete ]]; then
      if $KUBECTL --context "$context" delete "${kind,,}" "$name" -n "$ns" --ignore-not-found --wait=false > /dev/null; then
        echo "Deleted unused generated ${kind,,} ${ns}/${name}"
        deleted=$((deleted + 1))
      else
        echo "Could not delete ${kind,,} ${ns}/${name}; the next apply tries again."
        failed=$((failed + 1))
      fi
    fi
  done <<< "$selection"
  if [[ -n "$dry_run" ]]; then
    echo "${deleted} would be deleted, ${kept} kept."
  elif ((deleted + failed > 0)); then
    local summary="Deleted ${deleted} unused generated ConfigMaps and Secrets"
    if ((failed > 0)); then
      summary+="; ${failed} could not be deleted"
    fi
    echo "${summary}."
  fi
  ((failed == 0))
}

# Hold the lock for the cluster kubectl points at until this arcuscmd exits, or
# stop if another apply or prune against it on this host holds it, from this
# checkout or any other, so one can't create a generated object between pruning's
# listing and its deletes. The lock file is named from a hash of the cluster's API
# server URL (the context name is "default" on every k3s node). If the URL can't
# be read, it locks this checkout only and says so.
_ARCUS_APPLY_LOCK=""  # the lock's file descriptor, once this process holds it
function _lock_apply() {
  if [[ -n "${_ARCUS_APPLY_LOCK:-}" ]]; then
    return 0  # this process holds it already
  fi
  if ! command -v flock &> /dev/null; then
    echo "Error: flock (util-linux) is needed to keep two applies from running at once; install it and try again."
    exit 1
  fi
  local server dir file what
  if server=$($KUBECTL config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2> /dev/null) && [[ -n "$server" ]]; then
    dir="${XDG_CACHE_HOME:-$HOME/.cache}/arcus-k8s"
    file="$dir/apply-$(printf '%s' "$server" | sha256sum | cut -c1-16).lock"
    what="against this cluster (${server})"
  else
    echo "Warning: couldn't read the cluster's API server from kubectl's config, so only applies from this checkout are kept out (.cache/apply.lock)."
    dir="$ROOT/.cache"
    file="$dir/apply.lock"
    what="from this checkout"
  fi
  mkdir -p "$dir"
  local fd
  exec {fd}> "$file"
  if ! flock -n "$fd"; then
    echo "Error: another apply or prune ${what} is running on this host (it holds ${file}); try again once it has finished."
    exit 1
  fi
  _ARCUS_APPLY_LOCK=$fd
}

# ./arcuscmd.sh prune [--dry-run] [--include-unlabelled]: what apply does last,
# on its own, for the -local overlay as the last apply left it
function prune() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --dry-run|--include-unlabelled) ;;
      *) echo "Usage: ./arcuscmd.sh prune [--dry-run] [--include-unlabelled]"; return 1 ;;
    esac
  done
  load
  if [[ ! -d "overlays/${ARCUS_OVERLAY_NAME}-local" ]]; then
    echo "Error: overlays/${ARCUS_OVERLAY_NAME}-local doesn't exist yet; run ./arcuscmd.sh apply first."
    return 1
  fi
  _lock_apply
  prune_generated "$@" "overlays/${ARCUS_OVERLAY_NAME}-local"
}

function apply() {
  # Apply the configuration
  load
  _lock_apply

  if [ ! -d "overlays/${ARCUS_OVERLAY_NAME}" ] && [ "${ARCUS_OVERLAY_NAME}" != 'local-production-local' ]; then
    echo "Could not find overlay ${ARCUS_OVERLAY_NAME}"
    exit 1
  fi

  local missing=()
  [[ -n "${ARCUS_CASSANDRA_HOST-}" ]] || missing+=(cassandra-host)
  [[ -n "${ARCUS_KAFKA_HOST-}" ]] || missing+=(kafka-host)
  [[ -n "${ARCUS_ZOOKEEPER_HOST-}" ]] || missing+=(zookeeper-host)
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "Error: missing .config/ ${missing[*]}. Cassandra, Kafka and ZooKeeper run outside the cluster;"
    echo "run './arcuscmd.sh configure' or write their hosts to .config/ directly."
    exit 1
  fi
  if [[ "${ARCUS_METALLB:-}" == "yes" && -z "${ARCUS_SUBNET-}" ]]; then
    echo "Error: MetalLB is enabled but .config/subnet, its address range, is empty."
    echo "Run './arcuscmd.sh configure', which asks for it."
    exit 1
  fi
  local reason
  if ! reason=$(_admin_sources); then
    echo "Error: .config/admin-allowed-sources: ${reason}."
    exit 1
  fi
  if ! reason=$(_admin_path); then
    echo "Error: .config/admin-path: ${reason}."
    exit 1
  fi
  _require_installed

  mkdir -p "overlays/${ARCUS_OVERLAY_NAME}-local"

  # Preserve user-customized tunable files before overwriting the overlay
  local arcus_tunable="overlays/${ARCUS_OVERLAY_NAME}-local/arcus-config-tunable.yaml"
  local cluster_tunable="overlays/${ARCUS_OVERLAY_NAME}-local/cluster-config-tunable.yaml"
  local saved_arcus_tunable="" saved_cluster_tunable=""
  # Check .yaml first, fall back to .yml for nodes that haven't been migrated yet
  if [[ -f "$arcus_tunable" ]]; then
    saved_arcus_tunable=$(cat "$arcus_tunable")
  elif [[ -f "${arcus_tunable%.yaml}.yml" ]]; then
    saved_arcus_tunable=$(cat "${arcus_tunable%.yaml}.yml")
  fi
  if [[ -f "$cluster_tunable" ]]; then
    saved_cluster_tunable=$(cat "$cluster_tunable")
  elif [[ -f "${cluster_tunable%.yaml}.yml" ]]; then
    saved_cluster_tunable=$(cat "${cluster_tunable%.yaml}.yml")
  fi

  cp -r "overlays/${ARCUS_OVERLAY_NAME}/"* "overlays/${ARCUS_OVERLAY_NAME}-local/"

  # Restore tunable files if user had customized them
  [[ -n "$saved_arcus_tunable" ]] && echo "$saved_arcus_tunable" > "$arcus_tunable"
  [[ -n "$saved_cluster_tunable" ]] && echo "$saved_cluster_tunable" > "$cluster_tunable"

  _keep_deployed_versions "overlays/${ARCUS_OVERLAY_NAME}-local/kustomization.yaml"
  # Keep each bridge's lockdown setting, or add it when .config/lockdown says so.
  # This reads the cluster, so it runs before apply changes anything there.
  _lockdown_patch "overlays/${ARCUS_OVERLAY_NAME}-local"

  # Clean up old .yml tunables after migration
  rm -f "overlays/${ARCUS_OVERLAY_NAME}-local/arcus-config-tunable.yml" \
        "overlays/${ARCUS_OVERLAY_NAME}-local/cluster-config-tunable.yml"

  # Clean up stale ingress-nginx overlay from the Traefik migration
  rm -f "overlays/${ARCUS_OVERLAY_NAME}-local/nginx-proxy.yaml"

  # Clean up the in-cluster datastore manifests, which were removed from the overlay
  rm -f "overlays/${ARCUS_OVERLAY_NAME}-local/"{cassandra,kafka,zookeeper}.yaml \
        "overlays/${ARCUS_OVERLAY_NAME}-local/zookeeper.yml"

  # Apply Cassandra DC overrides from .config/ into the cluster tunable
  if [[ -n "${ARCUS_CASSANDRA_DC-}" ]]; then
    sed -i "s/CASSANDRA_LOADBALANCINGPOLICY: roundrobin$/CASSANDRA_LOADBALANCINGPOLICY: roundrobindc/" "$cluster_tunable"
    sed -i "s/CASSANDRA_LOCAL_DATACENTER: .*/CASSANDRA_LOCAL_DATACENTER: '${ARCUS_CASSANDRA_DC}'/" "$cluster_tunable"
    local history_dc="${ARCUS_CASSANDRA_HISTORY_DC:-$ARCUS_CASSANDRA_DC}"
    sed -i "s/CASSANDRA_HISTORY_LOCAL_DATACENTER: .*/CASSANDRA_HISTORY_LOCAL_DATACENTER: '${history_dc}'/" "$cluster_tunable"
  fi
  if [[ -n "${ARCUS_KAFKA_CLIENT_RACK-}" ]]; then
    sed -i "s/KAFKA_CLIENT_RACK: .*/KAFKA_CLIENT_RACK: '${ARCUS_KAFKA_CLIENT_RACK}'/" "$cluster_tunable"
  fi

  if [[ "${ARCUS_CERT_SOLVER:-http}" == "dns" ]]; then
    cp config/templates/cert-provider-dns.yaml "overlays/${ARCUS_OVERLAY_NAME}-local/cert-provider.yaml"
    sed -i "s!PLACEHOLDER_EMAIL!${ARCUS_ADMIN_EMAIL}!" "overlays/${ARCUS_OVERLAY_NAME}-local/cert-provider.yaml"
    sed -i "s!PLACEHOLDER_ROUTE53_REGION!${ARCUS_ROUTE53_REGION}!" "overlays/${ARCUS_OVERLAY_NAME}-local/cert-provider.yaml"
    sed -i "s!PLACEHOLDER_ROUTE53_ZONE_ID!${ARCUS_ROUTE53_ZONE_ID}!" "overlays/${ARCUS_OVERLAY_NAME}-local/cert-provider.yaml"
  else
    sed -i "s/me@example.com/$ARCUS_ADMIN_EMAIL/" "overlays/${ARCUS_OVERLAY_NAME}-local/cert-provider.yaml"
  fi

  cp config/configmaps/arcus-config.yaml "overlays/${ARCUS_OVERLAY_NAME}-local/shared-config.yaml"
  sed -i "s/arcussmarthome.com/$ARCUS_DOMAIN_NAME/g" "overlays/${ARCUS_OVERLAY_NAME}-local/shared-config.yaml"

  cp config/configmaps/cluster-config.yaml "overlays/${ARCUS_OVERLAY_NAME}-local/cluster-config.yaml"
  sed -i -e "s!PLACEHOLDER_CASSANDRA_HOST!${ARCUS_CASSANDRA_HOST}!g" \
         -e "s!PLACEHOLDER_KAFKA_HOST!${ARCUS_KAFKA_HOST}!g" \
         -e "s!PLACEHOLDER_ZOOKEEPER_HOST!${ARCUS_ZOOKEEPER_HOST}!g" \
         "overlays/${ARCUS_OVERLAY_NAME}-local/cluster-config.yaml"

  cp config/service/ui-service-ingress.yaml "overlays/${ARCUS_OVERLAY_NAME}-local/"ui-service-ingress.yaml
  sed -i "s/arcussmarthome.com/$ARCUS_DOMAIN_NAME/" "overlays/${ARCUS_OVERLAY_NAME}-local/ui-service-ingress.yaml"
  # Grafana on admin.<domain>, open to .config/admin-allowed-sources
  _render_admin_ingress "overlays/${ARCUS_OVERLAY_NAME}-local/admin-ingress.yaml"

  if [[ "${ARCUS_METALLB:-}" == "yes" ]]; then
    cp config/templates/metallb.yaml "overlays/${ARCUS_OVERLAY_NAME}-local/metallb.yaml"
    sed -i "s!PLACEHOLDER_1!$ARCUS_SUBNET!" "overlays/${ARCUS_OVERLAY_NAME}-local/metallb.yaml"
    $KUBECTL apply -f "overlays/${ARCUS_OVERLAY_NAME}-local/metallb.yaml"
  fi

  # A separate admin domain gets its own routes and certificate (admin-ingress
  # covers admin.$ARCUS_DOMAIN_NAME). Without one, the generated copy goes.
  local dc_admin="overlays/${ARCUS_OVERLAY_NAME}-local/dc-admin-ingress.yaml"
  if [[ -n "${ARCUS_ADMIN_DOMAIN-}" && "${ARCUS_ADMIN_DOMAIN}" != "admin.${ARCUS_DOMAIN_NAME}" ]]; then
    _render_dc_admin_ingress "$dc_admin"
  else
    rm -f "$dc_admin"
  fi

  _render_grafana "overlays/${ARCUS_OVERLAY_NAME}-local/grafana.yaml"

  if [[ "${ARCUS_CERT_TYPE:-}" == 'production' ]]; then
    sed -i 's/letsencrypt-staging/letsencrypt-production/g' "overlays/${ARCUS_OVERLAY_NAME}-local/ui-service-ingress.yaml"
    sed -i 's/nginx-staging-tls/nginx-production-tls/g' "overlays/${ARCUS_OVERLAY_NAME}-local/ui-service-ingress.yaml"
  fi

  if [[ "${ARCUS_CERT_SOLVER:-http}" == "dns" ]]; then
    $KUBECTL create secret generic route53-credentials \
      --namespace cert-manager \
      --from-file=access-key-id=secret/route53-access-key-id \
      --from-file=secret-access-key=secret/route53-secret-access-key \
      --dry-run=client -o yaml | $KUBECTL apply -f - > /dev/null
  fi

  # Applied in place: deleting and recreating it left a window (or, if the create
  # failed, a gap until the next apply) in which a restarting pod couldn't mount it
  $KUBECTL create configmap extrafiles \
    --from-file=firmware.xml=config/extrafiles/firmware.xml \
    --from-file=logback.xml=config/extrafiles/logback.xml \
    --dry-run=client -o yaml | $KUBECTL apply -f - > /dev/null

  # TCP check targets for the blackbox-datastores Prometheus job. ZooKeeper's
  # connect string may end in a chroot (host:2181/arcus), which isn't part of a host.
  local targets="overlays/${ARCUS_OVERLAY_NAME}-local/datastores.json"
  printf '[%s,\n %s,\n %s]\n' \
    "$(_datastore_targets cassandra 9042 "$ARCUS_CASSANDRA_HOST")" \
    "$(_datastore_targets kafka 9092 "$ARCUS_KAFKA_HOST")" \
    "$(_datastore_targets zookeeper 2181 "${ARCUS_ZOOKEEPER_HOST%%/*}")" > "$targets"
  # Grafana health checks of the other datacenters for the blackbox-peers job,
  # their public services for blackbox-peer-public, this cluster's own public
  # URLs for blackbox-public, and Grafana's metrics under its path for grafana
  local peers="overlays/${ARCUS_OVERLAY_NAME}-local/peers.json"
  local peer_public="overlays/${ARCUS_OVERLAY_NAME}-local/peer-public.json"
  local public="overlays/${ARCUS_OVERLAY_NAME}-local/public.json"
  local grafana_targets="overlays/${ARCUS_OVERLAY_NAME}-local/grafana-targets.json"
  _peer_targets "${ARCUS_PEER_ADMIN_DOMAINS-}" > "$peers"
  _peer_public_targets "${ARCUS_PEER_ADMIN_DOMAINS-}" "$ARCUS_DOMAIN_NAME" > "$peer_public"
  _public_targets "$ARCUS_DOMAIN_NAME" "${ARCUS_ADMIN_DOMAIN-}" > "$public"
  _grafana_targets "$(_admin_path)" > "$grafana_targets"

  # Alert rules with this node's thresholds, Loki's config with its retention,
  # and the contact points and notification policy for .config/alert-*; the
  # overlay's generators turn them into the grafana-alerting and loki-config
  # ConfigMaps and the grafana-notifications Secret, so Grafana and Loki
  # restart and re-read them when they change.
  _render_alert_rules "overlays/${ARCUS_OVERLAY_NAME}-local/alerting.yaml"
  _render_loki_config "overlays/${ARCUS_OVERLAY_NAME}-local/loki.yaml"
  _grafana_notifications > "overlays/${ARCUS_OVERLAY_NAME}-local/grafana-notifications.yaml"
  if [[ -n "${ARCUS_ALERT_DISCORD_WEBHOOK-}${ARCUS_ALERT_PUSHOVER_USER_KEY-}" ]]; then
    echo "Grafana alert notifications provisioned from .config/alert-*:${ARCUS_ALERT_DISCORD_WEBHOOK:+ Discord}${ARCUS_ALERT_PUSHOVER_USER_KEY:+ Pushover (critical)}."
  fi

  ensure_grafana_renderer_token
  ensure_grafana_admin_password
  $KUBECTL create secret generic shared --from-file secret/ --dry-run=client -o yaml | $KUBECTL apply -f - > /dev/null

  # The schema changes this release needs, before any Deployment changes
  if ! _run_schema_jobs auto "$(_schema_tag)"; then
    echo ""
    echo "Error: a schema job failed, so no Deployment was changed. Fix the cause and run"
    echo "apply again; ./arcuscmd.sh modelmanager runs the schema jobs on their own."
    exit 1
  fi

  # Grafana's routes on their own, the admin-allowlist Middleware first: kubectl
  # apply -k would create the Ingresses before any traefik.io object, and a
  # route that names a Middleware Traefik doesn't have yet is dropped. Straight
  # after, ui-service-ingress, whose old admin.<domain> rule would otherwise
  # tie with admin-ingress's (the same rule, so either could win) until kubectl
  # apply -k. Then a separate admin domain's routes, or a leftover
  # dc-admin-ingress put behind the list. kubectl apply -k finds them as they are.
  $KUBECTL apply -f "overlays/${ARCUS_OVERLAY_NAME}-local/admin-ingress.yaml"
  $KUBECTL apply -f "overlays/${ARCUS_OVERLAY_NAME}-local/ui-service-ingress.yaml"
  if [[ -f "$dc_admin" ]]; then
    $KUBECTL apply -f "$dc_admin"
  else
    _guard_stale_dc_admin
  fi

  # Show what would change before applying, leaving out the schema jobs, which
  # were just run. kubectl diff exits 0 = no diff, 1 = has diff, >1 = error.
  # script/kubectl-diff.sh blanks the last-applied annotation, which holds a
  # Secret's data where kubectl's own masking doesn't reach, in what it prints;
  # its exit status still counts a change there. The path is relative,
  # like apply's others, since kubectl splits KUBECTL_EXTERNAL_DIFF at spaces.
  local diff_exit=0
  KUBECTL_EXTERNAL_DIFF=script/kubectl-diff.sh \
    $KUBECTL diff -k "overlays/${ARCUS_OVERLAY_NAME}-local" -l 'arcus.io/role!=schema-migration' 2>/dev/null || diff_exit=$?
  if [[ $diff_exit -eq 0 ]]; then
    echo "No changes to apply."
  else
    $KUBECTL apply -k "overlays/${ARCUS_OVERLAY_NAME}-local" -l 'arcus.io/role!=schema-migration'
  fi

  # Prometheus's targets, written above, once Grafana's StatefulSet has its path:
  # an apply that stopped before here would otherwise leave Prometheus scraping
  # a path the running Grafana doesn't serve
  $KUBECTL create configmap prometheus-targets --from-file=datastores.json="$targets" \
    --from-file=peers.json="$peers" --from-file=peer-public.json="$peer_public" \
    --from-file=public.json="$public" --from-file=grafana.json="$grafana_targets" \
    --dry-run=client -o yaml | $KUBECTL apply -f - > /dev/null

  # Remove the ingress-nginx IngressClass left over from pre-Traefik days.
  $KUBECTL delete ingressclass nginx --ignore-not-found > /dev/null

  mkdir -p "$ROOT/.cache"
  git -C "$ROOT" rev-parse HEAD > "$ROOT/.cache/last-applied-rev"

  # Last, once everything else has worked. What this build made is never deleted,
  # and the revisions it replaced keep their ReplicaSets and ControllerRevisions
  # as rollout history, so what the old pods use stays even though apply doesn't
  # wait for rollouts. Only copies with the label go; ./arcuscmd.sh prune
  # --include-unlabelled takes the ones from before it. It only reports; a failure
  # here doesn't fail apply.
  prune_generated "overlays/${ARCUS_OVERLAY_NAME}-local" || true

  _warn_no_load_balancer
  local warning
  while IFS= read -r warning; do
    echo "Warning: .config/admin-allowed-sources: ${warning}"
  done < <(_admin_allowlist_warnings)
  local level message
  while IFS=$'\t' read -r level message; do
    if [[ "$level" == note ]]; then
      echo "Note: ${message}"
    else
      echo "Warning: ${message}"
    fi
  done < <(_cluster_tunable_warnings)
}

# Move deployment $1 onto image tag $2 if one is given, or restart it, and wait
# for the rollout to finish.
function _rollout_app() {
  local app=$1 version=$2 container image back=""
  if [[ -z "$version" ]]; then
    echo "Restarting ${app}..."
    $KUBECTL rollout restart deployment/"$app"
  else
    container=$($KUBECTL get deployment/"$app" -o jsonpath='{.spec.template.spec.containers[0].name}')
    image=$($KUBECTL get deployment/"$app" -o jsonpath='{.spec.template.spec.containers[0].image}')
    back=${image##*:}
    if [[ "${image##*:}" == "$version" ]]; then
      echo "${app} is already on ${version}."
    else
      echo "Updating ${app} to ${version}..."
      $KUBECTL set image deployment/"$app" "${container}=${image%:*}:${version}"
    fi
    # Before waiting: the Deployment is on $version from here even if the wait
    # times out or is interrupted, and apply mustn't move it back
    _record_version "$app" "$version"
  fi
  if ! $KUBECTL rollout status deployment/"$app" --timeout=120s; then
    # kubectl has printed why: a timeout, an API error, a missed progress deadline
    echo "${app}: the rollout didn't complete (kubectl's reason is above; './arcuscmd.sh status' shows the pods)."
    if [[ -n "$version" ]]; then
      # Recorded already, so apply keeps a crash-looping release too: say how back
      [[ "$back" != "$version" ]] || back=$(_configured_tag "$(_app_image "$app")")
      echo "${app} is on ${version}. If it's still starting, run the same deploy again to finish"
      echo "(services already on ${version} are only waited for)."
      if [[ -n "$back" && "$back" != "$version" ]]; then
        echo "If ${version} is broken, move ${app} back: ./arcuscmd.sh deploy --version ${back} ${app}"
      fi
    fi
    return 1
  fi
  echo "${app} ready."
}

# Deploy the platform in a way that causes minimal downtime
function deploy_platform() {
  local verify_output
  verify_output=$(verify_config 2>&1) || {
    echo "$verify_output"
    echo ""
    echo "Fix configuration issues before deploying, or run './arcuscmd.sh configure'."
    return 1
  }

  if [[ ! -d "overlays/${ARCUS_OVERLAY_NAME}-local" ]]; then
    echo "Error: overlay 'overlays/${ARCUS_OVERLAY_NAME}-local' not found."
    echo "Run './arcuscmd.sh apply' before deploying."
    return 1
  fi

  local pull=0
  local workers=1
  local version=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --pull)
        pull=1
        shift
        ;;
      --version)
        if [[ -z "${2:-}" || "$2" == -* ]]; then
          echo "Error: --version requires an image tag (e.g. 2026.10.3)"
          return 1
        fi
        version="$2"
        shift 2
        ;;
      -w|--workers)
        if [[ -z "${2:-}" ]] || ! [[ "$2" =~ ^[0-9]+$ ]] || [[ "$2" -lt 1 ]]; then
          echo "Error: --workers requires a positive integer argument"
          return 1
        fi
        workers="$2"
        shift 2
        ;;
      *)
        break
        ;;
    esac
  done

  local targets
  if [[ $# -gt 0 ]]; then
    targets="$*"
    for app in $targets; do
      if ! echo "$APPS" | tr ' ' '\n' | grep -qx "$app"; then
        echo "Error: unknown service '$app'"
        echo "Available: $APPS"
        return 1
      fi
    done
  else
    targets="$APPS"
  fi

  if [[ -n "$version" ]]; then
    # Only services whose image tag config/kustomization.yaml sets have versions
    local versioned="" behind="" configured
    for app in $targets; do
      configured=$(_configured_tag "$(_app_image "$app")")
      if [[ -z "$configured" ]]; then
        if [[ $# -gt 0 ]]; then
          echo "Error: ${app} has no image tag in config/kustomization.yaml to change"
          return 1
        fi
        echo "Skipping ${app} (no image tag in config/kustomization.yaml)."
        continue
      fi
      versioned+="${versioned:+ }$app"
      if _version_newer "$configured" "$version"; then
        behind+="${behind:+ }$app"
      fi
    done
    targets=$versioned
    if ! _is_release_tag "$version"; then
      echo "Note: ${version} isn't a release tag (like 2026.10.3), so it can't be kept: the next apply"
      echo "moves these back to the version each was held at, or config/kustomization.yaml's: ${targets}."
    elif [[ -n "$behind" ]]; then
      echo "Note: config/kustomization.yaml has a newer version than ${version} for: ${behind}."
      echo "The next apply moves these back to it."
    fi
  fi

  local mode="Rolling restart"
  [[ $pull -eq 1 ]] && mode="Pull and restart"
  [[ -n "$version" ]] && mode="Rolling update to ${version}"
  _notify_start "$mode: $targets"

  local _deploy_current_app=""
  trap 'echo ""; [[ -n "$_deploy_current_app" ]] && echo "Interrupted during: ${_deploy_current_app}"; _notify_failure "$mode interrupted"; trap - INT; kill -INT $$' INT

  # A new version is pulled before any service changes, so a tag that doesn't
  # exist stops the deploy here instead of leaving a service in ImagePullBackOff
  if [[ $pull -eq 1 || -n "$version" ]]; then
    for app in $targets; do
      _deploy_current_app="pulling $app"
      local image
      image=$($KUBECTL get deployment/"$app" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null) || true
      if [[ -z "$image" ]]; then
        echo "Warning: could not determine image for ${app}, skipping pull"
        continue
      fi
      [[ -z "$version" ]] || image="${image%:*}:${version}"
      echo "Pulling ${image}..."
      if sudo crictl pull "$image" 2>/dev/null; then
        echo "Pulled ${image}."
      elif [[ -n "$version" ]]; then
        echo "Error: could not pull ${image}. No services were changed."
        trap - INT
        _notify_failure "$mode failed: could not pull ${image}"
        return 1
      else
        echo "Failed to pull ${image}, continuing with cached image."
      fi
    done
  fi

  # The schema changes the new version needs, before any service moves to it.
  # A rebuilt tag ('--pull') can bring new ones too, so then they always run.
  if [[ $pull -eq 1 || -n "$version" ]]; then
    _deploy_current_app="schema jobs"
    local schema_mode=auto schema_pull=required
    [[ $pull -eq 1 ]] && schema_mode=force
    [[ -z "$version" ]] && schema_pull=try
    if ! _run_schema_jobs "$schema_mode" "${version:-$(_schema_tag)}" "$schema_pull"; then
      echo "Error: a schema job failed, so no services were changed."
      trap - INT
      _notify_failure "$mode failed: a schema job failed"
      return 1
    fi
  fi

  if [[ $workers -eq 1 ]]; then
    for app in $targets; do
      if ! $KUBECTL get deployment/"$app" &>/dev/null; then
        echo "Skipping ${app} (not deployed)."
        continue
      fi
      _deploy_current_app="rolling out $app"
      _rollout_app "$app" "$version"
    done
  else
    echo "Deploying with ${workers} workers..."
    local pids=()
    local running=0
    local failed=0

    for app in $targets; do
      if ! $KUBECTL get deployment/"$app" &>/dev/null; then
        echo "Skipping ${app} (not deployed)."
        continue
      fi

      # Wait for a worker slot to free up
      while [[ $running -ge $workers ]]; do
        local new_pids=()
        for pid in "${pids[@]}"; do
          if kill -0 "$pid" 2>/dev/null; then
            new_pids+=("$pid")
          else
            wait "$pid" || failed=$((failed + 1))
            running=$((running - 1))
          fi
        done
        pids=("${new_pids[@]}")
        [[ $running -ge $workers ]] && sleep 1
      done

      _rollout_app "$app" "$version" &
      pids+=($!)
      running=$((running + 1))
    done

    # Wait for remaining workers
    for pid in "${pids[@]}"; do
      wait "$pid" || failed=$((failed + 1))
    done

    if [[ $failed -gt 0 ]]; then
      trap - INT
      _notify_failure "$mode failed: ${failed} service(s) had errors"
      return 1
    fi
  fi

  trap - INT
  _notify_success "$mode complete: $targets"
}

function killallpods() {
  load
  if [[ "${ARCUS_OVERLAY_NAME:-}" == *cluster* ]]; then
    echo "WARNING: This will delete every Arcus pod at once, taking all services down until they restart."
    echo "Consider using './arcuscmd.sh deploy' for a safe rolling restart instead."
    echo ""
    local confirm
    prompt confirm "Are you sure you want to continue? [yes/no]:"
    if [[ "$confirm" != "yes" ]]; then
      echo "Aborted."
      return 0
    fi
  fi
  # Bridges, then the core services, then everything else in APPS (so new
  # services are included without editing this list)
  local bridges="hub-bridge api-bridge client-bridge"
  local core="driver-services rule-service scheduler-service"
  local rest="" app
  for app in $APPS; do
    [[ " $bridges $core " == *" $app "* ]] || rest+="$app "
  done
  echo "$bridges" | tr ' ' '\n' | xargs -P 2 -I{} "$KUBECTL" delete pod -l app={} --ignore-not-found 2>/dev/null
  echo "$core" | tr ' ' '\n' | xargs -P 2 -I{} "$KUBECTL" delete pod -l app={} --ignore-not-found 2>/dev/null
  echo "${rest% }" | tr ' ' '\n' | xargs -P 3 -I{} "$KUBECTL" delete pod -l app={} --ignore-not-found 2>/dev/null
}

function useprodcert() {
  load
  echo 'production' > "$ARCUS_CONFIGDIR/cert-issuer"
  local ingress="overlays/${ARCUS_OVERLAY_NAME}-local/ui-service-ingress.yaml"
  # Fall back to .yml for nodes that haven't re-run apply since the rename
  if [[ ! -f "$ingress" && -f "${ingress%.yaml}.yml" ]]; then
    ingress="${ingress%.yaml}.yml"
  fi
  if [[ ! -f "$ingress" ]]; then
    echo "Error: $ingress not found. Run './arcuscmd.sh apply' first."
    exit 1
  fi
  sed -i 's/letsencrypt-staging/letsencrypt-production/g' "$ingress"
  sed -i 's/nginx-staging-tls/nginx-production-tls/g' "$ingress"
  $KUBECTL apply -f "$ingress"
  # Grafana's admin routes serve the same certificate (and the file carries the
  # admin-allowlist as apply rendered it)
  local admin="overlays/${ARCUS_OVERLAY_NAME}-local/admin-ingress.yaml"
  if [[ -f "$admin" ]]; then
    sed -i 's/nginx-staging-tls/nginx-production-tls/g' "$admin"
    $KUBECTL apply -f "$admin"
  fi
}

function renewcert() {
  local certs=("$@")
  if [[ ${#certs[@]} -eq 0 ]]; then
    mapfile -t certs < <($KUBECTL get certificates -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
  fi
  if [[ ${#certs[@]} -eq 0 ]]; then
    echo "Error: no certificates found."
    exit 1
  fi

  local cert i op path now
  local -a conditions
  local -A revisions=()
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  for cert in "${certs[@]}"; do
    if ! revisions[$cert]=$($KUBECTL get certificate "$cert" -o jsonpath='{.status.revision}' 2>/dev/null); then
      echo "Error: certificate $cert not found."
      exit 1
    fi

    # Same mechanism as 'cmctl renew': cert-manager re-issues when the
    # Issuing condition is set to True. Replace an existing (failed) Issuing
    # condition in place, since conditions are keyed by type.
    op=add
    path=/status/conditions/-
    mapfile -t conditions < <($KUBECTL get certificate "$cert" -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}')
    for i in "${!conditions[@]}"; do
      case "${conditions[$i]}" in
      Issuing=True) op='' ;;
      Issuing=*) op=replace path="/status/conditions/$i" ;;
      esac
    done
    if [[ -z "$op" ]]; then
      echo "$cert: issuance already in progress."
      continue
    fi

    echo "$cert: triggering renewal..."
    $KUBECTL patch certificate "$cert" --subresource status --type json -p "[{\"op\":\"$op\",\"path\":\"$path\",\"value\":{\"type\":\"Issuing\",\"status\":\"True\",\"reason\":\"ManuallyTriggered\",\"message\":\"Certificate re-issuance manually triggered by arcuscmd\",\"lastTransitionTime\":\"$now\"}}]" >/dev/null
  done

  echo "Waiting for cert-manager to issue new certificates (timeout 5m)..."
  local deadline=$((SECONDS + 300)) revision ready
  local -a pending
  while true; do
    pending=()
    for cert in "${certs[@]}"; do
      revision=$($KUBECTL get certificate "$cert" -o jsonpath='{.status.revision}')
      ready=$($KUBECTL get certificate "$cert" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
      if [[ "$revision" == "${revisions[$cert]}" || "$ready" != "True" ]]; then
        pending+=("$cert")
      fi
    done
    if [[ ${#pending[@]} -eq 0 ]]; then
      break
    fi
    if ((SECONDS >= deadline)); then
      echo "Error: timed out waiting for: ${pending[*]}"
      echo "Check progress with '$KUBECTL describe certificate <name>' or './arcuscmd.sh certlogs'."
      exit 1
    fi
    sleep 5
  done
  echo "Certificates renewed: ${certs[*]}"

  # hub-bridge serves its own copy of the production cert; refresh it now
  # rather than waiting for the hub-keystore-renewal CronJob.
  for cert in "${certs[@]}"; do
    if [[ "$cert" == nginx-production-tls ]]; then
      updatehubkeystore
    fi
  done
}

function updatehubkeystore() {
  echo "Creating hub-keystore..."

  if ! $KUBECTL get secret nginx-production-tls &>/dev/null; then
    echo "Error: nginx-production-tls secret not found. Has a production certificate been issued?"
    exit 1
  fi

  # Read the resourceVersion before the data, so a certificate rotated mid-run
  # leaves an older annotation and the renewal CronJob picks it up
  local source_rv
  source_rv=$($KUBECTL get secret nginx-production-tls -o jsonpath='{.metadata.resourceVersion}')

  # Keep the certificate and key in memory so the private key never touches disk
  local cert key
  cert=$($KUBECTL get secret nginx-production-tls -o jsonpath='{.data.tls\.crt}' | base64 -d)

  if ! printf '%s\n' "$cert" | openssl x509 -checkend 0 -noout &>/dev/null; then
    echo "Error: certificate has expired. Renew it before updating the hub keystore."
    exit 1
  fi

  key=$($KUBECTL get secret nginx-production-tls -o jsonpath='{.data.tls\.key}' | base64 -d | openssl pkcs8 -topk8 -nocrypt)

  # Apply over the existing secret rather than delete and recreate, so
  # hub-keystore never goes missing while hub-bridge might mount it
  $KUBECTL create secret generic truststore --from-file util/truststore.jks --dry-run=client -o yaml | $KUBECTL apply -f -
  $KUBECTL create secret tls hub-keystore --cert <(printf '%s\n' "$cert") --key <(printf '%s\n' "$key") \
    --dry-run=client -o yaml | $KUBECTL apply -f -

  # Annotate hub-keystore with source resourceVersion so the renewal CronJob
  # can detect when the certificate has been rotated.
  $KUBECTL annotate secret hub-keystore "arcus.io/source-resource-version=${source_rv}" --overwrite

  echo "Hub keystore created with production certificate and trust store."

  echo "Restarting hub-bridge..."
  $KUBECTL rollout restart deployment/hub-bridge
  $KUBECTL rollout status deployment/hub-bridge --timeout=120s
  echo "hub-bridge restarted."
}

# Run the schema jobs now, whether or not they have run at this version, and
# wait for them. apply and 'deploy --version' run them on their own.
function runmodelmanager() {
  if [[ ! -d "overlays/${ARCUS_OVERLAY_NAME}-local" ]]; then
    echo "Error: overlay 'overlays/${ARCUS_OVERLAY_NAME}-local' not found."
    echo "Run './arcuscmd.sh apply', which runs the schema jobs itself."
    return 1
  fi
  # modelmanager-video is gone (modelmanager no longer ships video-resources);
  # deleting it still clears the Job a cluster has left from earlier runs.
  $KUBECTL delete job modelmanager-video --ignore-not-found > /dev/null
  _run_schema_jobs force "$(_schema_tag)"
}
