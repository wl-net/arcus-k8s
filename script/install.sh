# shellcheck shell=bash
# Installation and infrastructure setup functions

function check_prerequisites() {
  local missing=()
  for cmd in curl git openssl sudo flock python3; do
    if ! command -v "$cmd" &>/dev/null; then
      missing+=("$cmd")
    fi
  done
  local status=0
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "Error: required commands not found: ${missing[*]}"
    echo "Install them before running setup."
    status=1
  fi
  # apply reads its build with PyYAML to find the generated objects it may delete.
  # It runs python3 -I, which doesn't look in a user's pip --user packages.
  if command -v python3 &>/dev/null && ! python3 -I -c 'import yaml' &>/dev/null; then
    echo "Error: Python's PyYAML module isn't installed; on Debian or Ubuntu: sudo apt install python3-yaml"
    status=1
  fi
  return "$status"
}

function setup_k3s() {
  # The Node Disk Filling alert fires at 80%, but by default the kubelet only
  # deletes unused images from 85%. Start at 75% and clear down to 65%, so old
  # release images go before the alert does. Written before the installer runs,
  # since it (re)starts k3s.
  sudo mkdir -p /etc/rancher/k3s/config.yaml.d
  sudo tee /etc/rancher/k3s/config.yaml.d/arcus-image-gc.yaml > /dev/null <<'EOF'
# Written by arcuscmd.sh k3s
kubelet-arg+:
  - image-gc-high-threshold=75
  - image-gc-low-threshold=65
EOF

  local started_at
  started_at=$(date '+%Y-%m-%d %H:%M:%S')
  curl -sfL https://get.k3s.io | sudo INSTALL_K3S_VERSION="${K3S_VERSION}" INSTALL_K3S_EXEC='--disable=servicelb --write-kubeconfig-mode 644' sh -

  # The installer returns as soon as the service is started; wait until the
  # kubelet is actually up rather than leaving a crash loop for later. Pods
  # keep running under containerd throughout; only the API is away.
  _wait_for_k3s "$started_at" || return 1
  $KUBECTL get nodes

  local inotify_watches
  inotify_watches=$(cat /proc/sys/fs/inotify/max_user_watches 2>/dev/null) || true
  if [[ -n "$inotify_watches" && "$inotify_watches" -lt 524288 ]]; then
    echo ""
    echo "fs.inotify.max_user_watches is $inotify_watches (recommended: 524288)"
    echo "Kubernetes requires a higher value to avoid 'too many open files' errors."
    sudo sysctl -w fs.inotify.max_user_watches=524288
    echo 'fs.inotify.max_user_watches=524288' | sudo tee -a /etc/sysctl.d/99-inotify.conf > /dev/null
    echo "inotify watches increased and persisted."
  fi

  # Make kubectl work without KUBECONFIG being set
  mkdir -p "$HOME/.kube"
  cp /etc/rancher/k3s/k3s.yaml "$HOME/.kube/config"
  chmod 600 "$HOME/.kube/config"
  echo "Kubeconfig written to ~/.kube/config"
}

# Wait for k3s to serve the API with the service staying up. One known way an
# upgrade fails is repaired here: the installer's restart can cut the kubelet
# off mid-write on /var/lib/kubelet/cpu_manager_state, after which the new
# kubelet refuses to start ("checkpoint is corrupted ... delete the CPU manager
# checkpoint file") and k3s crash-loops with the API up for a few seconds per
# cycle (dev, 2026-10-23, v1.36.5 -> v1.37.1). With no CPU manager policy
# configured that file holds only the policy name and an empty CPU set, and
# the kubelet rewrites it on start, so when the journal shows that exact error
# the file is removed and k3s restarted. Nothing is touched on a clean start.
function _wait_for_k3s() {
  local since=$1 deadline=$((SECONDS + 180)) repaired=0
  until $KUBECTL get nodes &>/dev/null && [[ "$(sudo systemctl is-active k3s)" == "active" ]]; do
    if [[ $repaired -eq 0 ]] && sudo journalctl -u k3s --since "$since" -o cat 2>/dev/null \
         | grep -q 'CPU manager checkpoint file'; then
      echo "k3s is failing on a corrupted kubelet CPU manager checkpoint (truncated during the restart);"
      echo "removing /var/lib/kubelet/cpu_manager_state (policy none: it holds no pod state) and restarting k3s..."
      sudo systemctl stop k3s
      sudo rm -f /var/lib/kubelet/cpu_manager_state
      sudo systemctl start k3s
      repaired=1
    fi
    if ((SECONDS >= deadline)); then
      echo "k3s did not become ready within 3 minutes. Check: sudo journalctl -u k3s -n 50"
      return 1
    fi
    sleep 5
  done
}

