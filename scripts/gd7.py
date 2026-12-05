#!/usr/bin/env python3
"""GD7: the lock pile-up. Subcommands:
  precheck        exit 0 only if lock_timeout and idle_in_transaction_session_timeout are still 0 for this role (a first run)
  selftest        the root-blocker safety check on synthetic rows, no database; exit 0 only if every case is judged as expected
  run OUTDIR      both phases (before and after the two timeouts); writes OUTDIR/raw.json
PG* variables come from the environment."""
import json
import os
import sys
import threading
import time

import psycopg
from psycopg import sql

BLOCKER, MIGR = "dbl-gd7-blocker", "dbl-gd7-migration"
PROBE_STMT_MS = 8000
ACTIVITY_SQL = """SELECT a.pid, a.application_name, a.state, a.wait_event_type, a.wait_event,
       round(extract(epoch FROM now() - a.xact_start)::numeric, 1), pg_blocking_pids(a.pid), left(a.query, 48)
  FROM pg_stat_activity a
 WHERE a.datname = current_database() AND a.pid <> pg_backend_pid() AND a.application_name LIKE 'dbl-gd7-%'
 ORDER BY a.pid"""
LOCKS_SQL = "SELECT l.pid, l.mode, l.granted FROM pg_locks l WHERE l.relation = 'gd7_orders'::regclass ORDER BY l.granted DESC, l.pid"


def conn(name, autocommit=True, **kw):
    return psycopg.connect(connect_timeout=5, autocommit=autocommit, application_name=name, **kw)


def show(c, what):
    return c.execute(f"SHOW {what}").fetchone()[0]


def choose_root(rows):
    """Return (pid, reason). pid None means: refuse to end anything."""
    blockers = set()
    for r in rows:
        blockers.update(r["blocked_by"])
    by_pid = {r["pid"]: r for r in rows}
    unknown = [p for p in blockers if p not in by_pid]
    if unknown:
        return None, f"blocker pid(s) {unknown} not visible in the activity view"
    roots = [p for p in blockers if not by_pid[p]["blocked_by"]]
    if len(roots) != 1:
        return None, f"expected exactly one root blocker, found {len(roots)}"
    r = by_pid[roots[0]]
    if r["state"] != "idle in transaction":
        return None, f"root blocker {r['pid']} is '{r['state']}', not idle in transaction"
    if r["application_name"] != BLOCKER:
        return None, f"root blocker {r['pid']} belongs to application '{r['application_name']}', not {BLOCKER}"
    return r["pid"], "ok"


def selftest():
    good = [
        {"pid": 1, "application_name": BLOCKER, "state": "idle in transaction", "blocked_by": []},
        {"pid": 2, "application_name": MIGR, "state": "active", "blocked_by": [1]},
        {"pid": 3, "application_name": "dbl-gd7-probe-same", "state": "active", "blocked_by": [2]},
    ]
    two_roots = good + [{"pid": 4, "application_name": BLOCKER, "state": "idle in transaction", "blocked_by": []},
                        {"pid": 5, "application_name": MIGR, "state": "active", "blocked_by": [4]}]
    cases = [
        ("the real situation (must pick pid 1)", good, 1),
        ("blocker belongs to another application (must refuse)", [dict(good[0], application_name="some-other-app")] + good[1:], None),
        ("blocker is active, not idle in transaction (must refuse)", [dict(good[0], state="active")] + good[1:], None),
        ("two independent root blockers (must refuse)", two_roots, None),
        ("blocker not visible in the view (must refuse)", good[1:], None),
    ]
    ok = True
    for name, rows, want in cases:
        pid, why = choose_root(rows)
        fine = pid == want
        ok = ok and fine
        print(f"   {'ok   ' if fine else 'WRONG'} {name}: pid={pid} ({why})")
    return 0 if ok else 1


class Probe(threading.Thread):
    def __init__(self, label, query, stop, t0):
        super().__init__(daemon=True)
        self.label, self.query, self.halt, self.t0 = label, query, stop, t0
        self.samples = []

    def run(self):
        c = None
        while not self.halt.is_set():
            try:
                if c is None or c.closed:
                    c = conn("dbl-gd7-probe-" + self.label, options=f"-c statement_timeout={PROBE_STMT_MS}")
                t = time.monotonic()
                try:
                    c.execute(self.query).fetchone()
                    out = "ok"
                except Exception as e:  # noqa: BLE001
                    msg = " ".join(str(e).split())
                    out = "lock_timeout" if "lock timeout" in msg else "statement_timeout" if "statement timeout" in msg else "error:" + msg[:60]
                self.samples.append((round(t - self.t0, 2), round((time.monotonic() - t) * 1000), out))
            except Exception as e:  # noqa: BLE001
                self.samples.append((round(time.monotonic() - self.t0, 2), 0, "connect:" + " ".join(str(e).split())[:60]))
                c = None
            self.halt.wait(0.5)


