#!/bin/bash
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
  echo "Error: Do not run arcuscmd as root. Commands that need elevated privileges will use sudo."
  exit 1
fi

K3S_VERSION='v1.37.1+k3s1'
METALLB_VERSION='v0.16.1'
TRAEFIK_VERSION='3.7.13'
CERT_MANAGER_VERSION='v1.21.3'

SCRIPT_PATH="$0"
SCRIPT_DIR=$(dirname "${SCRIPT_PATH}")
. "${SCRIPT_DIR}/script/common.sh"
. "${SCRIPT_DIR}/script/funcs.sh"

# setup

if ! ROOT=$(git rev-parse --show-toplevel 2>/dev/null); then
  echo "Couldn't get root of git repository. You must checkout arcus-k8s as a git repository, not as an extracted zip."
  exit 1
fi

ARCUS_CONFIGDIR="${ROOT}/.config"
mkdir -p "$ARCUS_CONFIGDIR"

KUBECTL=${KUBECTL:-kubectl}

if [[ ${1:-help} != 'help' && ${1:-help} != 'setup' && ${1:-help} != 'configure' && ${1:-help} != 'verifyconfig' && ${1:-help} != 'shell-setup' && ${1:-help} != 'validate' && ${1:-help} != 'k3s' && ${1:-help} != 'drain' && ${1:-help} != 'resume' && ${1:-help} != 'auto-resume' ]]; then
  if ! command -v "$KUBECTL" &>/dev/null; then
    echo "Error: kubectl not found. Is it installed and in your PATH?"
    exit 1
  fi
fi

if [[ ${1:-help} != 'help' && ${1:-help} != 'setup' && ${1:-help} != 'configure' && ${1:-help} != 'verifyconfig' && ${1:-help} != 'shell-setup' && ${1:-help} != 'validate' && ${1:-help} != 'k3s' && ${1:-help} != 'drain' && ${1:-help} != 'resume' && ${1:-help} != 'auto-resume' ]]; then
  require_config
fi

function print_available() {
  cat <<ENDOFDOC
arcuscmd: manage your arcus deployment

Setup:
  setup               Setup a new instance of Arcus (configure, k3s, install, apply)
  configure           Configure Arcus by answering a few questions
  k3s                 Install or upgrade k3s
  install [component] Install/upgrade infrastructure (metallb, traefik, cert-manager)
                        Installs all if none specified (MetalLB when .config/metallb
                        is yes); waits until MetalLB and cert-manager are ready
  shell-setup         Add 'arcuscmd' shortcut to your shell config

Deploy:
  apply               Apply the current configuration to the cluster, then delete the
                        ConfigMaps and Secrets earlier applies generated that nothing
                        uses any more (like prune)
  prune               Delete those generated ConfigMaps and Secrets now
                        --dry-run     List what it would delete, and why it keeps the rest
                        --include-unlabelled  Also delete copies made before apply
                                        labelled them (run with --dry-run first)
  deploy [svc...]     Rolling restart of services (all if none specified)
                        --pull        Force re-pull images, and run the schema jobs
                                        again, before restarting
                        --version TAG Run the schema jobs at TAG, then move services to
                                        it one at a time; apply keeps them there until
                                        config/kustomization.yaml reaches TAG (a tag that
                                        isn't a release, like pr-397, lasts until the
                                        next apply)
                        -w, --workers N  Restart N services concurrently (default: 1)
  update [--apply]    Pull latest changes and show what changed
  rollback            Revert to a previous version (update returns to the branch)
  history             Show recent update history
  useprodcert         Switch from Let's Encrypt staging to production certificate
  renewcert [cert...] Force cert-manager to re-issue certificates (all if none specified)
  updatehubkeystore   Convert production TLS key to PKCS#8 for hub-bridge
  modelmanager        Run the schema jobs now and wait for them (apply and
                        deploy --version run them before changing services)

Status:
  status              Show services, their builds, certificates, and infrastructure versions
  versions            Show installed vs configured infrastructure versions
  info                Show DNS to IP/port mappings
  check               Test public connectivity to Arcus services
  validate            Validate YAML syntax, kustomize build, and Kubernetes schemas
  verifyconfig        Verify that all configuration and secrets are present

Backup:
  backupconfig        Backup local configuration to a tarball

Monitoring:
  silence [duration]  Silence Grafana alerts (default: 2h, e.g. 30m, 4h)
  unsilence           Remove active Grafana alert silences
  notify-off          Silence Discord notifications
  notify-on           Re-enable Discord notifications

Traffic:
  drain               Set Route 53 weighted record to 0 (drain traffic);
                        refuses if no other datacenter is taking traffic
  resume              Restore Route 53 weighted record to its previous value
  auto-resume         Resume traffic if drained for over 4 hours (for cron)

Security:
  security lockdown   Reduce attack surface: the bridges refuse email and phone changes,
                        hub factory resets, and deleting accounts, places, hubs, people
                        and logins, from every client including account owners
  security unlock     Lift the lockdown
  security status     Show whether the bridges are locked down

Node:
  upgrade-node        Update and upgrade system packages (apt)
  reboot-node         Drain traffic, silence alerts, and reboot this host

Troubleshooting:
  logs <app>          Get logs for a service
  certlogs [part]     Get logs for cert-manager (optionally: webhook, cainjector)
  httplogs            Get logs for the Traefik ingress controller, requests included
  shell <app>         Get an interactive shell on a pod
  deletepod <app>     Delete pods matching an application
  killall             Delete all Arcus pods, triggering a full reschedule
ENDOFDOC

}