function setup_shell() {
  local shell_name rcfile
  shell_name=$(basename "$SHELL")

  case "$shell_name" in
    zsh)  rcfile="$HOME/.zshrc" ;;
    bash) rcfile="$HOME/.bashrc" ;;
    *)
      echo "Unsupported shell: $shell_name"
      echo "Add this to your shell config manually:"
      echo "  arcuscmd() { \"${ROOT}/arcuscmd.sh\" \"\$@\"; }"
      return 1
      ;;
  esac

  local func_line="arcuscmd() { \"${ROOT}/arcuscmd.sh\" \"\$@\"; }"

  if grep -qF 'arcuscmd()' "$rcfile" 2>/dev/null; then
    echo "arcuscmd is already in $rcfile"
    return 0
  fi

  {
    echo ""
    echo "# Arcus deployment CLI"
    echo "$func_line"
  } >> "$rcfile"
  echo "Added arcuscmd to $rcfile — run 'source $rcfile' or open a new terminal to use it."
}

# The k3s that setup_k3s installs runs with servicelb disabled, so MetalLB is
# the only thing that gives Traefik (80/443) and hub-bridge (8082) addresses.
# servicelb isn't offered instead: its pods masquerade every connection, so
# Traefik would see one address for every client and PROXY protocol from
# proxy-real-ip would arrive from the wrong address, and it would fight MetalLB
# over the addresses on a cluster that later turned MetalLB on. setup turns
# MetalLB on for configure (which then asks for the range) and stops if
# .config/metallb turns it off.
function require_local_metallb() {
  load
  case "${ARCUS_METALLB:-}" in
    yes)
      # load() also reads a set .config/subnet without .config/metallb as yes
      # (installs from before the flag); record it
      [[ -s "$ARCUS_CONFIGDIR/metallb" ]] || echo yes > "$ARCUS_CONFIGDIR/metallb"
      ;;
    '')
      echo "This k3s has no load balancer of its own, so Arcus uses MetalLB to give Traefik (80/443)"
      echo "and hub-bridge (8082) addresses from a range you set aside; configure asks for it."
      echo yes > "$ARCUS_CONFIGDIR/metallb"
      ;;
    *)
      echo "Error: .config/metallb is '${ARCUS_METALLB}', but the k3s that setup installs has no load balancer"
      echo "besides MetalLB (servicelb is disabled), so Traefik and hub-bridge would never get an address."
      echo "Nothing has been installed. Set aside a range outside your DHCP scope, then run:"
      echo "  echo yes > .config/metallb && ./arcuscmd.sh setup"
      echo "configure asks for the range, unless .config/subnet already has one. On a cluster whose provider"
      echo "gives LoadBalancer Services their addresses, run './arcuscmd.sh configure', 'install' and 'apply'"
      echo "instead of setup."
      exit 1
      ;;
  esac
}

# How to turn MetalLB on, for the messages that find it off
function _metallb_enable_steps() {
  echo "To turn MetalLB on, set aside a range outside your DHCP scope, then run:"
  echo "  echo yes > .config/metallb"
  echo "  ./arcuscmd.sh configure    (asks for the range, unless .config/subnet already has one)"
  echo "  ./arcuscmd.sh install && ./arcuscmd.sh apply"
}

# setup's EXIT trap once k3s is installed: a failed setup is finished with
# install and apply, since setup again would run the k3s installer again
function _setup_failed_hint() {
  local rc=$?
  [[ $rc -ne 0 ]] || return 0
  echo ""
  echo "Setup stopped. Once the cause above is fixed, finish with './arcuscmd.sh install' and then"
  echo "'./arcuscmd.sh apply'; running setup again would run the k3s installer again."
}

# Wait until the admission webhook that checks the manifest on stdin accepts it,
# as a server-side dry run, which creates nothing. A webhook's pod can be Ready
# before the API server can reach it or trusts its certificate, and an apply in
# that window fails.
function _wait_for_webhook() {
  local what=$1 manifest err deadline=$((SECONDS + 120))
  manifest=$(cat)
  until err=$($KUBECTL apply --dry-run=server -f - <<< "$manifest" 2>&1 > /dev/null); do
    if ((SECONDS >= deadline)); then
      echo "${what}'s webhook still refuses requests after 2 minutes: ${err}"
      return 1
    fi
    sleep 5
  done
}

