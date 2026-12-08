"""Writes the cluster side of test-prune.sh's fixtures into directory $1:
objects.yaml, the ConfigMaps and Secrets (a List, for kubectl label --local),
and workloads.json, what might use them (kubectl get -o json). build.yaml next
to this file is the build."""
import json
import os
import sys

out = sys.argv[1]
APPLIED = {"kubectl.kubernetes.io/last-applied-configuration": "{}"}
MARK = "arcus.io/generated-by"


def obj(kind, name, ns="default", applied=True, typ=None, owner=False, annotations=None, labels=None, mark="kustomize"):
    meta = {"name": name, "namespace": ns}
    ann = dict(APPLIED) if applied else {}
    ann.update(annotations or {})
    if ann:
        meta["annotations"] = ann
    lab = dict(labels or {})
    if mark is not None:
        lab[MARK] = mark
    if lab:
        meta["labels"] = lab
    if owner:
        meta["ownerReferences"] = [{"apiVersion": "cert-manager.io/v1", "kind": "Certificate",
                                    "name": "x", "uid": "00000000-0000-0000-0000-000000000001"}]
    o = {"apiVersion": "v1", "kind": kind, "metadata": meta}
    if typ:
        o["type"] = typ
    return o


CM, S = "ConfigMap", "Secret"
objects = [
    # current outputs of the build's generators
    obj(CM, "grafana-alerting-bh45248fdt"),
    obj(CM, "grafana-dashboards-mgmcft89cb"),
    obj(CM, "grafana-dashboards-provider-bg26cch57k"),
    obj(CM, "prometheus-config-ggg5c6d7f6"),
    obj(CM, "mon-config-4444444444", ns="monitoring"),
    obj(S, "grafana-notifications-8mcd9c475k", typ="Opaque"),
    # stale, labelled and unused: delete
    obj(CM, "grafana-alerting-27dh5dkht4"),
    obj(CM, "grafana-alerting-f9kd978ktf"),           # only a pod in another namespace names it
    obj(CM, "grafana-dashboards-27dh5dkht4"),
    obj(CM, "grafana-dashboards-provider-27dh5dkht4"),
    obj(CM, "mon-config-27dh5dkht4", ns="monitoring"),
    obj(S, "grafana-notifications-27dh5dkht4", typ="Opaque"),
    # stale but used: keep
    obj(CM, "grafana-alerting-5b6t9244hk"),           # old ReplicaSet
    obj(CM, "grafana-alerting-5t869t6bf8"),           # ControllerRevision
    obj(CM, "grafana-alerting-8m89429mmh"),           # Pod, projected source
    obj(CM, "grafana-alerting-9m8c97h6g7"),           # Job, envFrom
    obj(CM, "grafana-alerting-b4f6tg8bk8"),           # CronJob, env valueFrom
    obj(CM, "prometheus-config-4tg89hk246"),          # Deployment template only
    obj(CM, "prometheus-config-672bg74dmt"),          # StatefulSet
    obj(CM, "prometheus-config-79d2gbh88t"),          # DaemonSet
    obj(CM, "prometheus-config-b5tg7bt2bb"),          # ReplicationController
    obj(CM, "prometheus-config-cbhbhh4kmg", mark=None),  # unlabelled, old ReplicaSet
    obj(S, "grafana-notifications-5b6t9244hk", typ="Opaque"),  # Pod, secret volume
    obj(S, "grafana-notifications-5t869t6bf8", typ="Opaque"),  # Pod, imagePullSecrets
    obj(S, "grafana-notifications-9m8c97h6g7", typ="Opaque"),  # Pod, csi nodePublishSecretRef
    # stale-looking but not ours: keep
    obj(CM, "grafana-alerting-t6kgmb2gh7", owner=True),
    obj(CM, "grafana-alerting-tcbcbgg4f4", applied=False),
    obj(CM, "grafana-alerting-tt65fd2fgf", annotations={"meta.helm.sh/release-name": "grafana"}),
    obj(CM, "grafana-alerting-2bt8hh748b", labels={"app.kubernetes.io/managed-by": "Helm"}),
    obj(CM, "grafana-alerting-k6cc5th528", mark="other"),      # someone else's label value
    obj(CM, "grafana-alerting-m2c4f6h8k9", mark=""),           # the label with no value isn't the label missing
    obj(S, "grafana-notifications-t6kgmb2gh7", typ="kubernetes.io/tls"),
    # unlabelled and unused: kept unless --include-unlabelled
    obj(CM, "grafana-alerting-k24g6fc82h", mark=None),
    obj(CM, "grafana-dashboards-bdfg4kc2mh", mark=None),
    obj(S, "grafana-notifications-bcdfghkm24", typ="Opaque", mark=None),
    # the build's loki-config-h559b22tk2 isn't in the cluster: keep its siblings
    obj(CM, "loki-config-t78m2c89ch"),
    # never candidates
    obj(CM, "grafana-alerting-mdhh468ggc", ns="kube-system"),   # another namespace
    obj(CM, "mon-config-5b6t9244hk"),                           # its generator is in monitoring
    obj(CM, "grafana-notifications-4km942425h"),                # a ConfigMap; the generator makes Secrets
    obj(CM, "grafana-alerting-legacy"),
    obj(CM, "grafana-alerting-0123456789"),                     # 0, 1, 3 aren't in kustomize's alphabet
    obj(CM, "grafana-alerting-bh45248fd"),                      # 9 characters
    obj(CM, "grafana-alerting-bh45248fdtt"),                    # 11 characters
    obj(CM, "grafana-alertingx-27dh5dkht4"),
    obj(CM, "my-app-bcdfghkm24"),
    obj(CM, "legacy-cm-bcdfghkm24"),                            # legacy-cm isn't labelled in the build
    obj(CM, "alloy-config"),
    obj(CM, "kube-root-ca.crt", applied=False, mark=None),
    obj(CM, "arcus-config", mark=None),
    obj(S, "default-token-fhqwb", typ="kubernetes.io/service-account-token", applied=False, mark=None),
    obj(S, "nginx-production-tls", typ="kubernetes.io/tls", applied=False, mark=None),
]


