#!/usr/bin/env python3
"""Grafana API client for the lab. A port-forward is started per request (it dies after one connection, F48).
Credentials come from .dbl-state/grafana.env and are never printed.
Usage: grafana_check.py datasource-uid | search | panels UID
Exit: 0 ok, 1 wrong kube context, 2 failure / no data / not found."""
import base64
import json
import os
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

CTX, NS, PORT = "kind-dbl-cluster", "dbl-monitoring", 25096
ROOT = os.environ.get("DBL_ROOT") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def creds():
    d = {}
    for ln in open(os.path.join(ROOT, ".dbl-state/grafana.env")):
        if "=" in ln:
            k, v = ln.rstrip("\n").split("=", 1)
            d[k] = v
    return d["admin-user"], d["admin-password"]


def port_open():
    s = socket.socket()
    s.settimeout(0.5)
    try:
        s.connect(("127.0.0.1", PORT))
        return True
    except OSError:
        return False
    finally:
        s.close()


def api(path):
    u, p = creds()
    auth = "Basic " + base64.b64encode(f"{u}:{p}".encode()).decode()
    last = None
    for _ in range(6):
        pf = subprocess.Popen(["kubectl", "--context", CTX, "-n", NS, "port-forward", "svc/dbl-monitoring-grafana", f"{PORT}:80"],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            for _ in range(20):
                if port_open():
                    break
                time.sleep(0.5)
            req = urllib.request.Request(f"http://127.0.0.1:{PORT}{path}", headers={"Authorization": auth})
            with urllib.request.urlopen(req, timeout=10) as r:
                return json.loads(r.read())
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            last = e
        except Exception as e:  # noqa: BLE001
            last = e
        finally:
            pf.terminate()
            try:
                pf.wait(timeout=5)
            except Exception:  # noqa: BLE001
                pf.kill()
        time.sleep(1)
    raise RuntimeError(f"grafana api failed: {type(last).__name__}")


def walk(panels):
    for p in panels or []:
        yield p
        yield from walk(p.get("panels"))


def main():
    a = sys.argv[1:]
    cur = subprocess.run(["kubectl", "config", "current-context"], capture_output=True, text=True).stdout.strip()
    if cur != CTX:
        print(f"REFUSING: kube context is '{cur}', expected '{CTX}'", file=sys.stderr)
        return 1
    try:
        if a == ["datasource-uid"]:
            ds = [d for d in api("/api/datasources") if d.get("type") == "prometheus" and d.get("isDefault")]
            if len(ds) != 1:
                print(f"expected exactly one default prometheus datasource, found {len(ds)}", file=sys.stderr)
                return 2
            print(ds[0]["uid"])
            return 0
        if a == ["search"]:
            res = api("/api/search?type=dash-db") or []
            print(f"[{len(res)} dashboards]")
            for d in res:
                print(f"   {d['uid']} | {d['title']}")
            return 0
        if len(a) == 2 and a[0] == "panels":
            dash = api(f"/api/dashboards/uid/{a[1]}")
            if dash is None:
                print(f"dashboard {a[1]} not found")
                return 2
            ok, n = True, 0
            for p in walk(dash["dashboard"].get("panels")):
                for t in p.get("targets", []) or []:
                    expr = t.get("expr")
                    if not expr:
                        continue
                    n += 1
                    r = subprocess.run([sys.executable, os.path.join(ROOT, "scripts/promq.py"), expr, "--max", "0"], capture_output=True, text=True)
                    m = re.match(r"\[(\d+) series\]", r.stdout)
                    series = int(m.group(1)) if m else (1 if r.stdout.startswith("[scalar]") else -1)
                    print(f"   {'ok     ' if series > 0 else 'NO DATA'} series={series:<3} | {p.get('title', '?')}")
                    ok = ok and series > 0
            print(f"PANELS GATE {'PASS' if ok and n else 'FAIL'} ({n} queries)")
            return 0 if ok and n else 2
    except Exception as e:  # noqa: BLE001
        print("grafana check error:", e, file=sys.stderr)
        return 2
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
