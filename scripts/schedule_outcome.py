#!/usr/bin/env python3
"""Compare the committed schedule forecast with what happened. Every number comes from data, not from me."""
import datetime as dt
import json
import os
import re
import subprocess
import sys
import urllib.parse

UTC = dt.timezone.utc
CTX, ROOT = "kind-dbl-cluster", os.environ["DBL_ROOT"]


def sh(cmd):
    return subprocess.run(cmd, capture_output=True, text=True).stdout


def ts(s):
    s = re.sub(r"(\.\d{1,6})\d*Z$", r"\1Z", s)
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(UTC)


def iso(t):
    return t.astimezone(UTC).isoformat(timespec="seconds").replace("+00:00", "Z")


def hms(sec):
    sign = "-" if sec < 0 else ""
    sec = abs(int(round(sec)))
    return f"{sign}{sec // 3600}h{(sec % 3600) // 60:02d}m{sec % 60:02d}s"


def main():
    cur = sh(["kubectl", "config", "current-context"]).strip()
    if cur != CTX:
        print(f"REFUSING: kube context is '{cur}', expected '{CTX}'", file=sys.stderr)
        return 1
    now = dt.datetime.now(UTC)
    fc = json.load(open(os.path.join(ROOT, "evidence/phase-4/schedule-forecast.json")))
    base, req = ts(fc["schedule_requeue_base_utc"]), fc["awake_seconds_required"]
    predicted, written = ts(fc["predicted_fire_utc"]), ts(fc["generated_utc"])
    cross26, last_stop = ts(fc["age_26h_threshold_crossed_utc"]), ts(fc["last_completed_backup_stopped_utc"])

    out = sh(["journalctl", "-k", "--utc", "-o", "short-iso", "--since", "2026-12-01 00:00", "--no-pager", "-g", "PM: suspend (entry|exit)"])
    ev = []
    for line in out.splitlines():
        m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)\S*\s.*PM: suspend (entry|exit)", line)
        if m:
            ev.append((dt.datetime.fromisoformat(m.group(1)).replace(tzinfo=UTC), m.group(2)))
    ivals, start = [], None
    for t, k in ev:
        if k == "entry":
            start = t
        elif start is not None:
            ivals.append((start, t))
            start = None
    if start is not None:
        ivals.append((start, now))

    def susp(a, b):
        return sum(max(0.0, (min(b, e) - max(a, s)).total_seconds()) for s, e in ivals)

    def awake(a, b):
        return (b - a).total_seconds() - susp(a, b)

    bk = json.loads(sh(["kubectl", "--context", CTX, "-n", "dbl-data", "get", "backup", "-o", "json"]))["items"]
    cand = [b for b in bk if b["metadata"]["name"].startswith("dbl-daily-20261203")]
    if not cand:
        print("ABORT: no dbl-daily-20261203* backup found", file=sys.stderr)
        return 2
    created = ts(cand[0]["metadata"]["creationTimestamp"])

    got = awake(base, created)
    # when would awake-time accounting say the timer fires? walk the awake segments from base
    t, acc, fire = base, 0.0, None
    pts = sorted({base, now} | {x for iv in ivals for x in iv if base <= x <= now})
    for a, b in zip(pts, pts[1:]):
        seg = awake(a, b)
        if fire is None and acc + seg >= req:
            frac = (req - acc) / seg if seg else 0
            fire = a + (b - a) * frac
        acc += seg
    window_susp = susp(written, predicted)
    awake_after = susp(predicted, predicted + dt.timedelta(minutes=15)) == 0
    existed = any(ts(b["metadata"]["creationTimestamp"]) <= predicted + dt.timedelta(minutes=15) and b["metadata"]["name"].startswith("dbl-daily-20261203") for b in bk)

    # alert history from Prometheus
    q = urllib.parse.quote('ALERTS{alertname="DblPostgresBackupTooOld"}')
    s_, e_ = int((cross26 - dt.timedelta(hours=1)).timestamp()), int(now.timestamp())
    path = f"/api/v1/namespaces/dbl-monitoring/services/dbl-monitoring-kube-promet-prometheus:http-web/proxy/api/v1/query_range?query={q}&start={s_}&end={e_}&step=60"
    r = subprocess.run(["kubectl", "--context", CTX, "get", "--raw", path], capture_output=True, text=True)
    first_pending = first_firing = last_firing = None
    if r.returncode == 0:
        for s in json.loads(r.stdout)["data"]["result"]:
            st = s["metric"].get("alertstate")
            times = [dt.datetime.fromtimestamp(float(v[0]), UTC) for v in s["values"]]
            if not times:
                continue
            if st == "pending":
                first_pending = min(times) if first_pending is None else min(first_pending, min(times))
            if st == "firing":
                first_firing = min(times) if first_firing is None else min(first_firing, min(times))
                last_firing = max(times) if last_firing is None else max(last_firing, max(times))
    res = {
        "generated_utc": iso(now),
        "prediction_written_utc": iso(written), "predicted_fire_utc": iso(predicted), "actual_backup_created_utc": iso(created),
        "awake_seconds_required": req, "awake_seconds_base_to_created": round(got), "accounting_error_seconds": round(got - req),
        "accounting_predicted_fire_utc": iso(fire) if fire else None,
        "suspended_seconds_between_prediction_and_predicted_time": round(window_susp),
        "host_awake_whole_15_min_after_predicted": awake_after, "backup_existed_15_min_after_predicted": existed,
        "alert_expected_first_firing_utc": iso(cross26 + dt.timedelta(minutes=5)),
        "alert_first_pending_utc": iso(first_pending) if first_pending else None,
        "alert_first_firing_utc": iso(first_firing) if first_firing else None,
        "alert_last_firing_utc": iso(last_firing) if last_firing else None,
    }
    json.dump(res, open(os.path.join(ROOT, "evidence/phase-4/schedule-outcome.json"), "w"), indent=2)
    print(f"pre-registered forecast: new backup at {iso(predicted)} (written {iso(written)}, assumed the host stays awake)")
    print(f"actual: dbl-daily-20261203* created {iso(created)}")
    print(f"host suspended {hms(window_susp)} between the prediction and the predicted time, so the premise was violated")
    print(f"host awake during the 15 min after the predicted time: {awake_after}; backup existed then: {existed}")
    print(f"awake time from the requeue base {iso(base)} to the actual creation: {hms(got)} (forecast needed {hms(req)}, difference {hms(got - req)})")
    print(f"post-hoc accounting with the REAL suspend intervals says the timer fires at {iso(fire) if fire else 'n/a'}; actual {iso(created)}")
    print(f"BackupTooOld: expected first firing {res['alert_expected_first_firing_utc']} | pending {res['alert_first_pending_utc']} | firing {res['alert_first_firing_utc']} .. {res['alert_last_firing_utc']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
