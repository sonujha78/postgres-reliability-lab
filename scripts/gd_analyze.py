#!/usr/bin/env python3
"""Usage: gd_analyze.py ACK ERR FAULT_ISO POLL OLD_PRIMARY OUT_JSON
Outage = the largest gap between consecutive acknowledgements that ENDS after the fault (the first method looked only at the acks
on either side of the fault timestamp and missed outages that start a little later). Also: error window and primary-change timing."""
import datetime as dt
import json
import sys

UTC = dt.timezone.utc


def p(s):
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(UTC)


def iso(t):
    return t.astimezone(UTC).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def main():
    ack, err, fault_s, poll, old, out = sys.argv[1:7]
    fault = p(fault_s)
    acks = []
    for line in open(ack):
        line = line.strip()
        if line:
            s, t = line.split(",", 1)
            acks.append((int(s), p(t)))
    gaps = [(b[1] - a[1]).total_seconds() for a, b in zip(acks, acks[1:])]
    cand = [(g, a, b) for g, a, b in zip(gaps, acks, acks[1:]) if b[1] > fault]
    if not cand:
        print("ABORT: no acknowledgements after the fault", file=sys.stderr)
        return 2
    g, a, b = max(cand, key=lambda x: x[0])
    errs = []
    try:
        for line in open(err):
            parts = line.strip().split(",", 3)
            if len(parts) >= 3:
                errs.append((p(parts[1]), parts[2]))
    except FileNotFoundError:
        pass
    tgt_at = cur_at = None
    for line in open(poll):
        try:
            ep, rest = line.strip().split(" ", 1)
            cur, tgt, _ = rest.split("|", 2)
        except ValueError:
            continue
        ep = float(ep)
        if ep < fault.timestamp():
            continue
        if tgt_at is None and tgt and tgt != old:
            tgt_at = ep - fault.timestamp()
        if cur_at is None and cur and cur != old:
            cur_at = ep - fault.timestamp()
    res = {
        "fault_utc": iso(fault), "method": "largest ack gap ending after the fault",
        "write_gap_seconds": round(g, 3), "last_ack_before_gap_utc": iso(a[1]), "first_ack_after_gap_utc": iso(b[1]),
        "gap_starts_seconds_after_fault": round((a[1] - fault).total_seconds(), 3),
        "gap_visible": g > 1.0, "acks_total": len(acks),
        "errors": len(errs), "error_stages": sorted({e[1] for e in errs}),
        "first_error_utc": iso(errs[0][0]) if errs else None, "last_error_utc": iso(errs[-1][0]) if errs else None,
        "target_primary_changed_after_s": round(tgt_at, 1) if tgt_at is not None else None,
        "current_primary_changed_after_s": round(cur_at, 1) if cur_at is not None else None,
    }
    json.dump(res, open(out, "w"), indent=2)
    print(json.dumps(res))
    return 0


if __name__ == "__main__":
    sys.exit(main())
