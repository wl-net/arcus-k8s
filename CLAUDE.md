# CLAUDE.md

## Project Overview

`arcus-k8s` is a Kubernetes deployment infrastructure project for [Arcus Smart Home](https://github.com/arcus-smart-home), an open-source home automation platform. It provides shell scripts and Kustomize manifests to deploy Arcus on local (k3s) or cloud Kubernetes clusters.

## Repository Layout

```
arcuscmd.sh                  # Main CLI — entry point for all operations
script/
  common.sh                  # Shared utilities (prompts, APPS list, .config loading)
  funcs.sh                   # Sources the function modules below
  install.sh config.sh deploy.sh status.sh update.sh backup.sh
  route53.sh validate.sh grafana.sh node.sh notify.sh security.sh  # One module per command area
config/
  kustomization.yaml         # Root Kustomize manifest (image tags live here)
  configmaps/arcus-config.yaml # Global app config (domains, URLs, feature flags)
  configmaps/cluster-config.yaml # Datastore hosts (rewritten by apply from .config/)
  deployments/               # One YAML per microservice
  service/                   # Service and Ingress definitions
  stateful/                  # Prometheus, Loki & Grafana StatefulSets
  grafana/ dashboards/       # Grafana provisioning (datasources, alerting, dashboards: arcus-overview, arcus-cluster and arcus-service)
  egress/                    # Envoy egress proxy, the way out for third-party API calls
  extrafiles/                # firmware.xml, logback.xml, Prometheus, Loki, blackbox exporter and egress proxy config
  logging/                   # Alloy log collector: DaemonSet in alloy.yaml, pipeline in config.alloy (joins stack traces, adds a level label to every stream)
  monitoring/                # kube-state-metrics (running image tags, pod restarts, CrashLoopBackOff, OOM kills, Pending pods, stuck rollouts, failed Jobs, node conditions), blackbox exporter (TCP/TLS/HTTP checks), node-exporter (disk space, CPU, memory, swap)
  certprovider/              # Let's Encrypt issuers
  cronjob/                   # Scheduled jobs (hub-keystore renewal)
  jobs/                      # modelmanager schema Jobs, run by apply and deploy --version before services change
  templates/                 # Templates applied at runtime (MetalLB address pool)
overlays/
  local-production/          # Base overlay for single-node dev deployments
  local-production-cluster/  # Cluster-specific overrides
docs/runbooks/               # One runbook per alert rule, named by uid (README.md has the index)
.github/workflows/ci.yml    # GitHub Actions CI (shellcheck + kustomize validation)
```

Secrets are written to `secret/` and local overlay state to `overlays/<overlay>-local/` — both are git-ignored.

## Key Technologies

| Layer | Tool / Version |
|---|---|
| Kubernetes distro | k3s v1.37.1+k3s1 (recommended) |
| Config management | Kustomize |
| Ingress | Traefik v3.7.13 (bundled with k3s) |
| Load balancer | MetalLB v0.16.1 (required on k3s) |
| Certificates | cert-manager v1.21.3 + Let's Encrypt |
| Database | Apache Cassandra (external) |
| Messaging | Apache Kafka + Zookeeper (external) |
| Monitoring | Prometheus + Grafana (optional) |

## Common Commands

```bash
# Setup
./arcuscmd.sh setup          # Full first-time cluster init (interactive): configure, k3s, install, apply
./arcuscmd.sh configure      # Interactive configuration wizard (needs no cluster)
./arcuscmd.sh k3s            # Install or upgrade k3s
./arcuscmd.sh install        # Install/upgrade all infrastructure components (MetalLB when .config/metallb is yes), waiting for MetalLB, Traefik and cert-manager
./arcuscmd.sh install traefik  # Install/upgrade a single component (metallb, traefik, cert-manager)
./arcuscmd.sh shell-setup    # Add 'arcuscmd' shortcut to your shell

# Deploy
./arcuscmd.sh apply          # Deploy/update Arcus configuration
./arcuscmd.sh deploy         # Rolling restart of all services, one at a time
./arcuscmd.sh deploy --version 2026.10.3  # Run the release's schema jobs, then move services to it one at a time (or: deploy --version <tag> <svc...>)
./arcuscmd.sh update         # Pull latest changes, show what changed
./arcuscmd.sh rollback       # Revert to a previous version (checks out its commit; the next update returns to the branch if HEAD is still there)
./arcuscmd.sh history        # Show recent update history with apply status
./arcuscmd.sh useprodcert    # Switch from staging to production Let's Encrypt cert
./arcuscmd.sh renewcert      # Force re-issue of all certificates (or: renewcert <name>)
./arcuscmd.sh updatehubkeystore  # Convert PKCS#1 key to PKCS#8 for hub-bridge

# Status
./arcuscmd.sh status         # Show services, their builds, certificates, and infrastructure versions
./arcuscmd.sh versions       # Show installed vs configured infrastructure versions
./arcuscmd.sh info           # Show DNS to IP/port mappings
./arcuscmd.sh check          # Test public connectivity to Arcus services
./arcuscmd.sh verifyconfig   # Verify all configuration and secrets are present
./arcuscmd.sh validate       # YAML syntax, kustomize build, Traefik config, kubeconform schema, shared Secret keys and monitoring config checks (same as CI; the last need Docker)

# Operations
./arcuscmd.sh backupconfig   # Backup local configuration (.config, secrets, overlays) to a tarball
./arcuscmd.sh drain          # Set Route 53 weighted record to 0 (drain traffic from this cluster); refuses unless another datacenter's record has weight above 0
./arcuscmd.sh resume         # Restore Route 53 weighted record to its previous value
./arcuscmd.sh security lockdown  # Refuse risky client operations on client-bridge and api-bridge (security unlock lifts it, security status shows it)
./arcuscmd.sh logs <app>     # Get logs for a service (targets running pods only)
./arcuscmd.sh shell <app>    # Get an interactive shell on a pod
./arcuscmd.sh modelmanager   # Run the schema jobs now and wait for them (apply and deploy --version run them first on their own)
./arcuscmd.sh deletepod <app>  # Delete pods matching an application
./arcuscmd.sh silence [2h]   # Silence Grafana alerts (unsilence to remove)
./arcuscmd.sh upgrade-node   # apt dist-upgrade this host
./arcuscmd.sh reboot-node    # Drain, silence alerts, disconnect bridges, reboot (asks before rebooting undrained if drain refuses)
./arcuscmd.sh help           # List all commands
```

## Making Changes

### Kubernetes manifests
- Edit files under `config/` for changes that apply to all environments.
- Put environment-specific overrides in `overlays/local-production/` (committed) or the `-local` copy (generated by `apply`, not committed).
- Run `./arcuscmd.sh apply` to deploy. The overlay tunable files (`arcus-config-tunable.yaml`, `cluster-config-tunable.yaml`) are preserved across apply runs.

### Image versions
- Image tags are centrally managed in `config/kustomization.yaml`.
- When `apply` changes the tags it updates every service at once. `./arcuscmd.sh deploy --version <tag>` moves services one at a time instead (it pulls the tag first, so one that doesn't exist changes nothing). A tag ahead of `config/kustomization.yaml` is recorded in `.config/image-version/<service>`, and `apply` keeps the service on it until `config/kustomization.yaml` reaches that version, then drops the record. A tag behind it lasts until the next `apply`. `status` lists the services held ahead. The record is written as soon as the Deployment changes, so a rollout that times out is still kept. Tags are compared number by number (`2026.10.3` is after `2026.9.12`). A suffixed build comes before its release (`2026.11.4-SNAPSHOT` before `2026.11.4`). A tag that isn't numbered (`latest`, `pr-397`) can't be placed, so it is never recorded and lasts until the next `apply` like a tag behind, and its schema jobs run unless their last run was at that same tag.
- modelmanager's tag is in the same list and moves with every release; `validate` fails if it falls behind the services'. Its Jobs in `config/jobs/` make the Cassandra schema changes a release needs, so `apply` and `deploy --version` run them before changing any Deployment, at the newest tag any service will run, wait for them, print the schema changes each one made, or that it made none (from the list modelmanager logs before starting, which always ends with the localization import it does every run), and stop with no service changed if one fails (printing its log, or why its pod can't start, which also deletes that Job). A job is skipped when its last run succeeded with the same spec at that tag or a newer one, so a release without schema changes costs a few seconds, and moving a service back to an older release never runs an older modelmanager over a newer schema. That ordering doesn't reach a tag that isn't a release (`pr-397`): its jobs run unless the last run was at that same tag, and the configured release's jobs run again after it. `deploy --pull` always runs them, since a rebuilt tag can bring new changesets; `./arcuscmd.sh modelmanager` runs them on demand; `status` shows each one's last run. They're labelled `arcus.io/role=schema-migration`, and `apply` leaves them out of its `kubectl apply -k` (a Job's pod template can't be changed, only replaced). The overlay's image renames apply to them, they read the keyspace from cluster-config's `CASSANDRA_KEYSPACE` like the services, and they find the install directory with a glob, since the image puts it at `/modelmanager-<version>/` (`-SNAPSHOT` for a private build).

### Alert rules and dashboards
- Rules live in `config/grafana/alerting.yaml` in three groups (Node Health, Service Health, Monitoring Health), each rule with a `severity` label: `critical` (users or hubs affected now or without action today; also paged to Pushover), `warning` (working hours), `info`. Give every rule a `summary` and a `description` that ends with first steps.
- Every rule has a runbook at `docs/runbooks/<uid>.md` (title = the rule's title; sections `What it means`, `Confirm`, `Fix`, `Related alerts`; see the README there) that its `runbook_url` annotation points to on GitHub at the deployed commit (`PLACEHOLDER_RUNBOOK_REF`, filled by `_render_alert_rules` from `git rev-parse HEAD`, so a rolled-back datacenter links to the runbook that matches its rule), and an entry in `docs/runbooks/README.md`'s index. The description stays short; the procedure goes in the runbook. Link the rule to the panel it reads from with `__dashboardUid__`/`__panelId__` (node, workload, certificate, probe and monitoring panels are on `config/dashboards/arcus-cluster.json`, Arcus panels on `arcus-overview.json`; `arcus-service.json` is the per-service drill-down, driven by its `service` variable, which Overview's per-service panels link to, so rules don't point at it); the notification then carries Panel and Runbook links and a screenshot. `validate` checks all of this without Docker, and that summary, description and runbook line together stay under Pushover's 1024-character message limit.
- Every rule has `execErrState: KeepLast` so Loki or Prometheus restarting during `apply` does not raise a DatasourceError alert (a rule with `for: 0s` would fire on the first failed evaluation); Monitoring Service Down alone stays on `Error`, so Prometheus itself being down for 5 minutes still pages, as a DatasourceError for that rule. `validate` enforces both.
- A threshold that differs per environment is a `PLACEHOLDER_*` token that `_render_alert_rules` in `script/deploy.sh` fills from `.config/` (today `PLACEHOLDER_EXPECTED_HUBS` from `expected-hubs`); `apply` writes the rendered file into the `-local` overlay, whose `configMapGenerator` replaces the one `config/` generates, so CI's `kubectl kustomize config` still builds.
- Grafana exits at startup if a provisioned rule, template or contact point is rejected, so run `./arcuscmd.sh validate` before `apply`: it starts the pinned Grafana image against the provisioning files and checks every rule loaded (Docker required; CI does this too).
- Contact points and the notification policy are generated by `_grafana_notifications` in `script/deploy.sh` from `.config/alert-*` into the `grafana-notifications` Secret (the overlay's `secretGenerator`), mounted next to the rules. They are only provisioned when one of those keys is set.
- Loki streams carry a `level` label (`error`, `warn`, `info`, `debug`, `trace`), set by the Alloy pipeline in `config/logging/config.alloy` from the first character of each Arcus log line and from logfmt `level=` elsewhere; stack traces are joined onto the line that raised them. Query errors with `{app="x", level="error"}`, not a regex on the text. After the thread name, Arcus lines carry the place, actor and client address of the message being handled, whichever the service has in its MDC (`<place:…> <by:…> <ip:…>`), so `|= "<ip:203.0.113.7>"` finds one source's requests. The pipeline's first-line pattern matches the logback pattern in `config/extrafiles/logback.xml`; change them together. Alloy can re-send a pod's last log line when it restarts (and did every hour before v1.21.3), which Loki refuses once it is a week old, so the pipeline drops lines older than 167 hours. Alloy doesn't reload its config, so `config.alloy` goes into a generated (hash-named) ConfigMap and changing it restarts the DaemonSet.

### Secrets
- Secrets are generated once by `configure` and stored in `secret/`. Re-running configure will not overwrite existing secrets; it asks again only for external credentials that are still empty.
- Secrets are pushed to the cluster by `apply` (not `configure`), which builds the `shared` Secret from every file in `secret/`. A pod that requires a key the Secret lacks doesn't start (CreateContainerConfigError, FailedMount), so `configure` creates every key the manifests require: `SHARED_SECRETS_GENERATED` and `SHARED_SECRETS_EXTERNAL` in `script/config.sh`. It generates the first list and asks for the second (SmartyStreets, Mailgun, Twilio). Before asking anything about secrets it writes an empty placeholder for each missing credential, so `apply` starts every service even when configure stops early, and what an empty credential is for doesn't work until it is filled in. End of input at "Configure external service credentials now?" counts as no. `validate` fails if a manifest requires a key of `shared` that isn't in those lists, or a listed key no manifest reads; a reference to anything else must be `optional: true`.
- APNS's certificate (`secret/apns.pfx`) comes from Apple, not `configure`. notification-services mounts it as optional, since push is off by default (`NOTIFICATIONSERVICE_SENDER_APNS: noop`).
- Mailgun reads `email.provider.apikey` and `email.provider.domain`. Email is off until `NOTIFICATIONSERVICE_SENDER_EMAIL` is `mailgun` in the `-local` `arcus-config-tunable.yaml` (the committed overlays set `noop`).
- Never commit the `secret/` directory.
- Run `./arcuscmd.sh verifyconfig` to check the secrets. It reports a missing key as an error, and an empty placeholder or the `12345` default as a warning. The Mailgun keys are errors when empty while `NOTIFICATIONSERVICE_SENDER_EMAIL` is `mailgun`, and so is a missing `apns.pfx` while `NOTIFICATIONSERVICE_SENDER_APNS` isn't `noop`. `NOTIFICATIONSERVICE_SENDER_EMAIL` itself is an error unless it is `mailgun` or `noop`: notification-services' Deployment requires it, and the service refuses to start on any other value.

### Adding a new microservice
1. Add a deployment manifest in `config/deployments/`.
2. Add a service manifest in `config/service/` if network access is needed. Make it `ClusterIP`: Traefik and Prometheus reach the pods over the cluster network, and a NodePort would open the service on every node address, bypassing Traefik. Only hub-bridge-service, which hubs connect to directly, is a LoadBalancer.
3. Reference both in `config/kustomization.yaml` under `resources`.
4. Add any required config keys to `config/configmaps/arcus-config.yaml`, and any key of the `shared` Secret it reads to `SHARED_SECRETS_GENERATED` (generating it in `configure`) or `SHARED_SECRETS_EXTERNAL` in `script/config.sh`; `validate` fails otherwise.
5. Add readiness and liveness probes (TCP socket on the metrics port).
6. Set resource requests and limits. For JVM services keep the memory limit well above `-Xmx`: the existing services run at roughly 3× their `-Xmx` in total (e.g. 128m heap, ~390Mi working set).
7. If it calls a third-party HTTPS API, send it through the egress proxy: add the proxy properties to `JAVA_OPTS` as notification-services does, and the host to the `listed` domains in `config/extrafiles/egress-proxy.yaml`. Check that the client library honours the JVM proxy properties first: OkHttp, `HttpURLConnection` and `java.net.http` do; Apache HttpClient only when built with `useSystemProperties()` (our SmartyStreets client isn't); Netty clients such as pushy (APNS) need a proxy handler in code.

## Infrastructure Notes

- The project targets **k3s** as the recommended Kubernetes distribution.
- `./arcuscmd.sh k3s` writes `/etc/rancher/k3s/config.yaml.d/arcus-image-gc.yaml`, so the kubelet deletes unused images once the disk passes 75% (clearing down to 65%) instead of its default 85%. That's below the Node Disk Filling alert's 80%, so old release images no longer set it off. A node picks this up the next time `./arcuscmd.sh k3s` runs (which restarts k3s; running containers keep going).
- After the installer, `./arcuscmd.sh k3s` waits up to three minutes for the node to come back. The installer's restart can truncate `/var/lib/kubelet/cpu_manager_state` mid-write, after which the new kubelet refuses to start and k3s crash-loops with the API up for a few seconds per cycle (dev, 2026-10-23). If the journal shows that error the command deletes the file and restarts k3s, and says so; with no CPU manager policy configured the file holds only the policy name, and the kubelet rewrites it. A clean upgrade touches nothing. By hand the fix is the same delete plus `sudo systemctl restart k3s`.
- MetalLB gives the LoadBalancer Services (Traefik on 80/443, hub-bridge on 8082) their addresses from `.config/subnet`, through the address pool template in `config/templates/metallb.yaml`. Configure the subnet to a static range excluded from your DHCP scope. `./arcuscmd.sh k3s` installs k3s with `--disable=servicelb`, so on k3s MetalLB is required: `setup` writes `yes` to `.config/metallb` before `configure` asks for the range (also when only `.config/subnet` was set, which `load()` already counts as `yes`), and stops before installing anything if `.config/metallb` says `no`. With MetalLB off, `install` (with no arguments), `apply` and `verifyconfig` warn when the k3s node runs without servicelb and Traefik has no address, and say how to turn MetalLB on. servicelb isn't offered instead: its pods masquerade every connection, so Traefik would see one address for every client and PROXY protocol would arrive from the pod rather than from `proxy-real-ip`, and it would fight MetalLB over the addresses. `.config/metallb` `no` is for a cluster whose provider gives LoadBalancer Services their addresses.
- `setup` runs `configure`, `k3s`, `install` and `apply` in that order. `configure` needs no cluster (its MetalLB detection reads a failed kubectl as MetalLB not running), and `install` reads `.config/` (`metallb`, and `proxy-real-ip` for Traefik), so it refuses to run before `configure`. `install` with no arguments installs MetalLB first when `.config/metallb` is `yes`. It waits for MetalLB's controller (not the speakers, one per node, so a NotReady node doesn't hold it up) and cert-manager's three Deployments to roll out, then until their webhooks accept an address pool and a ClusterIssuer (server-side dry runs, which create nothing), so an `apply` straight after doesn't meet a webhook that isn't answering yet. Before it changes anything, `apply` stops if cert-manager isn't installed, or MetalLB with `.config/metallb` `yes`, pointing at `./arcuscmd.sh install`; with MetalLB on it also stops if `.config/subnet` is empty. Once k3s is installed, a failed `setup` prints that it is finished with `install` and then `apply`; running `setup` again would run the k3s installer again.
- Traefik's Service uses `externalTrafficPolicy: Local` (set in both `config/traefik-config.yaml` and `config/templates/traefik-proxy.yaml`, applied by `./arcuscmd.sh install traefik`). Under `Cluster`, kube-proxy made every connection appear to come from the node (`10.42.0.1`), so Traefik ignored the PROXY headers from `proxy-real-ip` and every client had the same address. client-bridge, api-bridge and ivr-callback-server set `ALLOW_FORWARDEDFOR=true` (`allow.forwardedfor`) and take the client address from `X-Forwarded-For`. Traefik writes that header itself and discards any value the client sends; their Services are ClusterIP, so only a pod inside the cluster can reach them without going through Traefik. It's the address in the `<ip:…>` log field, except on each request's first line (`BindClientContextHandler`), which still shows Traefik. hub-bridge isn't behind Traefik and doesn't set it. With `Local`, only a node running Traefik answers on its address, so a multi-node cluster needs MetalLB (which announces the address from that node) or a router that forwards to that node.
- Traefik redirects plain HTTP to HTTPS and sends HSTS, both set on its entry points in the same two files (keep them in step). Port 80 answers every request with a permanent redirect to the same URL on https (301 for GET, 308 for other methods, which keeps the method and body), except under `/.well-known/acme-challenge/`: `allowACMEByPass` takes that path out of the redirect router's rule, so cert-manager's HTTP-01 solver Ingress still answers Let's Encrypt on port 80 (the rest of that path still reaches the services over plain HTTP). Every router on 443 runs the `hsts@file` middleware, defined in the chart's file provider (`providers.file.content`), which the chart puts in the `traefik-file-provider` ConfigMap mounted in Traefik's pod; an entry point middleware that doesn't exist would break every router on 443, and a Middleware object can be deleted from under a running Traefik. It sends `Strict-Transport-Security: max-age=31536000`, no includeSubDomains or preload, and replaces a backend's own header (ui-server's nginx sent the same year for the apex). To change it, edit `stsSeconds` in both files and run `./arcuscmd.sh install traefik`; the running Traefik picks up the ConfigMap without a restart. Traefik ignores file content it can't build (logging `Error while building configuration`) and keeps what it had, but a restarted pod would then start without the middleware, turn Ready all the same, and answer 404 on every router on 443. Traefik also reads the kubelet's `..<timestamp>/` copy of the file, so the `HTTP middleware already configured, skipping` warning in its log is expected. Both files set `failurePolicy: retry`: left unset it defaults to `reinstall`, which overrides k3s's own HelmChart (`retry`) and makes klipper-helm uninstall Traefik (Deployment, Service, IngressClass) after a failed upgrade before installing it again, which may never succeed; `retry` upgrades the failed release again on the next attempt and whenever the file changes, and `abort` would ignore a fixed file until someone repaired the release with helm by hand. Since `retry` fails quietly, `install traefik` waits up to 5 minutes for the `helm-install-traefik` Job to complete (printing its latest attempt's log if it doesn't), then for Traefik's rollout, then reports any `building configuration` or `middleware ... does not exist` error the newest Traefik pod logged since the change, and exits non-zero on any of them; an unchanged HelmChartConfig returns at once. `validate` checks that both files set `failurePolicy: retry`, match apart from `proxyProtocol` (on web and websecure, in the template only), define every entry point middleware they use in the same file (`name@file` in `providers.file.content`, `<namespace>-<name>@kubernetescrd` as an `extraObjects` Middleware), keep `providers.file.content` to `http.middlewares` entries that are each a `headers` middleware setting only a positive integer `stsSeconds`, and redirect only with `allowACMEByPass: true` (the chart's default `redirections: {entryPoint: {}}` doesn't count as a redirect). Every URL that points at this cluster (in `arcus-config`, Twilio's callbacks and the blackbox probes) is already https. Grafana sets `GF_SECURITY_COOKIE_SECURE`, so browsers send its session cookie over HTTPS only; `kubectl port-forward` to http://localhost still logs in, since Chrome and Firefox count localhost as secure, but Grafana over any other plain-http address (`port-forward --address 0.0.0.0` opened by the node's IP), or Safari on localhost, may not keep the login. The image renderer sets its own `renderKey` cookie without Secure, so alert screenshots still reach Grafana on its http callback URL. Grafana's own HSTS header stays off: Traefik would replace it.
- cert-manager handles Let's Encrypt certificates. Start with the staging issuer and switch to production via `./arcuscmd.sh useprodcert` once DNS is verified.
- Hub-bridge requires PKCS#8 keys; run `./arcuscmd.sh updatehubkeystore` after obtaining a production certificate. It creates the `hub-keystore` and `truststore` secrets hub-bridge mounts. A CronJob (`hub-keystore-renewal`) runs every 6 hours to automatically detect cert-manager renewals of `nginx-production-tls`, update the `hub-keystore` secret in place and restart hub-bridge. It uses an `arcus.io/source-resource-version` annotation for idempotency. Its ServiceAccount can only read `nginx-production-tls`, read and patch `hub-keystore`, and get, list, watch and patch the hub-bridge Deployment. It can't create Secrets, because RBAC can't limit `create` to a name and unlimited `create` could mint a token for any ServiceAccount, so the job fails until `updatehubkeystore` has created `hub-keystore`. `patch` on hub-bridge alone would let the token run any image there, privileged and with the node's filesystem mounted (`default` has no Pod Security labels), pause it, or give it a made-up owner for the garbage collector to delete it for. The ValidatingAdmissionPolicy `hub-keystore-renewal-restart-only`, in the same file, therefore keeps a Deployment the token updates as it was, apart from the `kubectl.kubernetes.io/restartedAt` pod annotation that `kubectl rollout restart` sets: the pod spec, selector, replicas and rollout settings, the pod labels, annotations and finalizers, and the Deployment's own labels, annotations, finalizers and owner references. A request the policy can't evaluate is refused. Both of the CronJob's images are pinned by digest as well as tag, since the token is in their pods; Dependabot updates the two together. To test manually: `kubectl create job --from=cronjob/hub-keystore-renewal hub-keystore-test`. Grafana alerts if the CronJob hasn't succeeded in 13 hours, if hub-bridge stops completing TLS handshakes on 8082, or if the certificate it serves there is within 21 days of expiry (the blackbox exporter probes 8082 directly, so this catches a keystore that missed a renewal whatever the cause).
- Alert notification text comes from the `arcus` notification template at the end of `config/grafana/alerting.yaml`. With `.config/alert-discord-webhook` or the `alert-pushover-*` keys set, `apply` provisions the contact points and a notification policy (everything to Discord, critical also to Pushover); a datacenter without them keeps the contact points set up by hand in Grafana, which need Title `{{ template "arcus.title" . }}` and Message `{{ template "arcus.message" . }}` (Discord) or `{{ template "arcus.text" . }}` (Pushover). Grafana exits at startup if a provisioned template fails to parse (e.g. an undefined function: `humanizeDuration` isn't available); `./arcuscmd.sh validate` catches that by starting Grafana against the files.
- `status` lists alert rules created by hand in Grafana (provenance not `file`), which `alerting.yaml` doesn't manage; move them into the file or delete them.
- `./arcuscmd.sh security lockdown` reduces one datacenter's attack surface: it sets `AUTHZ_DISABLED_RISKY_OPERATIONS=all` (`authz.disabled.risky.operations`) on client-bridge and api-bridge, changing both before waiting for their rollouts, so they refuse `email.change`, `phone.change`, `account.delete`, `place.delete`, `hub.delete`, `hub.factoryreset`, `person.delete` and `login.delete` from every client, account owners included. Services aren't affected, so deleting a place still removes its hubs. It differs per datacenter, so it isn't in `config/`: `security lockdown` sets it on the live Deployments and records it in `.config/lockdown`, and `apply` writes `lockdown.yaml` into the `-local` overlay, a patch that keeps whatever value each bridge has now, or adds the lockdown when `.config/lockdown` says so. A Deployment `apply` recreates therefore starts locked down, and `apply` never lifts a lockdown (`security unlock` does). Lockdown writes `.config/lockdown` before changing the bridges, and unlock removes it only once both Deployments have the change, so an interrupted run leaves the datacenter recorded as locked; either command reports a bridge it couldn't change or whose rollout didn't finish in 3 minutes, and can be run again to finish. `status` shows it and warns when the Deployments and `.config/lockdown` disagree. It reports what the Deployments are set to, not what the running build does with it: a build without the feature ignores the setting, and one with it logs `Operation <name> is disabled via configuration` at startup for each operation, so that line in the new pods is the check.
- notification-services reaches Twilio and Mailgun through the egress proxy (`config/egress/egress-proxy.yaml`): two Envoy replicas taking HTTPS CONNECT on `egress-proxy:3128`, enabled with `-Dhttps.proxyHost`/`-Dhttps.proxyPort` in its `JAVA_OPTS`. The allowlist is the `listed` virtual host in `config/extrafiles/egress-proxy.yaml`; any other host is still forwarded for now, logged with `route=unlisted` and raised by Egress To Unlisted Host, so the list can be completed before the proxy refuses the rest. Plain HTTP is refused. So is a CONNECT to anything but a host name or IPv4 address on 443 (`route=not-443`) or to an internal destination (`route=internal`): loopback, 0.0.0.0/8, private, link-local and CGNAT IPv4 addresses, every IPv6 literal, single-label names, names under `.localhost`, `.svc`, `.pod`, `.local`, `.internal`, `.lan`, `.home.arpa` and `.localdomain`, and `<service>.<namespace>` for the namespaces that have Services. That stops a pod from reaching Envoy's admin interface (`127.0.0.1:9901`), the datastores or the node through the proxy. These routes sit above `unlisted` but don't apply to `listed`, so the list takes public names on `:443` only. They match the name as written, so a public name that resolves to an internal address still gets through, to port 443 only. The proxy resolves names without the pod's DNS search path, so a short name such as `<pod>.client-bridge` doesn't become a cluster address. Envoy refuses a route regex whose RE2 program size is over 100 (the largest is 76), and `validate` catches that. Every connection is logged in logfmt when it closes (`{app="egress-proxy"} | logfmt`), and the Egress row of the Arcus Cluster dashboard shows connections by route and destination. The admin interface listens on loopback only; `:9100` serves just `/metrics` and `/ready` from it. Nothing stops a pod from connecting directly yet. Grafana sends its notifications directly rather than through the proxy, so a broken proxy can still be reported.
- Prometheus scrapes itself, Grafana, Loki and Alloy too (Monitoring Service Down is the warning-level twin of Service Down for them), and keeps 30 days or 4GB of data, whichever comes first.
- Prometheus reads container start times from each node's kubelet on port 10250 (`/metrics/cadvisor`, the `kubelet-cadvisor` job) with its ServiceAccount token. It verifies the kubelet's serving certificate against the pod's `ca.crt` (the `kube-root-ca.crt` ConfigMap), since k3s signs that certificate with the same server CA as the API server's. The kubelet authorizes the path as `nodes/metrics`. The `prometheus` ClusterRole grants that and the `nodes` get/list/watch its discovery needs, and no `nodes/proxy`: the API server's node proxy needs it, and a GET on it also opens the kubelet's exec endpoint, so it would let the token run commands in any pod on the node. Pods reach the node's port 10250 through its firewall (dev checked 2026-12-07); a node that drops them leaves the job down with `context deadline exceeded` (the 10s scrape timeout runs out before the dial does).
- Grafana writes alert state history to Loki (`GF_UNIFIED_ALERTING_STATE_HISTORY_*` in the Grafana StatefulSet; stream `{from="state-history"}`), so Alerting → History and a rule's History tab can be queried next to the logs. Loki keeps that stream 30 days (`retention_stream` in `config/extrafiles/loki.yaml`); everything else it keeps for `.config/loki-retention-days` (default 7), which `_render_loki_config` in `script/deploy.sh` writes into the `-local` overlay's `loki.yaml` in place of `PLACEHOLDER_LOKI_RETENTION`, the same way the alert thresholds are filled. Grafana still starts when Loki is down; it logs the failed writes.
- The Grafana StatefulSet comes from `config/stateful/grafana.yaml`, which `apply` copies into the `-local` overlay (filling `PLACEHOLDER_ADMIN_DOMAIN`); `config/kustomization.yaml` doesn't include it. The overlays list `grafana.yaml` as a resource but carry no copy of it.
- Grafana's initial admin password is `secret/grafana.admin.password`, generated by `configure` (and by `apply` if missing) and passed as `GF_SECURITY_ADMIN_PASSWORD`. Grafana reads it only when it creates the admin user, so it sets the password on a fresh datacenter and does not change one already stored in Grafana's database; to reset an existing one use `grafana cli admin reset-admin-password` in the pod.
- Grafana, the image renderer, Loki, Prometheus and Alloy run with the same pod hardening as the Arcus services (read-only root filesystem, no capabilities, seccomp, `runAsNonRoot`), each as its image's own uid (472, 65532, 10001, 65534, 473) so the data on existing volumes stays readable; the exporters and the hub-keystore CronJob run as 65534 with seccomp too. Grafana, the renderer and Loki get an `emptyDir` at `/tmp` (Loki's compactor builds its retention markers there; without it nothing is deleted). Alloy's `--storage.path` (its read positions in each pod's log) is `/var/lib/arcus/alloy` on the node, which a `data-owner` init container hands to 473 (root with only `CAP_CHOWN`, since fsGroup doesn't apply to hostPath), so a replaced Alloy pod carries on where the last one stopped instead of re-sending every log, which Loki refuses as `too_far_behind`. alpine/k8s has no openssl, so the CronJob converts the key in an `alpine/openssl` init container into a memory-backed `emptyDir` instead of installing packages at run time. The `default` ServiceAccount mounts no token; only Prometheus (its own `prometheus` account, for `kubernetes_sd_configs` and the kubelet scrape), kube-state-metrics, Alloy and the CronJob have one. Everything `apply` deploys has a memory limit. Prometheus and the renderer are `ClusterIP` services, reachable from inside the cluster only. The modelmanager schema Jobs, which change the Cassandra schema (modelmanager-platform also holds the AES keys), have the services' hardening and run as the services' uid, 1000, not the image's own (`arcus`, 999), with the same memory-backed `emptyDir` at `/tmp`; modelmanager reads its install directory and logs to stdout, so the JVM's temporary files are its only writes.

## Per-Node Configuration (`.config/`)

Each node stores its local configuration in `.config/` (git-ignored). These files are read by `load()` at startup and written by `./arcuscmd.sh configure`.

| File | Required | Description |
|---|---|---|
| `domain.name` | Yes | Main Arcus domain (e.g. `arcus.example.com`) |
| `admin.email` | Yes | Let's Encrypt admin email |
| `cert-issuer` | Yes | `staging` or `production` |
| `overlay-name` | Optional | Kustomize overlay under `overlays/` to use (default `local-production`; e.g. `local-production-cluster`); `configure` doesn't write it |
| `metallb` | On k3s | `yes` or `no` — MetalLB gives Traefik and hub-bridge their addresses; required on k3s (`setup` writes `yes`), `no` only where the cluster's provider does that. Without the file, a set `subnet` counts as `yes` |
| `subnet` | If MetalLB | MetalLB IP range (e.g. `192.168.1.200-192.168.1.207`) |
| `proxy-real-ip` | Optional | Upstream proxy IP/subnet for PROXY protocol (e.g. `192.168.1.1/32`) |
| `cassandra-host` | Yes | Cassandra contact points, comma-separated (e.g. `10.0.0.10,10.0.0.11`) |
| `zookeeper-host` | Yes | ZooKeeper connect string, every ensemble member comma-separated (e.g. `10.0.0.30:2181,10.0.0.31:2181,10.0.0.32:2181`); with one member listed, the services lose their sessions whenever it is away |
| `kafka-host` | Yes | Kafka bootstrap server `host:port` (e.g. `10.0.0.20:9092`) |
| `cassandra-dc` | Optional | Local datacenter of a multi-datacenter Cassandra cluster (e.g. `DC1`). `apply` writes it into the `-local` `cluster-config-tunable.yaml` by replacing values already there: `CASSANDRA_LOCAL_DATACENTER`'s, and `CASSANDRA_LOADBALANCINGPOLICY: roundrobin` becomes `roundrobindc`. It never adds a missing key, so a tunable from before a key existed needs it added by hand; without `CASSANDRA_LOCAL_DATACENTER`, the policy switches while the local datacenter stays at the driver's default |
| `cassandra-history-dc` | With `cassandra-dc` | Datacenter for the history keyspace (default: `cassandra-dc`); replaces the value of `CASSANDRA_HISTORY_LOCAL_DATACENTER` in the cluster tunable, which must already have the key |
| `kafka-client-rack` | Optional | Kafka client rack (e.g. `dc1`); `configure` asks for it only with `cassandra-dc`, defaulting to that name in lower case. Replaces the value of `KAFKA_CLIENT_RACK` in the cluster tunable, which must already have the key |
| `admin-domain` | Optional | Grafana admin domain (e.g. `admin.arcus-dc1.example.com`) |
| `peer-admin-domains` | Optional | Admin domains of the other datacenters, comma-separated (e.g. `admin.arcus-dc2.example.com`); this node alerts when their Grafana or public services stop answering |
| `cert-solver` | Optional | `http` (default) or `dns` — use DNS-01 challenges via Route 53 |
| `route53-hosted-zone-id` | If DNS solver | Route 53 hosted zone ID |
| `route53-region` | If DNS solver | AWS region for Route 53 (e.g. `us-east-1`) |
| `route53-set-identifier` | Optional | Route 53 set identifier for weighted record (used by `drain`/`resume`) |
| `discord-webhook` | Optional | Discord webhook URL for notifications on state-changing commands |
| `discord-silent` | Optional | If present, suppresses Discord notifications (`notify-off`/`notify-on`) |
| `alert-discord-webhook` | Optional | Discord webhook Grafana sends every alert to; with this or the Pushover keys, `apply` provisions the contact points and notification policy |
| `alert-pushover-user-key` | Optional | Pushover user key Grafana sends critical alerts to (and the rest quietly when there is no Discord webhook) |
| `alert-pushover-api-token` | With the user key | Pushover application API token |
| `expected-hubs` | Optional | Most hubs that may be connected before Unexpected Hub Connections fires (default `4`) |
| `loki-retention-days` | Optional | Days Loki keeps logs (default `7`); alert state history keeps 30 regardless |
| `lockdown` | Written by `security lockdown` | `yes` while this datacenter refuses risky client operations; removed by `security unlock` |
| `image-version/<service>` | Written by `deploy --version` | Image tag a service was moved to ahead of `config/kustomization.yaml`; removed by `apply` once the configured tag catches up |

Run `./arcuscmd.sh configure` to set these interactively, or write the files directly.

## Cassandra / Kafka / Zookeeper

Cassandra, Kafka and Zookeeper always run outside the cluster (production uses a dedicated 3-datacenter Cassandra cluster); this repo has no in-cluster copies. `.config/cassandra-host`, `.config/kafka-host` and `.config/zookeeper-host` are required: `configure` asks for them, and `apply` stops if one is missing. `apply` writes them into the generated `cluster-config.yaml` in place of the `PLACEHOLDER_*` hosts in `config/configmaps/cluster-config.yaml`; both overlays apply that file. A node's `-local` `cluster-config-tunable.yaml` is applied after it, so any host keys left in that file override `.config/`. `apply` also writes every host to the `prometheus-targets` ConfigMap, and the blackbox exporter checks each one accepts TCP connections (ports default to 9042, 9092 and 2181). One host down is a warning (Datastore Unreachable); it pages after an hour (Datastore Still Unreachable), or straight away when half or more of a datastore's hosts are down (Datastore Quorum Lost). List every member of the ZooKeeper ensemble in `zookeeper-host`: a session is global, so a client with the whole ensemble in its connect string fails over to another member in under a second, while one with a single member listed loses its session (and every Arcus service exits on that, the ZooKeeper Session Expired alert) whenever that member is away for longer than the session timeout. With `.config/peer-admin-domains` set, it also writes the other datacenters' Grafana health endpoints (`https://<admin domain>/api/health`) there, and their public hostnames (`<domain>`, `client.`, `static.`) checked at each peer's own address through the blackbox exporter's `hostname` parameter, so each datacenter alerts when another one, or its monitoring, stops answering (the Peer Datacenter Unreachable alert) wherever the weighted public record points. This cluster's own public URLs are probed through public DNS as well (Public Endpoint Unreachable).

## External Service Dependencies

Arcus requires accounts with:
- **SmartyStreets** — address verification (required for account creation)
- **Twilio** — voice call notifications
- **Mailgun** — email notifications (optional, disabled by default)
- **APNS / GCM** — push notifications (optional, disabled by default)

## Backups

```bash
./arcuscmd.sh backupconfig   # Creates a timestamped tarball of .config, secrets, and local overlays
```

Cassandra is the only stateful component that needs backup. It runs outside the cluster, so back it up where it runs; this repo doesn't manage it.

## CI

GitHub Actions runs on push and PRs to master:
- **shellcheck** — lints `arcuscmd.sh` and `script/*.sh` with a pinned shellcheck (0.11.0) at the default `style` severity; run `shellcheck -x arcuscmd.sh script/*.sh` locally
- **cli** — smoke tests: `help` works without kubectl, kubectl-dependent commands fail early without it, the root guard, and unknown subcommands exit non-zero
- **manifests** — `./arcuscmd.sh validate`: YAML syntax for `config/` and `overlays/`, `config/` kustomize build, that the two Traefik configs set `failurePolicy: retry`, agree apart from `proxyProtocol`, define the middlewares their entry points use (a file provider one only as `headers` with a positive `stsSeconds`) and redirect only with `allowACMEByPass`, kubeconform schemas for the Kubernetes version in `K3S_VERSION`, that every Job in `config/` is a labelled schema job and modelmanager is at the services' release, that every key of the `shared` Secret a manifest requires is one `configure` creates, and the monitoring configs checked by their own programs in Docker (promtool, blackbox `--config.check`, `envoy --mode validate` for the egress proxy, Loki `-verify-config`, `alloy validate`, and a Grafana started against the provisioning files that must load every alert rule and the generated contact points). The overlays aren't built, since they need files `apply` generates.

## Hardware Requirements

- 12 GB RAM minimum
- 20 GB disk minimum
- Public IP with ports 80/443 reachable for Let's Encrypt and mobile app support