def podspec(volumes=None, env=None, env_from=None, pull=None):
    c = {"name": "c", "image": "x"}
    if env:
        c["env"] = env
    if env_from:
        c["envFrom"] = env_from
    spec = {"containers": [c]}
    if volumes:
        spec["volumes"] = volumes
    if pull:
        spec["imagePullSecrets"] = pull
    return spec


def cmvol(name):
    return [{"name": "v", "configMap": {"name": name}}]


def w(kind, name, ns="default", **body):
    o = {"apiVersion": "v1", "kind": kind, "metadata": {"name": name, "namespace": ns}}
    o.update(body)
    return o


workloads = [
    w("ReplicaSet", "grafana-old", spec={"replicas": 0, "template": {"spec": podspec(cmvol("grafana-alerting-5b6t9244hk"))}}),
    w("ReplicaSet", "grafana-new", spec={"template": {"spec": podspec(cmvol("grafana-alerting-bh45248fdt"))}}),
    w("ReplicaSet", "prometheus-old", spec={"replicas": 0, "template": {"spec": podspec(cmvol("prometheus-config-cbhbhh4kmg"))}}),
    w("ControllerRevision", "grafana-6d4f", revision=3,
      data={"spec": {"template": {"spec": podspec(cmvol("grafana-alerting-5t869t6bf8")), "$patch": "replace"}}}),
    w("Pod", "grafana-0", spec=podspec([
        {"name": "p", "projected": {"sources": [{"configMap": {"name": "grafana-alerting-8m89429mmh"}}]}},
        {"name": "s", "secret": {"secretName": "grafana-notifications-5b6t9244hk"}}])),
    w("Pod", "puller", spec=podspec(pull=[{"name": "grafana-notifications-5t869t6bf8"}])),
    w("Pod", "csi-user", spec=podspec([{"name": "c", "csi": {"driver": "d",
                                        "nodePublishSecretRef": {"name": "grafana-notifications-9m8c97h6g7"}}}])),
    w("Job", "modelmanager-platform", spec={"template": {"spec": podspec(
        env_from=[{"configMapRef": {"name": "grafana-alerting-9m8c97h6g7"}}])}}),
    w("CronJob", "hub-keystore-renewal", spec={"jobTemplate": {"spec": {"template": {"spec": podspec(
        env=[{"name": "X", "valueFrom": {"configMapKeyRef": {"name": "grafana-alerting-b4f6tg8bk8", "key": "k"}}}])}}}}),
    w("Pod", "elsewhere", ns="kube-system", spec=podspec(cmvol("grafana-alerting-f9kd978ktf"))),
    w("Deployment", "blackbox-exporter", spec={"template": {"spec": podspec(cmvol("prometheus-config-4tg89hk246"))}}),
    w("StatefulSet", "prometheus", spec={"template": {"spec": podspec(cmvol("prometheus-config-672bg74dmt"))}}),
    w("DaemonSet", "alloy", spec={"template": {"spec": podspec(cmvol("prometheus-config-79d2gbh88t"))}}),
    w("ReplicationController", "legacy", spec={"template": {"spec": podspec(cmvol("prometheus-config-b5tg7bt2bb"))}}),
]

with open(os.path.join(out, "objects.yaml"), "w") as f:
    json.dump({"apiVersion": "v1", "kind": "List", "items": objects}, f, indent=1)
with open(os.path.join(out, "workloads.json"), "w") as f:
    json.dump({"apiVersion": "v1", "kind": "List", "items": workloads}, f, indent=1)
