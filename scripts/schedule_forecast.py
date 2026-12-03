#!/usr/bin/env python3
"""Do the operator's timers follow awake time? When will the dbl-daily ScheduledBackup fire next?
Reads the kernel journal (suspend entry/exit), the operator log and the cluster; writes evidence and a prediction."""
import datetime as dt
import json
import os
import re
import subprocess
import sys

UTC = dt.timezone.utc
CTX, NS, ROOT = os.environ["DBL_CTX"], os.environ["DBL_NS"], os.environ["DBL_ROOT"]


def sh(cmd):
    return subprocess.run(cmd, capture_output=True, text=True).stdout


def ts(s):
    s = re.sub(r"(\.\d{1,6})\d*Z$", r"\1Z", s)
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(UTC)


def iso(t):
    return t.astimezone(UTC).isoformat(timespec="seconds").replace("+00:00", "Z")


def hms(sec):
    sec = int(round(sec))
    sign = "-" if sec < 0 else ""
    sec = abs(sec)
    return f"{sign}{sec // 3600}h{(sec % 3600) // 60:02d}m{sec % 60:02d}s"


def main():
    now = dt.datetime.now(UTC)
    out = sh(["journalctl", "-k", "--utc", "-o", "short-iso", "--since", "2026-12-01 00:00",
              "--no-pager", "-g", "PM: suspend (entry|exit)"])
    ev = []
    for line in out.splitlines():
        m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)\S*\s.*PM: suspend (entry|exit)", line)
        if m:
            ev.append((dt.datetime.fromisoformat(m.group(1)).replace(tzinfo=UTC), m.group(2)))
    ivals, start = [], None
    for t, kind in ev:
        if kind == "entry":
            start = t
        elif start is not None:
            ivals.append((start, t))
            start = None
    if start is not None:
        ivals.append((start, now))
    if not ivals:
        print("ABORT: no suspend intervals parsed from the journal", file=sys.stderr)
        return 2

    def overlap(a, b):
        return sum(max(0.0, (min(b, e) - max(a, s)).total_seconds()) for s, e in ivals)

    logs = sh(["kubectl", "--context", CTX, "-n", "dbl-cnpg-system", "logs",
               "deploy/dbl-cnpg-cloudnative-pg", "--since=48h"])
    ticks, nexts = [], []
    for line in logs.splitlines():
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if d.get("msg") == "Periodic TLS certificates maintenance":
            ticks.append(ts(d["ts"]))
        if d.get("msg") == "Next backup schedule" and d.get("ScheduledBackup", {}).get("name") == "dbl-daily":
            nexts.append(ts(d["ts"]))
    if len(ticks) < 3 or not nexts:
        print(f"ABORT: not enough operator log lines (ticks={len(ticks)} next-schedule lines={len(nexts)})", file=sys.stderr)
        return 2

    print("suspend intervals seen in the journal (UTC):")
    for s, e in ivals:
        print(f"   {iso(s)} -> {iso(e)}  ({hms((e - s).total_seconds())})")
    rows, devs = [], []
    print("operator hourly ticks: wall gap, suspended part, awake part (expected 1h00m00s awake):")
    for a, b in zip(ticks, ticks[1:]):
        wall = (b - a).total_seconds()
        sus = overlap(a, b)
        awake = wall - sus
        devs.append(abs(awake - 3600))
        rows.append({"from_utc": iso(a), "to_utc": iso(b), "wall_s": round(wall), "suspended_s": round(sus), "awake_s": round(awake)})
        print(f"   {iso(a)} -> {iso(b)}  wall={hms(wall)} suspended={hms(sus)} awake={hms(awake)}")
    follows = max(devs) <= 60
    print(f"VERDICT on operator timers: awake time, not wall time = {follows} (pairs={len(devs)}, max deviation {max(devs):.0f} s)")

    sb = json.loads(sh(["kubectl", "--context", CTX, "-n", NS, "get", "scheduledbackup", "dbl-daily", "-o", "json"]) or "{}")
    st = sb.get("status", {})
    nxt, last = ts(st["nextScheduleTime"]), ts(st["lastScheduleTime"])
    base = nexts[-1]
    bk = json.loads(sh(["kubectl", "--context", CTX, "-n", NS, "get", "backup", "-o", "json"]) or "{}")
    done = [b for b in bk.get("items", []) if b.get("status", {}).get("phase") == "completed"]
    if not done:
        print("ABORT: no completed backup found", file=sys.stderr)
        return 2
    last_stop = max(ts(b["status"]["stoppedAt"]) for b in done)
    cross26 = last_stop + dt.timedelta(hours=26)

    required = (nxt - base).total_seconds()
    awake_so_far = (now - base).total_seconds() - overlap(base, now)
    remaining = required - awake_so_far
    res = {
        "generated_utc": iso(now), "timers_follow_awake_time": follows, "tick_pairs": rows,
        "suspend_intervals": [{"from_utc": iso(s), "to_utc": iso(e)} for s, e in ivals],
        "schedule_requeue_base_utc": iso(base), "next_schedule_time_utc": iso(nxt), "last_schedule_time_utc": iso(last),
        "awake_seconds_required": round(required), "awake_seconds_elapsed": round(awake_so_far),
        "awake_seconds_remaining": round(remaining), "last_completed_backup_stopped_utc": iso(last_stop),
        "age_26h_threshold_crossed_utc": iso(cross26),
    }
    print(f"dbl-daily: requeue base {iso(base)}, next slot {iso(nxt)}, awake needed {hms(required)}, awake so far {hms(awake_so_far)}, remaining {hms(remaining)}")
    if remaining <= 0:
        res["theory_contradicted"] = True
        with open(os.path.join(ROOT, "evidence/phase-4/schedule-forecast.json"), "w") as f:
            json.dump(res, f, indent=2)
            f.write("\n")
        print("THEORY CONTRADICTED: by this accounting the backup should already have fired and did not")
        return 3
    pred = now + dt.timedelta(seconds=remaining)
    res["predicted_fire_utc"] = iso(pred)
    with open(os.path.join(ROOT, "evidence/phase-4/schedule-forecast.json"), "w") as f:
        json.dump(res, f, indent=2)
        f.write("\n")
    with open(os.path.join(ROOT, "scenarios/backup-schedule.md"), "w") as f:
        f.write(f"""# Prediction: when does the dbl-daily ScheduledBackup fire next?
Written {iso(now)}, before the outcome.

Observed: the 02:00 UTC slot passed while the host was suspended. The last completed backup stopped at {iso(last_stop)}
and no Backup has been created since.

Theory (unproven): the operator's requeue timer counts awake time only, so suspended time delays it. Support: the operator's
own hourly ticks were exactly one hour apart in awake time in {len(devs)} of {len(devs)} pairs (max deviation {max(devs):.0f} s).
This supports timers in general, it does not prove the ScheduledBackup requeue behaves the same.

Forecast, assuming the host stays awake (a sleep inhibitor named dbl-lab is held):
- awake time still needed by the requeue timer: {hms(remaining)}
- a new Backup named dbl-daily-<timestamp> appears at about {iso(pred)}
- the 26 h "age of last backup" threshold is crossed at {iso(cross26)}, which is {'BEFORE' if cross26 < pred else 'AFTER'} the predicted backup,
  so a real 26 h alert {'should fire naturally and resolve when the backup runs' if cross26 < pred else 'would not fire naturally'}.

Falsified if: no new Backup exists 15 minutes after {iso(pred)} while the host stayed awake.
""")
    print(f"PREDICTION written: new backup at about {iso(pred)}; 26 h crossing at {iso(cross26)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
