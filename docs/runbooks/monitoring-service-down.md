# Monitoring Service Down

Severity **warning** · group Service Health · fires when Prometheus has not been able to scrape one of the monitoring components for 5 minutes. Also fires on no data.
Rule `monitoring-service-down` in [`config/grafana/alerting.yaml`](../../config/grafana/alerting.yaml).

## What it means

Prometheus, Grafana, Loki, Alloy, kube-state-metrics, node-exporter, the
kubelet's cAdvisor endpoint or cert-manager is not answering. Users are not
affected, but the alerts that read from it are blind:

If the notification is named **DatasourceError** with `rulename = Monitoring
Service Down`, Prometheus itself is the one not answering: this rule reads
its scrape targets from Prometheus and is the only rule that turns an
evaluation error into an alert (the others keep their last state). Treat it
as Prometheus down and start with its pod.

| Down | Blind |
|---|---|
| grafana | everything; the other datacenters notice through Peer Datacenter Unreachable |
| prometheus | everything except the Loki rules (Grafana evaluates them) |
| loki, alloy | ZooKeeper Session Expired (critical), Hub Firmware Upgrade Stuck, Egress To Unlisted Host, Log Flood, Alloy Inotify Errors, Log Ingestion Stopped |
| kube-state-metrics | Pod Crash Looping, OOM, Image Pull, Workload Unavailable, Pending, Rollout Stuck, Job Failed, Node Not Ready, Node Under Pressure, Keystore Renewal Stale |
| node-exporter | the disk, memory, CPU and swap alerts |
| cert-manager | the two certificate alerts |

## Confirm

```bash
kubectl get pods -l app=<job>             # kube-state-metrics, node-exporter, loki, alloy, grafana, prometheus
kubectl describe pod <pod>
kubectl logs <pod> --tail=50
```

For `kubelet-cadvisor`, Prometheus scrapes each kubelet directly on port 10250
with its own token. The error it got:

```bash
kubectl get --raw '/api/v1/namespaces/default/services/prometheus-service:9080/proxy/api/v1/targets?scrapePool=kubelet-cadvisor' \
  | grep -o '"lastError":"[^"]*"'
```

`kubectl get --raw /api/v1/nodes/<node>/proxy/metrics/cadvisor | head` checks
the kubelet itself, with your own (admin) credentials.

For `cert-manager`: `kubectl get pods -n cert-manager`.

## Fix

- Pod crash looping or OOM killed: the generic [Pod Crash Looping](pod-crash-looping.md)
  steps; the monitoring pods have limits in `config/stateful/` and
  `config/monitoring/` too.
- A StatefulSet pod stuck (prometheus-0, loki-0, grafana-0): `kubectl delete pod <pod>`.
  Their volumes keep the data. A full volume needs its retention lowered:
  the `--storage.tsdb.retention.*` arguments in `config/stateful/prometheus.yaml`
  for Prometheus, `.config/loki-retention-days` for Loki.
- Grafana crash looping after an `apply`: provisioning was rejected (a bad
  alert rule, template or contact point). `kubectl logs grafana-0 --previous`
  names it; fix `config/grafana/alerting.yaml` or `.config/alert-*`,
  `./arcuscmd.sh validate`, `./arcuscmd.sh apply`, and delete the pod if the
  rollout is stuck on the broken one.
- cert-manager: `./arcuscmd.sh install cert-manager` reinstalls the pinned version.
- kubelet-cadvisor, by the error:
  - `server returned HTTP status 403 Forbidden`: the kubelet refused the
    `prometheus` account. `kubectl auth can-i get nodes --subresource=metrics --as=system:serviceaccount:default:prometheus`
    says no when its ClusterRole lacks `nodes/metrics`; `./arcuscmd.sh apply`
    puts back `config/clusterrole.yaml`. Don't grant `nodes/proxy` instead: a GET
    on it reaches the kubelet's exec endpoint.
  - `server returned HTTP status 401 Unauthorized`: the kubelet rejected the
    token. It checks tokens with the API server, and its errors show in
    `journalctl -u k3s` on the node. A `prometheus` ServiceAccount recreated
    since the pod started invalidates the pod's token;
    `kubectl delete pod prometheus-0` gets it a new one.
  - `x509: certificate signed by unknown authority`, or a certificate not valid for the node's IP:
    the kubelet's serving certificate no longer chains to the cluster CA in the
    pod's `ca.crt` (the `kube-root-ca.crt` ConfigMap), or doesn't name the
    node's InternalIP. Compare
    `openssl s_client -connect <node IP>:10250 </dev/null 2>/dev/null | openssl x509 -noout -issuer -ext subjectAltName`
    with `kubectl get configmap kube-root-ca.crt -o jsonpath='{.data.ca\.crt}' | openssl x509 -noout -subject`.
  - `context deadline exceeded` or `connection refused` on `<node IP>:10250`:
    the node's firewall drops (the scrape times out) or rejects pods'
    connections to the kubelet port, or (refused) the kubelet is down. The
    blackbox exporter tests the same path from the pod network:
    `kubectl get --raw '/api/v1/namespaces/default/services/blackbox-exporter:9115/proxy/probe?module=tcp_connect&target=<node IP>:10250' | grep '^probe_success'`.
  - Otherwise the kubelet itself: `systemctl status k3s` on the node.

## Related alerts

- [Service Down](service-down.md) — the critical twin for the Arcus services.
- [Prometheus Storage Errors](prometheus-storage-errors.md), [Log Ingestion Stopped](log-ingestion-stopped.md).