# Wait for the rollout of $2 in namespace $1. kubectl's progress goes to stdout
# as usual; its error is kept to tell a rollout that didn't finish from one
# that couldn't be followed at all (not found, API errors).
function _wait_for_rollout() {
  local err
  if { err=$($KUBECTL rollout status -n "$1" "$2" --timeout=180s 2>&1 >&3 3>&-); } 3>&1; then
    return 0
  fi
  if [[ "$err" == *"timed out"* || "$err" == *"deadline exceeded"* ]]; then
    echo "$2 in $1 isn't ready after 3 minutes. Check: kubectl get pods -n $1"
  else
    echo "Couldn't follow the rollout of $2 in $1: ${err}"
  fi
  return 1
}

function install_metallb() {
  if [[ "${ARCUS_METALLB:-no}" != "yes" ]]; then
    echo "Skipping MetalLB: .config/metallb isn't yes."
    _metallb_enable_steps
    return 0
  fi

  $KUBECTL apply -f "https://raw.githubusercontent.com/metallb/metallb/${METALLB_VERSION}/config/manifests/metallb-native.yaml"
  # apply's address pool goes through the webhook the controller serves. The
  # speakers (one per node) only announce addresses, so they aren't waited for:
  # one NotReady node would hold install up.
  echo "Waiting for MetalLB..."
  _wait_for_rollout metallb-system deployment/controller
  _wait_for_webhook MetalLB <<'EOF'
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: arcus-webhook-check
  namespace: metallb-system
spec:
  addresses:
  - 192.0.2.1/32
EOF
}

function install_traefik() {
  # Traefik is bundled with k3s. We configure it via a HelmChartConfig in
  # kube-system; k3s's helm controller reconciles the chart. Requires k3s to
  # be installed WITHOUT --disable=traefik.
  local file=config/traefik-config.yaml before after old_job old_pod pod start=$SECONDS failed=0
  if [[ -n "${ARCUS_PROXY_REAL_IP-}" ]]; then
    mkdir -p "overlays/${ARCUS_OVERLAY_NAME}-local"
    file="overlays/${ARCUS_OVERLAY_NAME}-local/traefik-config.yaml"
    cp config/templates/traefik-proxy.yaml "$file"
    sed -i "s!PLACEHOLDER_PROXY_IP!${ARCUS_PROXY_REAL_IP}!" "$file"
  fi
  # A changed HelmChartConfig makes the helm controller replace the
  # helm-install-traefik Job, which runs helm upgrade. Under failurePolicy
  # retry a failed upgrade only runs again, quietly, so check the Job and the
  # Traefik that came of it. Only a failed or stuck Job and configuration errors
  # in Traefik's log count as failures; the caller carries on either way.
  before=$($KUBECTL get helmchartconfig traefik -n kube-system -o jsonpath='{.spec}' 2>/dev/null) || true
  old_job=$($KUBECTL get job -n kube-system helm-install-traefik -o jsonpath='{.metadata.uid}' 2>/dev/null) || true
  old_pod=$(_newest_traefik_pod)
  $KUBECTL apply -f "$file" || return 1
  after=$($KUBECTL get helmchartconfig traefik -n kube-system -o jsonpath='{.spec}' 2>/dev/null) || true

  if [[ -n "$before" && "$before" == "$after" ]]; then
    echo "Traefik's HelmChartConfig is unchanged; checking its last upgrade and Traefik's log..."
    _wait_for_traefik_job || failed=1
    pod=$(_newest_traefik_pod)
    if [[ -z "$pod" ]]; then
      echo "WARNING: no Traefik pod is running. Check: kubectl get pods -n kube-system -l app.kubernetes.io/name=traefik"
    else
      _check_traefik_log "$pod" || failed=1
    fi
    return "$failed"
  fi

  echo "Waiting for k3s to upgrade Traefik's chart..."
  if _wait_for_new_traefik_job "$old_job"; then
    _wait_for_traefik_job || failed=1
  fi
  _wait_for_rollout kube-system deployment/traefik || failed=1
  # Traefik builds its configuration a few seconds after it starts
  sleep 10
  pod=$(_newest_traefik_pod)
  if [[ -z "$pod" ]]; then
    echo "WARNING: no Traefik pod is running. Check: kubectl get pods -n kube-system -l app.kubernetes.io/name=traefik"
  elif [[ "$pod" != "$old_pod" ]]; then
    _check_traefik_log "$pod" || failed=1
  else
    # Same pod (only the file provider's ConfigMap changed, which it reloads):
    # its log since the apply, timed by the cluster rather than this clock
    _check_traefik_log "$pod" "$((SECONDS - start + 5))s" || failed=1
  fi
  return "$failed"
}