def summ(samples, lo, hi):
    s = [x for x in samples if lo <= x[0] < hi]
    if not s:
        return {"n": 0}
    ms = sorted(x[1] for x in s)
    kinds = {}
    for x in s:
        kinds[x[2]] = kinds.get(x[2], 0) + 1
    return {"n": len(ms), "p50_ms": ms[len(ms) // 2], "max_ms": ms[-1], "outcomes": kinds}


def diagnose(adm):
    cols = ["pid", "application_name", "state", "wait_event_type", "wait_event", "xact_age_s", "blocked_by", "query"]
    rows = [dict(zip(cols, r)) for r in adm.execute(ACTIVITY_SQL).fetchall()]
    for r in rows:
        r["xact_age_s"] = float(r["xact_age_s"]) if r["xact_age_s"] is not None else None
    locks = [{"pid": p, "mode": m, "granted": g} for p, m, g in adm.execute(LOCKS_SQL).fetchall()]
    pid, why = choose_root(rows)
    return rows, locks, pid, why


def run_phase(label, kill_manually):
    out = {"label": label}
    adm = conn("dbl-gd7-admin")
    out["settings_seen_by_a_new_session"] = {"lock_timeout": show(adm, "lock_timeout"),
                                             "idle_in_transaction_session_timeout": show(adm, "idle_in_transaction_session_timeout")}
    print(f"[{label}] a new session sees {out['settings_seen_by_a_new_session']}")
    stop = threading.Event()
    t0 = time.monotonic()
    pa = Probe("same", "SELECT count(*) FROM gd7_orders", stop, t0)
    pb = Probe("other", "SELECT count(*) FROM gd7_other", stop, t0)
    pa.start()
    pb.start()
    time.sleep(3)
    bc = conn(BLOCKER, autocommit=False)
    bc.execute("UPDATE gd7_orders SET note = 'held' WHERE id = 1")
    out["blocker_started_s"] = round(time.monotonic() - t0, 2)
    mig = {}

    def migrate():
        mc = conn(MIGR)
        ts = time.monotonic()
        try:
            mc.execute("ALTER TABLE gd7_orders ADD COLUMN gd7_new int")
            mig["result"] = "completed"
        except Exception as e:  # noqa: BLE001
            mig["result"] = "failed: " + " ".join(str(e).split())[:100]
        mig["start_s"] = round(ts - t0, 2)
        mig["end_s"] = round(time.monotonic() - t0, 2)
        mig["waited_s"] = round(mig["end_s"] - mig["start_s"], 2)
        mc.close()

    mt = threading.Thread(target=migrate, daemon=True)
    mt.start()
    time.sleep(2)
    rows, locks, root, why = diagnose(adm)
    print(f"[{label}] activity view 2 s after the migration started:")
    for r in rows:
        print(f"     pid={r['pid']} app={r['application_name']} state={r['state']} wait={r['wait_event_type']}/{r['wait_event']} xact_age_s={r['xact_age_s']} blocked_by={r['blocked_by']} query={r['query']}")
    print(f"[{label}] locks on gd7_orders: " + "; ".join(f"pid {l['pid']} {l['mode']} granted={l['granted']}" for l in locks))
    root_app = next((r["application_name"] for r in rows if r["pid"] == root), None)
    print(f"[{label}] root blocker: {root} ({why})")
    out["diagnosis"] = {"activity": rows, "locks": locks, "root_pid": root, "root_app": root_app, "root_reason": why}
    killed = done_after = None
    if kill_manually:
        time.sleep(10)
        if root is not None:
            killed = round(time.monotonic() - t0, 2)
            adm.execute("SELECT pg_terminate_backend(%s)", (root,))
            print(f"[{label}] ended the root blocker {root} at t={killed} s")
        else:
            print(f"[{label}] REFUSING to end anything ({why}); releasing only my own blocker connection")
            try:
                bc.close()
            except Exception:  # noqa: BLE001
                pass
        mt.join(20)
        if killed is not None and "end_s" in mig:
            done_after = round(mig["end_s"] - killed, 2)
        time.sleep(3)
    else:
        time.sleep(12)
        try:
            bc.execute("SELECT 1")
            out["blocker_after"] = "STILL ALIVE"
        except Exception as e:  # noqa: BLE001
            out["blocker_after"] = " ".join(str(e).split())[:140]
        mt.join(5)
        time.sleep(3)
    stop.set()
    pa.join(15)
    pb.join(15)
    try:
        bc.close()
    except Exception:  # noqa: BLE001
        pass
    lo, hi = mig.get("start_s", 0), mig.get("end_s", 999)
    out["migration"] = mig
    out["killed_at_s"] = killed
    out["migration_done_after_kill_s"] = done_after
    out["window"] = {"same": summ(pa.samples, lo, hi), "other": summ(pb.samples, lo, hi)}
    out["after_blocker"] = {"same": summ(pa.samples, out["blocker_started_s"], 999), "other": summ(pb.samples, out["blocker_started_s"], 999)}
    out["before_blocker"] = {"same": summ(pa.samples, 0, out["blocker_started_s"]), "other": summ(pb.samples, 0, out["blocker_started_s"])}
    print(f"[{label}] migration: {mig}")
    print(f"[{label}] probes of gd7_orders during the migration window: {out['window']['same']}")
    print(f"[{label}] probes of gd7_other during the migration window: {out['window']['other']}")
    print(f"[{label}] probes of gd7_orders from the blocker start to the end: {out['after_blocker']['same']}")
    return out, {"same": pa.samples, "other": pb.samples}


def precheck():
    c = conn("dbl-gd7-precheck")
    vals = {p: show(c, p) for p in ("lock_timeout", "idle_in_transaction_session_timeout")}
    print(f"role defaults seen by a new session: {vals}")
    return 0 if all(v == "0" for v in vals.values()) else 1


def run(outdir):
    os.makedirs(outdir, exist_ok=True)
    if precheck() != 0:
        print("REFUSING: this drill needs a first run (both timeouts still 0)")
        return 1
    adm = conn("dbl-gd7-setup")
    adm.execute("DROP TABLE IF EXISTS gd7_orders, gd7_other")
    adm.execute("CREATE TABLE gd7_orders(id bigint PRIMARY KEY, note text)")
    adm.execute("INSERT INTO gd7_orders SELECT g, 'x' FROM generate_series(1, 1000) g")
    adm.execute("CREATE TABLE gd7_other(id bigint PRIMARY KEY)")
    adm.execute("INSERT INTO gd7_other SELECT g FROM generate_series(1, 1000) g")
    raw = {"phases": {}, "samples": {}}
    r1, s1 = run_phase("before", True)
    raw["phases"]["before"], raw["samples"]["before"] = r1, s1
    adm.execute("ALTER TABLE gd7_orders DROP COLUMN IF EXISTS gd7_new")
    role = os.environ["PGUSER"]
    try:
        adm.execute(sql.SQL("ALTER ROLE {} SET lock_timeout = '3s'").format(sql.Identifier(role)))
        adm.execute(sql.SQL("ALTER ROLE {} SET idle_in_transaction_session_timeout = '10s'").format(sql.Identifier(role)))
    except Exception as e:  # noqa: BLE001
        print("FAIL: ALTER ROLE was refused:", " ".join(str(e).split())[:160])
        json.dump(raw, open(os.path.join(outdir, "raw.json"), "w"), indent=1)
        return 1
    print(f"[fix] ALTER ROLE {role} SET lock_timeout = '3s' and idle_in_transaction_session_timeout = '10s' (they stay set: this is the fix)")
    r2, s2 = run_phase("after", False)
    raw["phases"]["after"], raw["samples"]["after"] = r2, s2
    adm.execute("DROP TABLE IF EXISTS gd7_orders, gd7_other")
    json.dump(raw, open(os.path.join(outdir, "raw.json"), "w"), indent=1)
    return 0


if __name__ == "__main__":
    a = sys.argv[1:]
    if a == ["precheck"]:
        sys.exit(precheck())
    if a == ["selftest"]:
        sys.exit(selftest())
    if len(a) == 2 and a[0] == "run":
        sys.exit(run(a[1]))
    print(__doc__)
    sys.exit(2)
