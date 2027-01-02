# arcus-k8s

[![CI](https://github.com/wl-net/arcus-k8s/actions/workflows/ci.yml/badge.svg)](https://github.com/wl-net/arcus-k8s/actions/workflows/ci.yml)

Kubernetes deployment infrastructure for [Arcus Smart Home](https://github.com/arcus-smart-home). Provides shell scripts and Kustomize manifests to deploy Arcus on local (k3s) or cloud Kubernetes clusters.

# Quickstart

```bash
# Local deployment (k3s)
./arcuscmd.sh setup              # Interactive first-time setup (configures, installs k3s and infrastructure, deploys)

# Or step by step / cloud deployment
./arcuscmd.sh configure          # Configure domain, secrets, external services, and MetalLB
./arcuscmd.sh k3s                # Install k3s (skip if the cluster already runs k3s)
./arcuscmd.sh install            # Install infrastructure (MetalLB if enabled, traefik, cert-manager)
./arcuscmd.sh apply              # Provision the database schemas, then deploy Arcus to the cluster

# Day-to-day
./arcuscmd.sh update             # Pull latest changes and see what changed
./arcuscmd.sh apply              # Deploy updated configuration
./arcuscmd.sh deploy             # Rolling restart of services
./arcuscmd.sh status             # Show services, builds, certs, and infrastructure versions
./arcuscmd.sh help               # List all commands
```

`install` reads `.config/`, so `configure` comes first. `apply` stops before changing anything if `install` hasn't put cert-manager, and MetalLB when it's enabled, in the cluster, or if Traefik's CRDs (which k3s installs with its Traefik) are missing.

# Prerequisites

You either need access to a Kubernetes environment, or suitable bare metal to run one on. You should have 12GB or more of RAM, and at least 20GB of disk space. In order to obtain browser-trusted certificates, you will need to have Arcus publicly accessible, on a well known port (80/443). Using self-signed certificates is not recommended, and will not be supported by the iOS or Android applications (outside of modifying the trust store yourself).

Arcus needs a Cassandra cluster, Kafka and ZooKeeper running outside Kubernetes. `./arcuscmd.sh configure` asks for their addresses.

The host that runs `arcuscmd.sh` needs `curl`, `git`, `openssl`, `sudo`, `flock` (util-linux) and `python3` with PyYAML (`python3-yaml` on Debian and Ubuntu; `apply` runs `python3 -I`, which doesn't see a `pip install --user` copy); `setup` checks for them. `apply` uses PyYAML to find the generated ConfigMaps and Secrets it may delete, and `validate` to check the manifests.

Notifications use Twilio for voice calls and Mailgun for email. `./arcuscmd.sh configure` asks for the Twilio and Mailgun credentials and leaves an empty placeholder in `secret/` for any you skip, so `apply` still starts every service; run `configure` again later to fill them in. Email is disabled until `NOTIFICATIONSERVICE_SENDER_EMAIL` is `mailgun` in `overlays/<overlay>-local/arcus-config-tunable.yaml`. APNS and GCM support is disabled by default and must be configured if desired; APNS also needs its certificate in `secret/apns.pfx`. Typically this also requires that you distribute and side-load the app onto your device.

# Keeping Up to Date

Only the latest version of this project is supported. To stay current:

1. **Pull changes:** `./arcuscmd.sh update`
2. **Upgrade infrastructure** (MetalLB when enabled, traefik, cert-manager): `./arcuscmd.sh install`
3. **Apply configuration:** `./arcuscmd.sh apply`
4. **Restart services** to pick up new images: `./arcuscmd.sh deploy`

It is recommended to do this at least weekly. Running `install` and `apply` together ensures infrastructure components and Arcus configuration stay in sync.

# Run locally (k3s) - Recommended

[k3s by rancher](https://k3s.io/) is the recommended means of installing Kubernetes, as it's lightweight and bundles Traefik, which serves Arcus' web traffic.

Simply execute:

`./arcuscmd.sh setup`

and choose "local". It asks its questions first, then installs k3s, MetalLB, Traefik and cert-manager, and deploys Arcus. If it stops after installing k3s, fix the cause and finish with `./arcuscmd.sh install` and then `./arcuscmd.sh apply`; running `setup` again would run the k3s installer again.

## Configuring networking

In order to access the Arcus UI and connect a hub, you will need to configure your network. You have some options when it comes to this. If you are operating in a home environment (e.g. you have NAT and you're behind a gateway), then you have Arcus run a "LoadBalancer" on your local network. For this configuration, you will need to exclude a region of your network from DHCP. For example, if you are using the 192.168.1.1/24 subnet, then you should configure DHCP to assign addresses between 192.168.1.2-192.168.1.150, and use 192.168.1.151-192.168.1.155 for Arcus.

The k3s that `./arcuscmd.sh k3s` installs has no load balancer of its own: its servicelb is disabled, since it would hide every client's address from Traefik. On k3s, Arcus therefore needs MetalLB, and `setup` turns it on. Answer no to MetalLB in `./arcuscmd.sh configure` only on a cluster whose provider gives LoadBalancer Services their addresses.

Once you have configured this, and Arcus is running you should check to see which IP addresses in that space are actually being used. You can either do this via kubectl, or with the `info` utility in arcuscmd.

```
$ ./arcuscmd.sh info
DNS -> IP/Port Mappings: 
If these IP addresses are private, you are responsible for setting up port forwarding

dev.arcus.wl-net.net:80           -> 172.16.6.4:80
dev.arcus.wl-net.net:443          -> 172.16.6.4:443
client.dev.arcus.wl-net.net:443   -> 172.16.6.4:443
static.dev.arcus.wl-net.net:443   -> 172.16.6.4:443
api.dev.arcus.wl-net.net:443      -> 172.16.6.4:443
admin.dev.arcus.wl-net.net:443    -> 172.16.6.4:443
hub.dev.arcus.wl-net.net:8082     -> 172.16.6.2:8082
```

Alternatively, ask kubectl. Only two Services have an address outside the cluster, both LoadBalancers: hub-bridge's, which hubs connect to directly, and Traefik's, which serves everything else. The rest are ClusterIP, reachable from inside the cluster only.

```
$ kubectl get service hub-bridge-service
NAME                 TYPE           CLUSTER-IP     EXTERNAL-IP   PORT(S)          AGE
hub-bridge-service   LoadBalancer   10.43.241.17   172.16.6.2    8082:31804/TCP   27h
```

This shows that 172.16.6.2 is the IP address of our hub-bridge service (listening on port 8082).

```
$ kubectl get service -n kube-system traefik
NAME      TYPE           CLUSTER-IP      EXTERNAL-IP   PORT(S)                      AGE
traefik   LoadBalancer   10.43.54.181    172.16.6.4    80:30359/TCP,443:31988/TCP   27h
```

This shows that 172.16.6.4 is the shared IP for the Arcus web ingress (ui-server, client-bridge, static, etc.) via Traefik. 

It's beyond the scope of this document to describe how to configure your network, but at a high level your router needs to forward ports 80 and 443 to Traefik's address and 8082 to hub-bridge's (port forwarding). Don't source-NAT (masquerade) that inbound traffic: Traefik passes each client's address on to the services, which log it, and a router that rewrites the source makes every client look like the router. Replies have to go back through the same router, so it should be the Arcus node's default gateway. Client addresses survive on 80 and 443 only: hub-bridge's Service uses `externalTrafficPolicy: Cluster`, so inside the cluster a hub's address is rewritten to a node's whatever the router does.

Without source NAT, a device on the same network as the MetalLB addresses (as in the DHCP example above) can't reach Arcus through the router's public address. A phone at home that looks up `client.<domain>`, or a hub that looks up `hub.<domain>`, gets the public address, and the router forwards the connection to the MetalLB address; the node, on the same link as the device, answers directly from that address, and the device, which expects the answer from the public address, drops it. There are two ways round this:

- Local DNS overrides on your network that point the Arcus names (`<domain>`, `client.`, `static.`, `api.`, `admin.` and `hub.<domain>`) at the MetalLB addresses. This is the better one: devices at home connect straight to Arcus, and Traefik sees their own addresses too.
- A masquerade on the router limited to translated traffic from your network, for example `iptables -t nat -I POSTROUTING -s <LAN subnet> -d <MetalLB addresses> -m conntrack --ctstate DNAT -j MASQUERADE`. Clients on the Internet keep their addresses; devices at home appear as the router.

If a proxy in front of Arcus opens its own connections to Traefik instead of forwarding packets (HAProxy, for example), run it in TCP mode with TLS passed through, and have it send PROXY protocol on 80 and 443 only: hub-bridge on 8082 isn't behind Traefik and must get its connections without a PROXY header. Write the proxy's address, a single address or CIDR, to `.config/proxy-real-ip` (e.g. `192.168.1.1/32`) and run `./arcuscmd.sh install traefik` before the proxy starts sending PROXY headers, since an entry point without proxyProtocol breaks the connections that carry one. Traefik then takes the client's address from the PROXY header on connections from that address; without it, every request seems to come from the proxy.

Forward port 80 as well as 443. Traefik answers plain HTTP with a redirect to HTTPS, except for Let's Encrypt's HTTP-01 challenge (`/.well-known/acme-challenge/`), which it still serves on port 80. HTTPS responses carry a `Strict-Transport-Security` header, so a browser that has visited over a trusted certificate goes straight to HTTPS for a year afterwards.

For cloud hosting, arcuscmd still needs k3s with its bundled Traefik: `install` configures Traefik through a k3s HelmChartConfig, and the Ingress and the Let's Encrypt HTTP-01 solver use the `traefik` IngressClass. A managed Kubernetes service that isn't k3s won't work. Answer no to MetalLB only when the provider gives that k3s cluster's LoadBalancer Services their addresses (see above), and open ports 80, 443 and 8082 to them in the provider's firewall.

## Using a production certificate

Once your network is setup, and you are able to access Arcus (and get a certificate warning from the untrusted LetsEncrypt Staging CA), then it's time to setup a production certificate:

Run `./arcuscmd.sh useprodcert`

It writes `production` to `.config/cert-issuer`, which later `apply` runs follow, and switches the `-local` overlay's copy of `ui-service-ingress.yaml` to the production issuer and applies it; `config/service/ui-service-ingress.yaml` stays as it is. Wait a few minutes: you should no longer see a certificate warning when navigating to the site.

You can view cert-manager logs if you don't get a certificate:

`./arcuscmd.sh certlogs -f`

## DNS-01 certificates via Route 53

By default, cert-manager uses HTTP-01 challenges to verify domain ownership — it serves a token on port 80. This works for most setups, but DNS-01 challenges are required when:

- You need **wildcard certificates** (e.g. `*.arcus.example.com`)
- Your cluster is **not publicly accessible on port 80** (e.g. behind a firewall or NAT without port forwarding)

DNS-01 proves domain ownership by creating a TXT record in Route 53 instead of serving an HTTP response.

### AWS prerequisites

1. A **Route 53 hosted zone** for your domain
2. An **IAM user** (or role) with the following permissions on your hosted zone:
   - `route53:GetChange`
   - `route53:ChangeResourceRecordSets`
   - `route53:ListResourceRecordSets`

### Setup

Run `./arcuscmd.sh configure` and select `dns` when prompted for the certificate solver. You will be asked for:

- **Route 53 hosted zone ID** — stored in `.config/route53-hosted-zone-id`
- **AWS region** (e.g. `us-east-1`) — stored in `.config/route53-region`
- **AWS access key ID** — stored in `secret/route53-access-key-id`
- **AWS secret access key** — stored in `secret/route53-secret-access-key`

Then run `./arcuscmd.sh apply` to deploy the updated cert-manager configuration. The staging and production ClusterIssuers will use Route 53 for domain validation instead of HTTP-01.

You can verify your configuration at any time with `./arcuscmd.sh verifyconfig`.

## Multi-cluster traffic management

If you run multiple Arcus clusters behind Route 53 weighted records, you can use the `drain` and `resume` commands to shift traffic away from a cluster for maintenance.

### Prerequisites

- DNS-01 solver configured (see above)
- The `aws` CLI installed on the node
- A **Route 53 weighted record** pointing to this cluster
- The **set identifier** for this cluster's record, configured via `./arcuscmd.sh configure` or by writing it to `.config/route53-set-identifier`

### Usage

```bash
./arcuscmd.sh drain    # Set this cluster's Route 53 weight to 0 (stop receiving traffic)
./arcuscmd.sh resume   # Restore the previous weight (resume traffic)
```

`drain` saves the current weight to `.cache/route53-saved-weight` before setting it to 0. `resume` reads the saved weight and restores it, then removes the saved file.

`drain` changes nothing unless another datacenter's record for the same name has a weight above 0. With every record in a weighted group at 0, Route 53 answers with all of them, so draining the last datacenter would send traffic to the ones already drained; run `resume` on one of them first. When this stops `reboot-node`, it asks whether to reboot without draining.

### Typical maintenance workflow

1. `./arcuscmd.sh drain` — stop traffic to this cluster
2. Wait for in-flight requests to complete
3. Perform maintenance (upgrades, restarts, etc.)
4. `./arcuscmd.sh resume` — restore traffic

## Alerting

Grafana evaluates the rules in `config/grafana/alerting.yaml`; `apply` provisions them with this node's thresholds from `.config/`. Each rule has a severity: `critical` means users or hubs are affected now, or will be without action today; `warning` needs attention in working hours; `info` is for the record.

Where notifications go is also provisioned by `apply`, from `.config/alert-discord-webhook` and `.config/alert-pushover-user-key` + `alert-pushover-api-token` (`configure` asks for them). Every alert goes to Discord, critical ones to Pushover as well; with only Pushover configured the rest arrive there quietly. With neither set, `apply` provisions no policy and whatever is set up by hand in Grafana stays in charge.

Grafana's admin password is `secret/grafana.admin.password`, generated by `configure`; Grafana reads it only on first start, so changing the file does not change an existing installation's password.

Grafana is on `admin.<domain>`, and on `.config/admin-domain` if that is another name. List the networks you use it from in `.config/admin-allowed-sources` (`configure` asks): their public addresses or CIDR ranges, IPv4 and IPv6, comma-separated. A site's public address lets in everything behind it, this cluster's own pods included, since they reach the admin name through it too. Traefik answers every other address 403, judging by the connection (after PROXY protocol from `proxy-real-ip`, as `./arcuscmd.sh install traefik` set it up), not by headers a client could write. Only `GET /api/health` over HTTPS stays open, for the datacenters' checks of each other. Until the file lists an address anyone can reach the login page, and `./arcuscmd.sh verifyconfig` says so; it also warns about entries that let in more than they seem to. To see the address Traefik gets from a network, open `https://static.<domain>/` from it and read the last field of `kubectl logs -l app=static-server --since=5m`.

To keep scanners that find the admin name (it is in DNS and the certificate logs) from finding Grafana as well, write a path to `.config/admin-path`, such as `/mons` or something less guessable, and run `./arcuscmd.sh apply`. Grafana then answers at `https://admin.<domain>/mons/`, and everything else on the admin domains answers 404 except `GET /api/health`. It doesn't replace the allowlist.

`./arcuscmd.sh status` lists alert rules created by hand in Grafana, which `alerting.yaml` doesn't manage, and `./arcuscmd.sh validate` starts a Grafana against the provisioning files (it needs Docker) so a broken rule or template is caught before `apply` takes Grafana down with it.

Every rule has a runbook in [`docs/runbooks/`](docs/runbooks/README.md) (what it means, how to confirm it, how to fix it), linked from the notification and from the rule in Grafana, and a panel on the Arcus Overview or Arcus Cluster dashboard that the notification links to and screenshots. Arcus Overview compares every service; clicking a service in its Service Up/Down, JVM, thread-pool, DAO or log panels opens Arcus Service, the drill-down for that one service (running version, availability, platform messages, Cassandra, JVM, thread pools, logs). Arcus Requests lists every HTTP request that came through Traefik (status, host, path, time taken, client address), filtered by any of them, with the most requested paths and busiest addresses. Overview's Running Versions tile shows which image tags are live and how many services are on each. The Alerts panel at the top of Arcus Overview shows what is firing now, and Grafana keeps 30 days of alert state history in Loki (Alerting → History, or `{from="state-history"}` in Explore). `validate` checks that every rule has a runbook and a panel that exist, and every runbook a rule.

## Setting up the Hub Trust Store

Unfortunately, the hub-bridge doesn't work out of the box because it expects a Java Key Store, something we can't provide with cert-manager. Arcusplatform now supports PKCS#8 keys as well (via netty's internal support for PKCS#8), but the private key that cert-manager generates is in PKCS#1 format. As a result, you'll have to manually convert the private key to PKCS#8.

This can be accomplished by running `./arcuscmd.sh updatehubkeystore` once you have production certificates (see above).

## Backups

`./arcuscmd.sh backupconfig` saves `.config/`, `secret/` and the generated overlays to a timestamped tarball.

The only critical persistent system is Cassandra. It runs outside Kubernetes, so back it up where it runs; this repository doesn't manage it.

## Troubleshooting

### View pod log

`./arcuscmd.sh logs hub-bridge`

`./arcuscmd.sh logs platform-services`

## Adjusting configuration

The first time you setup Arcus, new secrets will be stored in the secrets directory. Once you have completed `./arcuscmd.sh setup`, feel free to adjust any of these secrets to your needs, and further uses of the setup tools in `./arcuscmd.sh` will not cause you to lose your secrets.

`./arcuscmd.sh verifyconfig` lists every secret that is missing, which keeps the services that read it from starting, and every one that still holds a placeholder. It also names any of the retired SmartyStreets keys that still holds a credential: 2026.11.2 and later don't read them, so replace each with the placeholder it gives and run `apply`, but keep the files, which older versions require.

### Node configuration

Each node stores its local configuration in `.config/` (git-ignored). The easiest way to set these is:

`./arcuscmd.sh configure`

You can also write the files directly:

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
| `admin-allowed-sources` | Optional | Addresses and CIDR ranges, comma-separated, that may reach Grafana (e.g. `203.0.113.7,2001:db8:1:2::/64`); every other address gets 403, except on `GET /api/health` over HTTPS. While it lists no address anyone can |
| `admin-path` | Optional | Path Grafana is served under on the admin domains (e.g. `/mons`); everything else there answers 404, except `GET /api/health` |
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

This node's own Arcus settings go in `overlays/<overlay>-local/arcus-config-tunable.yaml` and `cluster-config-tunable.yaml`, which start as copies of the committed overlay's and which `apply` keeps. Everything else `apply` deploys from `overlays/<overlay>-local/` it writes again on every run (from the committed overlay, `config/`, `.config/` and, for the lockdown patch, the live bridges), so edits there are lost. The only change `apply` makes to them is in the cluster tunable: with `.config/cassandra-dc`, `cassandra-history-dc` or `kafka-client-rack` set, it replaces the values of the keys they belong to (see the table above), and it adds none that is missing.

### Cluster membership

Each Arcus service claims a cluster id when it starts, and the id decides which places it works on. `config/configmaps/cluster-config.yaml` keeps the claims in ZooKeeper for every node: `CLUSTER_SERVICE_DAO: zookeeper`, `CLUSTER_ZK_HOST` from `.config/zookeeper-host`, and `CLUSTER_ZK_TIMEOUT`. A node's cluster tunable overrides them. Nodes set up before the committed template stopped setting `CLUSTER_SERVICE_DAO: cassandra` still have it in theirs, so their services claim ids in Cassandra, where the other datacenters' copies don't look, and two copies of a service can work on the same places at once. `verifyconfig` and `apply` warn about every `CLUSTER_SERVICE_DAO` and `CLUSTER_ZK_*` key in the tunable, or print a note for one that only repeats what the services get without it. A key with no value, `null` or `~` doesn't fall back to `config/`: the tunable is a patch, and it deletes the key from `cluster-config`, so the services use their built-in default.

Changing where the claims go (the backend, the ensemble or `cluster_zk_pathPrefix`) needs every service stopped first. `cluster-config` isn't a generated ConfigMap, so `apply` doesn't restart anything when it changes, and the restarts that pick it up later start each new pod before the old one has gone: `deploy` (`maxSurge: 1`, `maxUnavailable: 0`), `killallpods` and, on a cluster of several nodes, `kubectl drain` all do (`./arcuscmd.sh drain` only moves traffic away, and restarts nothing). A pod on the old setting and one on the new don't see each other's claims. So:

1. Delete the keys from `overlays/<overlay>-local/cluster-config-tunable.yaml`, or change them.
2. Stop every Arcus service on this node, and wait until none of its pods is left:

   ```
   kubectl scale deployment --replicas=0 api-bridge client-bridge driver-services history-service hub-bridge ivr-callback-server notification-services platform-services rule-service scheduler-service subsystem-service
   kubectl get pods -l 'app in (api-bridge,client-bridge,driver-services,history-service,hub-bridge,ivr-callback-server,notification-services,platform-services,rule-service,scheduler-service,subsystem-service)'
   ```

3. Run `./arcuscmd.sh apply`. It brings each service back at the replica count in `config/deployments/`, with the new settings.

The node's services are down from step 2 until they have started again.

## Starting over

To completely remove k3s and all cluster data:

```
/usr/local/bin/k3s-uninstall.sh
```

This script is installed by k3s and removes the k3s installation, all pods, volumes, and configuration. Your local `.config/` and `secret/` directories are not affected.
