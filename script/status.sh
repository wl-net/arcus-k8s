# shellcheck shell=bash
# Status, monitoring, and diagnostic functions

function arcus_status() {
  load

  # Node health
  echo "Node:"
  local warnings=0
  local mem_avail mem_total mem_pct
  mem_avail=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
  mem_total=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
  mem_pct=$(( (mem_total - mem_avail) * 100 / mem_total ))
  local disk_pct
  disk_pct=$(df --output=pcent / | tail -1 | tr -d ' %')
  local load_avg
  load_avg=$(cut -d' ' -f1-3 /proc/loadavg)
  printf "  %-16s memory %s%%  disk %s%%  load %s\n" "$(hostname)" "${mem_pct}" "${disk_pct}" "$load_avg"
  if [[ -f /var/run/reboot-required ]]; then
    echo "  Warning: reboot required"
    warnings=1
  fi
  local inotify_watches
  inotify_watches=$(cat /proc/sys/fs/inotify/max_user_watches 2>/dev/null) || true
  if [[ -n "$inotify_watches" && "$inotify_watches" -lt 524288 ]]; then
    echo "  Warning: fs.inotify.max_user_watches is $inotify_watches (recommended: 524288)"
    warnings=1
  fi
  if [[ $warnings -eq 0 ]]; then
    echo "  No warnings"
  fi

  # Drain state
  if [[ -f .cache/route53-saved-weight ]]; then
    local drain_duration="unknown"
    if [[ -f .cache/route53-drain-time ]]; then
      local drain_time now elapsed
      drain_time=$(cat .cache/route53-drain-time)
      now=$(date +%s)
      elapsed=$(( now - drain_time ))
      drain_duration=$(_format_drain_duration "$elapsed")
    fi
    echo ""
    echo "Traffic:"
    echo "  WARNING: cluster is DRAINED (Route 53 weight 0) — drained ${drain_duration} ago"
    echo "  Run './arcuscmd.sh resume' to restore traffic."
  fi

  echo ""
  security_status

  # Application services — show pods, not just deployments
  echo ""
  echo "Application Services:"
  set +e
  # shellcheck disable=SC2086
  $KUBECTL get deployments $APPS --ignore-not-found
  set -e

  echo ""
  echo "Arcus Builds:"
  _arcus_builds

  local pin header="Ahead of config/kustomization.yaml (deploy --version):"
  for pin in "$ARCUS_CONFIGDIR"/image-version/*; do
    [[ -f "$pin" ]] || continue
    if [[ -n "$header" ]]; then
      printf '\n%s\n' "$header"
      header=""
    fi
    printf "  %-24s %s (configured: %s)\n" "${pin##*/}" "$(cat "$pin")" \
      "$(_configured_tag "$(_app_image "${pin##*/}")")"
  done

  # The last run of each schema job, which apply and deploy --version start
  echo ""
  echo "Schema Jobs:"
  local schema
  schema=$($KUBECTL get jobs -l arcus.io/role=schema-migration -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.labels.app\.kubernetes\.io/version}{"\t"}{.status.succeeded}{"\t"}{.status.failed}{"\t"}{.status.active}{"\t"}{.status.startTime}{"\t"}{.status.completionTime}{"\n"}{end}' 2>/dev/null) || true
  if [[ -z "$schema" ]]; then
    echo "  none run yet (apply runs them)"
  else
    awk -F '\t' '{
      if ($3 + 0 > 0) state = "succeeded " $7
      else if ($5 + 0 > 0) state = "running since " $6
      else if ($4 + 0 > 0) state = "FAILED (started " $6 ")"
      else state = "waiting to start"
      printf "  %-24s %-12s %s\n", $1, $2, state
    }' <<< "$schema"
  fi

  # Show pods that are not fully healthy
  local unhealthy
  unhealthy=$($KUBECTL get pods -l '!job-name' -o wide --no-headers 2>/dev/null | awk '
    # Not Running (CrashLoopBackOff, Pending, Error, Init:*, etc.)
    $3 != "Running" { print; next }
    # Running but not all containers ready (e.g. 0/1)
    {
      split($2, a, "/")
      if (a[1] != a[2]) print
    }
  ')
  if [[ -n "$unhealthy" ]]; then
    echo ""
    echo "Unhealthy Pods:"
    echo "$unhealthy"
  fi

  # Show pods with high restart counts
  local restarting
  restarting=$($KUBECTL get pods -l '!job-name' --no-headers 2>/dev/null | awk '$4+0 >= 3 { print }')
  if [[ -n "$restarting" ]]; then
    echo ""
    echo "Pods with restarts:"
    echo "$restarting"
  fi

  local external_hosts=()
  [[ -n "${ARCUS_CASSANDRA_HOST-}" ]] && external_hosts+=("cassandra:${ARCUS_CASSANDRA_HOST}")
  [[ -n "${ARCUS_KAFKA_HOST-}" ]]     && external_hosts+=("kafka:${ARCUS_KAFKA_HOST}")
  [[ -n "${ARCUS_ZOOKEEPER_HOST-}" ]] && external_hosts+=("zookeeper:${ARCUS_ZOOKEEPER_HOST%%/*}")  # drop any /chroot

  if [[ ${#external_hosts[@]} -gt 0 ]]; then
    echo ""
    echo "External Services:"
    for entry in "${external_hosts[@]}"; do
      local name="${entry%%:*}"
      local hosts_str="${entry#*:}"
      IFS=',' read -ra hosts <<< "$hosts_str"
      for host in "${hosts[@]}"; do
        host="${host// /}"  # trim spaces
        host="${host%%:*}"  # drop the port
        [[ -n "$host" ]] || continue
        if ping -c 1 -W 2 "$host" &>/dev/null; then
          printf "  %-16s %s  [OK]\n" "$name" "$host"
        else
          printf "  %-16s %s  [UNREACHABLE]\n" "$name" "$host"
        fi
      done
    done
  fi

  local found_certs=0
  for secret in nginx-staging-tls nginx-production-tls dc-admin-production-tls; do
    if $KUBECTL get secret "$secret" &>/dev/null; then
      if [[ $found_certs -eq 0 ]]; then
        echo ""
        echo "Certificates:"
        found_certs=1
      fi
      local cert enddate
      cert=$($KUBECTL get secret "$secret" -o jsonpath='{.data.tls\.crt}' | base64 -d)
      enddate=$(echo "$cert" | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
      if echo "$cert" | openssl x509 -checkend 0 -noout &>/dev/null; then
        echo "  $secret: valid, expires $enddate"
      else
        echo "  $secret: EXPIRED ($enddate)"
      fi
    fi
  done

  # Alert rules made by hand in Grafana, which config/grafana/alerting.yaml doesn't
  # manage (needs the API token 'silence' creates)
  if $KUBECTL get secret "$GRAFANA_SECRET_NAME" &>/dev/null; then
    local unmanaged
    unmanaged=$({ _grafana_api GET /api/v1/provisioning/alert-rules; echo; _grafana_api GET /api/folders; } 2>/dev/null \
      | python3 -c '
import sys, json
rules, folders = sys.stdin.read().split("\n", 1)
names = {f["uid"]: f["title"] for f in json.loads(folders)}
for r in json.loads(rules):
    if r.get("provenance") != "file":
        print("  %s  (folder: %s)" % (r["title"], names.get(r["folderUID"], r["folderUID"])))' 2>/dev/null) || true
    if [[ -n "$unmanaged" ]]; then
      echo ""
      echo "Grafana alert rules not managed by config/grafana/alerting.yaml:"
      echo "$unmanaged"
      echo "  Move them into alerting.yaml or delete them in Grafana (Alerting > Alert rules)."
    fi
  fi

  echo ""
  infra_versions
}

# Print the build each service runs, grouped so a mixed rollout stands out.
# The build (version, commit and build time) comes from _app_build, which runs
# for every service at once; the nginx images carry none, so they show their
# image tag. The images of one release are built seconds apart, so services
# group by version and commit, under the build time of the first one listed.
function _arcus_builds() {
  local -A apps_by_build=() built_at=()
  local -a builds=()
  local app image build built
  while IFS='|' read -r _ app image build built; do
    [[ -n "$build" ]] || build="image tag ${image##*:} (no build info)"
    if [[ -z "${apps_by_build[$build]+x}" ]]; then
      builds+=("$build")
      built_at[$build]=$built
    fi
    apps_by_build[$build]+="${apps_by_build[$build]:+, }$app"
  done < <(
    # One line per service, numbered so sort can put them back in order
    {
      n=0
      while read -r app image; do
        n=$((n + 1))
        (
          IFS='|' read -r build built < <(_app_build "$app") || true
          printf '%d|%s|%s|%s|%s\n' "$n" "$app" "$image" "${build:-}" "${built:-}"
        ) &
      done < <(
        # shellcheck disable=SC2086
        $KUBECTL get deployments $APPS --ignore-not-found \
          -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.template.spec.containers[0].image}{"\n"}{end}' 2>/dev/null
      )
      wait
    } | sort -t '|' -k1,1n
  )
  if [[ ${#builds[@]} -eq 0 ]]; then
    echo "  No Arcus deployments found"
    return
  fi
  for build in "${builds[@]}"; do
    echo "  $build${built_at[$build]:+, built ${built_at[$build]}}"
    fold -s -w 92 <<< "${apps_by_build[$build]}" | sed 's/ *$//; s/^/    /'
  done
}

# Services whose images are nginx serving files, with no jar and no build banner
BUILDLESS_APPS='ui-server static-server'

# Print "v<version> (<commit>)|<build time>" for a service, or nothing. It reads
# META-INF/application.properties from the service's jar in the running pod:
# the jar's entries are stored uncompressed, so grep finds the lines there. A
# pod that can't be exec'd into (crash looping, say) falls back to the banner
# the service logs at startup, which the kubelet's log rotation eventually drops.
function _app_build() {
  local app=$1 build
  [[ " $BUILDLESS_APPS " == *" $app "* ]] && return 0
  build=$($KUBECTL exec "deploy/$app" -- sh -c \
    "grep -a -h -m3 -E '^(application\.version|build\.timestamp|build\.commit)=' /$app-[0-9]*/lib/$app-[0-9]*.jar" 2>/dev/null \
    | awk -F= '{ v[$1] = $2 }
      END { if (v["application.version"] != "" && v["build.commit"] != "")
              printf "v%s (%s)|%s\n", v["application.version"], v["build.commit"], v["build.timestamp"] }') || true
  if [[ -n "$build" ]]; then
    echo "$build"
    return
  fi
  $KUBECTL logs "deploy/$app" --limit-bytes=4194304 2>/dev/null | grep -m1 -F '[built: ' \
    | sed -E 's/^[[:space:]]*[^ ]+ v([^ ]+) \(([^)]*)\) \[built: ([^]]*)\].*/v\1 (\2)|\3/' || true
}

function infra_versions() {
  echo "Infrastructure:"
  set +e
  _infra_version_check "metallb" \
    "$($KUBECTL get deployment -n metallb-system controller -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | grep -oP 'v[\d.]+')" \
    "$METALLB_VERSION"
  _infra_version_check "traefik" \
    "$($KUBECTL get deployment -n kube-system traefik -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | grep -oP '[\d.]+$')" \
    "$TRAEFIK_VERSION"
  _infra_version_check "cert-manager" \
    "$($KUBECTL get deployment -n cert-manager cert-manager -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | grep -oP 'v[\d.]+')" \
    "$CERT_MANAGER_VERSION"
  set -e
}

function _infra_version_check() {
  local name=$1 installed=$2 configured=$3
  if [[ -z "$installed" ]]; then
    printf "  %-16s not installed\n" "$name"
  elif [[ "$installed" == "$configured" ]]; then
    printf "  %-16s %s  [OK]\n" "$name" "$installed"
  else
    printf "  %-16s installed=%-10s configured=%-10s [UPGRADE AVAILABLE]\n" "$name" "$installed" "$configured"
  fi
}

# The external address of the LoadBalancer Service that kubectl get service
# arguments $@ name: its IP, else its host name (some cloud load balancers have
# only that). Nothing when it has neither yet or the Service is missing.
function _lb_address() {
  local out ip='' host=''
  out=$($KUBECTL get service "$@" \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}{"\n"}{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null) || return 0
  { read -r ip; read -r host; } <<< "$out" || true
  echo "${ip:-$host}"
}

function info() {
  load
  local ip hub_ip
  # Empty when the Service is missing or has no address yet. That is reported
  # below rather than ending info (and setup, which runs it last) with an error.
  ip=$(_lb_address -n kube-system traefik)
  hub_ip=$(_lb_address hub-bridge-service)
  local web=${ip:-<no address>} hub=${hub_ip:-<no address>}

  echo "DNS -> IP/Port Mappings: "
  echo "If these IP addresses are private, you are responsible for setting up port forwarding"
  echo ""
  echo "${ARCUS_DOMAIN_NAME}:80           -> $web:80"
  echo "${ARCUS_DOMAIN_NAME}:443          -> $web:443"
  echo "client.${ARCUS_DOMAIN_NAME}:443   -> $web:443"
  echo "static.${ARCUS_DOMAIN_NAME}:443   -> $web:443"
  echo "api.${ARCUS_DOMAIN_NAME}:443      -> $web:443"
  echo "admin.${ARCUS_DOMAIN_NAME}:443    -> $web:443"
  # apply gives an admin domain outside ui-service-ingress its own Ingress
  if [[ -n "${ARCUS_ADMIN_DOMAIN-}" && "$ARCUS_ADMIN_DOMAIN" != "admin.${ARCUS_DOMAIN_NAME}" ]]; then
    printf '%-*s -> %s\n' "$(( ${#ARCUS_DOMAIN_NAME} + 13 ))" "${ARCUS_ADMIN_DOMAIN}:443" "$web:443"
  fi
  echo "hub.${ARCUS_DOMAIN_NAME}:8082     -> $hub:8082"

  if [[ -z "$ip" || -z "$hub_ip" ]]; then
    echo ""
    [[ -n "$ip" ]] || echo "Traefik's Service (kube-system/traefik) is missing or has no external address yet."
    [[ -n "$hub_ip" ]] || echo "hub-bridge-service is missing or has no external address yet."
    echo "See 'kubectl get service -A | grep LoadBalancer', and ./arcuscmd.sh verifyconfig, which checks the MetalLB settings."
  fi
}

function connectivity_check() {
  load
  local public_ip
  local ip_cache=".cache/public-ip"
  mkdir -p .cache
  if [[ -f "$ip_cache" ]] && [[ $(( $(date +%s) - $(date -r "$ip_cache" +%s) )) -lt 3600 ]]; then
    public_ip=$(cat "$ip_cache")
  else
    public_ip=$(curl -s --max-time 5 ifconfig.me) || { echo "Failed to determine public IP"; exit 1; }
    echo "$public_ip" > "$ip_cache"
  fi
  echo "Public IP: $public_ip"
  echo ""

  local domains=(
    "https://${ARCUS_DOMAIN_NAME}"
    "https://client.${ARCUS_DOMAIN_NAME}"
    "https://static.${ARCUS_DOMAIN_NAME}"
    # api-bridge answers 404 at /; /check is its health check
    "https://api.${ARCUS_DOMAIN_NAME}/check"
  )
  # Grafana on admin.<domain> and a separate admin domain: its health check,
  # open to everyone like the blackbox probe, and its front page, which answers
  # 403 to an address not in admin-allowed-sources. Under .config/admin-path the
  # front page is there, and / must answer 404, so nothing at the root leads to it.
  local admin_hosts=("admin.${ARCUS_DOMAIN_NAME}") admin_host admin_path
  local -A admin_root=() admin_hidden=()
  if [[ -n "${ARCUS_ADMIN_DOMAIN-}" && "$ARCUS_ADMIN_DOMAIN" != "admin.${ARCUS_DOMAIN_NAME}" ]]; then
    admin_hosts+=("$ARCUS_ADMIN_DOMAIN")
  fi
  if ! admin_path=$(_admin_path); then
    echo "Warning: .config/admin-path: ${admin_path}; checking Grafana at /"
    echo ""
    admin_path=""
  fi
  for admin_host in "${admin_hosts[@]}"; do
    domains+=("https://${admin_host}/api/health" "https://${admin_host}${admin_path}/")
    admin_root["https://${admin_host}${admin_path}/"]=1
    if [[ -n "$admin_path" ]]; then
      domains+=("https://${admin_host}/")
      admin_hidden["https://${admin_host}/"]=1
    fi
  done

  local failed=0
  local -A seen=()
  echo "DNS Resolution:"
  for url in "${domains[@]}"; do
    local host="${url#https://}"
    host="${host%%/*}"
    [[ -z "${seen[$host]-}" ]] || continue
    seen[$host]=1
    local resolved
    # Under pipefail a missing dig, or getent finding nothing, would exit the script
    resolved=$(dig +short "$host" 2>/dev/null | tail -1) || true
    if [[ -z "$resolved" ]]; then
      resolved=$(getent hosts "$host" 2>/dev/null | awk '{print $1}') || true
    fi
    if [[ -z "$resolved" ]]; then
      printf "  %-50s [FAIL] not resolved\n" "$host"
      failed=1
    elif [[ "$resolved" != "$public_ip" ]]; then
      printf "  %-50s %s  [WARN] expected %s\n" "$host" "$resolved" "$public_ip"
    else
      printf "  %-50s %s  [OK]\n" "$host" "$resolved"
    fi
  done

  echo ""
  echo "Connectivity Check:"
  for url in "${domains[@]}"; do
    local host="${url#https://}"
    host="${host%%/*}"
    local status enddate cert_info
    status=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$url") || status="000"
    enddate=$(echo | openssl s_client -connect "${host}:443" -servername "$host" 2>/dev/null \
      | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2) || true
    if [[ -n "$enddate" ]]; then
      cert_info=" (cert expires $enddate)"
    else
      cert_info=""
    fi
    if [[ -n "${admin_hidden[$url]-}" ]]; then
      if [[ "$status" == 404 ]]; then
        printf "  %-50s %s  [OK] hidden: Grafana is under .config/admin-path%s\n" "$url" "$status" "$cert_info"
      else
        printf "  %-50s %s  [FAIL] expected 404 with .config/admin-path set; run ./arcuscmd.sh apply%s\n" \
          "$url" "$status" "$cert_info"
        failed=1
      fi
    elif [[ "$status" =~ ^[23] ]]; then
      printf "  %-50s %s  [OK]%s\n" "$url" "$status" "$cert_info"
    elif [[ -n "${admin_root[$url]-}" && "$status" == 403 ]]; then
      printf "  %-50s %s  [OK] restricted: this address isn't in admin-allowed-sources%s\n" "$url" "$status" "$cert_info"
    elif [[ -n "${admin_root[$url]-}" && "$status" == 404 ]]; then
      printf "  %-50s %s  [FAIL] no route (kubectl get ingress; kubectl get middleware admin-allowlist)%s\n" \
        "$url" "$status" "$cert_info"
      failed=1
    else
      printf "  %-50s %s  [FAIL]%s\n" "$url" "$status" "$cert_info"
      failed=1
    fi
  done

  echo ""
  echo "Hub TLS Certificate:"
  local hub_host="hub.${ARCUS_DOMAIN_NAME}"
  local hub_enddate hub_status
  hub_enddate=$(echo | openssl s_client -connect "${hub_host}:443" -servername "$hub_host" 2>/dev/null \
    | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2) || true
  if [[ -n "$hub_enddate" ]]; then
    local hub_epoch now_epoch days_left
    hub_epoch=$(date -d "$hub_enddate" +%s 2>/dev/null) || hub_epoch=0
    now_epoch=$(date +%s)
    days_left=$(( (hub_epoch - now_epoch) / 86400 ))
    if [[ $days_left -lt 7 ]]; then
      hub_status="[WARN] expires in ${days_left} days"
    else
      hub_status="[OK] expires in ${days_left} days"
    fi
    printf "  %-50s %s (%s)\n" "$hub_host" "$hub_status" "$hub_enddate"
  else
    printf "  %-50s [FAIL] could not retrieve certificate\n" "$hub_host"
    failed=1
  fi

  return $failed
}

function logs() {
  if [[ $# -eq 0 ]]; then
    echo "Usage: arcuscmd logs <app> [--follow] [--tail=N]"
    exit 1
  fi
  local app=$1
  shift
  local pod
  pod=$($KUBECTL get pod -l app="$app" --field-selector=status.phase=Running -o name | head -1)
  if [[ -z "$pod" ]]; then
    echo "Error: no running pod found for app=$app"
    exit 1
  fi
  $KUBECTL logs --tail=1000 -c "$app" "$pod" "$@"
}

function certlogs() {
  local component=cert-manager
  if [[ $# -gt 0 && $1 != -* ]]; then
    component=$1
    shift
  fi
  $KUBECTL logs --tail=1000 -n cert-manager -l app.kubernetes.io/name="$component" "$@"
}

function httplogs() {
  $KUBECTL logs --tail=1000 -n kube-system -l app.kubernetes.io/name=traefik "$@"
}

function delete() {
  $KUBECTL delete pod -l app="$1"
}

function shell_exec() {
  if [[ $# -eq 0 ]]; then
    echo "Usage: arcuscmd shell <app> [command]"
    exit 1
  fi
  local app=$1
  shift
  local pod
  pod=$($KUBECTL get pod -l app="$app" -o name | head -1)
  if [[ -z "$pod" ]]; then
    echo "Error: no running pod found for app=$app"
    exit 1
  fi
  local cmd=(/bin/sh)
  if [[ $# -gt 0 ]]; then
    cmd=("$@")
  fi
  $KUBECTL exec --stdin --tty "$pod" -- "${cmd[@]}"
}
