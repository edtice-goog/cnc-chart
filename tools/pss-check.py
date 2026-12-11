"""Check every pod template in a rendered chart against Pod Security "restricted" (Kubernetes' pod security standard).

usage: python3 tools/pss-check.py <rendered.yaml>      (needs PyYAML; PYTHONPATH may point at it)
Prints a count, then one line per violation: kind/name [init:]container: rule. Exit 0 always: tools/patch-dir.sh
decides. Pods that only `helm test` creates (annotation helm.sh/hook: test) are skipped: an install never makes them.
"""
import sys

import yaml

ALLOWED_VOLUMES = {"configMap", "csi", "downwardAPI", "emptyDir", "ephemeral", "persistentVolumeClaim", "projected",
                   "secret"}


def pod_spec(doc):
    k = doc.get("kind")
    s = doc.get("spec") or {}
    if k == "Pod":
        return s
    if k in ("Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job"):
        return (s.get("template") or {}).get("spec")
    if k == "CronJob":
        return (((s.get("jobTemplate") or {}).get("spec") or {}).get("template") or {}).get("spec")
    return None


def check(doc):
    out = []
    ps = pod_spec(doc)
    if ps is None:
        return out
    if "test" in ((doc.get("metadata") or {}).get("annotations") or {}).get("helm.sh/hook", "").split(","):
        return out
    name = f'{doc["kind"]}/{doc["metadata"]["name"]}'
    psc = ps.get("securityContext") or {}
    for f in ("hostNetwork", "hostPID", "hostIPC"):
        if ps.get(f):
            out.append(f"{name}: {f}")
    for v in ps.get("volumes") or []:
        t = [k for k in v if k != "name"]
        if t and t[0] not in ALLOWED_VOLUMES:
            out.append(f"{name}: volume {v['name']} type {t[0]}")
    pod_nonroot = psc.get("runAsNonRoot") is True
    pod_seccomp = (psc.get("seccompProfile") or {}).get("type") in ("RuntimeDefault", "Localhost")
    if psc.get("runAsUser") == 0:
        out.append(f"{name}: pod runAsUser 0")
    conts = [("init", c) for c in ps.get("initContainers") or []] + [("", c) for c in ps.get("containers") or []]
    for kind, c in conts:
        cn = f"{name} {kind + ':' if kind else ''}{c['name']}"
        sc = c.get("securityContext") or {}
        if sc.get("privileged"):
            out.append(f"{cn}: privileged")
        if sc.get("allowPrivilegeEscalation") is not False:
            out.append(f"{cn}: allowPrivilegeEscalation not false")
        caps = sc.get("capabilities") or {}
        if "ALL" not in (caps.get("drop") or []):
            out.append(f"{cn}: capabilities.drop lacks ALL")
        extra = [a for a in caps.get("add") or [] if a != "NET_BIND_SERVICE"]
        if extra:
            out.append(f"{cn}: capabilities.add {extra}")
        nonroot = sc.get("runAsNonRoot")
        if not (nonroot is True or (pod_nonroot and nonroot is not False)):
            out.append(f"{cn}: runAsNonRoot not true")
        if sc.get("runAsUser") == 0:
            out.append(f"{cn}: runAsUser 0")
        seccomp = (sc.get("seccompProfile") or {}).get("type")
        if not (seccomp in ("RuntimeDefault", "Localhost") or (pod_seccomp and seccomp is None)):
            out.append(f"{cn}: seccompProfile not RuntimeDefault")
        for p in c.get("ports") or []:
            if p.get("hostPort"):
                out.append(f"{cn}: hostPort")
    return out


docs = [d for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")) if isinstance(d, dict)]
pods = [d for d in docs if pod_spec(d) is not None]
bad = []
for d in docs:
    bad += check(d)
print(f"{len(pods)} pod templates, {len(bad)} violations")
for b in bad:
    print(b)
