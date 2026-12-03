#!/usr/bin/env python3
"""List the alerting rules Prometheus has loaded for a group.
Usage: promrules.py GROUP EXPECTED_COUNT [REQUIRED_STATE]
Exit: 0 = exactly EXPECTED_COUNT rules, all health ok (and all in REQUIRED_STATE if given); 1 = wrong kube context; 2 = mismatch or error."""
import json
import subprocess
import sys

CTX, NS = "kind-dbl-cluster", "dbl-monitoring"
SVC, PORT = "dbl-monitoring-kube-promet-prometheus", "http-web"


def main():
    a = sys.argv[1:]
    if len(a) < 2:
        print(__doc__)
        return 2
    group, want = a[0], int(a[1])
    state = a[2] if len(a) > 2 else None
    cur = subprocess.run(["kubectl", "config", "current-context"], capture_output=True, text=True).stdout.strip()
    if cur != CTX:
        print(f"REFUSING: kube context is '{cur}', expected '{CTX}'", file=sys.stderr)
        return 1
    path = f"/api/v1/namespaces/{NS}/services/{SVC}:{PORT}/proxy/api/v1/rules?type=alert"
    r = subprocess.run(["kubectl", "--context", CTX, "get", "--raw", path], capture_output=True, text=True)
    if r.returncode != 0:
        print("query error:", " ".join(r.stderr.split())[:200], file=sys.stderr)
        return 2
    d = json.loads(r.stdout)
    rules = [x for g in d["data"]["groups"] if g["name"] == group for x in g["rules"]]
    print(f"group {group}: {len(rules)} alerting rule(s) loaded, {want} expected")
    for x in rules:
        err = x.get("lastError", "")
        print(f"   {x['name']:34} health={x.get('health')} state={x.get('state')} severity={x.get('labels', {}).get('severity')} for={x.get('duration')}s {err[:100]}")
    ok = len(rules) == want and all(x.get("health") == "ok" for x in rules)
    if state:
        ok = ok and all(x.get("state") == state for x in rules)
    print("RULES GATE PASS" if ok else "RULES GATE FAIL")
    return 0 if ok else 2


if __name__ == "__main__":
    sys.exit(main())
