#!/usr/bin/env python3
"""Query the lab Alertmanager through the API server service proxy.
Usage:
  amctl.py alerts                      list active alerts with their receivers
  amctl.py count                       number of active alerts
  amctl.py receivers NAME [NAME...]    exit 0 only if every NAME is a receiver in the loaded config
  amctl.py wait NAME firing|gone SECS [--save PATH]
Exit: 0 ok, 1 wrong kube context, 2 not reached / mismatch / error."""
import json
import subprocess
import sys
import time

import yaml

CTX, NS = "kind-dbl-cluster", "dbl-monitoring"
SVC = "dbl-monitoring-kube-promet-alertmanager"


def kube(args):
    return subprocess.run(["kubectl", "--context", CTX] + args, capture_output=True, text=True)


def api(path):
    r = kube(["-n", NS, "get", "svc", SVC, "-o", "json"])
    if r.returncode != 0:
        raise RuntimeError(" ".join(r.stderr.split())[:200])
    port = next(p["name"] for p in json.loads(r.stdout)["spec"]["ports"] if p["port"] == 9093)
    r = kube(["get", "--raw", f"/api/v1/namespaces/{NS}/services/{SVC}:{port}/proxy{path}"])
    if r.returncode != 0:
        raise RuntimeError(" ".join(r.stderr.split())[:200])
    return json.loads(r.stdout)


def active():
    return api("/api/v2/alerts?active=true&silenced=false&inhibited=false")


def main():
    a = sys.argv[1:]
    if not a:
        print(__doc__)
        return 2
    cur = subprocess.run(["kubectl", "config", "current-context"], capture_output=True, text=True).stdout.strip()
    if cur != CTX:
        print(f"REFUSING: kube context is '{cur}', expected '{CTX}'", file=sys.stderr)
        return 1
    try:
        if a[0] == "count":
            print(len(active()))
            return 0
        if a[0] == "alerts":
            al = active()
            print(f"[{len(al)} active alert(s)]")
            for x in al:
                lb = x["labels"]
                print(f"   {lb.get('alertname')} severity={lb.get('severity')} pod={lb.get('pod', '-')} "
                      f"receivers={[r['name'] for r in x['receivers']]} startsAt={x['startsAt']}")
            return 0
        if a[0] == "receivers":
            orig = api("/api/v2/status")["config"]["original"]
            have = [r["name"] for r in yaml.safe_load(orig).get("receivers", [])]
            missing = [n for n in a[1:] if n not in have]
            print(f"receivers in the loaded Alertmanager config: {have}")
            print("RECEIVERS GATE PASS" if not missing else f"RECEIVERS GATE FAIL: missing {missing}")
            return 0 if not missing else 2
        if a[0] == "wait":
            name, state, secs = a[1], a[2], float(a[3])
            save = a[a.index("--save") + 1] if "--save" in a else None
            end = time.time() + secs
            while True:
                al = [x for x in active() if x["labels"].get("alertname") == name]
                if state == "firing" and al:
                    if save:
                        with open(save, "w") as f:
                            json.dump(al, f, indent=2)
                            f.write("\n")
                    print(f"REACHED {name} firing startsAt={al[0]['startsAt']} "
                          f"receivers={[r['name'] for r in al[0]['receivers']]} series={len(al)}")
                    return 0
                if state == "gone" and not al:
                    print(f"REACHED {name} gone")
                    return 0
                if time.time() >= end:
                    print(f"TIMEOUT {name} never reached state {state}")
                    return 2
                time.sleep(5)
    except Exception as e:  # noqa: BLE001
        print("alertmanager query error:", e, file=sys.stderr)
        return 2
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
