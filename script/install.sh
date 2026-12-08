# shellcheck shell=bash
# Installation and infrastructure setup functions

function check_prerequisites() {
  local missing=()
  for cmd in curl git openssl sudo; do
    if ! command -v "$cmd" &>/dev/null; then
      missing+=("$cmd")
    fi
  done

  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "Error: required commands not found: ${missing[*]}"
    echo "Install them before running setup."
    return 1
  fi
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
  local file=config/traefik-config.yaml old_job since out
  if [[ -n "${ARCUS_PROXY_REAL_IP-}" ]]; then
    mkdir -p "overlays/${ARCUS_OVERLAY_NAME}-local"
    file="overlays/${ARCUS_OVERLAY_NAME}-local/traefik-config.yaml"
    cp config/templates/traefik-proxy.yaml "$file"
    sed -i "s!PLACEHOLDER_PROXY_IP!${ARCUS_PROXY_REAL_IP}!" "$file"
  fi
  # A changed HelmChartConfig makes the helm controller replace the
  # helm-install-traefik Job, which runs helm upgrade. Under failurePolicy
  # retry a failed upgrade only runs again, quietly, so wait for the new Job
  # and then read the Traefik that came of it.
  old_job=$($KUBECTL get job -n kube-system helm-install-traefik -o jsonpath='{.metadata.uid}' 2>/dev/null) || true
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  out=$($KUBECTL apply -f "$file") || return 1
  echo "$out"
  if [[ "$out" == *" unchanged" ]]; then
    return 0
  fi
  _wait_for_traefik_chart "$old_job" || return 1
  _wait_for_rollout kube-system deployment/traefik || return 1
  _check_traefik_log "$since"
}

# Wait for the helm-install-traefik Job that replaces the one with UID $1 (empty
# if there was none) to complete. If it doesn't within 5 minutes, print the log
# of its latest attempt; the helm controller keeps retrying it.
function _wait_for_traefik_chart() {
  local old=$1 uid deadline=$((SECONDS + 120)) pod
  echo "Waiting for k3s to upgrade Traefik's chart..."
  until uid=$($KUBECTL get job -n kube-system helm-install-traefik -o jsonpath='{.metadata.uid}' 2>/dev/null) \
      && [[ -n "$uid" && "$uid" != "$old" ]]; do
    if ((SECONDS >= deadline)); then
      echo "k3s hasn't started a new helm-install-traefik Job after 2 minutes. Check: kubectl get helmchart,job -n kube-system"
      return 1
    fi
    sleep 2
  done
  if $KUBECTL wait -n kube-system --for=condition=complete job/helm-install-traefik --timeout=300s > /dev/null 2>&1; then
    return 0
  fi
  echo "helm-install-traefik hasn't succeeded after 5 minutes, and k3s keeps retrying it. Its latest attempt's log:"
  pod=$($KUBECTL get pods -n kube-system -l batch.kubernetes.io/job-name=helm-install-traefik \
    --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null) || true
  if [[ -n "$pod" ]]; then
    $KUBECTL logs -n kube-system "$pod" --tail=40 2>&1 | sed 's/^/  /'
  fi
  return 1
}

# Traefik turns Ready even when its configuration doesn't build: it logs the
# error and carries on without what it couldn't build, and without the hsts
# middleware every router on 443 answers 404. Report those errors from the
# newest Traefik pod's log since $1 (RFC 3339).
function _check_traefik_log() {
  local since=$1 pod errors line
  # It builds its configuration a few seconds after it starts
  sleep 10
  pod=$($KUBECTL get pods -n kube-system -l app.kubernetes.io/name=traefik \
    --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null) || true
  if [[ -z "$pod" ]]; then
    echo "Couldn't find a Traefik pod to check. Check: kubectl get pods -n kube-system -l app.kubernetes.io/name=traefik"
    return 1
  fi
  errors=$($KUBECTL logs -n kube-system "$pod" --since-time="$since" 2>&1 \
    | grep -E 'building configuration|middleware .* does not exist' | tail -n 10) || true
  if [[ -n "$errors" ]]; then
    echo "Traefik ($pod) couldn't build part of its configuration:"
    while IFS= read -r line; do echo "  $line"; done <<< "$errors"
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
  local targets=("$@")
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
      traefik)      install_traefik ;;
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
}
