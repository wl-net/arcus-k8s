# Public Endpoint Unreachable

Severity **critical** · group Service Health · fires when one of this cluster's public URLs has failed its check for 5 minutes.
Rule `public-endpoint-unreachable` in [`config/grafana/alerting.yaml`](../../config/grafana/alerting.yaml).

## What it means

The blackbox exporter resolves the public name through public DNS and
connects to it over HTTPS the way the app or a browser would. It checks
`https://<domain>/`, `https://client.<domain>/`, `https://static.<domain>/`
and the admin domain's `/api/health`, not the hubs' port 8082 ([Hub TLS
Failing](hub-tls-failing.md) covers that). The probe runs inside the cluster,
so it reaches the public address from this datacenter's own network rather
than from the internet; `dig` and `curl` from outside the LAN (below) show
what users see. It failed: the name does not resolve
to a working address, the port is closed, TLS fails (expired or wrong
certificate), or the answer is not a 2xx/3xx. The in-cluster services may
be fine; the path to them is not.

A drained cluster passes this check, because the name then points at the
other datacenter. So when this fires, users on this datacenter's record are
failing right now.

## Confirm

```bash
./arcuscmd.sh check                       # the same checks, from here
./arcuscmd.sh info                        # what the names should resolve to
dig +short <name>                         # from outside the LAN if you can
curl -vk https://<name>/ 2>&1 | grep -E 'Connected|SSL|HTTP/'
curl -sS https://<admin domain>/api/health  # the admin domain: Grafana answers 403 to most addresses
kubectl get ingress; kubectl get svc traefik -n kube-system
kubectl get middleware,ingressroute       # admin-allowlist, admin-health (dc-admin-health)
```

On the admin domain only `GET /api/health` over HTTPS is open to everyone, and that is
what the probe checks. Everything else there answers 403 to an address not in
`.config/admin-allowed-sources`, so a 403 from `curl https://<admin domain>/`
is expected from outside those networks. With `.config/admin-path` set, Grafana is
at `https://<admin domain>/<path>/` and the rest of the domain answers 404,
`/api/health` excepted.

## Fix

By where it stops:

- **DNS**: the Route 53 record (weighted, with `route53-set-identifier`) or
  the public IP changed. Dynamic DNS or the health check in the AWS console.
- **Connection refused / timeout**: port forwarding 80/443 on the router to
  the Traefik LoadBalancer IP (`kubectl get svc -n kube-system traefik`;
  with MetalLB, the pool in `.config/subnet`). If Traefik's Service or pods
  are gone, k3s's chart didn't install: `kubectl get helmchart,job -n kube-system`
  and `kubectl logs -n kube-system job/helm-install-traefik` say why.
  `./arcuscmd.sh install traefik` re-applies the HelmChartConfig (k3s does
  nothing if it is unchanged) and reports the Job's result.
- **TLS**: the certificate. `./arcuscmd.sh status` shows it; a staging
  certificate on a production cluster needs `./arcuscmd.sh useprodcert`;
  an expired one, [Certificate Expiring Soon](cert-expiring-soon.md).
- **HTTP 404 / 502 / 503**: Traefik is up but the Ingress or the service
  behind it is not. `kubectl get ingress`, and [Service Down](service-down.md)
  for ui-server, client-bridge or static. The Arcus Requests dashboard lists
  the requests and what answered each: `traefik` means no route matched.
- **HTTP 403 from the admin domain's `/api/health`**: the `admin-health`
  IngressRoute (`dc-admin-health` for a separate admin domain) is missing, so
  the request fell through to the allowlisted route. `kubectl get ingressroute`,
  then `./arcuscmd.sh apply`.
- **HTTP 404 from the admin domain**: Traefik dropped the admin routes, which it
  does when the `admin-allowlist` Middleware they name is missing or invalid.
  `kubectl get middleware admin-allowlist`, `./arcuscmd.sh httplogs --tail=-1 | grep -i middleware`,
  then `./arcuscmd.sh apply`.

If it cannot be fixed quickly, `./arcuscmd.sh drain` moves users and hubs to
the other datacenter; `./arcuscmd.sh resume` when it is back.

## Related alerts

- [Certificate Expiring Soon](cert-expiring-soon.md), [Service Down](service-down.md).
- [Peer Datacenter Unreachable](peer-datacenter-unreachable.md) — the same check, run by the other datacenters.