function _newest_traefik_pod() {
  $KUBECTL get pods -n kube-system -l app.kubernetes.io/name=traefik \
    --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null || true
}

# Wait for the helm controller to replace the helm-install-traefik Job that had
# UID $1 (empty if there was none). It waits for the old Job's pods to finish
# first, so keep waiting while it has some, for up to 10 minutes in all. If no
# new Job turns up, warn and return 1: nothing changed for k3s to apply, or
# Traefik or the helm controller is disabled.
function _wait_for_new_traefik_job() {
  local old=$1 uid active deadline=$((SECONDS + 120)) limit=$((SECONDS + 600))
  while true; do
    IFS='|' read -r uid active < <($KUBECTL get job -n kube-system helm-install-traefik \
      -o jsonpath='{.metadata.uid}|{.status.active}' 2>/dev/null || true; echo)
    if [[ -n "$uid" && "$uid" != "$old" ]]; then
      return 0
    fi
    if [[ -n "$uid" && "${active:-0}" -gt 0 ]] && ((deadline < limit)); then
      deadline=$((SECONDS + 120 < limit ? SECONDS + 120 : limit))
    fi
    if ((SECONDS >= deadline)); then
      echo "WARNING: k3s hasn't started a new helm-install-traefik Job. Unless the release already matches"
      echo "this config, k3s may run with --disable=traefik or --disable-helm-controller."
      echo "Check: kubectl get helmchart,helmchartconfig,job -n kube-system"
      return 1
    fi
    sleep 2
  done
}

# Wait up to 5 minutes for job/helm-install-traefik to complete. Fails, with its
# latest attempt's log, if it reports Failed or hasn't completed by then (k3s
# keeps retrying it). A missing Job is only warned about.
function _wait_for_traefik_job() {
  local uid complete failed_cond deadline=$((SECONDS + 300)) pod
  while true; do
    IFS='|' read -r uid complete failed_cond < <($KUBECTL get job -n kube-system helm-install-traefik \
      -o jsonpath='{.metadata.uid}|{.status.conditions[?(@.type=="Complete")].status}|{.status.conditions[?(@.type=="Failed")].status}' \
      2>/dev/null || true; echo)
    if [[ -z "$uid" ]]; then
      echo "WARNING: there is no helm-install-traefik Job. Check: kubectl get helmchart,job -n kube-system"
      return 0
    fi
    [[ "$complete" != "True" ]] || return 0
    if [[ "$failed_cond" == "True" ]]; then
      echo "helm-install-traefik failed. Its latest attempt's log:"
      break
    fi
    if ((SECONDS >= deadline)); then
      echo "helm-install-traefik hasn't succeeded after 5 minutes, and k3s keeps retrying it. Its latest attempt's log:"
      break
    fi
    sleep 5
  done
  pod=$($KUBECTL get pods -n kube-system -l batch.kubernetes.io/job-name=helm-install-traefik \
    --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null) || true
  if [[ -n "$pod" ]]; then
    $KUBECTL logs -n kube-system "$pod" --tail=40 2>&1 | sed 's/^/  /'
  fi
  return 1
}

