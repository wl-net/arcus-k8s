"""Selection for prune_generated in deploy.sh; see the comment there.

plan BUILD DEFAULT_NS LABEL
    Reads the kustomize build and prints, tab-separated:
      generator KIND NS GENERATOR NAME TYPE   a labelled, hash-suffixed object
      built KIND NS NAME                      every ConfigMap and Secret in it
      note TEXT                               hash-suffixed objects without the label

select PLAN OBJECTS WORKLOADS LABEL INCLUDE_UNLABELLED
    OBJECTS has the namespaces' ConfigMaps and Secrets, one per line: kind,
    namespace, name, type, "owned", "applied", app.kubernetes.io/managed-by,
    "Helm", and "=" followed by the LABEL's value, or nothing when the object
    hasn't got the label (so an empty value isn't taken for no label).
    WORKLOADS has, for each namespace, a line
    "namespace NS" and then that namespace's 'kubectl get -o json' List. Prints
    "delete KIND NS NAME" or "keep KIND NS NAME WHY" for each object named like
    an older copy of a generator's output.
"""
import json
import re
import sys
from collections import defaultdict

# kustomize's suffix: the first 10 hex digits of a SHA-256, with 0, 1, 3, a and e
# turned into g, h, k, m and t
HASHED = re.compile(r"(.+)-[2456789bcdfghkmt]{10}")


def plan(build_file, default_ns, label):
    import yaml
    loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
    unlabelled, labelled = [], 0
    with open(build_file) as f:
        for doc in yaml.load_all(f, Loader=loader):
            if not isinstance(doc, dict) or doc.get("kind") not in ("ConfigMap", "Secret"):
                continue
            meta = doc["metadata"]
            kind, ns, name = doc["kind"], meta.get("namespace") or default_ns, meta["name"]
            print("\t".join(("built", kind, ns, name)))
            m = HASHED.fullmatch(name)
            if not m:
                continue
            if label in (meta.get("labels") or {}):
                labelled += 1
                print("\t".join(("generator", kind, ns, m.group(1), name, doc.get("type", ""))))
            else:
                unlabelled.append(name)
    if unlabelled and not labelled:
        print("note\tNone of the build's generated ConfigMaps and Secrets carries the " + label +
              " label yet: its kustomization predates the label. The next apply writes it with the label, "
              "and older copies can be told apart from then on.")
    elif unlabelled:
        print("note\tLeaving the older copies of " + ", ".join(unlabelled) + " alone: they look generated "
              "but have no " + label + " label in the build. A -local overlay from before the label gets it at "
              "the next apply; another kustomization needs generatorOptions like config/kustomization.yaml's.")


def select(plan_file, objects_file, workloads_file, label, include_unlabelled):
    generators, built = {}, set()
    with open(plan_file) as f:
        for line in f.read().splitlines():
            fields = line.split("\t")
            if fields[0] == "generator":
                generators[tuple(fields[1:4])] = (fields[4], fields[5])
            elif fields[0] == "built":
                built.add(tuple(fields[1:4]))
    existing = {}
    with open(objects_file) as f:
        for line in f.read().splitlines():
            if not line:
                continue
            fields = line.split("\t")
            if len(fields) != 9:
                sys.exit("the ConfigMap and Secret list isn't in the expected form")
            existing[tuple(fields[:3])] = fields[3:]
    # One List per namespace, each after a "namespace NS" line, and one for every
    # namespace a generator's objects go to: nothing listed must not read as unused
    users, listed = defaultdict(list), set()
    with open(workloads_file) as f:
        blocks = re.split(r"^namespace (\S+)\n", f.read(), flags=re.M)
    if blocks[0].strip():
        sys.exit("the list of what might use them isn't in the expected form")
    for ns, text in zip(blocks[1::2], blocks[2::2]):
        doc = json.loads(text)
        if not isinstance(doc, dict) or doc.get("kind") != "List" or not isinstance(doc.get("items"), list):
            sys.exit(f"the list of what might use them in {ns} isn't a List")
        listed.add(ns)
        for w in doc["items"]:
            meta = w["metadata"]
            users[ns].append((f"{w['kind'].lower()}/{meta['name']}", json.dumps(w)))
    missing = {ns for _, ns, _ in generators} - listed
    if missing:
        sys.exit("nothing was listed for what might use them in " + ", ".join(sorted(missing)))
    for (kind, ns, name), (typ, owned, applied, managed, helm, mark) in sorted(existing.items()):
        m = HASHED.fullmatch(name)
        gen = generators.get((kind, ns, m.group(1))) if m else None
        if not gen or (kind, ns, name) in built or name == gen[0]:
            continue
        current, gen_type = gen
        using = [obj for obj, text in users[ns] if name in text]
        why = ""
        if (kind, ns, current) not in existing:
            why = f"the build's {current} isn't in the cluster"
        elif owned:
            why = "it has an owner"
        elif applied != "applied":
            why = "kubectl apply didn't create it"
        elif managed or helm:
            why = f"it is managed by {managed or helm}"
        elif typ != gen_type:
            why = f"its type is {typ or 'none'}, the build's is {gen_type or 'none'}"
        elif using:
            why = "in use by " + ", ".join(using[:3]) + (f" and {len(using) - 3} more" if len(using) > 3 else "")
        elif mark and mark != "=kustomize":
            why = f"its {label} label is {mark.removeprefix('=') or 'empty'}"
        elif not mark and include_unlabelled != "yes":
            why = f"it has no {label} label (made before the label existed?); --include-unlabelled would delete it"
        print("\t".join(("keep", kind, ns, name, why) if why else ("delete", kind, ns, name)))


if __name__ == "__main__":
    if sys.argv[1:2] == ["plan"] and len(sys.argv) == 5:
        plan(*sys.argv[2:])
    elif sys.argv[1:2] == ["select"] and len(sys.argv) == 7:
        select(*sys.argv[2:])
    else:
        sys.exit(__doc__)
