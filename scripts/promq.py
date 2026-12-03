#!/usr/bin/env python3
"""Query the lab Prometheus through the API server service proxy.
Usage: promq.py EXPR [--keys k1,k2] [--max N]
Exit: 0 ok (even if empty), 1 wrong kube context, 2 query or access error."""
import json
import subprocess
import sys
import urllib.parse

CTX, NS = "kind-dbl-cluster", "dbl-monitoring"
SVC, PORT = "dbl-monitoring-kube-promet-prometheus", "http-web"


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return 2
    expr, keys, mx = args[0], None, 6
    if "--keys" in args:
        keys = args[args.index("--keys") + 1].split(",")
    if "--max" in args:
        mx = int(args[args.index("--max") + 1])
    cur = subprocess.run(["kubectl", "config", "current-context"], capture_output=True, text=True).stdout.strip()
    if cur != CTX:
        print(f"REFUSING: kube context is '{cur}', expected '{CTX}'", file=sys.stderr)
        return 1
    path = f"/api/v1/namespaces/{NS}/services/{SVC}:{PORT}/proxy/api/v1/query?query=" + urllib.parse.quote(expr)
    r = subprocess.run(["kubectl", "--context", CTX, "get", "--raw", path], capture_output=True, text=True)
    if r.returncode != 0:
        print("query error:", " ".join(r.stderr.split())[:200], file=sys.stderr)
        return 2
    d = json.loads(r.stdout)
    if d.get("status") != "success":
        print("query error:", str(d)[:200], file=sys.stderr)
        return 2
    if d["data"].get("resultType") == "scalar":
        print(f"[scalar] {expr} = {d['data']['result'][1]}")
        return 0
    res = d["data"]["result"]
    print(f"[{len(res)} series] {expr}")
    for s in res[:mx]:
        m = {k: v for k, v in s["metric"].items() if k != "__name__"}
        if keys:
            m = {k: m[k] for k in keys if k in m}
        print("   ", json.dumps(m, sort_keys=True)[:230], "=", s["value"][1])
    return 0


if __name__ == "__main__":
    sys.exit(main())
