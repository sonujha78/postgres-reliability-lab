#!/usr/bin/env python3
"""Connection storm client. Usage: storm.py CLIENTS SECONDS OUT_JSON [--think SECS]
PG* variables from the environment. All clients connect at the same moment, then each runs a point SELECT every think seconds on its own connection.
Prepared statements are off so that the comparison is about connections only. Exit 0 = ran, 2 = refused."""
import json
import random
import sys
import threading
import time

import psycopg

MAX_CLIENTS = 1000


def pct(v, p):
    if not v:
        return None
    v = sorted(v)
    return round(v[min(len(v) - 1, max(0, int(round(p / 100 * (len(v) - 1)))))], 2)


def main():
    a = sys.argv[1:]
    if len(a) < 3:
        print(__doc__)
        return 2
    clients, secs, out = int(a[0]), float(a[1]), a[2]
    think = float(a[a.index("--think") + 1]) if "--think" in a else 0.2
    if clients < 1 or clients > MAX_CLIENTS:
        print(f"REFUSING: {clients} clients (allowed 1 to {MAX_CLIENTS})", file=sys.stderr)
        return 2
    lock = threading.Lock()
    lat, conn_ms, errors, connected = [], [], {}, [0]
    go, end = threading.Event(), [0.0]

    def err(kind):
        with lock:
            errors[kind] = errors.get(kind, 0) + 1

    def classify(e):
        m = " ".join(str(e).split())
        if "too many clients" in m:
            return "too_many_clients"
        if "timeout" in m.lower() or "timed out" in m.lower():
            return "timeout"
        return "other: " + m[:80]

    def client():
        go.wait()
        t = time.monotonic()
        try:
            c = psycopg.connect(connect_timeout=5, autocommit=True, application_name="dbl-storm")
            c.prepare_threshold = None
        except Exception as e:  # noqa: BLE001
            err("connect:" + classify(e))
            return
        with lock:
            connected[0] += 1
            conn_ms.append((time.monotonic() - t) * 1000)
        try:
            while time.monotonic() < end[0]:
                t = time.monotonic()
                try:
                    c.execute("select abalance from pgbench_accounts where aid = %s", (random.randint(1, 200000),)).fetchone()
                    with lock:
                        lat.append((time.monotonic() - t) * 1000)
                except Exception as e:  # noqa: BLE001
                    err("query:" + classify(e))
                    break
                time.sleep(think)
        finally:
            try:
                c.close()
            except Exception:  # noqa: BLE001
                pass

    threads = [threading.Thread(target=client, daemon=True) for _ in range(clients)]
    for t in threads:
        t.start()
    t0 = time.monotonic()
    end[0] = t0 + secs
    go.set()
    for t in threads:
        t.join(timeout=secs + 20)
    dur = time.monotonic() - t0
    res = {
        "clients": clients, "seconds": secs, "think_seconds": think, "connected": connected[0], "connect_failed": clients - connected[0],
        "errors": errors, "error_total": sum(errors.values()), "queries_ok": len(lat), "qps": round(len(lat) / dur, 1),
        "latency_ms": {"p50": pct(lat, 50), "p95": pct(lat, 95), "p99": pct(lat, 99), "max": round(max(lat), 2) if lat else None},
        "connect_ms": {"p50": pct(conn_ms, 50), "p95": pct(conn_ms, 95), "max": round(max(conn_ms), 2) if conn_ms else None},
    }
    json.dump(res, open(out, "w"), indent=2)
    print(f"clients={clients} connected={res['connected']} connect_failed={res['connect_failed']} errors={errors} qps={res['qps']} latency_ms={res['latency_ms']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
