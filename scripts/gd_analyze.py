#!/usr/bin/env python3
"""Usage: gd_analyze.py ACK ERR FAULT_ISO POLL OLD_PRIMARY OUT_JSON
Write gap around the fault from the ledger timestamps, error window, and when the operator changed targetPrimary / currentPrimary."""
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
    before = [a for a in acks if a[1] <= fault]
    after = [a for a in acks if a[1] > fault]
    if not before or not after:
        print("ABORT: no acknowledgements on one side of the fault", file=sys.stderr)
        return 2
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
        "fault_utc": iso(fault),
        "last_ack_before_utc": iso(before[-1][1]), "first_ack_after_utc": iso(after[0][1]),
        "write_gap_seconds": round((after[0][1] - before[-1][1]).total_seconds(), 3),
        "acks_before": len(before), "acks_after": len(after),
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