# Traefik turns Ready even when its configuration doesn't build: it logs the
# error and carries on without what it couldn't build, and without the hsts
# middleware every router on 443 answers 404. Fail on those errors in Traefik
# pod $1's log, all of it or since $2 (a duration, e.g. 95s). Any other "does
# not exist" is only a warning: an Ingress's @kubernetescrd middleware can be
# logged missing once at startup, before the CRD provider has loaded it. The
# access log's lines (JSON) are left out: clients write what is in them.
function _check_traefik_log() {
  local pod=$1 since=${2-} log fatal other line
  local -a args=()
  [[ -z "$since" ]] || args=(--since="$since")
  if ! log=$($KUBECTL logs -n kube-system "$pod" "${args[@]}"); then
    echo "WARNING: couldn't read the log of Traefik's pod $pod (above), so its configuration wasn't checked"
    return 0
  fi
  log=$(grep -v '^{' <<< "$log") || true
  # kubectl only reads the current log file, and the access log fills one
  # (10 MiB by default) sooner than Traefik's own log did
  if [[ -z "$since" && "$log" != *"Traefik version"* ]]; then
    echo "NOTE: the log of Traefik's pod $pod no longer goes back to its start, so errors it logged only then aren't checked"
  fi
  local file_mw='middleware \\?"[^"]*@file\\?" does not exist'
  fatal=$(grep -E "building configuration|${file_mw}|watcher callback" <<< "$log" | tail -n 10) || true
  other=$(grep -E 'does not exist' <<< "$log" | grep -v -E "$file_mw" | tail -n 5) || true
  if [[ -n "$other" ]]; then
    echo "WARNING: Traefik ($pod) logged something missing; at startup that can be an Ingress's middleware"
    echo "its CRD provider hadn't loaded yet:"
    while IFS= read -r line; do echo "  $line"; done <<< "$other"
  fi
  if [[ -n "$fatal" ]]; then
    echo "Traefik ($pod) couldn't build part of its configuration:"
    while IFS= read -r line; do echo "  $line"; done <<< "$fatal"
    return 1
  fi
}

function install_certmanager() {
  $KUBECTL apply -f "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml"
  # apply's ClusterIssuers go through cert-manager's webhook, which takes a
  # while to come up on a new cluster
  echo "Waiting for cert-manager..."
  local d
  for d in cert-manager cert-manager-cainjector cert-manager-webhook; do
    _wait_for_rollout cert-manager deployment/"$d"
  done
  # A ClusterIssuer, as apply creates: the webhook skips namespaces labelled
  # cert-manager.io/disable-validation, which older installs gave cert-manager's
  _wait_for_webhook cert-manager <<'EOF'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: arcus-webhook-check
spec:
  selfSigned: {}
EOF
}

# True on a k3s running without servicelb (as setup_k3s installs it) whose
# Traefik Service has no address: with MetalLB off, nothing will give Traefik
# or hub-bridge one. False wherever kubectl can't tell.
function _no_load_balancer() {
  local node_args
  node_args=$($KUBECTL get nodes -o jsonpath='{.items[*].metadata.annotations.k3s\.io/node-args}' 2>/dev/null) || return 1
  grep -qE '"--disable(=|",")[^"]*servicelb' <<< "$node_args" || return 1
  [[ -z "$($KUBECTL get service -n kube-system traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)" ]]
}

# Warn, after install or apply, when MetalLB is off and nothing else will give
# Traefik and hub-bridge their addresses
function _warn_no_load_balancer() {
  if [[ "${ARCUS_METALLB:-}" != "yes" ]] && _no_load_balancer; then
    echo ""
    echo "Warning: nothing in this cluster gives LoadBalancer Services an address. k3s runs with servicelb"
    echo "disabled and .config/metallb isn't yes, so Traefik (80/443) and hub-bridge (8082) stay Pending."
    _metallb_enable_steps
  fi
}

function install() {
  load
  local targets=("$@") failed=0
  if [[ ${#targets[@]} -eq 0 ]]; then
    targets=(traefik cert-manager)
    # MetalLB first, so Traefik's Service gets its address as soon as it can
    if [[ "${ARCUS_METALLB:-}" == "yes" ]]; then
      targets=(metallb "${targets[@]}")
    fi
  fi
  for target in "${targets[@]}"; do
    case "$target" in
      metallb)      install_metallb ;;
      # Traefik's checks after the apply don't hold up the other components
      traefik)      install_traefik || failed=1 ;;
      cert-manager) install_certmanager ;;
      *)
        echo "Unknown component: $target"
        echo "Available: metallb, traefik, cert-manager"
        return 1
        ;;
    esac
  done
  if [[ $# -eq 0 ]]; then
    _warn_no_load_balancer
  fi
  if ((failed)); then
    echo ""
    if ((${#targets[@]} > 1)); then
      echo "Traefik's upgrade or configuration failed (above); the other components were installed."
    else
      echo "Traefik's upgrade or configuration failed (above)."
    fi
    return 1
  fi
}