trap _notify_on_exit EXIT

subcmd=${1:-help}

if [[ "$subcmd" != 'help' && "$subcmd" != 'validate' && "$subcmd" != 'shell-setup' && "$subcmd" != 'drain' && "$subcmd" != 'resume' && "$subcmd" != 'auto-resume' ]]; then
  _check_drain_timeout
fi

case "$subcmd" in
setup)
  check_prerequisites
  answer=''
  prompt answer "Setup Arcus on this machine, or in the cloud: [local/cloud]:"
  if [[ $answer != 'cloud' && $answer != 'local' ]]; then
    echo "Invalid option $answer, must pick 'local' or 'cloud'"
    exit 1
  fi

  if [[ $answer == 'local' ]]; then
    # configure first: install reads .config/metallb and proxy-real-ip
    require_local_metallb
    configure
    setup_k3s
    # setup doesn't notify, so this replaces _notify_on_exit, which would do nothing
    trap _setup_failed_hint EXIT
    install
    apply
    info
  else
    echo "For cloud deployments, ensure kubectl is configured to point at your cluster, then run:"
    echo "  ./arcuscmd.sh configure   (answer no to MetalLB if your provider gives LoadBalancer Services addresses)"
    echo "  ./arcuscmd.sh install"
    echo "  ./arcuscmd.sh apply"
  fi
  ;;
apply)
  # the lock first, so a run turned away because another holds it posts nothing
  _lock_apply
  _notify_start "Applying configuration"
  apply
  ;;
prune)
  _lock_apply
  if [[ " ${*:2} " != *" --dry-run "* ]]; then
    _notify_start "Deleting unused generated ConfigMaps and Secrets"
  fi
  prune "${@:2}"
  ;;
k3s)
  setup_k3s
  ;;
install)
  install "${@:2}"
  ;;
configure)
  configure
  ;;
deploy)
  deploy_platform "${@:2}"
  ;;
killall)
  _notify_start "Killing all pods" "$_NOTIFY_COLOR_ORANGE"
  killallpods
  ;;
updatehubkeystore)
  _notify_start "Updating hub keystore"
  updatehubkeystore
  ;;
modelmanager)
  _notify_start "Running model manager"
  runmodelmanager
  ;;
shell-setup)
  setup_shell
  ;;
useprodcert)
  _notify_start "Switching to production certificate"
  useprodcert
  ;;
renewcert)
  _notify_start "Renewing certificates"
  renewcert "${@:2}"
  ;;
info)
  info
  ;;
check)
  connectivity_check
  ;;
update)
  update "${@:2}"
  ;;
rollback)
  _notify_start "Rolling back to previous version" "$_NOTIFY_COLOR_ORANGE"
  rollback
  ;;
history)
  update_history
  ;;
logs)
  logs "${@:2}"
  ;;
certlogs)
  certlogs "${@:2}"
  ;;
httplogs)
  httplogs "${@:2}"
  ;;
shell)
  shell_exec "${@:2}"
  ;;
deletepod)
  _notify_start "Deleting pods: ${*:2}"
  delete "${@:2}"
  ;;
backupconfig)
  backup_config
  ;;
silence)
  _notify_start "Silencing alerts for ${2:-2h}"
  silence_alerts "${2:-2h}"
  ;;
unsilence)
  _notify_start "Removing alert silences"
  unsilence_alerts
  ;;
upgrade-node)
  _notify_start "Upgrading node packages"
  upgrade_node
  ;;
reboot-node)
  _notify_start "Rebooting node" "$_NOTIFY_COLOR_ORANGE"
  reboot_node
  ;;
drain)
  load  # drain and resume skip require_config; the start message needs the webhook
  _notify_start "Draining traffic" "$_NOTIFY_COLOR_ORANGE"
  route53_drain
  ;;
resume)
  load
  _notify_start "Resuming traffic"
  route53_resume
  ;;
auto-resume)
  auto_resume
  ;;
security)
  security "${@:2}"
  ;;
validate)
  validate_manifests
  ;;
verifyconfig)
  verify_config
  ;;
status)
  arcus_status
  ;;
versions)
  infra_versions
  ;;
notify-off)
  touch "$ARCUS_CONFIGDIR/discord-silent"
  echo "Discord notifications silenced."
  ;;
notify-on)
  rm -f "$ARCUS_CONFIGDIR/discord-silent"
  echo "Discord notifications enabled."
  ;;
help)
  print_available
  ;;
*)
  echo "Unsupported Command: $subcmd"
  echo
  print_available
  exit 1
  ;;
esac
